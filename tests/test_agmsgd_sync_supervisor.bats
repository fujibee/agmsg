#!/usr/bin/env bats

@test "agmsgd sync supervisor: one engine child per connected team, backoff, stall kill, named states, one team never delays another, no secret on argv or in a log" {
  run node --test "$BATS_TEST_DIRNAME/agmsgd_sync_supervisor.test.mjs"
  [ "$status" -eq 0 ]
}
