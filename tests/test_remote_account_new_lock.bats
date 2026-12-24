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

@test "account new-lock: with no controlling terminal, refuses before any request or browser open" {
  export AGMSG_KEY_FILE="$TEST_SKILL_DIR/key-file.json"
  node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE" >/dev/null

  # setsid (the same detachment remote.sh's own daemon launch uses, see test_remote.bats) starts
  # the command in a new session with no controlling terminal, so /dev/tty cannot be opened --
  # the same state a cron job, a CI runner, or an agent's own non-interactive shell is in.
  run perl -MPOSIX -e 'POSIX::setsid() or die "setsid: $!"; exec @ARGV' \
    bash "$SCRIPTS/remote.sh" account new-lock testteam </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs a terminal"* ]]
  # Refused before the device-id lookup could even run, so nothing network-shaped was attempted.
  [[ "$output" != *"device id"* ]]
}
