#!/usr/bin/env bats

load helpers

setup() {
  setup_fixture
}

@test "happy path deploys the target sha, applies pending migrations and keeps a backup" {
  run_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "result=success"
  assert_deploy_output "old_sha=$C1"
  assert_deploy_output "new_short=${C2:0:7}"
  assert_deploy_output "new_bundle=index-${C2:0:7}.js"
  assert_deploy_output "web_changed=true"
  assert_deploy_output "migrations_applied=1"
  [ "$(prod_head)" = "$C2" ]
  [ "$(env_git_sha)" = "${C2:0:7}" ]
  [ "$(stat -c %a "$PROD/.env")" = 600 ]
  grep -q '^JWT_SECRET=test-secret$' "$PROD/.env"
  [ "$(running_image api)" = "sha256:api-${C2:0:7}" ]
  [ "$(running_image web)" = "sha256:web-${C2:0:7}" ]
  [ "$(tag_image "cursor-sync-api:rollback-${C1:0:7}")" = "sha256:api-${C1:0:7}" ]
  [ "$(tag_image "cursor-sync-web:rollback-${C1:0:7}")" = "sha256:web-oldbundle" ]
  grep -q $'^005_revoked_session_tokens.sql\t' "$STUB_STATE/ledger.tsv"
  backup=$(find "$DEPLOY_ROOT_DIR/backups" -mindepth 1 -maxdepth 1 -type d)
  [ -s "$backup/db.dump.gz" ]
  gzip -t "$backup/db.dump.gz"
  cmp "$backup/env" <(printf 'JWT_SECRET=test-secret\nGIT_SHA=%s\nVITE_API_URL=https://api.cursor-sync.com\n' "${C1:0:7}")
  [ -f "$backup/docker-compose.prod.yml" ]
  [ "$(stat -c %a "$backup")" = 700 ]
  ls "$DEPLOY_ROOT_DIR"/logs/*-deploy-*.log
  grep -q 'ON_ERROR_STOP=1' "$STUB_STATE/calls.log"
  grep -q 'docker compose -f docker-compose.prod.yml up -d --no-deps --no-build api web' "$STUB_STATE/calls.log"
  grep -q 'docker compose -f docker-compose.prod.yml build api web' "$STUB_STATE/calls.log"
  assert_postgres_untouched
}

@test "redeploying the deployed sha is idempotent" {
  run_deploy "$C2"
  [ "$status" -eq 0 ]
  run_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "result=success"
  assert_deploy_output "web_changed=false"
  assert_deploy_output "migrations_applied=0"
  [ "$(prod_head)" = "$C2" ]
  [ "$(grep -c '^005_' "$STUB_STATE/ledger.tsv")" -eq 1 ]
}

@test "health gate failure rolls back to the previous release" {
  export STUB_API_BROKEN_SHA=${C2:0:7}
  run_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=ok"
  assert_deploy_output "result=failure"
  [[ $output == *"api health gate failed"* ]]
  assert_unchanged_release
  grep -q 'up -d --no-deps --no-build --force-recreate api web' "$STUB_STATE/calls.log"
  assert_postgres_untouched
}

@test "migration failure rolls back before services are restarted" {
  export STUB_MIGRATION_FAIL=005_revoked_session_tokens.sql
  run_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
  ! grep -q '^005_' "$STUB_STATE/ledger.tsv"
  ! grep -q ' up ' "$STUB_STATE/calls.log"
  assert_postgres_untouched
}

@test "build failure restores image tags and checkout" {
  export STUB_BUILD_FAIL=1
  run_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
}

@test "a rollback that cannot restore the old release exits 3" {
  export STUB_API_BROKEN_AFTER_UP=1
  run_deploy "$C2"
  [ "$status" -eq 3 ]
  assert_deploy_output "rollback=failed"
  [[ $output == *"ROLLBACK FAILED"* ]]
  [ "$(prod_head)" = "$C1" ]
  [ "$(env_git_sha)" = "${C1:0:7}" ]
}

@test "wrapper rejects malformed requests without touching anything" {
  local request
  for request in "" "abc123" "${C2^^}" "${C2:0:39}" "${C2}0" "$C2 " " $C2" "$C2;id" "$C2 && id" $'\n'"$C2" "$C2"$'\n' "deploy $C2" "../../$C2"; do
    run_wrapper "$request"
    [ "$status" -eq 2 ]
    [[ $output == *"rejected"* ]]
  done
  assert_unchanged_release
  [ ! -s "$STUB_STATE/calls.log" ]
}

@test "wrapper rejects a sha that is not reachable from origin/main" {
  run_wrapper "$C3"
  [ "$status" -eq 2 ]
  [[ $output == *"not reachable from origin/main"* ]]
  run_wrapper "0000000000000000000000000000000000000000"
  [ "$status" -eq 2 ]
  [[ $output == *"does not exist"* ]]
  assert_unchanged_release
  [ ! -s "$STUB_STATE/calls.log" ]
}

@test "wrapper deploys a valid main sha using the deploy script from origin/main" {
  run_wrapper "$C2"
  [ "$status" -eq 0 ]
  [[ $output == *"accepted: deploying $C2"* ]]
  assert_deploy_output "result=success"
  [ "$(prod_head)" = "$C2" ]
  [ -z "$(find "$DEPLOY_ROOT_DIR/run" -name 'deploy-prod.*')" ]
}

@test "deploy script refuses non-main shas on its own" {
  run_deploy "$C3"
  [ "$status" -eq 1 ]
  [[ $output == *"not reachable from origin/main"* ]]
  assert_unchanged_release
}

@test "concurrent deploys are blocked by the lock" {
  mkdir -p "${LOCK_PATH%/*}"
  exec 8>>"$LOCK_PATH"
  flock -n 8
  run_deploy "$C2"
  [ "$status" -eq 75 ]
  [[ $output == *"another deploy holds"* ]]
  run_wrapper "$C2"
  [ "$status" -eq 75 ]
  [[ $output == *"another deploy is in progress"* ]]
  exec 8>&-
  assert_unchanged_release
}

@test "a changed checksum of an applied migration is refused before any change" {
  awk -F'\t' -v OFS='\t' '$1 == "004_e2e_keys.sql" { $2 = "0000000000000000000000000000000000000000000000000000000000000000" } { print }' \
    "$STUB_STATE/ledger.tsv" >"$STUB_STATE/ledger.new"
  mv "$STUB_STATE/ledger.new" "$STUB_STATE/ledger.tsv"
  run_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"applied migrations must never change"* ]]
  [[ $output != *"rollback="* ]]
  assert_unchanged_release
}

@test "deploy refuses to run when the schema exists but the ledger was never baselined" {
  rm "$STUB_STATE/ledger_exists"
  : >"$STUB_STATE/ledger.tsv"
  run_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"run the one-time baseline"* ]]
  assert_unchanged_release
}

@test "baseline records verified files and refuses files whose objects are missing" {
  rm "$STUB_STATE/ledger_exists"
  : >"$STUB_STATE/ledger.tsv"
  run bash "$REPO_ROOT/scripts/deploy-prod.sh" baseline 005_revoked_session_tokens.sql
  [ "$status" -eq 1 ]
  [[ $output == *"refusing to baseline 005_revoked_session_tokens.sql: relation revoked_session_tokens"* ]]
  [ ! -s "$STUB_STATE/ledger.tsv" ]
  run bash "$REPO_ROOT/scripts/deploy-prod.sh" baseline 004_e2e_keys.sql
  [ "$status" -eq 0 ]
  assert_deploy_output "baselined=4"
  [ "$(grep -c $'\tt$' "$STUB_STATE/ledger.tsv")" -eq 4 ]
  ! grep -q 'CREATE TABLE users' "$STUB_STATE/psql-input.log"
  run bash "$REPO_ROOT/scripts/deploy-prod.sh" baseline 004_e2e_keys.sql
  [ "$status" -eq 0 ]
  assert_deploy_output "baselined=0"
  run_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "migrations_applied=1"
}

@test "preflight refuses when compose publishes unexpected host ports" {
  export STUB_WEB_HOST_PORT=3000
  run_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"expected host port 3110"* ]]
  assert_unchanged_release
}

@test "backup retention keeps the newest BACKUP_KEEP backups" {
  mkdir -p "$DEPLOY_ROOT_DIR/backups/20200101T000000Z-aaaaaaa" "$DEPLOY_ROOT_DIR/backups/20200102T000000Z-bbbbbbb" "$DEPLOY_ROOT_DIR/backups/keep-me"
  run_deploy "$C2"
  [ "$status" -eq 0 ]
  [ ! -d "$DEPLOY_ROOT_DIR/backups/20200101T000000Z-aaaaaaa" ]
  [ -d "$DEPLOY_ROOT_DIR/backups/20200102T000000Z-bbbbbbb" ]
  [ -d "$DEPLOY_ROOT_DIR/backups/keep-me" ]
}
