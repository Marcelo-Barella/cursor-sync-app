REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
SECRET_VALUE=test-secret-do-not-print

commit_all() {
  git -C "$TEST_ROOT/work" add -A
  git -C "$TEST_ROOT/work" commit -q -m "$1"
  git -C "$TEST_ROOT/work" rev-parse HEAD
}

copy_idempotent_init_files() {
  cp "$REPO_ROOT"/db/init/00[1-4]_*.sql "$TEST_ROOT/work/db/init/"
  sed -i 's/^CREATE TABLE /CREATE TABLE IF NOT EXISTS /; s/^CREATE INDEX /CREATE INDEX IF NOT EXISTS /' \
    "$TEST_ROOT/work/db/init/001_schema.sql" "$TEST_ROOT/work/db/init/002_login_codes.sql"
}

setup_fixture() {
  export TEST_ROOT=$BATS_TEST_TMPDIR
  export STUB_STATE=$TEST_ROOT/state
  export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
  export GIT_CONFIG_GLOBAL=$TEST_ROOT/gitconfig
  export GIT_CONFIG_NOSYSTEM=1
  export HOME=$TEST_ROOT/home
  export PROD=$TEST_ROOT/prod
  export MIN_FREE_MB=1
  export HEALTH_TIMEOUT_SECONDS=2
  export BACKUP_KEEP=2
  unset PREV_SHA
  mkdir -p "$HOME"

  git config --global user.name "Deploy Test"
  git config --global user.email deploy-test@example.invalid
  git config --global init.defaultBranch main
  git config --global advice.detachedHead false

  git init -q --bare "$TEST_ROOT/origin.git"
  git clone -q "$TEST_ROOT/origin.git" "$TEST_ROOT/work" 2>/dev/null
  mkdir -p "$TEST_ROOT/work/db/init" "$TEST_ROOT/work/apps/web"
  copy_idempotent_init_files
  echo v1 >"$TEST_ROOT/work/apps/web/marker"
  export C1
  C1=$(commit_all "release one, predates scripts/")
  mkdir -p "$TEST_ROOT/work/scripts"
  cp "$REPO_ROOT/db/init/005_revoked_session_tokens.sql" "$TEST_ROOT/work/db/init/"
  cp "$REPO_ROOT/scripts/deploy-prod.sh" "$TEST_ROOT/work/scripts/"
  echo v2 >"$TEST_ROOT/work/apps/web/marker"
  export C2
  C2=$(commit_all "release two")
  git -C "$TEST_ROOT/work" push -q origin main

  git clone -q "$TEST_ROOT/origin.git" "$PROD"
  git -C "$PROD" checkout -q --detach "$C1"
  printf 'JWT_SECRET=%s\nGIT_SHA=%s\nVITE_API_URL=https://api.cursor-sync.com\n' "$SECRET_VALUE" "${C1:0:7}" >"$PROD/.env"
  chmod 600 "$PROD/.env"
  printf 'services: {}\n' >"$PROD/docker-compose.prod.yml"

  mkdir -p "$STUB_STATE/containers"
  : >"$STUB_STATE/calls.log"
  : >"$STUB_STATE/psql-input.log"
  printf 'sha256:api-%s\n' "${C1:0:7}" >"$STUB_STATE/containers/api"
  printf 'sha256:web-oldbundle\n' >"$STUB_STATE/containers/web"
  printf 'sha256:postgres\n' >"$STUB_STATE/containers/postgres"
  printf 'cursor-sync-prod-api\tsha256:api-%s\ncursor-sync-prod-web\tsha256:web-oldbundle\n' "${C1:0:7}" >"$STUB_STATE/tags.tsv"
}

commit_on_main() {
  git -C "$TEST_ROOT/work" checkout -q main
  "$@"
  commit_all "extra release"
  git -C "$TEST_ROOT/work" push -q origin main
}

wrapper_deploy() {
  local prev
  prev=$(git -C "$PROD" rev-parse HEAD)
  git -C "$PROD" fetch -q origin main
  git -C "$PROD" checkout -q --detach "$1"
  run env -C "$PROD" PREV_SHA="$prev" bash scripts/deploy-prod.sh "$1"
}

run_in_prod() {
  run env -C "$PROD" "$@"
}

assert_deploy_output() {
  if [[ $output != *"DEPLOY_OUTPUT $1"* ]]; then
    printf 'expected DEPLOY_OUTPUT %s in output:\n%s\n' "$1" "$output" >&2
    return 1
  fi
}

assert_no_secret_printed() {
  local log
  if [[ $output == *"$SECRET_VALUE"* ]]; then
    printf 'secret value leaked to output\n' >&2
    return 1
  fi
  for log in "$HOME"/deploy-logs/*.log; do
    if grep -qF -- "$SECRET_VALUE" "$log"; then
      printf 'secret value leaked to %s\n' "$log" >&2
      return 1
    fi
  done
}

assert_migration_order() {
  local marker line last=0
  for marker in \
    "CREATE EXTENSION IF NOT EXISTS citext" \
    "CREATE TABLE IF NOT EXISTS login_codes" \
    "ALTER TABLE users" \
    "CREATE TABLE IF NOT EXISTS user_key_material" \
    "CREATE TABLE IF NOT EXISTS revoked_session_tokens"; do
    line=$(grep -nF -m1 -- "$marker" "$STUB_STATE/psql-input.log" | cut -d: -f1)
    if [[ -z $line || $line -le $last ]]; then
      printf 'migration "%s" missing or out of order\n' "$marker" >&2
      return 1
    fi
    last=$line
  done
}

assert_no_docker_calls() {
  if [[ -s $STUB_STATE/calls.log ]]; then
    printf 'unexpected calls:\n%s\n' "$(cat "$STUB_STATE/calls.log")" >&2
    return 1
  fi
}

prod_head() {
  git -C "$PROD" rev-parse HEAD
}

env_git_sha() {
  sed -n 's/^GIT_SHA=//p' "$PROD/.env"
}

running_image() {
  cat "$STUB_STATE/containers/$1"
}

tag_image() {
  awk -F'\t' -v ref="$1" '$1 == ref { print $2 }' "$STUB_STATE/tags.tsv"
}

assert_postgres_untouched() {
  if grep -E 'docker compose .* (up|build|restart|stop|start|rm|down|create|kill|pull)( |$)' "$STUB_STATE/calls.log" | grep -q postgres; then
    printf 'postgres was targeted by a lifecycle command:\n%s\n' "$(cat "$STUB_STATE/calls.log")" >&2
    return 1
  fi
  if grep -Eq 'docker compose .* (down|restart|rm|--remove-orphans)( |$)' "$STUB_STATE/calls.log"; then
    printf 'forbidden compose lifecycle command:\n%s\n' "$(cat "$STUB_STATE/calls.log")" >&2
    return 1
  fi
}

assert_unchanged_release() {
  [[ $(prod_head) == "$C1" ]]
  [[ $(env_git_sha) == "${C1:0:7}" ]]
  [[ $(running_image api) == "sha256:api-${C1:0:7}" ]]
  [[ $(running_image web) == "sha256:web-oldbundle" ]]
  [[ $(tag_image cursor-sync-prod-api) == "sha256:api-${C1:0:7}" ]]
  [[ $(tag_image cursor-sync-prod-web) == "sha256:web-oldbundle" ]]
  [[ ! -e $PROD/scripts/deploy-prod.sh ]]
}
