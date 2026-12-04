#!/usr/bin/env bats

@test "agmsgd duet backup: only on claude-code-remote, only when a store file changed, at most every ten minutes" {
  run node --test "$BATS_TEST_DIRNAME/agmsgd_duet_backup.test.mjs"
  [ "$status" -eq 0 ]
}
