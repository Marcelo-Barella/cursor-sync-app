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
readonly MAIN_REF=refs/remotes/origin/main
readonly LEDGER_DDL_PATH=db/deploy/000_schema_migrations_ledger.sql
readonly MIGRATIONS_DIR=db/init
readonly MIGRATION_LOCK_TIMEOUT=15s
readonly HEALTH_POLL_SECONDS=2
readonly SHA_RE='^[0-9a-f]{40}$'
readonly MIGRATION_NAME_RE='^[0-9]{3}_[a-z0-9_]+\.sql$'
readonly BACKUP_NAME_RE='^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{7}$'
readonly LOCAL_URL_RE='^https?://[^/]+:[0-9]+$'
readonly BUNDLE_RE='/assets/index-[A-Za-z0-9_-]+\.js'
readonly CONFIG_KEYS=" PROD_DIR DEPLOY_COMPOSE_FILE DEPLOY_ROOT BACKUP_DIR BACKUP_KEEP LOG_DIR LOCK_FILE MIN_FREE_MB API_LOCAL_URL WEB_LOCAL_URL HEALTH_TIMEOUT_SECONDS ROLLBACK_IMAGE_KEEP "
readonly PG_TARGET_ARGS="-U \"\${POSTGRES_USER:-postgres}\" -d \"\${POSTGRES_DB:-\${POSTGRES_USER:-postgres}}\""
readonly PSQL_IN_CONTAINER="exec psql -X -q -v ON_ERROR_STOP=1 $PG_TARGET_ARGS \"\$@\""
readonly PG_DUMP_IN_CONTAINER="exec pg_dump $PG_TARGET_ARGS --format=custom --compress=0"
readonly EXIT_FAILED=1
readonly EXIT_USAGE=2
readonly EXIT_ROLLBACK_FAILED=3
readonly EXIT_LOCKED=75

MODE=""
TARGET_SHA=""
TARGET_SHORT=""
BASELINE_THROUGH=""
OLD_SHA=""
OLD_SHORT=""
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
CHANGED=0
declare -A LEDGER=()
IMAGES_TOUCHED=0
UP_ATTEMPTED=0

usage() {
  printf 'usage: %s deploy <40-hex-sha> | baseline <NNN_name.sql>\n' "${0##*/}" >&2
  exit "$EXIT_USAGE"
}

log() {
  printf '[deploy] %s\n' "$*" >&2
}

die() {
  log "ERROR: $*"
  exit "$EXIT_FAILED"
}

output() {
  printf 'DEPLOY_OUTPUT %s=%s\n' "$1" "$2"
}

parse_args() {
  if [[ $# -ne 2 ]]; then
    usage
  fi
  case $1 in
    deploy)
      if [[ ! $2 =~ $SHA_RE ]]; then
        usage
      fi
      MODE=deploy
      TARGET_SHA=$2
      TARGET_SHORT=${2:0:SHORT_SHA_LENGTH}
      ;;
    baseline)
      if [[ ! $2 =~ $MIGRATION_NAME_RE ]]; then
        usage
      fi
      MODE=baseline
      BASELINE_THROUGH=$2
      ;;
    *)
      usage
      ;;
  esac
}

load_config() {
  local file=$1 line key value
  if [[ ! -f $file ]]; then
    return 0
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ ^[[:space:]]*(#|$) ]]; then
      continue
    fi
    if [[ ! $line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
      printf 'invalid config line in %s: %s\n' "$file" "$line" >&2
      exit "$EXIT_USAGE"
    fi
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    if [[ $CONFIG_KEYS != *" $key "* ]]; then
      printf 'unknown config key in %s: %s\n' "$file" "$key" >&2
      exit "$EXIT_USAGE"
    fi
    if [[ -z ${!key+x} ]]; then
      printf -v "$key" '%s' "$value"
    fi
  done <"$file"
}

require_positive_int() {
  if [[ ! $2 =~ ^[1-9][0-9]*$ ]]; then
    printf '%s must be a positive integer (got %q)\n' "$1" "$2" >&2
    exit "$EXIT_USAGE"
  fi
}

apply_defaults() {
  if [[ -z ${PROD_DIR:-} ]]; then
    printf 'PROD_DIR must be set in %s or the environment\n' "$1" >&2
    exit "$EXIT_USAGE"
  fi
  DEPLOY_ROOT=${DEPLOY_ROOT:-/opt/cursor-sync}
  DEPLOY_COMPOSE_FILE=${DEPLOY_COMPOSE_FILE:-docker-compose.prod.yml}
  BACKUP_DIR=${BACKUP_DIR:-$DEPLOY_ROOT/backups}
  BACKUP_KEEP=${BACKUP_KEEP:-10}
  LOG_DIR=${LOG_DIR:-$DEPLOY_ROOT/logs}
  LOCK_FILE=${LOCK_FILE:-$DEPLOY_ROOT/run/deploy.lock}
  MIN_FREE_MB=${MIN_FREE_MB:-4096}
  API_LOCAL_URL=${API_LOCAL_URL:-http://127.0.0.1:8110}
  WEB_LOCAL_URL=${WEB_LOCAL_URL:-http://127.0.0.1:3110}
  HEALTH_TIMEOUT_SECONDS=${HEALTH_TIMEOUT_SECONDS:-180}
  ROLLBACK_IMAGE_KEEP=${ROLLBACK_IMAGE_KEEP:-3}
  require_positive_int BACKUP_KEEP "$BACKUP_KEEP"
  require_positive_int MIN_FREE_MB "$MIN_FREE_MB"
  require_positive_int HEALTH_TIMEOUT_SECONDS "$HEALTH_TIMEOUT_SECONDS"
  require_positive_int ROLLBACK_IMAGE_KEEP "$ROLLBACK_IMAGE_KEEP"
  if [[ ! $API_LOCAL_URL =~ $LOCAL_URL_RE || ! $WEB_LOCAL_URL =~ $LOCAL_URL_RE ]]; then
    printf 'API_LOCAL_URL and WEB_LOCAL_URL must look like http://host:port\n' >&2
    exit "$EXIT_USAGE"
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
  LOG_FILE="$LOG_DIR/$(printf '%(%Y%m%dT%H%M%SZ)T' -1)-$MODE-$$.log"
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

acquire_lock() {
  mkdir -p -- "${LOCK_FILE%/*}"
  exec {LOCK_FD}>>"$LOCK_FILE"
  if ! flock -n "$LOCK_FD"; then
    log "ERROR: another deploy holds $LOCK_FILE"
    exit "$EXIT_LOCKED"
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

psql_query() {
  db_psql -At -c "$1" </dev/null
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

has_csp_header() {
  grep -qi '^content-security-policy:' -- "$1"
}

has_csp_meta() {
  grep -qi 'http-equiv="Content-Security-Policy"' -- "$1"
}

check_free_space() {
  local avail
  avail=$(df -Pm -- "$1" | awk 'NR == 2 { print $4 }')
  if [[ ! $avail =~ ^[0-9]+$ ]] || (( avail < MIN_FREE_MB )); then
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
  curl -fsS --max-time 5 -D "$WORK_DIR/web.headers" -o "$WORK_DIR/web.html" -- "$WEB_LOCAL_URL/" 2>/dev/null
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
  local expected=$1 require_csp=$2 deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS)) served=""
  while true; do
    if fetch_web; then
      served=$(bundle_in_file "$WORK_DIR/web.html")
      if [[ $served == "$expected" ]] && { [[ $require_csp == 0 ]] || { has_csp_header "$WORK_DIR/web.headers" && has_csp_meta "$WORK_DIR/web.html"; }; }; then
        return 0
      fi
    fi
    if ((SECONDS >= deadline)); then
      log "web: expected bundle $expected (csp required: $require_csp), last served ${served:-none}"
      return 1
    fi
    sleep "$HEALTH_POLL_SECONDS"
  done
}

load_ledger() {
  local rows name sum
  LEDGER=()
  rows=$(db_psql -At -F $'\t' -c "SELECT filename, sha256 FROM public.schema_migrations ORDER BY filename" </dev/null)
  while IFS=$'\t' read -r name sum; do
    if [[ -n $name ]]; then
      LEDGER["$name"]=$sum
    fi
  done <<<"$rows"
}

ensure_ledger() {
  git show "$MAIN_REF:$LEDGER_DDL_PATH" | db_psql --single-transaction
}

check_ledger_ready() {
  local ledger schema count=0
  ledger=$(psql_query "SELECT to_regclass('public.schema_migrations') IS NOT NULL")
  schema=$(psql_query "SELECT to_regclass('public.users') IS NOT NULL")
  if [[ $ledger == t ]]; then
    count=$(psql_query "SELECT count(*) FROM public.schema_migrations")
  fi
  if [[ $schema == t && $count == 0 ]]; then
    die "schema exists but the schema_migrations ledger is empty: run the one-time baseline (docs/deploy-prod.md) before deploying"
  fi
  if [[ $ledger == t ]]; then
    load_ledger
    verify_ledger_checksums "$TARGET_SHA"
  fi
}

verify_ledger_checksums() {
  local files path name sum
  files=$(git ls-tree --name-only "$1" "$MIGRATIONS_DIR/")
  while IFS= read -r path; do
    name=${path##*/}
    if [[ -z $name || -z ${LEDGER[$name]+x} ]]; then
      continue
    fi
    sum=$(git show "$1:$path" | sha256sum)
    sum=${sum%% *}
    if [[ ${LEDGER[$name]} != "$sum" ]]; then
      die "migration $name was already applied with sha256 ${LEDGER[$name]} but $1 has $sum; applied migrations must never change"
    fi
  done <<<"$files"
}

preflight() {
  log "preflight: target $TARGET_SHA"
  require_commands docker git curl flock sha256sum gzip df awk sed grep
  if [[ ! -d $PROD_DIR ]]; then
    die "PROD_DIR $PROD_DIR does not exist"
  fi
  cd -- "$PROD_DIR"
  git rev-parse --is-inside-work-tree >/dev/null
  if [[ ! -f $DEPLOY_COMPOSE_FILE || ! -f .env ]]; then
    die "$PROD_DIR must contain $DEPLOY_COMPOSE_FILE and .env"
  fi
  docker compose version >/dev/null
  mkdir -p -- "$BACKUP_DIR"
  check_free_space "$PROD_DIR"
  check_free_space "$BACKUP_DIR"
  check_free_space "$(docker info --format '{{.DockerRootDir}}')"
  git update-index -q --refresh || true
  if ! git diff --quiet HEAD -- || ! git diff --cached --quiet; then
    die "tracked files in $PROD_DIR have local modifications; refusing to deploy"
  fi
  OLD_SHA=$(git rev-parse HEAD)
  OLD_SHORT=${OLD_SHA:0:SHORT_SHA_LENGTH}
  git fetch --prune --quiet origin
  if ! git cat-file -e "$TARGET_SHA^{commit}" 2>/dev/null; then
    die "commit $TARGET_SHA not found after fetching origin"
  fi
  if ! git merge-base --is-ancestor "$TARGET_SHA" "$MAIN_REF"; then
    die "commit $TARGET_SHA is not reachable from origin/main"
  fi
  local api_cid web_cid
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
    die "could not find an index-*.js bundle in $WEB_LOCAL_URL"
  fi
  check_ledger_ready
  log "preflight: project=$PROJECT checkout=$OLD_SHA health=$OLD_HEALTH_SHA bundle=$OLD_BUNDLE"
  output old_sha "$OLD_SHA"
  output old_health_sha "$OLD_HEALTH_SHA"
  output old_bundle "$OLD_BUNDLE"
  output target_sha "$TARGET_SHA"
}

prune_backups() {
  local -a names=()
  local path name excess i
  for path in "$BACKUP_DIR"/*/; do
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
  BACKUP_PATH="$BACKUP_DIR/$(printf '%(%Y%m%dT%H%M%SZ)T' -1)-$OLD_SHORT"
  mkdir -m 700 -- "$BACKUP_PATH"
  dump="$BACKUP_PATH/db.dump.gz"
  log "backup: pg_dump -> $dump"
  compose exec -T "$DB_SERVICE" sh -c "$PG_DUMP_IN_CONTAINER" </dev/null | gzip -6 >"$dump.partial"
  gzip -t -- "$dump.partial"
  gzip -dc -- "$dump.partial" | compose exec -T "$DB_SERVICE" pg_restore --list >/dev/null
  mv -- "$dump.partial" "$dump"
  cp -p -- .env "$BACKUP_PATH/env"
  cp -p -- "$DEPLOY_COMPOSE_FILE" "$BACKUP_PATH/$DEPLOY_COMPOSE_FILE"
  printf 'old_sha=%s\ntarget_sha=%s\napi_image=%s %s\nweb_image=%s %s\n' \
    "$OLD_SHA" "$TARGET_SHA" "$API_REF" "$API_OLD_IMAGE" "$WEB_REF" "$WEB_OLD_IMAGE" >"$BACKUP_PATH/deploy-info"
  output backup_path "$BACKUP_PATH"
  prune_backups
}

tag_rollback_images() {
  log "images: tagging rollback-$OLD_SHORT"
  docker tag "$API_OLD_IMAGE" "$(image_repo "$API_REF"):rollback-$OLD_SHORT"
  docker tag "$WEB_OLD_IMAGE" "$(image_repo "$WEB_REF"):rollback-$OLD_SHORT"
}

checkout_target() {
  log "git: checkout --detach $TARGET_SHA"
  git checkout --detach --quiet "$TARGET_SHA"
  if [[ $(git rev-parse HEAD) != "$TARGET_SHA" ]]; then
    die "checkout did not land on $TARGET_SHA"
  fi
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
  replace_file_atomically "$WORK_DIR/env.next" .env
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
  if ! has_csp_meta "$WORK_DIR/built-index.html"; then
    die "built web index.html has no Content-Security-Policy meta tag"
  fi
  output new_bundle "$NEW_BUNDLE"
  if [[ $NEW_BUNDLE == "$OLD_BUNDLE" ]]; then
    log "build: web bundle unchanged ($NEW_BUNDLE)"
    output web_changed false
  else
    output web_changed true
  fi
}

migration_stream() {
  printf "SET LOCAL lock_timeout = '%s';\n" "$MIGRATION_LOCK_TIMEOUT"
  cat -- "$1"
  printf "\nINSERT INTO public.schema_migrations (filename, sha256, baseline) VALUES (:'mig_file', :'mig_sha', false);\n"
}

apply_migrations() {
  local path name sum applied=0
  ensure_ledger
  load_ledger
  for path in "$MIGRATIONS_DIR"/*.sql; do
    name=${path##*/}
    if [[ ! $name =~ $MIGRATION_NAME_RE ]]; then
      die "unexpected migration filename: $name"
    fi
    sum=$(sha256sum -- "$path")
    sum=${sum%% *}
    if [[ -n ${LEDGER[$name]+x} ]]; then
      if [[ ${LEDGER[$name]} != "$sum" ]]; then
        die "migration $name was already applied with sha256 ${LEDGER[$name]} but the file now hashes to $sum"
      fi
      continue
    fi
    log "migrate: applying $name"
    migration_stream "$path" | db_psql --single-transaction -v mig_file="$name" -v mig_sha="$sum"
    applied=$((applied + 1))
  done
  log "migrate: $applied file(s) applied"
  output migrations_applied "$applied"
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
  log "health: waiting for web bundle $NEW_BUNDLE with CSP"
  if ! wait_for_web "$NEW_BUNDLE" 1; then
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
      if ((seen <= ROLLBACK_IMAGE_KEEP)) || [[ $tag == "rollback-$OLD_SHORT" ]]; then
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
  log "ROLLBACK: restoring $OLD_SHA"
  git checkout --detach --force --quiet "$OLD_SHA" || failed=1
  replace_file_atomically "$BACKUP_PATH/env" .env || failed=1
  if ((IMAGES_TOUCHED)); then
    docker tag "$(image_repo "$API_REF"):rollback-$OLD_SHORT" "$API_REF" || failed=1
    docker tag "$(image_repo "$WEB_REF"):rollback-$OLD_SHORT" "$WEB_REF" || failed=1
  fi
  if ((UP_ATTEMPTED)); then
    compose up -d --no-deps --no-build --force-recreate "$API_SERVICE" "$WEB_SERVICE" || failed=1
  fi
  wait_for_api "$OLD_HEALTH_SHA" || failed=1
  wait_for_web "$OLD_BUNDLE" 0 || failed=1
  return "$failed"
}

on_err() {
  log "ERROR: exit $1 at line $2: $3"
}

on_exit() {
  local status=$?
  trap - ERR
  set +e
  if ((status != 0 && status != EXIT_LOCKED)); then
    status=$EXIT_FAILED
  fi
  if ((status != 0 && CHANGED == 1)); then
    if rollback; then
      log "ROLLBACK: complete, running $OLD_SHA (gitSha $OLD_HEALTH_SHA). Migrations are not reverted; see docs/deploy-prod.md for DB restore from $BACKUP_PATH"
      output rollback ok
    else
      log "ROLLBACK FAILED: manual intervention required (docs/deploy-prod.md)"
      output rollback failed
      status=$EXIT_ROLLBACK_FAILED
    fi
  fi
  if ((status == 0)); then
    output result success
  else
    output result failure
  fi
  output log_file "$LOG_FILE"
  rm -rf -- "$WORK_DIR"
  finish_logging
  exit "$status"
}

run_deploy() {
  preflight
  take_backup
  tag_rollback_images
  CHANGED=1
  checkout_target
  set_env_git_sha
  build_images
  apply_migrations
  start_services
  verify_deploy
  CHANGED=0
  output new_sha "$TARGET_SHA"
  output new_short "$TARGET_SHORT"
  log "deploy: $OLD_SHA -> $TARGET_SHA complete"
  prune_images || log "WARNING: image prune failed"
}

expected_objects() {
  local flat
  flat=$(sed 's/--.*$//' | tr -s '[:space:]' ' ' | tr '[:upper:]' '[:lower:]')
  { grep -oE 'create extension (if not exists )?[a-z0-9_]+' <<<"$flat" || true; } | awk '{ print "extension", $NF }'
  { grep -oE 'create table (if not exists )?[a-z0-9_.]+' <<<"$flat" || true; } | awk '{ print "relation", $NF }'
  { grep -oE 'create (unique )?index (concurrently )?(if not exists )?[a-z0-9_.]+' <<<"$flat" || true; } | awk '{ print "relation", $NF }'
  { grep -oE 'alter table (if exists )?(only )?[a-z0-9_.]+ add column (if not exists )?[a-z0-9_]+' <<<"$flat" || true; } |
    awk '{ for (i = 1; i <= NF; i++) if ($i == "add") t = $(i - 1); print "column", t, $NF }'
}

object_present() {
  local kind=$1 name=${2#public.} column=${3:-}
  if [[ $name == *.* ]]; then
    return 1
  fi
  case $kind in
    extension) [[ $(psql_query "SELECT count(*) FROM pg_extension WHERE extname = '$name'") == 1 ]] ;;
    relation) [[ $(psql_query "SELECT to_regclass('public.$name') IS NOT NULL") == t ]] ;;
    column) [[ $(psql_query "SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = '$name' AND column_name = '$column'") == 1 ]] ;;
    *) return 1 ;;
  esac
}

run_baseline() {
  local -a inserts=()
  local files path name sum objects kind obj column found reached=0
  log "baseline: through $BASELINE_THROUGH"
  require_commands docker git sha256sum awk sed grep
  cd -- "$PROD_DIR"
  git fetch --prune --quiet origin
  files=$(git ls-tree --name-only "$MAIN_REF" "$MIGRATIONS_DIR/" | sort)
  if ! grep -qx -- "$MIGRATIONS_DIR/$BASELINE_THROUGH" <<<"$files"; then
    die "$BASELINE_THROUGH does not exist in origin/main:$MIGRATIONS_DIR"
  fi
  ensure_ledger
  load_ledger
  while IFS= read -r path; do
    name=${path##*/}
    if [[ ! $name =~ $MIGRATION_NAME_RE ]]; then
      die "unexpected migration filename: $name"
    fi
    sum=$(git show "$MAIN_REF:$path" | sha256sum)
    sum=${sum%% *}
    if [[ -n ${LEDGER[$name]+x} ]]; then
      if [[ ${LEDGER[$name]} != "$sum" ]]; then
        die "ledger has $name with sha256 ${LEDGER[$name]} but origin/main hashes to $sum"
      fi
      log "baseline: $name already recorded"
    else
      objects=$(git show "$MAIN_REF:$path" | expected_objects)
      found=0
      while read -r kind obj column; do
        if [[ -z $kind ]]; then
          continue
        fi
        if ! object_present "$kind" "$obj" "$column"; then
          die "refusing to baseline $name: $kind $obj${column:+.$column} is not present in the database"
        fi
        found=$((found + 1))
      done <<<"$objects"
      if ((found == 0)); then
        die "refusing to baseline $name: no verifiable objects found"
      fi
      log "baseline: $name verified ($found objects)"
      inserts+=("INSERT INTO public.schema_migrations (filename, sha256, baseline) VALUES ('$name', '$sum', true);")
    fi
    if [[ $name == "$BASELINE_THROUGH" ]]; then
      reached=1
      break
    fi
  done <<<"$files"
  if ((!reached)); then
    die "did not reach $BASELINE_THROUGH"
  fi
  if ((${#inserts[@]} > 0)); then
    printf '%s\n' "${inserts[@]}" | db_psql --single-transaction
  fi
  log "baseline: recorded ${#inserts[@]} file(s)"
  output baselined "${#inserts[@]}"
}

main() {
  local config=${DEPLOY_CONFIG:-/opt/cursor-sync/etc/deploy.conf}
  parse_args "$@"
  load_config "$config"
  apply_defaults "$config"
  start_logging
  trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  acquire_lock
  case $MODE in
    deploy) run_deploy ;;
    baseline) run_baseline ;;
  esac
}

main "$@"
