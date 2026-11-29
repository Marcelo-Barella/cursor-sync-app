REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
STAGING_ENV_CONTENT='JWT_SECRET=staging-secret-do-not-print'

staging_commit_all() {
  git -C "$TEST_ROOT/work" add -A
  git -C "$TEST_ROOT/work" commit -q -m "$1"
  git -C "$TEST_ROOT/work" rev-parse HEAD
}

setup_staging_fixture() {
  export TEST_ROOT=$BATS_TEST_TMPDIR
  export STUB_STATE=$TEST_ROOT/state
  export PATH="$BATS_TEST_DIRNAME/stubs-staging:$BATS_TEST_DIRNAME/stubs:$PATH"
  export GIT_CONFIG_GLOBAL=$TEST_ROOT/gitconfig
  export GIT_CONFIG_NOSYSTEM=1
  export HOME=$TEST_ROOT/home
  export STAGING=$TEST_ROOT/staging-web
  export HEALTH_TIMEOUT_SECONDS=2
  unset PREV_SHA DEPLOY_SHA DEPLOY_LOG DEPLOY_MODE
  mkdir -p "$HOME"

  git config --global user.name "Deploy Test"
  git config --global user.email deploy-test@example.invalid
  git config --global init.defaultBranch staging
  git config --global advice.detachedHead false

  git init -q --bare "$TEST_ROOT/origin.git"
  git clone -q "$TEST_ROOT/origin.git" "$TEST_ROOT/work" 2>/dev/null
  mkdir -p "$TEST_ROOT/work/apps/web"
  echo v1 >"$TEST_ROOT/work/apps/web/marker"
  export S1
  S1=$(staging_commit_all "staging release one, predates scripts/")
  mkdir -p "$TEST_ROOT/work/scripts"
  cp "$REPO_ROOT/scripts/deploy-staging.sh" "$TEST_ROOT/work/scripts/"
  echo v2 >"$TEST_ROOT/work/apps/web/marker"
  export S2
  S2=$(staging_commit_all "staging release two")
  git -C "$TEST_ROOT/work" push -q origin staging

  git clone -q "$TEST_ROOT/origin.git" "$STAGING"
  git -C "$STAGING" checkout -q --detach "$S1"
  printf '%s\n' "$STAGING_ENV_CONTENT" >"$STAGING/.env"
  printf 'services: {}\n' >"$STAGING/compose.staging-web.yml"

  mkdir -p "$STUB_STATE/containers"
  : >"$STUB_STATE/calls.log"
  printf 'sha256:web-oldbundle\n' >"$STUB_STATE/containers/web"
  printf 'cursor-sync-staging-web-web\tsha256:web-oldbundle\n' >"$STUB_STATE/tags.tsv"
}

staging_wrapper_deploy() {
  local prev
  prev=$(git -C "$STAGING" rev-parse HEAD)
  git -C "$STAGING" fetch -q origin staging
  git -C "$STAGING" checkout -q --detach "$1"
  : >"$STUB_STATE/calls.log"
  run env -C "$STAGING" PREV_SHA="$prev" DEPLOY_SHA="$1" DEPLOY_LOG="$HOME/wrapper-logs/deploy-staging.log" DEPLOY_MODE="${2-staging}" bash scripts/deploy-staging.sh "$1"
}

staging_head() {
  git -C "$STAGING" rev-parse HEAD
}

staging_running_web() {
  cat "$STUB_STATE/containers/web"
}

staging_tag() {
  awk -F'\t' -v ref="$1" '$1 == ref { print $2 }' "$STUB_STATE/tags.tsv"
}

assert_staging_refused_before_change() {
  [[ $output == *"REFUSED"* ]]
  [[ $output != *"rollback="* ]]
  [[ ! -s $STUB_STATE/calls.log ]]
  [[ $(staging_running_web) == "sha256:web-oldbundle" ]]
  [[ $(staging_tag cursor-sync-staging-web-web) == "sha256:web-oldbundle" ]]
}

assert_web_only() {
  local allowed='^(curl -fsS --max-time 5 -o [^ ]+ -- http://127\.0\.0\.1:3130/|docker (compose version|compose -p cursor-sync-staging-web -f compose\.staging-web\.yml (config --images|ps -q web|port web 80|build web|up -d --no-deps( --no-build)?( --force-recreate)? web)|inspect --format [^ ]+ cursor-sync-staging-web-web-1|run --rm --network none --entrypoint cat cursor-sync-staging-web-web /usr/share/nginx/html/index\.html|image inspect --format \{\{\.Id\}\} cursor-sync-staging-web-web|tag [^ ]+ cursor-sync-staging-web-web(:rollback-[0-9a-f]{40})?))$'
  if grep -Ev "$allowed" "$STUB_STATE/calls.log"; then
    printf 'calls outside the staging web scope (above)\n' >&2
    return 1
  fi
  [[ $(cat "$STAGING/.env") == "$STAGING_ENV_CONTENT" ]]
}
