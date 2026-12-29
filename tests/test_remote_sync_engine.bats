#!/usr/bin/env bats

@test "Stage-1 sync engine protocol and security boundaries" {
  umask 0002
  run node --test "$BATS_TEST_DIRNAME/git_bash.test.mjs" "$BATS_TEST_DIRNAME/remote_sync_engine.test.mjs" "$BATS_TEST_DIRNAME/remote_sync_http.test.mjs" "$BATS_TEST_DIRNAME/remote_sync_fence.test.mjs" "$BATS_TEST_DIRNAME/remote_sync_history.test.mjs"
  [ "$status" -eq 0 ]
}
