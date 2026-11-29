#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit
export LC_ALL=C

readonly SHORT_RE='^[0-9a-f]{7}$'
readonly BUNDLE_NAME_RE='^index-[A-Za-z0-9_-]+\.js$'
readonly BUNDLE_RE='/assets/index-[A-Za-z0-9_-]+\.js'
readonly USER_AGENT=cursor-sync-deploy-check/1

PUBLIC_API_URL=${PUBLIC_API_URL:?PUBLIC_API_URL is required}
PUBLIC_WEB_URL=${PUBLIC_WEB_URL:?PUBLIC_WEB_URL is required}
CHECK_ATTEMPTS=${CHECK_ATTEMPTS:-12}
CHECK_INTERVAL_SECONDS=${CHECK_INTERVAL_SECONDS:-10}
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
FAILURE=""

usage() {
  printf 'usage: %s snapshot | verify <short-sha> <expected-bundle> <previous-bundle> <web-changed:true|false>\n' "${0##*/}" >&2
  exit 2
}

json_string_field() {
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" <<<"$2"
}

fetch() {
  curl -fsS --max-time 15 -A "$USER_AGENT" -H 'Cache-Control: no-cache' "$@"
}

fetch_health() {
  fetch -- "$PUBLIC_API_URL/health?deploy-check=$1" 2>/dev/null
}

fetch_web() {
  fetch -D "$WORK_DIR/headers" -o "$WORK_DIR/index.html" -- "$PUBLIC_WEB_URL/?deploy-check=$1" 2>/dev/null
}

served_bundle() {
  grep -oE "$BUNDLE_RE" -- "$WORK_DIR/index.html" | sed -n '1{s#.*/##;p;}' || true
}

snapshot() {
  local body="" bundle=""
  body=$(fetch_health "snapshot-$RANDOM") || true
  if fetch_web "snapshot-$RANDOM"; then
    bundle=$(served_bundle)
  fi
  printf 'git_sha=%s\n' "$(json_string_field gitSha "$body")"
  printf 'bundle=%s\n' "$bundle"
}

check_once() {
  local short=$1 expected=$2 previous=$3 web_changed=$4 attempt=$5 body status sha bundle csp
  FAILURE=""
  if ! body=$(fetch_health "$short-$attempt"); then
    FAILURE="api /health unreachable"
    return 1
  fi
  status=$(json_string_field status "$body")
  sha=$(json_string_field gitSha "$body")
  if [[ $status != ok || $sha != "$short" ]]; then
    FAILURE="api /health status=$status gitSha=$sha, expected ok/$short"
    return 1
  fi
  if ! fetch_web "$short-$attempt"; then
    FAILURE="web unreachable"
    return 1
  fi
  bundle=$(served_bundle)
  if [[ $bundle != "$expected" ]]; then
    FAILURE="web serves ${bundle:-no bundle}, expected $expected"
    return 1
  fi
  if [[ $web_changed == true && $bundle == "$previous" ]]; then
    FAILURE="web still serves the previous bundle $previous"
    return 1
  fi
  csp=$(grep -i '^content-security-policy:' -- "$WORK_DIR/headers" | tail -n1 || true)
  if [[ -z $csp ]]; then
    FAILURE="web response has no Content-Security-Policy header"
    return 1
  fi
  if [[ $csp != *"connect-src 'self' $PUBLIC_API_URL"* ]]; then
    FAILURE="web Content-Security-Policy connect-src does not allow $PUBLIC_API_URL"
    return 1
  fi
  if ! grep -qi 'http-equiv="Content-Security-Policy"' -- "$WORK_DIR/index.html"; then
    FAILURE="web index.html has no Content-Security-Policy meta tag"
    return 1
  fi
}

verify() {
  local short=$1 expected=$2 previous=$3 web_changed=$4 attempt
  if [[ ! $short =~ $SHORT_RE || ! $expected =~ $BUNDLE_NAME_RE || ! $web_changed =~ ^(true|false)$ ]]; then
    usage
  fi
  for ((attempt = 1; attempt <= CHECK_ATTEMPTS; attempt++)); do
    if check_once "$short" "$expected" "$previous" "$web_changed" "$attempt"; then
      printf 'public smoke ok: gitSha=%s bundle=%s (attempt %d)\n' "$short" "$expected" "$attempt"
      return 0
    fi
    printf 'attempt %d/%d: %s\n' "$attempt" "$CHECK_ATTEMPTS" "$FAILURE" >&2
    if ((attempt < CHECK_ATTEMPTS)); then
      sleep "$CHECK_INTERVAL_SECONDS"
    fi
  done
  printf 'public smoke failed: %s\n' "$FAILURE" >&2
  return 1
}

case ${1-} in
  snapshot)
    [[ $# -eq 1 ]] || usage
    snapshot
    ;;
  verify)
    [[ $# -eq 5 ]] || usage
    verify "$2" "$3" "$4" "$5"
    ;;
  *)
    usage
    ;;
esac
