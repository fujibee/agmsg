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
  grep -q -F -- 'agmsg:' <<<"$output"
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

# The y/N confirmation now happens in remote.sh itself, in bash, with `read -r -t` -- a real
# console read that a node command could not be made to exit reliably against (measured
# directly, on both macOS and Windows: destroying the stream, process.exit(), and even a
# self-inflicted SIGKILL all left it stuck in the kernel's own exit teardown for 60+ seconds).
# bash's read -t waits on a timer and select(), never a blocking read(), so these pty-based
# tests exercise the real mechanism the fix depends on, not a stand-in for it.
# AGMSG_ACCOUNT_NEW_LOCK_CONFIRM_TIMEOUT_S keeps the timeout case short; the real two minutes is
# never waited out in this suite. "testteam" here has no remote_binding, so every case below
# reaches the usage/connected-team refusal AFTER the confirmation step, which is exactly the
# point: nothing about that later refusal should depend on how the y/N question was answered.
new_lock_confirm_tty() {
  python3 "$BATS_TEST_DIRNAME/helpers/run_new_lock_confirm_tty.py" "$SCRIPTS/remote.sh" testteam "$@"
}

@test "account new-lock: a hidden console nobody answers still exits, within the timeout, saying plainly that nothing changed" {
  command -v python3 >/dev/null || skip "python3 not available"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  mkdir -p "$(dirname "$AGMSG_KEY_FILE")"
  node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  export AGMSG_ACCOUNT_NEW_LOCK_CONFIRM_TIMEOUT_S=1
  run new_lock_confirm_tty
  [ "$status" -eq 1 ]
  [[ "$output" == *"Nothing changed on your account."* ]]
}

@test "account new-lock: a plain n says plainly that nothing changed, and never reaches the connected-team check" {
  command -v python3 >/dev/null || skip "python3 not available"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  mkdir -p "$(dirname "$AGMSG_KEY_FILE")"
  node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  run new_lock_confirm_tty n
  [ "$status" -eq 1 ]
  grep -q -F -- 'Nothing changed on your account.' <<<"$output"
  [[ "$output" != *"is not connected to a server"* ]]
}

@test "account new-lock: a y goes on to the next check -- the team is not connected to a server" {
  command -v python3 >/dev/null || skip "python3 not available"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  mkdir -p "$(dirname "$AGMSG_KEY_FILE")"
  node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  run new_lock_confirm_tty y
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not connected to a server"* ]]
}

# win-test found this on a real machine: `if ! read ...; then confirm_rc=$?` captures the exit
# status of the negated CONDITION (always 0, since the condition was true), never read's own
# status -- so typing "y" with no Enter and then closing input (read fails on EOF, but still
# assigns the partial text it already saw) left confirm_rc at 0, and the partial "y" alone then
# matched the yes pattern and went on. Fixed with `read ... || confirm_rc=$?` in the same
# statement. This is the one case every test above cannot reach: they each send a complete line.
@test "account new-lock: a 'y' typed with no Enter, then end of input, refuses -- a failed read must not be read by its partial text alone" {
  command -v python3 >/dev/null || skip "python3 not available"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  mkdir -p "$(dirname "$AGMSG_KEY_FILE")"
  node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  run new_lock_confirm_tty eof-partial-y
  [ "$status" -ne 0 ]
  grep -q -F -- 'Nothing changed on your account.' <<<"$output"
  [[ "$output" != *"is not connected to a server"* ]]
}
