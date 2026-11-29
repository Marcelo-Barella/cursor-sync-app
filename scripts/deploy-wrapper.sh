#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C TZ=UTC

readonly SHA_RE='^[0-9a-f]{40}$'
readonly MAIN_REF=refs/remotes/origin/main
readonly DEPLOY_SCRIPT_PATH=scripts/deploy-prod.sh
readonly CONFIG_KEYS=" PROD_DIR DEPLOY_COMPOSE_FILE DEPLOY_ROOT BACKUP_DIR BACKUP_KEEP LOG_DIR LOCK_FILE MIN_FREE_MB API_LOCAL_URL WEB_LOCAL_URL HEALTH_TIMEOUT_SECONDS ROLLBACK_IMAGE_KEEP "
readonly EXIT_REJECTED=2
readonly EXIT_LOCKED=75

SCRIPT_COPY=""

audit() {
  local client=${SSH_CONNECTION:-local}
  printf '[deploy-wrapper] %s\n' "$*" >&2
  if command -v logger >/dev/null; then
    logger -t cursor-sync-deploy -- "$* client=${client%% *}" || true
  fi
}

reject() {
  audit "rejected: $2"
  exit "$1"
}

read_config_value() {
  local file=$1 wanted=$2 line key
  if [[ ! -f $file ]]; then
    return 0
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ ^[[:space:]]*(#|$) ]]; then
      continue
    fi
    if [[ ! $line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
      reject "$EXIT_REJECTED" "invalid line in $file"
    fi
    key=${BASH_REMATCH[1]}
    if [[ $CONFIG_KEYS != *" $key "* ]]; then
      reject "$EXIT_REJECTED" "unknown config key $key in $file"
    fi
    if [[ $key == "$wanted" ]]; then
      printf '%s\n' "${BASH_REMATCH[2]}"
    fi
  done <"$file"
}

main() {
  local config=${DEPLOY_CONFIG:-/opt/cursor-sync/etc/deploy.conf}
  local request=${SSH_ORIGINAL_COMMAND-}
  local prod_dir deploy_root lock_file run_dir status=0

  if [[ ! $request =~ $SHA_RE ]]; then
    reject "$EXIT_REJECTED" "request is not a 40-character lowercase hex commit SHA"
  fi

  prod_dir=${PROD_DIR:-$(read_config_value "$config" PROD_DIR)}
  deploy_root=${DEPLOY_ROOT:-$(read_config_value "$config" DEPLOY_ROOT)}
  deploy_root=${deploy_root:-/opt/cursor-sync}
  lock_file=${LOCK_FILE:-$(read_config_value "$config" LOCK_FILE)}
  lock_file=${lock_file:-$deploy_root/run/deploy.lock}
  if [[ -z $prod_dir || ! -d $prod_dir ]]; then
    reject "$EXIT_REJECTED" "PROD_DIR is not configured or missing"
  fi

  trap '' HUP
  run_dir=${lock_file%/*}
  mkdir -p -- "$run_dir"
  exec 9>>"$lock_file"
  if ! flock -n 9; then
    reject "$EXIT_LOCKED" "another deploy is in progress"
  fi

  cd -- "$prod_dir"
  git fetch --prune --quiet origin
  if ! git cat-file -e "$request^{commit}" 2>/dev/null; then
    reject "$EXIT_REJECTED" "commit $request does not exist in origin"
  fi
  if ! git merge-base --is-ancestor "$request" "$MAIN_REF"; then
    reject "$EXIT_REJECTED" "commit $request is not reachable from origin/main"
  fi

  SCRIPT_COPY=$(mktemp -- "$run_dir/deploy-prod.XXXXXX")
  trap 'rm -f -- "$SCRIPT_COPY"' EXIT
  git show "$MAIN_REF:$DEPLOY_SCRIPT_PATH" >"$SCRIPT_COPY"
  flock -u 9
  exec 9>&-

  audit "accepted: deploying $request with $DEPLOY_SCRIPT_PATH from $(git rev-parse "$MAIN_REF")"
  bash -- "$SCRIPT_COPY" deploy "$request" </dev/null || status=$?
  audit "finished: $request exit $status"
  exit "$status"
}

main "$@"
