#!/usr/bin/env bats

@test "engine lifetime lock: one engine per team, stale locks from hard kills are replaced, a new agmsgd ends only its own previous child" {
  run env -u AGMSG_HOME -u AGMSG_INSTALL_HOME node --test "$BATS_TEST_DIRNAME/engine_lifetime_lock.test.mjs"
  [ "$status" -eq 0 ]
}
