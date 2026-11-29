REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
SECRET_VALUE=test-secret-do-not-print

commit_all() {
  git -C "$TEST_ROOT/work" add -A
  git -C "$TEST_ROOT/work" commit -q -m "$1"
  git -C "$TEST_ROOT/work" rev-parse HEAD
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
  unset PREV_SHA DEPLOY_SHA DEPLOY_LOG
  mkdir -p "$HOME"

  git config --global user.name "Deploy Test"
  git config --global user.email deploy-test@example.invalid
  git config --global init.defaultBranch main
  git config --global advice.detachedHead false

  git init -q --bare "$TEST_ROOT/origin.git"
  git clone -q "$TEST_ROOT/origin.git" "$TEST_ROOT/work" 2>/dev/null
  mkdir -p "$TEST_ROOT/work/db/init" "$TEST_ROOT/work/apps/web"
  cp "$REPO_ROOT"/db/init/00[1-4]_*.sql "$TEST_ROOT/work/db/init/"
  echo v1 >"$TEST_ROOT/work/apps/web/marker"
  export C1
  C1=$(commit_all "release one, predates scripts/")
  mkdir -p "$TEST_ROOT/work/scripts"
  cp "$REPO_ROOT/db/init/005_revoked_session_tokens.sql" "$TEST_ROOT/work/db/init/"
  cp "$REPO_ROOT/scripts/deploy-prod.sh" "$REPO_ROOT/scripts/deploy-migrations.map" "$TEST_ROOT/work/scripts/"
  echo v2 >"$TEST_ROOT/work/apps/web/marker"
  export C2
  C2=$(commit_all "release two")
  git -C "$TEST_ROOT/work" push -q origin main

  git clone -q "$TEST_ROOT/origin.git" "$PROD"
  git -C "$PROD" checkout -q --detach "$C1"
  printf 'JWT_SECRET=%s\nGIT_SHA=%s\nVITE_API_URL=https://api.cursor-sync.com\n' "$SECRET_VALUE" "${C1:0:7}" >"$PROD/.env"
  chmod 600 "$PROD/.env"
  printf 'services: {}\n' >"$PROD/docker-compose.prod.yml"
  mkdir -p "$PROD/certs"
  export STUB_WORKING_DIR
  STUB_WORKING_DIR=$(cd "$PROD" && pwd -P)

  mkdir -p "$STUB_STATE/containers"
  : >"$STUB_STATE/calls.log"
  : >"$STUB_STATE/psql-input.log"
  : >"$STUB_STATE/objects.txt"
  printf 'sha256:api-%s\n' "${C1:0:7}" >"$STUB_STATE/containers/api"
  printf 'sha256:web-oldbundle\n' >"$STUB_STATE/containers/web"
  printf 'sha256:postgres\n' >"$STUB_STATE/containers/postgres"
  printf 'cursor-sync-prod-api\tsha256:api-%s\ncursor-sync-prod-web\tsha256:web-oldbundle\n' "${C1:0:7}" >"$STUB_STATE/tags.tsv"
  mark_applied 001_schema.sql 002_login_codes.sql 003_email_verification.sql
}

mark_applied() {
  local file
  for file in "$@"; do
    awk -v f="$file" '$1 == f { print $2, $3 }' "$REPO_ROOT/scripts/deploy-migrations.map" >>"$STUB_STATE/objects.txt"
  done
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
  run env -C "$PROD" PREV_SHA="$prev" DEPLOY_SHA="$1" DEPLOY_LOG="$HOME/wrapper-logs/deploy.log" bash scripts/deploy-prod.sh "$1"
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
  for log in "$HOME"/wrapper-logs/*.log "$HOME"/deploy-logs/*.log; do
    if grep -qF -- "$SECRET_VALUE" "$log"; then
      printf 'secret value leaked to %s\n' "$log" >&2
      return 1
    fi
  done
}

applied_files() {
  local file marker
  for file in "$REPO_ROOT"/db/init/*.sql; do
    marker=$(grep -m1 -E '^(CREATE TABLE|ALTER TABLE)' "$file")
    if grep -qxF -- "$marker" "$STUB_STATE/psql-input.log"; then
      printf '%s\n' "${file##*/}"
    fi
  done
}

assert_applied() {
  local expected actual
  expected=$(printf '%s\n' "$@")
  actual=$(applied_files)
  if [[ $actual != "$expected" ]]; then
    printf 'applied files:\n%s\nexpected:\n%s\n' "$actual" "$expected" >&2
    return 1
  fi
}

assert_no_docker_calls() {
  if [[ -s $STUB_STATE/calls.log ]]; then
    printf 'unexpected calls:\n%s\n' "$(cat "$STUB_STATE/calls.log")" >&2
    return 1
  fi
}

created_objects() {
  local flat stmt table rest
  local -a stmts=()
  local ident='([a-z_][a-z0-9_]*)'
  local create_table="^create table (if not exists )?(public\\.)?$ident"
  local create_index="^create (unique )?index (concurrently )?(if not exists )?$ident"
  local alter_table="^alter table (if exists )?(only )?(public\\.)?$ident (.*)$"
  local add_column="add column (if not exists )?$ident(.*)$"
  flat=$(sed 's/--.*$//' "$1" | tr -s '[:space:]' ' ' | tr '[:upper:]' '[:lower:]')
  IFS=';' read -r -a stmts <<<"$flat"
  for stmt in "${stmts[@]}"; do
    stmt=${stmt# }
    if [[ $stmt =~ $create_table ]]; then
      echo "table public.${BASH_REMATCH[3]}"
    elif [[ $stmt =~ $create_index ]]; then
      echo "index public.${BASH_REMATCH[4]}"
    elif [[ $stmt =~ $alter_table ]]; then
      table=${BASH_REMATCH[4]}
      rest=${BASH_REMATCH[5]}
      while [[ $rest =~ $add_column ]]; do
        echo "column public.$table.${BASH_REMATCH[2]}"
        rest=${BASH_REMATCH[3]}
      done
    fi
  done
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

assert_refused_before_change() {
  [[ $output == *"REFUSED"* ]]
  [[ $output != *"rollback="* ]]
  [[ $(env_git_sha) == "${C1:0:7}" ]]
  assert_no_docker_calls
}
