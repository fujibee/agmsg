#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
}

teardown() {
  teardown_test_env
}

@test "account: unknown subcommand refuses with a usage line" {
  run bash "$SCRIPTS/remote.sh" account bogus
  [ "$status" -ne 0 ]
  [[ "$output" == *"Usage: remote.sh account"* ]]
}

@test "account new-lock: refuses with no team" {
  run bash "$SCRIPTS/remote.sh" account new-lock
  [ "$status" -ne 0 ]
  [[ "$output" == *"usage: remote.sh account new-lock"* ]]
}

@test "account new-lock: refuses an unknown option before anything else" {
  run bash "$SCRIPTS/remote.sh" account new-lock --bogus testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown option --bogus"* ]]
}

@test "account new-lock: refuses a team name that is not a local team" {
  run bash "$SCRIPTS/remote.sh" account new-lock not-a-real-team
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not a local team"* ]]
}

@test "account new-lock: refuses with no device key file, before touching the network" {
  unset AGMSG_KEY_FILE
  run bash "$SCRIPTS/remote.sh" account new-lock testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"no device key file"* ]]
}
