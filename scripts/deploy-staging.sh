#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit
umask 027
export LC_ALL=C TZ=UTC

readonly DEPLOY_MODE_REQUIRED=staging
readonly COMPOSE_PROJECT=cursor-sync-staging-web
readonly COMPOSE_FILE=compose.staging-web.yml
readonly WEB_SERVICE=web
readonly WEB_CONTAINER_PORT=80
readonly WEB_INDEX_PATH=/usr/share/nginx/html/index.html
readonly HEALTH_POLL_SECONDS=2
readonly SHA_RE='^[0-9a-f]{40}$'
readonly LOCAL_URL_RE='^https?://[^/]+:[0-9]+$'
readonly BUNDLE_RE='/assets/index-[A-Za-z0-9_-]+\.js'
readonly EXIT_ROLLED_BACK=1
readonly EXIT_ROLLBACK_FAILED=3
readonly EXIT_REFUSED=10
readonly EXIT_LOCKED=11

LOG_DIR=${LOG_DIR:-${HOME:?}/deploy-logs}
LOCK_FILE=${LOCK_FILE:-$HOME/.cursor-sync-deploy-staging-web.lock}
WEB_LOCAL_URL=${WEB_LOCAL_URL:-http://127.0.0.1:3130}
HEALTH_TIMEOUT_SECONDS=${HEALTH_TIMEOUT_SECONDS:-180}

TARGET_SHA=""
OLD_BUNDLE=""
NEW_BUNDLE=""
WEB_REF=""
WEB_OLD_IMAGE=""
LOG_FILE=""
LOG_PID=""
LOCK_FD=""
WORK_DIR=""
ROLLBACK_ARMED=0
IMAGES_TOUCHED=0
UP_ATTEMPTED=0

log() {
  printf '[deploy-staging] %s\n' "$*" >&2
}

die() {
  log "ERROR: $*"
  exit "$EXIT_ROLLED_BACK"
}

refuse() {
  log "REFUSED: $*"
  exit "$EXIT_REFUSED"
}

output() {
  printf 'DEPLOY_OUTPUT %s=%s\n' "$1" "$2"
}

validate_settings() {
  if [[ ! $HEALTH_TIMEOUT_SECONDS =~ ^[1-9][0-9]*$ ]]; then
    printf '[deploy-staging] REFUSED: HEALTH_TIMEOUT_SECONDS must be a positive integer\n' >&2
    exit "$EXIT_REFUSED"
  fi
  if [[ ! $WEB_LOCAL_URL =~ $LOCAL_URL_RE ]]; then
    printf '[deploy-staging] REFUSED: WEB_LOCAL_URL must look like http://host:port\n' >&2
    exit "$EXIT_REFUSED"
  fi
  if [[ -n ${DEPLOY_LOG:-} && $DEPLOY_LOG != /* ]]; then
    printf '[deploy-staging] REFUSED: DEPLOY_LOG must be an absolute path\n' >&2
    exit "$EXIT_REFUSED"
  fi
}

timestamp_lines() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    printf '%(%Y-%m-%dT%H:%M:%SZ)T %s\n' -1 "$line"
  done
}

start_logging() {
  if [[ -n ${DEPLOY_LOG:-} ]]; then
    LOG_FILE=$DEPLOY_LOG
  else
    LOG_FILE="$LOG_DIR/$(printf '%(%Y%m%dT%H%M%SZ)T' -1)-deploy-staging-$$.log"
  fi
  mkdir -p -- "${LOG_FILE%/*}"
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
    refuse "usage: deploy-staging.sh <40-hex sha>"
  fi
  TARGET_SHA=$1
  if [[ ${DEPLOY_MODE:-} != "$DEPLOY_MODE_REQUIRED" ]]; then
    refuse "DEPLOY_MODE (${DEPLOY_MODE:-unset}) must be $DEPLOY_MODE_REQUIRED"
  fi
  if [[ ${DEPLOY_SHA:-} != "$TARGET_SHA" ]]; then
    refuse "DEPLOY_SHA (${DEPLOY_SHA:-unset}) must be set by the wrapper and equal the sha argument $TARGET_SHA"
  fi
  if [[ ! ${PREV_SHA:-} =~ $SHA_RE ]]; then
    refuse "PREV_SHA must be set by the wrapper to the previous 40-hex HEAD"
  fi
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    refuse "must run from the staging web git checkout"
  fi
  if ! git cat-file -e "$PREV_SHA^{commit}" 2>/dev/null; then
    refuse "PREV_SHA $PREV_SHA is not a commit in this checkout"
  fi
  head=$(git rev-parse HEAD)
  if [[ $head != "$TARGET_SHA" ]]; then
    refuse "HEAD is $head but DEPLOY_SHA is $TARGET_SHA; the wrapper must check it out first"
  fi
  if [[ ! -f $COMPOSE_FILE ]]; then
    refuse "$PWD/$COMPOSE_FILE is missing; it is host-local and untracked"
  fi
}

acquire_lock() {
  exec {LOCK_FD}>>"$LOCK_FILE"
  if ! flock -n "$LOCK_FD"; then
    log "REFUSED: another deploy-staging.sh holds $LOCK_FILE"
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
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" "$@"
}

image_repo() {
  local last=${1##*/}
  if [[ $last == *:* ]]; then
    printf '%s\n' "${1%:*}"
  else
    printf '%s\n' "$1"
  fi
}

image_with_tag() {
  local last=${1##*/}
  if [[ $last == *:* ]]; then
    printf '%s\n' "$1"
  else
    printf '%s:latest\n' "$1"
  fi
}

bundle_in_file() {
  grep -oE "$BUNDLE_RE" -- "$1" | sed -n '1{s#.*/##;p;}' || true
}

served_bundle() {
  if ! curl -fsS --max-time 5 -o "$WORK_DIR/web.html" -- "$WEB_LOCAL_URL/" 2>/dev/null; then
    return 0
  fi
  bundle_in_file "$WORK_DIR/web.html"
}

web_container() {
  local ids count
  ids=$(compose ps -q "$WEB_SERVICE")
  count=$(grep -c . <<<"$ids" || true)
  if [[ $count -ne 1 ]]; then
    die "expected exactly one running '$WEB_SERVICE' container in compose project $COMPOSE_PROJECT, found $count"
  fi
  if [[ $(docker inspect --format '{{.State.Running}}' "$ids") != true ]]; then
    die "the '$WEB_SERVICE' container is not running"
  fi
  printf '%s\n' "$ids"
}

preflight() {
  local cid images published expected
  log "preflight: target $TARGET_SHA, previous $PREV_SHA"
  require_commands docker git curl flock grep sed
  docker compose version >/dev/null
  cid=$(web_container)
  WEB_REF=$(docker inspect --format '{{.Config.Image}}' "$cid")
  if [[ -z $WEB_REF || $WEB_REF == *@* ]]; then
    die "unsupported web image reference '$WEB_REF'"
  fi
  WEB_OLD_IMAGE=$(docker inspect --format '{{.Image}}' "$cid")
  images=$(compose config --images | while IFS= read -r ref; do image_with_tag "$ref"; done)
  if ! grep -qxF -- "$(image_with_tag "$WEB_REF")" <<<"$images"; then
    die "running web image '$WEB_REF' is not an image of $COMPOSE_FILE (compose config --images); the rollback tag would not take effect"
  fi
  published=$(compose port "$WEB_SERVICE" "$WEB_CONTAINER_PORT")
  expected=${WEB_LOCAL_URL#*://}
  if [[ $published != "$expected" ]]; then
    die "'$WEB_SERVICE' publishes container port $WEB_CONTAINER_PORT on '$published', expected exactly $expected"
  fi
  OLD_BUNDLE=$(served_bundle)
  if [[ -z $OLD_BUNDLE ]]; then
    die "could not read the served index-*.js from $WEB_LOCAL_URL"
  fi
  log "preflight: project=$COMPOSE_PROJECT web=$WEB_REF bundle=$OLD_BUNDLE"
  output old_sha "$PREV_SHA"
  output old_bundle "$OLD_BUNDLE"
  output target_sha "$TARGET_SHA"
}

tag_rollback_image() {
  log "images: tagging $(image_repo "$WEB_REF"):rollback-$PREV_SHA"
  docker tag "$WEB_OLD_IMAGE" "$(image_repo "$WEB_REF"):rollback-$PREV_SHA"
}

build_and_start() {
  log "build: $WEB_SERVICE"
  IMAGES_TOUCHED=1
  compose build "$WEB_SERVICE"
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
  log "up: $WEB_SERVICE (--no-deps)"
  UP_ATTEMPTED=1
  compose up -d --no-deps "$WEB_SERVICE"
}

wait_for_bundle() {
  local expected=$1 deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS)) served=""
  while true; do
    served=$(served_bundle)
    if [[ $served == "$expected" ]]; then
      return 0
    fi
    if ((SECONDS >= deadline)); then
      log "web: expected bundle $expected, last served ${served:-none}"
      return 1
    fi
    sleep "$HEALTH_POLL_SECONDS"
  done
}

verify_running_image() {
  local cid running expected
  cid=$(web_container)
  running=$(docker inspect --format '{{.Image}}' "$cid")
  expected=$(docker image inspect --format '{{.Id}}' "$WEB_REF")
  if [[ $running != "$expected" ]]; then
    die "'$WEB_SERVICE' runs $running, expected freshly built $expected"
  fi
}

verify_built_bundle() {
  log "health: waiting for $WEB_LOCAL_URL to serve the built bundle $NEW_BUNDLE"
  if ! wait_for_bundle "$NEW_BUNDLE"; then
    die "web did not serve the built bundle $NEW_BUNDLE within ${HEALTH_TIMEOUT_SECONDS}s"
  fi
  verify_running_image
}

rollback() {
  local failed=0
  log "ROLLBACK: restoring $PREV_SHA"
  git checkout --detach --quiet "$PREV_SHA" || failed=1
  if ((IMAGES_TOUCHED)); then
    docker tag "$(image_repo "$WEB_REF"):rollback-$PREV_SHA" "$WEB_REF" || failed=1
    if ((UP_ATTEMPTED)); then
      compose up -d --no-deps --no-build --force-recreate "$WEB_SERVICE" || failed=1
    else
      compose up -d --no-deps --no-build "$WEB_SERVICE" || failed=1
    fi
  fi
  if [[ -n $OLD_BUNDLE ]]; then
    wait_for_bundle "$OLD_BUNDLE" || failed=1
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
    if ((ROLLBACK_ARMED)); then
      if rollback; then
        status=$EXIT_ROLLED_BACK
        log "ROLLBACK: complete, checkout $PREV_SHA, serving ${OLD_BUNDLE:-unknown}"
        output rollback ok
      else
        status=$EXIT_ROLLBACK_FAILED
        log "ROLLBACK FAILED: manual intervention required (docs/deploy-prod.md, staging web)"
        output rollback failed
      fi
    elif ((status != EXIT_LOCKED)); then
      status=$EXIT_REFUSED
    fi
    output result failure
  else
    output result success
  fi
  output exit_code "$status"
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
  tag_rollback_image
  build_and_start
  verify_built_bundle
  ROLLBACK_ARMED=0
  output new_sha "$TARGET_SHA"
  log "deploy-staging: $PREV_SHA -> $TARGET_SHA complete"
}

main "$@"
