#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load helpers

setup() {
  setup_fixture
}

add_new_file() {
  printf '%s\n' "$1" >"$TEST_ROOT/work/db/init/006_new.sql"
}

add_idempotent_new_file() {
  add_new_file "CREATE TABLE IF NOT EXISTS probe_new (id int);"
}

add_plain_new_file() {
  add_new_file "CREATE TABLE probe_new (id int);"
}

@test "happy path on a prod-like database applies only the files whose precheck finds nothing" {
  mkdir -p "$HOME/wrapper-logs"
  echo "wrapper: accepted deploy $C2" >"$HOME/wrapper-logs/deploy.log"
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "result=success"
  assert_deploy_output "exit_code=0"
  assert_deploy_output "old_sha=$C1"
  assert_deploy_output "new_short=${C2:0:7}"
  assert_deploy_output "new_bundle=index-${C2:0:7}.js"
  assert_deploy_output "web_changed=true"
  assert_deploy_output "migrations_skipped=3"
  assert_deploy_output "migrations_applied=2"
  [[ $output == *"migrate plan: 001_schema.sql: skip (precheck: 2/2 objects present)"* ]]
  [[ $output == *"migrate plan: 004_e2e_keys.sql: apply (precheck: 0/6 objects present)"* ]]
  assert_applied 004_e2e_keys.sql 005_revoked_session_tokens.sql
  [ "$(prod_head)" = "$C2" ]
  [ "$(env_git_sha)" = "${C2:0:7}" ]
  [ "$(stat -c %a "$PROD/.env")" = 600 ]
  grep -q "^JWT_SECRET=$SECRET_VALUE\$" "$PROD/.env"
  [ "$(running_image api)" = "sha256:api-${C2:0:7}" ]
  [ "$(running_image web)" = "sha256:web-${C2:0:7}" ]
  [ "$(tag_image "cursor-sync-prod-api:rollback-$C1")" = "sha256:api-${C1:0:7}" ]
  [ "$(tag_image "cursor-sync-prod-web:rollback-$C1")" = "sha256:web-oldbundle" ]
  backup=$(find "$HOME/backups" -mindepth 1 -maxdepth 1 -type d -name "cursor-sync-prod-*-${C1:0:7}")
  [ -s "$backup/db.dump.gz" ]
  gzip -t "$backup/db.dump.gz"
  cmp "$backup/env" <(printf 'JWT_SECRET=%s\nGIT_SHA=%s\nVITE_API_URL=https://api.cursor-sync.com\n' "$SECRET_VALUE" "${C1:0:7}")
  [ "$(stat -c %a "$backup")" = 700 ]
  [ "$(head -n1 "$HOME/wrapper-logs/deploy.log")" = "wrapper: accepted deploy $C2" ]
  grep -q 'DEPLOY_OUTPUT result=success' "$HOME/wrapper-logs/deploy.log"
  [ -d "$PROD/certs" ]
  grep -q 'docker compose -p cursor-sync-prod -f docker-compose.prod.yml build api web' "$STUB_STATE/calls.log"
  grep -q 'docker compose -p cursor-sync-prod -f docker-compose.prod.yml up -d --no-deps --no-build api web' "$STUB_STATE/calls.log"
  run ! grep -v ' -p cursor-sync-prod ' <(grep '^docker compose' "$STUB_STATE/calls.log" | grep -v '^docker compose version')
  assert_no_secret_printed
  assert_postgres_untouched
}

@test "prechecks are read-only catalog lookups" {
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  grep -q '^BEGIN READ ONLY;$' "$STUB_STATE/precheck-input.log"
  run ! grep -vE '^(BEGIN READ ONLY;|COMMIT;|SELECT EXISTS \(SELECT 1 FROM (pg_catalog\.pg_tables|pg_catalog\.pg_indexes|information_schema\.columns) WHERE .*\);)$' "$STUB_STATE/precheck-input.log"
}

@test "when 004 is already present only 005 is applied" {
  mark_applied 004_e2e_keys.sql
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "migrations_skipped=4"
  assert_deploy_output "migrations_applied=1"
  assert_applied 005_revoked_session_tokens.sql
}

@test "redeploying skips every file" {
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  : >"$STUB_STATE/psql-input.log"
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "migrations_skipped=5"
  assert_deploy_output "migrations_applied=0"
  assert_deploy_output "web_changed=false"
  [ ! -s "$STUB_STATE/psql-input.log" ]
  [ "$(tag_image "cursor-sync-prod-api:rollback-$C2")" = "sha256:api-${C2:0:7}" ]
}

@test "an empty database gets every file in order" {
  : >"$STUB_STATE/objects.txt"
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  assert_deploy_output "migrations_applied=5"
  assert_applied 001_schema.sql 002_login_codes.sql 003_email_verification.sql 004_e2e_keys.sql 005_revoked_session_tokens.sql
}

@test "a partially applied non-idempotent file is refused before any change and rolled back" {
  : >"$STUB_STATE/objects.txt"
  echo "table public.users" >>"$STUB_STATE/objects.txt"
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"001_schema.sql is partially applied (1/2 objects present) and not safely re-runnable"* ]]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
  [ ! -s "$STUB_STATE/psql-input.log" ]
  [ ! -d "$HOME/backups" ] || [ -z "$(ls -A "$HOME/backups")" ]
  run ! grep -q ' build ' "$STUB_STATE/calls.log"
}

@test "a partially applied idempotent file is re-applied" {
  mark_applied 004_e2e_keys.sql
  echo "table public.revoked_session_tokens" >>"$STUB_STATE/objects.txt"
  wrapper_deploy "$C2"
  [ "$status" -eq 0 ]
  [[ $output == *"005_revoked_session_tokens.sql: apply (precheck: 1/3 objects present, re-runnable)"* ]]
  assert_applied 005_revoked_session_tokens.sql
}

@test "a new non-idempotent file without a precheck is refused before touching containers" {
  C4=$(commit_on_main add_plain_new_file)
  wrapper_deploy "$C4"
  [ "$status" -eq 1 ]
  [[ $output == *"not re-runnable: 006_new.sql: CREATE TABLE without IF NOT EXISTS"* ]]
  [[ $output == *"006_new.sql has no precheck in scripts/deploy-migrations.map"* ]]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
  [ ! -s "$STUB_STATE/psql-input.log" ]
  run ! grep -qE ' (build|up|tag) ' "$STUB_STATE/calls.log"
}

@test "a new idempotent file without a precheck is applied" {
  C4=$(commit_on_main add_idempotent_new_file)
  mark_applied 004_e2e_keys.sql 005_revoked_session_tokens.sql
  wrapper_deploy "$C4"
  [ "$status" -eq 0 ]
  [[ $output == *"006_new.sql: apply (no precheck, re-runnable)"* ]]
  grep -qxF "CREATE TABLE IF NOT EXISTS probe_new (id int);" "$STUB_STATE/psql-input.log"
  assert_deploy_output "migrations_applied=1"
}

@test "untracked SQL files in db/init are refused" {
  git -C "$PROD" fetch -q origin main
  echo "CREATE TABLE IF NOT EXISTS stray (id int);" >"$PROD/db/init/007_stray.sql"
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"untracked SQL files in db/init: db/init/007_stray.sql"* ]]
  [ ! -s "$STUB_STATE/psql-input.log" ]
}

@test "a precheck that still misses objects after apply fails the deploy and rolls back" {
  export STUB_MIGRATION_NOOP=1
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"004_e2e_keys.sql applied but its precheck still finds 0/6 objects"* ]]
  assert_deploy_output "rollback=ok"
  assert_unchanged_release
}

@test "the migration map covers exactly the objects every db/init file creates" {
  local path name expected actual
  for path in "$REPO_ROOT"/db/init/*.sql; do
    name=${path##*/}
    expected=$(created_objects "$path" | sort)
    actual=$(awk -v f="$name" '$1 == f { print $2, $3 }' "$REPO_ROOT/scripts/deploy-migrations.map" | sort)
    [ -n "$actual" ]
    if [ "$expected" != "$actual" ]; then
      printf '%s: map has\n%s\nfile creates\n%s\n' "$name" "$actual" "$expected" >&2
      return 1
    fi
  done
  while read -r name _ _; do
    [ -f "$REPO_ROOT/db/init/$name" ]
  done <"$REPO_ROOT/scripts/deploy-migrations.map"
}

@test "health gate failure rolls back checkout, .env and images" {
  export STUB_API_BROKEN_SHA=${C2:0:7}
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  assert_deploy_output "rollback=ok"
  assert_deploy_output "result=failure"
  assert_deploy_output "exit_code=1"
  [[ $output == *"api health gate failed"* ]]
  assert_unchanged_release
  grep -q "docker tag cursor-sync-prod-api:rollback-$C1 cursor-sync-prod-api" "$STUB_STATE/calls.log"
  grep -q "docker tag cursor-sync-prod-web:rollback-$C1 cursor-sync-prod-web" "$STUB_STATE/calls.log"
  grep -q 'up -d --no-deps --no-build --force-recreate api web' "$STUB_STATE/calls.log"
  [ "$(grep -c ' build ' "$STUB_STATE/calls.log")" -eq 1 ]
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

@test "a rollback that cannot restore the old release exits 3" {
  export STUB_API_BROKEN_AFTER_UP=1
  wrapper_deploy "$C2"
  [ "$status" -eq 3 ]
  assert_deploy_output "rollback=failed"
  assert_deploy_output "exit_code=3"
  [[ $output == *"ROLLBACK FAILED"* ]]
  [ "$(prod_head)" = "$C1" ]
  [ "$(env_git_sha)" = "${C1:0:7}" ]
}

@test "the script never fetches or checks out the target itself" {
  git -C "$PROD" fetch -q origin main
  git -C "$PROD" checkout -q --detach "$C2"
  C4=$(commit_on_main touch "$TEST_ROOT/work/newer")
  run_in_prod PREV_SHA="$C1" DEPLOY_SHA="$C2" bash scripts/deploy-prod.sh "$C2"
  [ "$status" -eq 0 ]
  [ "$(prod_head)" = "$C2" ]
  [ "$(git -C "$PROD" rev-parse refs/remotes/origin/main)" = "$C2" ]
  run ! git -C "$PROD" cat-file -e "$C4^{commit}"
}

@test "refuses with 10 when HEAD is not DEPLOY_SHA" {
  git -C "$PROD" checkout -q --detach "$C2"
  run_in_prod PREV_SHA="$C1" DEPLOY_SHA="$C1" bash scripts/deploy-prod.sh "$C1"
  [ "$status" -eq 10 ]
  [[ $output == *"HEAD is $C2 but DEPLOY_SHA is $C1"* ]]
  assert_deploy_output "exit_code=10"
  [ "$(prod_head)" = "$C2" ]
  assert_refused_before_change
}

@test "refuses with 10 when DEPLOY_SHA is missing or differs from the argument" {
  git -C "$PROD" checkout -q --detach "$C2"
  run_in_prod PREV_SHA="$C1" bash scripts/deploy-prod.sh "$C2"
  [ "$status" -eq 10 ]
  [[ $output == *"DEPLOY_SHA (unset) must be set by the wrapper"* ]]
  run_in_prod PREV_SHA="$C1" DEPLOY_SHA="$C1" bash scripts/deploy-prod.sh "$C2"
  [ "$status" -eq 10 ]
  assert_refused_before_change
}

@test "refuses with 10 on a missing or invalid PREV_SHA" {
  git -C "$PROD" checkout -q --detach "$C2"
  local prev
  for prev in "" "${C1:0:7}" "${C1^^}" "0000000000000000000000000000000000000000"; do
    run_in_prod PREV_SHA="$prev" DEPLOY_SHA="$C2" bash scripts/deploy-prod.sh "$C2"
    [ "$status" -eq 10 ]
    [[ $output == *"PREV_SHA"* ]]
  done
  run_in_prod -u PREV_SHA DEPLOY_SHA="$C2" bash scripts/deploy-prod.sh "$C2"
  [ "$status" -eq 10 ]
  [ "$(prod_head)" = "$C2" ]
  assert_refused_before_change
}

@test "refuses with 10 on a malformed sha argument or a relative DEPLOY_LOG" {
  git -C "$PROD" checkout -q --detach "$C2"
  local arg
  for arg in "" "${C2:0:7}" "${C2^^}" "${C2}0" "deploy $C2" "$C2;id"; do
    run_in_prod PREV_SHA="$C1" DEPLOY_SHA="$arg" bash scripts/deploy-prod.sh "$arg"
    [ "$status" -eq 10 ]
    [[ $output == *"usage: deploy-prod.sh <40-hex sha>"* ]]
  done
  run_in_prod PREV_SHA="$C1" DEPLOY_SHA="$C2" bash scripts/deploy-prod.sh "$C2" extra
  [ "$status" -eq 10 ]
  run_in_prod PREV_SHA="$C1" DEPLOY_SHA="$C2" DEPLOY_LOG=deploy.log bash scripts/deploy-prod.sh "$C2"
  [ "$status" -eq 10 ]
  [[ $output == *"DEPLOY_LOG must be an absolute path"* ]]
  [ "$(prod_head)" = "$C2" ]
  assert_refused_before_change
}

@test "a held script lock refuses with 11 without changing anything" {
  git -C "$PROD" checkout -q --detach "$C2"
  exec 8>>"$HOME/.cursor-sync-deploy-prod.lock"
  flock -n 8
  run_in_prod PREV_SHA="$C1" DEPLOY_SHA="$C2" bash scripts/deploy-prod.sh "$C2"
  exec 8>&-
  [ "$status" -eq 11 ]
  [[ $output == *"another deploy-prod.sh holds"* ]]
  assert_deploy_output "exit_code=11"
  [ "$(prod_head)" = "$C2" ]
  assert_refused_before_change
}

@test "preflight refuses ports that are not bound to 127.0.0.1" {
  export STUB_API_PUBLISHED=0.0.0.0:8110
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"publishes container port 8100 on '0.0.0.0:8110', expected exactly 127.0.0.1:8110"* ]]
  assert_unchanged_release
}

@test "preflight refuses containers that were not started as cursor-sync-prod from the prod dir" {
  export STUB_CONTAINER_PREFIX=cursor-sync-app-prod
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"expected cursor-sync-prod-postgres-1"* ]]
  assert_unchanged_release
  unset STUB_CONTAINER_PREFIX
  export STUB_WORKING_DIR=/somewhere/else
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"was started from '/somewhere/else'"* ]]
  assert_unchanged_release
}

@test "preflight refuses when the running image is not the one compose uses" {
  export STUB_COMPOSE_API_IMAGE=registry.example/cursor-sync-api:prod
  wrapper_deploy "$C2"
  [ "$status" -eq 1 ]
  [[ $output == *"running image 'cursor-sync-prod-api' is not an image of docker-compose.prod.yml"* ]]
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
