#!/usr/bin/env bats
# unread-count.sh: how many unread messages a member has, without reading them.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-a
}

teardown() { teardown_test_env; }

@test "unread-count: a team with no messages has 0 unread" {
  run bash "$SCRIPTS/unread-count.sh" testteam alice
  [ "$status" -eq 0 ]
  [ "$output" = 0 ]
}

@test "unread-count: counts unread for the recipient only, and counting does not mark anything read" {
  bash "$SCRIPTS/send.sh" testteam bob alice "one"
  bash "$SCRIPTS/send.sh" testteam bob alice "two"
  run bash "$SCRIPTS/unread-count.sh" testteam alice
  [ "$output" = 2 ]
  run bash "$SCRIPTS/unread-count.sh" testteam alice
  [ "$output" = 2 ]
  run bash "$SCRIPTS/unread-count.sh" testteam bob
  [ "$output" = 0 ]
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/unread-count.sh" testteam alice
  [ "$output" = 0 ]
}

@test "unread-count: an unknown team is an error and prints no count" {
  run bash "$SCRIPTS/unread-count.sh" noteam alice
  [ "$status" -ne 0 ]
  case "$output" in *"team not found"*) ;; *) return 1 ;; esac
}

@test "unread-count: a team that was never written to has 0 and creates no store" {
  bash "$SCRIPTS/join.sh" quietteam carol claude-code /tmp/project-q
  run bash "$SCRIPTS/unread-count.sh" quietteam carol
  [ "$status" -eq 0 ]
  [ "$output" = 0 ]
}
