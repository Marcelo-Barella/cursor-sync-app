REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)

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
  export DEPLOY_CONFIG=$TEST_ROOT/deploy.conf
  export DEPLOY_ROOT_DIR=$TEST_ROOT/deploy-root
  export PROD=$TEST_ROOT/prod
  export LOCK_PATH=$DEPLOY_ROOT_DIR/run/deploy.lock

  git config --global user.name "Deploy Test"
  git config --global user.email deploy-test@example.invalid
  git config --global init.defaultBranch main
  git config --global advice.detachedHead false

  git init -q --bare "$TEST_ROOT/origin.git"
  git clone -q "$TEST_ROOT/origin.git" "$TEST_ROOT/work" 2>/dev/null
  mkdir -p "$TEST_ROOT/work/db/init" "$TEST_ROOT/work/db/deploy" "$TEST_ROOT/work/scripts" "$TEST_ROOT/work/apps/web"
  cp "$REPO_ROOT"/db/init/00[1-4]_*.sql "$TEST_ROOT/work/db/init/"
  cp "$REPO_ROOT/db/deploy/000_schema_migrations_ledger.sql" "$TEST_ROOT/work/db/deploy/"
  cp "$REPO_ROOT/scripts/deploy-prod.sh" "$REPO_ROOT/scripts/deploy-wrapper.sh" "$TEST_ROOT/work/scripts/"
  echo v1 >"$TEST_ROOT/work/apps/web/marker"
  export C1
  C1=$(commit_all "release one")
  cp "$REPO_ROOT/db/init/005_revoked_session_tokens.sql" "$TEST_ROOT/work/db/init/"
  echo v2 >"$TEST_ROOT/work/apps/web/marker"
  export C2
  C2=$(commit_all "release two")
  git -C "$TEST_ROOT/work" push -q origin main
  git -C "$TEST_ROOT/work" checkout -q -b feature
  echo side >"$TEST_ROOT/work/side"
  export C3
  C3=$(commit_all "side branch")
  git -C "$TEST_ROOT/work" push -q origin feature
  git -C "$TEST_ROOT/work" checkout -q main

  git clone -q "$TEST_ROOT/origin.git" "$PROD"
  git -C "$PROD" checkout -q --detach "$C1"
  printf 'JWT_SECRET=test-secret\nGIT_SHA=%s\nVITE_API_URL=https://api.cursor-sync.com\n' "${C1:0:7}" >"$PROD/.env"
  chmod 600 "$PROD/.env"
  printf 'services: {}\n' >"$PROD/docker-compose.prod.yml"

  mkdir -p "$STUB_STATE/containers"
  : >"$STUB_STATE/calls.log"
  printf 'sha256:api-%s\n' "${C1:0:7}" >"$STUB_STATE/containers/api"
  printf 'sha256:web-oldbundle\n' >"$STUB_STATE/containers/web"
  printf 'sha256:postgres\n' >"$STUB_STATE/containers/postgres"
  printf 'cursor-sync-api\tsha256:api-%s\ncursor-sync-web\tsha256:web-oldbundle\n' "${C1:0:7}" >"$STUB_STATE/tags.tsv"
  touch "$STUB_STATE/ledger_exists"
  : >"$STUB_STATE/ledger.tsv"
  local file
  for file in "$REPO_ROOT"/db/init/00[1-4]_*.sql; do
    printf '%s\t%s\tt\n' "${file##*/}" "$(sha256sum "$file" | cut -d' ' -f1)" >>"$STUB_STATE/ledger.tsv"
  done
  cat >"$STUB_STATE/objects.txt" <<'EOF'
extension citext
relation users
relation configs
relation login_codes
relation login_codes_expires_at_idx
column users email_verified_at
relation email_verification_tokens
relation email_verification_tokens_user_id_idx
relation email_verification_tokens_expires_at_idx
relation user_key_material
relation key_fetch_audit
relation key_fetch_audit_user_fetched_at_idx
relation key_fetch_audit_ip_fetched_at_idx
column configs manifest_ciphertext
column configs manifest_version
EOF

  cat >"$DEPLOY_CONFIG" <<EOF
PROD_DIR=$PROD
DEPLOY_ROOT=$DEPLOY_ROOT_DIR
MIN_FREE_MB=1
HEALTH_TIMEOUT_SECONDS=2
BACKUP_KEEP=2
EOF
}

run_deploy() {
  run bash "$REPO_ROOT/scripts/deploy-prod.sh" deploy "$1"
}

run_wrapper() {
  run env SSH_ORIGINAL_COMMAND="$1" bash "$REPO_ROOT/scripts/deploy-wrapper.sh"
}

assert_deploy_output() {
  if [[ $output != *"DEPLOY_OUTPUT $1"* ]]; then
    printf 'expected DEPLOY_OUTPUT %s in output:\n%s\n' "$1" "$output" >&2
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
  [[ $(tag_image cursor-sync-api) == "sha256:api-${C1:0:7}" ]]
  [[ $(tag_image cursor-sync-web) == "sha256:web-oldbundle" ]]
}
