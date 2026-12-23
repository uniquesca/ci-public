#!/usr/bin/env bash
# Variables and functions here are used by task.sh and by dispatch, which shellcheck cannot see.
# shellcheck disable=SC2034,SC2119,SC2120,SC2329
# Shared engine behind every project's task.sh. Do not copy it into a project: the project's
# task.sh downloads a pinned version, defines its own commands and calls run_task.
# See docs/task-runner.md.

if [[ -z "$project_path" ]]; then
  echo " ❌  project_path is not set. Run this through the project's task.sh." >&2
  exit 1
fi

# Everything from here on is exported, so .env values and the settings below reach docker compose
# and the commands it runs.
set -a

if [[ -f "$project_path/.env" ]]; then
  # shellcheck disable=SC1091
  source "$project_path/.env"
fi

# Empty means the name of the project folder: docker compose falls back to it by itself
compose_project="${COMPOSE_PROJECT_NAME:-}"
app_service="${SERVICE_NAME_APP:-app}"
app_env="${APP_ENV:-dev}"
compose_profile="${COMPOSE_PROFILE:-dev}"
xdebug_mode="${XDEBUG_MODE:-}"
behind_proxy="${BEHIND_PROXY:-1}"

# Docker Desktop on macOS maps file ownership itself and expects the default user.
if [[ "$OSTYPE" == darwin* ]]; then
  uid=1000
  gid=1000
else
  uid=$(id -u)
  gid=$(id -g)
fi

### Commands every project gets. A project overrides one by defining the same function in task.sh.

task_build()   { compose build "$@"; }
task_pull()    { compose pull "$@"; }
task_up()      { compose up "$@"; }
task_down()    { compose down "$@"; }
task_restart() { compose restart "$@"; }
task_logs()    { compose logs "$@"; }
task_connect() { app bash; }
task_exec()    { app "$@"; }
task_bash()    { app bash -c "$*"; }

# Tool commands exist only when the project has the tool's config, so `supports` stays truthful:
# CI uses it to decide which checks to run.
has() {
  local file
  for file in "$@"; do
    [[ -f "$project_path/$file" ]] && return 0
  done
  return 1
}

if has composer.json; then
  if has composer.phar; then
    task_composer() { app php composer.phar "$@"; }
  else
    task_composer() { app composer "$@"; }
  fi
fi
if has phpcs.xml phpcs.xml.dist .phpcs.xml .phpcs.xml.dist; then
  task_cs_check() { app ./vendor/bin/phpcs "$@"; }
  # phpcbf scans everything uncached every time. phpcs is cached, so ask it first.
  task_cs_fix() {
    if app ./vendor/bin/phpcs -q --report=summary "$@" > /dev/null 2>&1; then
      echo " ✅  Code style is already clean, phpcbf skipped"
      return 0
    fi
    app ./vendor/bin/phpcbf "$@"
  }
fi
if has psalm.xml psalm.xml.dist; then
  # Psalm drops to a single thread on CI unless --threads is on the command line
  task_psalm() {
    local threads=()
    if [[ " $* " != *" --threads"* && " $* " != *" --scan-threads"* ]]; then
      local cpus
      cpus="$(nproc 2>/dev/null || sysctl -n hw.ncpu)"
      threads=("--threads=$cpus" "--scan-threads=$cpus")
    fi
    app ./vendor/bin/psalm "${threads[@]}" "$@"
  }
fi
if declare -F task_cs_check > /dev/null || declare -F task_psalm > /dev/null; then
  task_code_quality() {
    local check failed=0
    for check in cs-fix cs-check psalm; do
      is_supported "$check" || continue
      echo " ⏩  Running $check..."
      "task_${check//-/_}" || failed=1
    done
    return "$failed"
  }
fi
if has phpunit.xml phpunit.xml.dist; then
  task_test() { app ./vendor/bin/phpunit "$@"; }
fi
if has phinx.php phinx.yml phinx.yaml phinx.json; then
  task_phinx()   { app ./vendor/bin/phinx "$@"; }
  task_migrate() { app ./vendor/bin/phinx migrate "$@"; }
fi
# Not yarn.lock alone: docker-deploy deletes it before retrying a failed install
if has yarn.lock || { has package.json && ! has package-lock.json; }; then
  task_yarn() { app yarn "$@"; }
elif has package-lock.json; then
  task_npm() { app npm "$@"; }
fi

# True when compose.yaml has a service called `mysql`
has_mysql() {
  [[ -f "$project_path/compose.yaml" ]] &&
    awk '/^[^ #]/ { s = /^services:/ } s && /^  mysql:/ { f = 1 } END { exit !f }' "$project_path/compose.yaml"
}

if has_mysql; then
  # The container already holds the credentials, so no project has to repeat them
  task_mysql() {
    # shellcheck disable=SC2016
    compose exec -T mysql sh -c 'exec mysql -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" "$@"' mysql "$@"
  }
  # 127.0.0.1, not the socket: during its first start MySQL answers on the socket before it is ready
  task_ping_mysql() {
    # shellcheck disable=SC2016
    compose exec -T mysql sh -c 'exec mysqladmin ping -h 127.0.0.1 -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" --silent'
  }
  task_reset_db() { reset_db "$@"; }
fi

### Helpers for task.sh

# docker compose with the project's files, project name and profile
compose() {
  env UID="$uid" GID="$gid" \
    COMPOSE_FILE="$compose_files" \
    COMPOSE_PROJECT_NAME="$compose_project" \
    VHOST_FILENAME="$vhost_filename" \
    XDEBUG_MODE="$xdebug_mode" \
    docker compose --profile "$compose_profile" "$@"
}

# Runs a command in the app container as the current user. A TTY only when there is one:
# deployments run task.sh over a non-interactive SSH session, where `exec --tty` fails with
# "the input device is not a TTY"
app() {
  local tty_flag=-T
  if [[ -t 0 && -t 1 ]]; then
    tty_flag=--tty
  fi
  compose exec "$tty_flag" -u "$uid:$gid" "$app_service" "$@"
}

# Same as app, with no TTY - for piping input in, like a SQL script
app_no_tty() {
  compose exec -T -u "$uid:$gid" "$app_service" "$@"
}

# Puts MySQL back to its first start: drops every database, then loads what the container has in
# /docker-entrypoint-initdb.d, with the MySQL image's own code, and runs `migrate`, since the dump can
# be older than the code. A project that needs more, such as test users, defines task_reset_db and
# calls this first.
reset_db() {
  if [[ "$1" != --yes ]]; then
    if [[ ! -t 0 ]]; then
      echo " ❌  This deletes all data in the mysql container. Pass --yes to confirm." >&2
      return 1
    fi
    local answer
    read -r -p " ⚠️  Delete all data in the mysql container and load it again? [y/N] " answer
    [[ "$answer" == [yY] ]] || return 1
  fi

  # shellcheck disable=SC2016
  compose exec -T mysql bash -c '
    source /usr/local/bin/docker-entrypoint.sh
    set -eo pipefail
    shopt -s nullglob
    dumps=(/docker-entrypoint-initdb.d/*.{sh,sql,sql.gz,sql.bz2,sql.xz,sql.zst})
    if [[ ${#dumps[@]} -eq 0 ]]; then
      echo "Nothing dropped: /docker-entrypoint-initdb.d has no dump to load" >&2
      exit 1
    fi
    docker_setup_env mysqld
    databases="$(docker_process_sql --database=mysql -N -e "SELECT schema_name FROM information_schema.schemata
      WHERE schema_name NOT IN (\"mysql\", \"sys\", \"information_schema\", \"performance_schema\")")"
    while IFS= read -r database; do
      [[ -z "$database" ]] || docker_process_sql --database=mysql -e "DROP DATABASE \`$database\`" < /dev/null
    done <<< "$databases"
    docker_process_sql --database=mysql -e "CREATE DATABASE \`$MYSQL_DATABASE\`"
    docker_process_init_files /docker-entrypoint-initdb.d/*
  ' || { echo " ❌  Resetting the database failed, see above" >&2; return 1; }
  if is_supported migrate; then
    echo " ⏩  Running migrations"
    task_migrate || { echo " ❌  The dump is loaded, but the migrations failed" >&2; return 1; }
  fi
  echo " ✅  The database is reset"
}

### Dispatch

is_supported() {
  [[ -n "$1" ]] && declare -F "task_${1//-/_}" > /dev/null
}

# The last line of every task.sh: run_task "$@"
run_task() {
  local args=() commands extra vhost_filename compose_files command_function

  # After the command, -e belongs to the command: `mysql -e "<sql>"`. --profile is taken anywhere,
  # because docker-spin-up appends it.
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == --profile ]]; then
      compose_profile="$2"
      shift 2 || shift
    elif [[ ${#args[@]} -eq 0 && ( "$1" == -e || "$1" == --env ) ]]; then
      app_env="$2"
      shift 2 || shift
    else
      args+=("$1")
      shift
    fi
  done
  set -- "${args[@]}"

  if [[ "$behind_proxy" == 1 ]]; then
    vhost_filename="vhost.conf"
  else
    vhost_filename="vhost_ssl.conf"
  fi

  compose_files="$project_path/compose.yaml"
  for extra in compose.override.yaml "compose.$compose_profile.yaml"; do
    if [[ -f "$project_path/$extra" ]]; then
      compose_files="$compose_files:$project_path/$extra"
    fi
  done

  commands="$(declare -F | awk '{print $3}' | sed -n 's/^task_//p' | tr '_' '-' | sort | tr '\n' ' ')"

  if [[ -z "$1" ]]; then
    echo " ❌  No command provided. Supported commands: $commands"
    exit 1
  fi

  if [[ "$1" == "supports" ]]; then
    if [[ -z "$2" ]]; then
      echo " ❌  No command specified to check."
      exit 1
    fi
    if is_supported "$2"; then
      echo " ✅  Command '$2' is supported."
      exit 0
    fi
    echo " ❌  Command '$2' is NOT supported."
    exit 1
  fi

  if ! is_supported "$1"; then
    echo " ❌  Command '$1' is not supported."
    echo " ✅  Supported commands are: $commands"
    exit 1
  fi

  echo " ⏩  Running command: $1"
  command_function="task_${1//-/_}"
  shift
  "$command_function" "$@"
  exit $?
}
