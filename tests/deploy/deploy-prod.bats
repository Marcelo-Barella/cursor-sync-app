#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load helpers

setup() {
  setup_fixture
}

use_non_idempotent_001() {
  cp "$REPO_ROOT/db/init/001_schema.sql" "$TEST_ROOT/work/db/init/001_schema.sql"
}

@test "happy path deploys the checked out sha, applies every db/init file in order and keeps a backup" {
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "result=success"
  assert_deploy_output "old_sha=$C1"
  assert_deploy_output "new_short=${C2:0:7}"
  assert_deploy_output "new_bundle=index-${C2:0:7}.js"
  assert_deploy_output "web_changed=true"
  assert_deploy_output "migrations_run=5"
  [ "$(prod_head)" = "$C2" ]
  [ "$(env_git_sha)" = "${C2:0:7}" ]
  [ "$(stat -c %a "$PROD/.env")" = 600 ]
  grep -q "^JWT_SECRET=$SECRET_VALUE\$" "$PROD/.env"
  [ "$(running_image api)" = "sha256:api-${C2:0:7}" ]
  [ "$(running_image web)" = "sha256:web-${C2:0:7}" ]
  [ "$(tag_image "cursor-sync-prod-api:rollback-$C1")" = "sha256:api-${C1:0:7}" ]
  [ "$(tag_image "cursor-sync-prod-web:rollback-$C1")" = "sha256:web-oldbundle" ]
  assert_migration_order
  [ "$(grep -c "SET lock_timeout = '15s';" "$STUB_STATE/psql-input.log")" -eq 5 ]
  backup=$(find "$HOME/backups" -mindepth 1 -maxdepth 1 -type d -name "cursor-sync-prod-*-${C1:0:7}")
  [ -s "$backup/db.dump.gz" ]
  gzip -t "$backup/db.dump.gz"
  cmp "$backup/env" <(printf 'JWT_SECRET=%s\nGIT_SHA=%s\nVITE_API_URL=https://api.cursor-sync.com\n' "$SECRET_VALUE" "${C1:0:7}")
  [ -f "$backup/docker-compose.prod.yml" ]
  [ "$(stat -c %a "$backup")" = 700 ]
  ls "$HOME"/deploy-logs/*-deploy-*.log
  grep -q 'ON_ERROR_STOP=1' "$STUB_STATE/calls.log"
  grep -q 'docker compose -f docker-compose.prod.yml build api web' "$STUB_STATE/calls.log"
  grep -q 'docker compose -f docker-compose.prod.yml up -d --no-deps --no-build api web' "$STUB_STATE/calls.log"
  assert_no_secret_printed
  assert_postgres_untouched
}

@test "redeploying the deployed sha re-runs the idempotent files and succeeds" {
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "result=success"
  assert_deploy_output "web_changed=false"
  assert_deploy_output "migrations_run=5"
  [ "$(prod_head)" = "$C2" ]
  [ "$(tag_image "cursor-sync-prod-api:rollback-$C2")" = "sha256:api-${C2:0:7}" ]
}

@test "health gate failure rolls back checkout, .env and images" {
  export STUB_API_BROKEN_SHA=${C2:0:7}
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=ok"
  assert_deploy_output "result=failure"
  [[ $output == *"api health gate failed"* ]]
  assert_unchanged_release
  grep -q "docker tag cursor-sync-prod-api:rollback-$C1 cursor-sync-prod-api" "$STUB_STATE/calls.log"
  grep -q 'up -d --no-deps --no-build --force-recreate api web' "$STUB_STATE/calls.log"
  [ "$(grep -c 'compose -f docker-compose.prod.yml build' "$STUB_STATE/calls.log")" -eq 1 ]
  assert_no_secret_printed
  assert_postgres_untouched
}

@test "migration failure rolls back before images are built or services restarted" {
  export STUB_MIGRATION_FAIL="CREATE TABLE IF NOT EXISTS revoked_session_tokens"
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
  run ! grep -q ' build ' "$STUB_STATE/calls.log"
  run ! grep -q ' up ' "$STUB_STATE/calls.log"
  assert_postgres_untouched
}

@test "build failure restores image tags, .env and checkout" {
  export STUB_BUILD_FAIL=1
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
  grep -q 'up -d --no-deps --no-build api web' "$STUB_STATE/calls.log"
}

@test "a rollback that cannot restore the old release still exits 1 and reports rollback=failed" {
  export STUB_API_BROKEN_AFTER_UP=1
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=failed"
  [[ $output == *"ROLLBACK FAILED"* ]]
  [ "$(prod_head)" = "$C1" ]
  [ "$(env_git_sha)" = "${C1:0:7}" ]
}

@test "the script never fetches or checks out the target itself" {
  git -C "$PROD" fetch -q origin main
  git -C "$PROD" checkout -q --detach "$C2"
  C4=$(commit_on_main touch "$TEST_ROOT/work/newer")
  run_in_prod PREV_SHA="$C1" bash scripts/deploy-prod.sh "$C2"
  [ "$status" -eq 0 ]
  [ "$(prod_head)" = "$C2" ]
  [ "$(git -C "$PROD" rev-parse refs/remotes/origin/main)" = "$C2" ]
  run ! git -C "$PROD" cat-file -e "$C4^{commit}"
}

@test "refuses when HEAD is not the requested sha, without changing anything" {
  git -C "$PROD" checkout -q --detach "$C2"
  run_in_prod PREV_SHA="$C1" bash scripts/deploy-prod.sh "$C1"
  [ "$status" -eq 1 ]
  [[ $output == *"HEAD is $C2 but the requested sha is $C1"* ]]
  [[ $output != *"rollback="* ]]
  [ "$(prod_head)" = "$C2" ]
  [ "$(env_git_sha)" = "${C1:0:7}" ]
  assert_no_docker_calls
}

@test "refuses a missing or invalid PREV_SHA, without changing anything" {
  git -C "$PROD" checkout -q --detach "$C2"
  local prev
  for prev in "" "${C1:0:7}" "${C1^^}" "0000000000000000000000000000000000000000"; do
    run_in_prod PREV_SHA="$prev" bash scripts/deploy-prod.sh "$C2"
    [ "$status" -eq 1 ]
    [[ $output == *"PREV_SHA"* ]]
    [[ $output != *"rollback="* ]]
  done
  run_in_prod -u PREV_SHA bash scripts/deploy-prod.sh "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"PREV_SHA must be set"* ]]
  [ "$(prod_head)" = "$C2" ]
  [ "$(env_git_sha)" = "${C1:0:7}" ]
  assert_no_docker_calls
}

@test "refuses a malformed sha argument, without changing anything" {
  git -C "$PROD" checkout -q --detach "$C2"
  local arg
  for arg in "" "${C2:0:7}" "${C2^^}" "${C2}0" "deploy $C2" "$C2;id"; do
    run_in_prod PREV_SHA="$C1" bash scripts/deploy-prod.sh "$arg"
    [ "$status" -eq 1 ]
    [[ $output == *"usage: deploy-prod.sh <40-hex sha>"* ]]
  done
  run_in_prod PREV_SHA="$C1" bash scripts/deploy-prod.sh "$C2" extra
  [ "$status" -eq 1 ]
  [ "$(prod_head)" = "$C2" ]
  assert_no_docker_calls
}

@test "a held script lock refuses without changing anything" {
  git -C "$PROD" checkout -q --detach "$C2"
  exec 8>>"$HOME/.cursor-sync-deploy-prod.lock"
  flock -n 8
  run_in_prod PREV_SHA="$C1" bash scripts/deploy-prod.sh "$C2"
  exec 8>&-
  [ "$status" -eq 1 ]
  [[ $output == *"another deploy holds"* ]]
  [[ $output != *"rollback="* ]]
  [ "$(prod_head)" = "$C2" ]
  assert_no_docker_calls
}

@test "a db/init file that is not safely re-runnable is refused and the checkout is rolled back" {
  C4=$(commit_on_main use_non_idempotent_001)
  wrapper_deploy "$C4"
  [ "$status" -eq 1 ]
  [[ $output == *"not re-runnable: 001_schema.sql: CREATE TABLE without IF NOT EXISTS"* ]]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
  [ ! -s "$STUB_STATE/psql-input.log" ]
  run ! grep -q ' build ' "$STUB_STATE/calls.log"
}

@test "preflight refuses when compose publishes unexpected host ports" {
  export STUB_WEB_HOST_PORT=3000
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"expected host port 3110"* ]]
  assert_unchanged_release
}

@test "backup retention keeps the newest BACKUP_KEEP deploy backups and ignores other files in ~/backups" {
  mkdir -p "$HOME/backups/cursor-sync-prod-20200101T000000Z-aaaaaaa" "$HOME/backups/cursor-sync-prod-20200102T000000Z-bbbbbbb" "$HOME/backups/other-service"
  touch "$HOME/backups/other-service.sql.gz"
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  [ ! -d "$HOME/backups/cursor-sync-prod-20200101T000000Z-aaaaaaa" ]
  [ -d "$HOME/backups/cursor-sync-prod-20200102T000000Z-bbbbbbb" ]
  [ -d "$HOME/backups/other-service" ]
  [ -f "$HOME/backups/other-service.sql.gz" ]
}
