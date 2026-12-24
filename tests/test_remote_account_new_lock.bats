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

# account-key-new-lock-cli-entry.mjs is invoked here through a real symlink to the real file,
# the same way a linked skills install or a Homebrew-style layout would reach it. An earlier
# version put a "run only when executed directly" guard inside the CLI module itself, comparing
# import.meta.url (Node resolves a symlink before computing this) against argv[1] (Node does
# NOT resolve it there) -- through a link that comparison is always false, so main() ran zero
# times and the process exited 0 silently: a command that does nothing and reports success. The
# entry file has no such guard -- it is the only caller of main(), so there is nothing to compare.
@test "account new-lock: the entry file still runs main() when reached through a symlink" {
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  [ -f "$cfg" ] || cfg="$(find "$TEST_SKILL_DIR" -name 'config.json' -path '*testteam*' | head -1)"
  local link="$BATS_TEST_TMPDIR/entry-link.mjs"
  ln -s "$SCRIPTS/internal/account-key-new-lock-cli-entry.mjs" "$link"
  run env AGMSG_SYNC_CONNECTION_DIR="$TEST_SKILL_DIR" node "$link" "$cfg" "$AGMSG_KEY_FILE"
  [ "$status" -ne 0 ]
  [[ "$output" == *"agmsg:"* ]]
  [[ "$output" != "" ]]
}

@test "account new-lock: with no controlling terminal, refuses before any request or browser open" {
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  mkdir -p "$(dirname "$AGMSG_KEY_FILE")"
  node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  run perl -MPOSIX -e 'POSIX::setsid() or die "setsid: $!"; exec @ARGV' \
    -- bash "$SCRIPTS/remote.sh" account new-lock testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs a terminal"* ]]
}
