#!/usr/bin/env bats

@test "agmsgd sync views: sync start|stop|status and sync mode, an engine started elsewhere ends naming agmsgd, CA paths reach the supervised engine" {
  run env -u AGMSG_HOME -u AGMSG_INSTALL_HOME node --test "$BATS_TEST_DIRNAME/agmsgd_sync_views.test.mjs"
  [ "$status" -eq 0 ]
}
