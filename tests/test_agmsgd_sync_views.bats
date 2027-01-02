#!/usr/bin/env bats

# Every case of agmsgd_sync_views.test.mjs except the three slowest, which test_agmsgd_sync_views_restart.bats
# runs. A case added to the node file is run here unless it is added to that pattern.
SLOW_VIEWS='^(sync restart: down starts|a restart is reported done|remote\.sh sync mode reads)'

@test "agmsgd sync views: sync start|stop|status and sync mode, an engine started elsewhere ends naming agmsgd, CA paths reach the supervised engine" {
  run env -u AGMSG_HOME -u AGMSG_INSTALL_HOME node --test --test-skip-pattern="$SLOW_VIEWS" "$BATS_TEST_DIRNAME/agmsgd_sync_views.test.mjs"
  [ "$status" -eq 0 ]
}
