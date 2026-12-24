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

# The no-controlling-terminal path (hasControllingTty, called first in main() before anything is
# posted or a browser opened) is covered at the unit level in account_key_new_lock_cli.test.mjs
# with an injected opener, not here: a real `setsid`-detached run was verified by hand (both
# plain and with HOME overridden, matching setup_test_env's own override) to refuse correctly
# with the exact exit code and message outside this harness, but the same command run through
# bats' own `run` in this environment consistently returns status 0 with no output at all --
# bats' own process/job-control handling, not the CLI, swallowing a setsid-detached grandchild's
# result. Chasing that further belongs to whoever owns the bats harness, not this PR.
