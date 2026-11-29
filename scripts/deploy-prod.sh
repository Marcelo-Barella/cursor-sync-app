#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit nullglob
umask 027
export LC_ALL=C TZ=UTC

readonly SHORT_SHA_LENGTH=7
readonly API_SERVICE=api
readonly WEB_SERVICE=web
readonly DB_SERVICE=postgres
readonly API_CONTAINER_PORT=8100
readonly WEB_CONTAINER_PORT=80
readonly WEB_INDEX_PATH=/usr/share/nginx/html/index.html
readonly MIGRATIONS_DIR=db/init
readonly MIGRATION_SESSION_SETTINGS="SET lock_timeout = '15s';
SET client_min_messages = warning;"
readonly HEALTH_POLL_SECONDS=2
readonly SHA_RE='^[0-9a-f]{40}$'
readonly BACKUP_PREFIX=cursor-sync-prod-
readonly BACKUP_NAME_RE='^cursor-sync-prod-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{7}$'
readonly LOCAL_URL_RE='^https?://[^/]+:[0-9]+$'
readonly BUNDLE_RE='/assets/index-[A-Za-z0-9_-]+\.js'
readonly PG_TARGET_ARGS="-U \"\${POSTGRES_USER:-postgres}\" -d \"\${POSTGRES_DB:-\${POSTGRES_USER:-postgres}}\""
readonly PSQL_IN_CONTAINER="exec psql -X -q -v ON_ERROR_STOP=1 $PG_TARGET_ARGS \"\$@\""
readonly PG_DUMP_IN_CONTAINER="exec pg_dump $PG_TARGET_ARGS --format=custom --compress=0"

DEPLOY_COMPOSE_FILE=${DEPLOY_COMPOSE_FILE:-docker-compose.prod.yml}
BACKUP_DIR=${BACKUP_DIR:-${HOME:?}/backups}
BACKUP_KEEP=${BACKUP_KEEP:-10}
LOG_DIR=${LOG_DIR:-$HOME/deploy-logs}
LOCK_FILE=${LOCK_FILE:-$HOME/.cursor-sync-deploy-prod.lock}
MIN_FREE_MB=${MIN_FREE_MB:-4096}
API_LOCAL_URL=${API_LOCAL_URL:-http://127.0.0.1:8110}
WEB_LOCAL_URL=${WEB_LOCAL_URL:-http://127.0.0.1:3110}
HEALTH_TIMEOUT_SECONDS=${HEALTH_TIMEOUT_SECONDS:-180}
ROLLBACK_IMAGE_KEEP=${ROLLBACK_IMAGE_KEEP:-3}

TARGET_SHA=""
TARGET_SHORT=""
PREV_SHORT=""
OLD_HEALTH_SHA=""
OLD_BUNDLE=""
NEW_BUNDLE=""
PROJECT=""
API_REF=""
WEB_REF=""
API_OLD_IMAGE=""
WEB_OLD_IMAGE=""
BACKUP_PATH=""
LOG_FILE=""
LOG_PID=""
LOCK_FD=""
WORK_DIR=""
HEALTH_STATUS=""
HEALTH_SHA=""
ROLLBACK_ARMED=0
ENV_CHANGED=0
IMAGES_TOUCHED=0
UP_ATTEMPTED=0

log() {
  printf '[deploy] %s\n' "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

output() {
  printf 'DEPLOY_OUTPUT %s=%s\n' "$1" "$2"
}

require_positive_int() {
  if [[ ! $2 =~ ^[1-9][0-9]*$ ]]; then
    printf '%s must be a positive integer (got %q)\n' "$1" "$2" >&2
    exit 1
  fi
}

validate_settings() {
  require_positive_int BACKUP_KEEP "$BACKUP_KEEP"
  require_positive_int MIN_FREE_MB "$MIN_FREE_MB"
  require_positive_int HEALTH_TIMEOUT_SECONDS "$HEALTH_TIMEOUT_SECONDS"
  require_positive_int ROLLBACK_IMAGE_KEEP "$ROLLBACK_IMAGE_KEEP"
  if [[ ! $API_LOCAL_URL =~ $LOCAL_URL_RE || ! $WEB_LOCAL_URL =~ $LOCAL_URL_RE ]]; then
    printf 'API_LOCAL_URL and WEB_LOCAL_URL must look like http://host:port\n' >&2
    exit 1
  fi
}

timestamp_lines() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    printf '%(%Y-%m-%dT%H:%M:%SZ)T %s\n' -1 "$line"
  done
}

start_logging() {
  mkdir -p -- "$LOG_DIR"
  LOG_FILE="$LOG_DIR/$(printf '%(%Y%m%dT%H%M%SZ)T' -1)-deploy-$$.log"
  exec > >(timestamp_lines | tee -p -a -- "$LOG_FILE") 2>&1
  LOG_PID=$!
  WORK_DIR=$(mktemp -d)
}

finish_logging() {
  exec 1>&- 2>&-
  if [[ -n $LOG_PID ]]; then
    wait "$LOG_PID" 2>/dev/null || true
  fi
}

validate_contract() {
  local head
  if [[ $# -ne 1 || ! $1 =~ $SHA_RE ]]; then
    die "usage: deploy-prod.sh <40-hex sha>"
  fi
  TARGET_SHA=$1
  TARGET_SHORT=${1:0:SHORT_SHA_LENGTH}
  if [[ ! ${PREV_SHA:-} =~ $SHA_RE ]]; then
    die "PREV_SHA must be set by the wrapper to the previous 40-hex HEAD"
  fi
  PREV_SHORT=${PREV_SHA:0:SHORT_SHA_LENGTH}
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    die "must run from the production git checkout"
  fi
  if ! git cat-file -e "$PREV_SHA^{commit}" 2>/dev/null; then
    die "PREV_SHA $PREV_SHA is not a commit in this checkout"
  fi
  head=$(git rev-parse HEAD)
  if [[ $head != "$TARGET_SHA" ]]; then
    die "HEAD is $head but the requested sha is $TARGET_SHA; the wrapper must check it out first"
  fi
  if [[ ! -f $DEPLOY_COMPOSE_FILE || ! -f .env ]]; then
    die "$PWD must contain $DEPLOY_COMPOSE_FILE and .env"
  fi
}

acquire_lock() {
  exec {LOCK_FD}>>"$LOCK_FILE"
  if ! flock -n "$LOCK_FD"; then
    die "another deploy holds $LOCK_FILE"
  fi
}

require_commands() {
  local cmd
  for cmd in "$@"; do
    if ! command -v "$cmd" >/dev/null; then
      die "required command not found: $cmd"
    fi
  done
}

compose() {
  docker compose -f "$DEPLOY_COMPOSE_FILE" "$@"
}

db_psql() {
  compose exec -T "$DB_SERVICE" sh -c "$PSQL_IN_CONTAINER" psql "$@"
}

url_port() {
  printf '%s\n' "${1##*:}"
}

image_repo() {
  local last=${1##*/}
  if [[ $last == *:* ]]; then
    printf '%s\n' "${1%:*}"
  else
    printf '%s\n' "$1"
  fi
}

json_string_field() {
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" <<<"$2"
}

bundle_in_file() {
  grep -oE "$BUNDLE_RE" -- "$1" | sed -n '1{s#.*/##;p;}' || true
}

check_free_space() {
  local avail
  avail=$(df -Pm -- "$1" | awk 'NR == 2 { print $4 }')
  if [[ ! $avail =~ ^[0-9]+$ ]] || ((avail < MIN_FREE_MB)); then
    die "insufficient disk space on $1: ${avail:-unknown}MB free, need ${MIN_FREE_MB}MB"
  fi
}

service_container() {
  local ids count
  ids=$(compose ps -q "$1")
  count=$(grep -c . <<<"$ids" || true)
  if [[ $count -ne 1 ]]; then
    die "expected exactly one running container for service '$1' in this compose project, found $count"
  fi
  if [[ $(docker inspect --format '{{.State.Running}}' "$ids") != true ]]; then
    die "container for service '$1' is not running"
  fi
  printf '%s\n' "$ids"
}

container_image_ref() {
  local ref
  ref=$(docker inspect --format '{{.Config.Image}}' "$1")
  if [[ -z $ref || $ref == *@* ]]; then
    die "unsupported image reference '$ref' for container $1"
  fi
  printf '%s\n' "$ref"
}

check_port_mapping() {
  local published expected
  published=$(compose port "$1" "$2")
  expected=$(url_port "$3")
  if [[ $published != *":$expected" ]]; then
    die "service '$1' publishes container port $2 on '$published', expected host port $expected ($3)"
  fi
}

read_health() {
  local body
  HEALTH_STATUS=""
  HEALTH_SHA=""
  body=$(curl -sS --max-time 5 -- "$API_LOCAL_URL/health" 2>/dev/null) || return 1
  HEALTH_STATUS=$(json_string_field status "$body")
  HEALTH_SHA=$(json_string_field gitSha "$body")
}

fetch_web() {
  curl -fsS --max-time 5 -o "$WORK_DIR/web.html" -- "$WEB_LOCAL_URL/" 2>/dev/null
}

wait_for_api() {
  local expected=$1 deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS))
  while true; do
    if read_health && [[ $HEALTH_STATUS == ok && $HEALTH_SHA == "$expected" ]]; then
      return 0
    fi
    if ((SECONDS >= deadline)); then
      log "api health: expected status=ok gitSha=$expected, last status=${HEALTH_STATUS:-unreachable} gitSha=${HEALTH_SHA:-none}"
      return 1
    fi
    sleep "$HEALTH_POLL_SECONDS"
  done
}

wait_for_web() {
  local expected=$1 deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS)) served=""
  while true; do
    if fetch_web; then
      served=$(bundle_in_file "$WORK_DIR/web.html")
      if [[ $served == "$expected" ]]; then
        return 0
      fi
    fi
    if ((SECONDS >= deadline)); then
      log "web: expected bundle $expected, last served ${served:-none}"
      return 1
    fi
    sleep "$HEALTH_POLL_SECONDS"
  done
}

statement_violation() {
  local s=$1 stripped
  local table='^create ((unlogged|temp|temporary) )?table ' table_ok='^create ((unlogged|temp|temporary) )?table if not exists '
  local index='^create (unique )?index ' index_ok='^create (unique )?index (concurrently )?if not exists '
  local object='^create (extension|schema|sequence) ' object_ok='^create (extension|schema|sequence) if not exists '
  local replaceable='^create (view|materialized view|function|procedure|trigger|rule) '
  local never='^create (type|domain) | add constraint | rename '
  local drop='^drop ' drop_ok='^drop [a-z ]*if exists '
  local insert='^insert into ' insert_ok=' on conflict '
  local add_column=' add column '
  stripped=${s//add column if not exists /}
  if [[ $s =~ $table && ! $s =~ $table_ok ]]; then
    echo "CREATE TABLE without IF NOT EXISTS"
  elif [[ $s =~ $index && ! $s =~ $index_ok ]]; then
    echo "CREATE INDEX without IF NOT EXISTS"
  elif [[ $s =~ $object && ! $s =~ $object_ok ]]; then
    echo "CREATE EXTENSION/SCHEMA/SEQUENCE without IF NOT EXISTS"
  elif [[ $s =~ $replaceable ]]; then
    echo "CREATE without OR REPLACE"
  elif [[ $s =~ $never ]]; then
    echo "statement that cannot be re-run (CREATE TYPE/DOMAIN, ADD CONSTRAINT, RENAME)"
  elif [[ $s =~ $drop && ! $s =~ $drop_ok ]]; then
    echo "DROP without IF EXISTS"
  elif [[ $s =~ $insert && ! $s =~ $insert_ok ]]; then
    echo "INSERT without ON CONFLICT"
  elif [[ $stripped =~ $add_column ]]; then
    echo "ADD COLUMN without IF NOT EXISTS"
  fi
}

idempotency_violations() {
  local flat stmt reason
  local -a stmts=()
  flat=$(sed 's/--.*$//' -- "$1" | tr -s '[:space:]' ' ' | tr '[:upper:]' '[:lower:]')
  IFS=';' read -r -a stmts <<<"$flat"
  for stmt in "${stmts[@]}"; do
    stmt=${stmt# }
    stmt=${stmt% }
    if [[ -z $stmt ]]; then
      continue
    fi
    reason=$(statement_violation "$stmt")
    if [[ -n $reason ]]; then
      printf '%s: %s: %.80s\n' "${1##*/}" "$reason" "$stmt"
    fi
  done
}

check_migrations_idempotent() {
  local path found violations=""
  for path in "$MIGRATIONS_DIR"/*.sql; do
    found=$(idempotency_violations "$path")
    if [[ -n $found ]]; then
      violations+="$found"$'\n'
    fi
  done
  if [[ -n $violations ]]; then
    while IFS= read -r found; do
      if [[ -n $found ]]; then
        log "not re-runnable: $found"
      fi
    done <<<"$violations"
    die "every $MIGRATIONS_DIR file is applied on every deploy and must be safely re-runnable; refusing to deploy"
  fi
}

preflight() {
  local api_cid web_cid
  log "preflight: target $TARGET_SHA, previous $PREV_SHA"
  require_commands docker git curl flock gzip df awk sed grep
  docker compose version >/dev/null
  mkdir -p -- "$BACKUP_DIR"
  check_free_space "$PWD"
  check_free_space "$BACKUP_DIR"
  check_free_space "$(docker info --format '{{.DockerRootDir}}')"
  git update-index -q --refresh || true
  if ! git diff --quiet HEAD -- || ! git diff --cached --quiet; then
    die "tracked files have local modifications; refusing to deploy"
  fi
  service_container "$DB_SERVICE" >/dev/null
  api_cid=$(service_container "$API_SERVICE")
  web_cid=$(service_container "$WEB_SERVICE")
  API_REF=$(container_image_ref "$api_cid")
  WEB_REF=$(container_image_ref "$web_cid")
  API_OLD_IMAGE=$(docker inspect --format '{{.Image}}' "$api_cid")
  WEB_OLD_IMAGE=$(docker inspect --format '{{.Image}}' "$web_cid")
  PROJECT=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$api_cid")
  check_port_mapping "$API_SERVICE" "$API_CONTAINER_PORT" "$API_LOCAL_URL"
  check_port_mapping "$WEB_SERVICE" "$WEB_CONTAINER_PORT" "$WEB_LOCAL_URL"
  if ! read_health || [[ $HEALTH_STATUS != ok || -z $HEALTH_SHA ]]; then
    die "current api is not healthy at $API_LOCAL_URL/health (status=${HEALTH_STATUS:-unreachable})"
  fi
  OLD_HEALTH_SHA=$HEALTH_SHA
  if ! fetch_web; then
    die "current web is not reachable at $WEB_LOCAL_URL"
  fi
  OLD_BUNDLE=$(bundle_in_file "$WORK_DIR/web.html")
  if [[ -z $OLD_BUNDLE ]]; then
    die "could not find an index-*.js bundle at $WEB_LOCAL_URL"
  fi
  check_migrations_idempotent
  log "preflight: project=$PROJECT api=$API_REF web=$WEB_REF health=$OLD_HEALTH_SHA bundle=$OLD_BUNDLE"
  output old_sha "$PREV_SHA"
  output old_health_sha "$OLD_HEALTH_SHA"
  output old_bundle "$OLD_BUNDLE"
  output target_sha "$TARGET_SHA"
}

prune_backups() {
  local -a names=()
  local path name excess i
  for path in "$BACKUP_DIR/$BACKUP_PREFIX"*/; do
    name=${path%/}
    name=${name##*/}
    if [[ $name =~ $BACKUP_NAME_RE ]]; then
      names+=("$name")
    fi
  done
  excess=$((${#names[@]} - BACKUP_KEEP))
  for ((i = 0; i < excess; i++)); do
    log "backup: retention removes ${names[i]}"
    rm -rf -- "${BACKUP_DIR:?}/${names[i]}"
  done
}

take_backup() {
  local dump
  BACKUP_PATH="$BACKUP_DIR/$BACKUP_PREFIX$(printf '%(%Y%m%dT%H%M%SZ)T' -1)-$PREV_SHORT"
  mkdir -m 700 -- "$BACKUP_PATH"
  dump="$BACKUP_PATH/db.dump.gz"
  log "backup: pg_dump -> $dump"
  compose exec -T "$DB_SERVICE" sh -c "$PG_DUMP_IN_CONTAINER" </dev/null | gzip -6 >"$dump.partial"
  gzip -t -- "$dump.partial"
  gzip -dc -- "$dump.partial" | compose exec -T "$DB_SERVICE" pg_restore --list >/dev/null
  mv -- "$dump.partial" "$dump"
  cp -p -- .env "$BACKUP_PATH/env"
  cp -p -- "$DEPLOY_COMPOSE_FILE" "$BACKUP_PATH/$DEPLOY_COMPOSE_FILE"
  printf 'prev_sha=%s\ntarget_sha=%s\napi_image=%s %s\nweb_image=%s %s\n' \
    "$PREV_SHA" "$TARGET_SHA" "$API_REF" "$API_OLD_IMAGE" "$WEB_REF" "$WEB_OLD_IMAGE" >"$BACKUP_PATH/deploy-info"
  output backup_path "$BACKUP_PATH"
  prune_backups
}

tag_rollback_images() {
  log "images: tagging rollback-$PREV_SHA"
  docker tag "$API_OLD_IMAGE" "$(image_repo "$API_REF"):rollback-$PREV_SHA"
  docker tag "$WEB_OLD_IMAGE" "$(image_repo "$WEB_REF"):rollback-$PREV_SHA"
}

replace_file_atomically() {
  local source=$1 dest=$2 tmp
  tmp=$(mktemp -- "$dest.tmp.XXXXXX")
  chmod --reference="$dest" -- "$tmp"
  cat -- "$source" >"$tmp"
  mv -f -- "$tmp" "$dest"
}

set_env_git_sha() {
  log "env: GIT_SHA=$TARGET_SHORT"
  awk -v value="$TARGET_SHORT" '
    /^[[:space:]]*(export[[:space:]]+)?GIT_SHA=/ { if (!done) print "GIT_SHA=" value; done = 1; next }
    { print }
    END { if (!done) print "GIT_SHA=" value }
  ' .env >"$WORK_DIR/env.next"
  ENV_CHANGED=1
  replace_file_atomically "$WORK_DIR/env.next" .env
}

apply_migrations() {
  local path count=0
  for path in "$MIGRATIONS_DIR"/*.sql; do
    log "migrate: $path"
    { printf '%s\n' "$MIGRATION_SESSION_SETTINGS"; cat -- "$path"; } | db_psql --single-transaction
    count=$((count + 1))
  done
  log "migrate: $count file(s) applied"
  output migrations_run "$count"
}

build_images() {
  log "build: $API_SERVICE $WEB_SERVICE"
  IMAGES_TOUCHED=1
  compose build "$API_SERVICE" "$WEB_SERVICE"
  docker run --rm --network none --entrypoint cat "$WEB_REF" "$WEB_INDEX_PATH" </dev/null >"$WORK_DIR/built-index.html"
  NEW_BUNDLE=$(bundle_in_file "$WORK_DIR/built-index.html")
  if [[ -z $NEW_BUNDLE ]]; then
    die "built web image has no index-*.js bundle"
  fi
  output new_bundle "$NEW_BUNDLE"
  if [[ $NEW_BUNDLE == "$OLD_BUNDLE" ]]; then
    log "build: web bundle unchanged ($NEW_BUNDLE), the web build output is identical"
    output web_changed false
  else
    output web_changed true
  fi
}

start_services() {
  log "up: $API_SERVICE $WEB_SERVICE (--no-deps)"
  UP_ATTEMPTED=1
  compose up -d --no-deps --no-build "$API_SERVICE" "$WEB_SERVICE"
}

verify_running_image() {
  local cid running expected
  cid=$(service_container "$1")
  running=$(docker inspect --format '{{.Image}}' "$cid")
  expected=$(docker image inspect --format '{{.Id}}' "$2")
  if [[ $running != "$expected" ]]; then
    die "service '$1' runs $running, expected freshly built $expected"
  fi
}

verify_deploy() {
  log "health: waiting for api gitSha=$TARGET_SHORT"
  if ! wait_for_api "$TARGET_SHORT"; then
    die "api health gate failed"
  fi
  log "health: waiting for web bundle $NEW_BUNDLE"
  if ! wait_for_web "$NEW_BUNDLE"; then
    die "web health gate failed"
  fi
  verify_running_image "$API_SERVICE" "$API_REF"
  verify_running_image "$WEB_SERVICE" "$WEB_REF"
}

prune_images() {
  local ref repo tags tag seen
  for ref in "$API_REF" "$WEB_REF"; do
    repo=$(image_repo "$ref")
    tags=$(docker image ls --format '{{.Tag}}' "$repo")
    seen=0
    while IFS= read -r tag; do
      if [[ $tag != rollback-* ]]; then
        continue
      fi
      seen=$((seen + 1))
      if ((seen <= ROLLBACK_IMAGE_KEEP)) || [[ $tag == "rollback-$PREV_SHA" ]]; then
        continue
      fi
      log "prune: removing $repo:$tag"
      docker image rm "$repo:$tag" >/dev/null || log "WARNING: could not remove $repo:$tag"
    done <<<"$tags"
  done
  docker image prune --force --filter "label=com.docker.compose.project=$PROJECT" >/dev/null
}

rollback() {
  local failed=0
  log "ROLLBACK: restoring $PREV_SHA"
  git checkout --detach --quiet "$PREV_SHA" || failed=1
  if ((ENV_CHANGED)); then
    replace_file_atomically "$BACKUP_PATH/env" .env || failed=1
  fi
  if ((IMAGES_TOUCHED)); then
    docker tag "$(image_repo "$API_REF"):rollback-$PREV_SHA" "$API_REF" || failed=1
    docker tag "$(image_repo "$WEB_REF"):rollback-$PREV_SHA" "$WEB_REF" || failed=1
    if ((UP_ATTEMPTED)); then
      compose up -d --no-deps --no-build --force-recreate "$API_SERVICE" "$WEB_SERVICE" || failed=1
    else
      compose up -d --no-deps --no-build "$API_SERVICE" "$WEB_SERVICE" || failed=1
    fi
  fi
  if [[ -n $OLD_HEALTH_SHA ]]; then
    wait_for_api "$OLD_HEALTH_SHA" || failed=1
  fi
  if [[ -n $OLD_BUNDLE ]]; then
    wait_for_web "$OLD_BUNDLE" || failed=1
  fi
  return "$failed"
}

on_err() {
  log "ERROR: exit $1 at line $2: $3"
}

on_exit() {
  local status=$?
  trap - ERR
  set +e
  if ((status != 0)); then
    status=1
    if ((ROLLBACK_ARMED)); then
      if rollback; then
        log "ROLLBACK: complete, checkout $PREV_SHA, api gitSha ${OLD_HEALTH_SHA:-unknown}. Migrations are not reverted; see docs/deploy-prod.md for DB restore${BACKUP_PATH:+ from $BACKUP_PATH}"
        output rollback ok
      else
        log "ROLLBACK FAILED: manual intervention required (docs/deploy-prod.md)"
        output rollback failed
      fi
    fi
    output result failure
  else
    output result success
  fi
  output log_file "$LOG_FILE"
  rm -rf -- "$WORK_DIR"
  finish_logging
  exit "$status"
}

main() {
  validate_settings
  start_logging
  trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  validate_contract "$@"
  acquire_lock
  ROLLBACK_ARMED=1
  preflight
  take_backup
  tag_rollback_images
  set_env_git_sha
  apply_migrations
  build_images
  start_services
  verify_deploy
  ROLLBACK_ARMED=0
  output new_sha "$TARGET_SHA"
  output new_short "$TARGET_SHORT"
  log "deploy: $PREV_SHA -> $TARGET_SHA complete"
  prune_images || log "WARNING: image prune failed"
}

main "$@"
