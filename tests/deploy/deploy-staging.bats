#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load staging-helpers

setup() {
  setup_staging_fixture
}

@test "staging happy path builds and starts only web and serves the built bundle" {
  mkdir -p "$HOME/wrapper-logs"
  echo "wrapper: accepted deploy-staging $S2" >"$HOME/wrapper-logs/deploy-staging.log"
  staging_wrapper_deploy "$S2"
  [ "$status" -eq 0 ]
  [[ $output == *"DEPLOY_OUTPUT result=success"* ]]
  [[ $output == *"DEPLOY_OUTPUT exit_code=0"* ]]
  [[ $output == *"DEPLOY_OUTPUT old_bundle=index-oldbundle.js"* ]]
  [[ $output == *"DEPLOY_OUTPUT new_bundle=index-${S2:0:7}.js"* ]]
  [[ $output == *"DEPLOY_OUTPUT web_changed=true"* ]]
  [ "$(staging_head)" = "$S2" ]
  [ "$(staging_running_web)" = "sha256:web-${S2:0:7}" ]
  [ "$(staging_tag "cursor-sync-staging-web-web:rollback-$S1")" = "sha256:web-oldbundle" ]
  grep -qx 'docker compose -p cursor-sync-staging-web -f compose.staging-web.yml build web' "$STUB_STATE/calls.log"
  grep -qx 'docker compose -p cursor-sync-staging-web -f compose.staging-web.yml up -d --no-deps web' "$STUB_STATE/calls.log"
  [ "$(head -n1 "$HOME/wrapper-logs/deploy-staging.log")" = "wrapper: accepted deploy-staging $S2" ]
  grep -q 'DEPLOY_OUTPUT result=success' "$HOME/wrapper-logs/deploy-staging.log"
  [ "$(git -C "$STAGING" rev-parse refs/remotes/origin/staging)" = "$S2" ]
  [ -z "$(git -C "$STAGING" status --porcelain --untracked-files=no)" ]
  run ! grep -q 'JWT_SECRET' "$HOME/wrapper-logs/deploy-staging.log"
  assert_web_only
}

@test "staging passes when the built web bundle is unchanged" {
  export STUB_WEB_SAME_BUNDLE=1
  staging_wrapper_deploy "$S2"
  [ "$status" -eq 0 ]
  [[ $output == *"DEPLOY_OUTPUT new_bundle=index-oldbundle.js"* ]]
  [[ $output == *"DEPLOY_OUTPUT web_changed=false"* ]]
  [[ $output == *"DEPLOY_OUTPUT result=success"* ]]
  [[ $output != *"rollback="* ]]
  [ "$(staging_head)" = "$S2" ]
  assert_web_only
}

@test "staging passes when the same sha is redeployed" {
  staging_wrapper_deploy "$S2"
  [ "$status" -eq 0 ]
  staging_wrapper_deploy "$S2"
  [ "$status" -eq 0 ]
  [[ $output == *"DEPLOY_OUTPUT old_sha=$S2"* ]]
  [[ $output == *"DEPLOY_OUTPUT web_changed=false"* ]]
  [[ $output == *"DEPLOY_OUTPUT result=success"* ]]
  [ "$(staging_head)" = "$S2" ]
  [ "$(staging_running_web)" = "sha256:web-${S2:0:7}" ]
  assert_web_only
}

@test "staging rolls back when the served bundle is not the built one" {
  export STUB_UP_NOOP=1
  staging_wrapper_deploy "$S2"
  [ "$status" -eq 1 ]
  [[ $output == *"web did not serve the built bundle index-${S2:0:7}.js"* ]]
  [[ $output == *"DEPLOY_OUTPUT rollback=ok"* ]]
  [[ $output == *"DEPLOY_OUTPUT exit_code=1"* ]]
  [ "$(staging_head)" = "$S1" ]
  [ "$(staging_running_web)" = "sha256:web-oldbundle" ]
  [ "$(staging_tag cursor-sync-staging-web-web)" = "sha256:web-oldbundle" ]
  grep -qx "docker tag cursor-sync-staging-web-web:rollback-$S1 cursor-sync-staging-web-web" "$STUB_STATE/calls.log"
  grep -qx 'docker compose -p cursor-sync-staging-web -f compose.staging-web.yml up -d --no-deps --no-build --force-recreate web' "$STUB_STATE/calls.log"
  assert_web_only
}

@test "staging refuses with 10 when DEPLOY_MODE is not staging" {
  local mode
  for mode in prod deploy ""; do
    staging_wrapper_deploy "$S2" "$mode"
    [ "$status" -eq 10 ]
    [[ $output == *"REFUSED: DEPLOY_MODE (${mode:-unset}) must be staging"* ]]
    assert_staging_refused_before_change
  done
}

@test "staging refuses with 10 when compose.staging-web.yml is missing" {
  rm "$STAGING/compose.staging-web.yml"
  staging_wrapper_deploy "$S2"
  [ "$status" -eq 10 ]
  [[ $output == *"compose.staging-web.yml is missing"* ]]
  assert_staging_refused_before_change
}
