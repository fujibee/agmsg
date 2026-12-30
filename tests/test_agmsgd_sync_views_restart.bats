#!/usr/bin/env bats

# The three slowest cases of agmsgd_sync_views.test.mjs run here, and test_agmsgd_sync_views.bats skips
# the same pattern, so every case runs in exactly one of the two and neither file comes near the 180 s
# limit on a slow CI machine.
SLOW_VIEWS='^(sync restart: down starts|a restart is reported done|remote\.sh sync mode reads)'

@test "agmsgd sync views, the slowest cases: restart through and around agmsgd, restart reported only for its own request, sync mode file" {
  run env -u AGMSG_HOME -u AGMSG_INSTALL_HOME node --test --test-name-pattern="$SLOW_VIEWS" "$BATS_TEST_DIRNAME/agmsgd_sync_views.test.mjs"
  [ "$status" -eq 0 ]
}
