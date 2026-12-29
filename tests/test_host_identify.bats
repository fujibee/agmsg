#!/usr/bin/env bats
# The one host answer (terminal-record.sh identify / agmsg_host_identify): install and first
# start print it in one line, and every host-specific step branches on it.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  mkdir -p "$TEST_SKILL_DIR/run"
  unset TMUX TMUX_PANE JARVIS_HATCHLING_ID CLAUDE_CODE_REMOTE GROK_BOT_CLAIM_PRINCIPAL AGMSG_TERMINAL_DRIVER
}

teardown() { teardown_test_env; }

identify() { bash "$SCRIPTS/terminal-record.sh" identify "$@"; }
record() { cat "$TEST_SKILL_DIR/run/install-terminal" 2>/dev/null || true; }

@test "host identify: no signal and no record is plain, said as such, and nothing is recorded" {
  run identify --write
  [ "$status" -eq 0 ]
  [ "$output" = "host: plain (no host signal)" ]
  [ -z "$(record)" ]
}

@test "host identify: a live signal is recorded with --write and said" {
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$output" = "host: claude-code-remote (detected, recorded now)" ]
  [ "$(record)" = claude-code-remote ]
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$output" = "host: claude-code-remote (detected, recorded)" ]
}

@test "host identify: without --write nothing is written" {
  GROK_BOT_CLAIM_PRINCIPAL=p run identify
  [ "$output" = "host: grokbot (detected)" ]
  [ -z "$(record)" ]
}

@test "host identify: with no live signal the record decides (grokbot under cron, a Dot)" {
  printf 'grokbot\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run identify --write
  [ "$output" = "host: grokbot (recorded)" ]
  printf 'dots\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run identify --write
  [ "$output" = "host: dots (recorded)" ]
  [ "$(record)" = dots ]
}

@test "host identify: a live signal that differs from the record wins and rewrites it, saying so" {
  printf 'claude-code-remote\n' > "$TEST_SKILL_DIR/run/install-terminal"
  GROK_BOT_CLAIM_PRINCIPAL=p run identify --write
  [ "$output" = "host: grokbot (detected; was recorded as claude-code-remote, record updated)" ]
  [ "$(record)" = grokbot ]
}

@test "host identify: a record named with --terminal is kept against another host's live signal, which is named" {
  bash "$SCRIPTS/terminal-record.sh" set dots
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$output" = "host: dots (named with --terminal, kept), also matched: claude-code-remote" ]
  [ "$(record)" = dots ]
  CLAUDE_CODE_REMOTE=1 run identify
  [ "$output" = "host: dots (named with --terminal, kept), also matched: claude-code-remote" ]
  # a detected write takes the mark away, so a later different live signal rewrites it again
  rm -f "$TEST_SKILL_DIR/run/install-terminal"
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$(record)" = claude-code-remote ]
  [ ! -e "$TEST_SKILL_DIR/run/install-terminal-origin" ]
}

@test "host identify: a dots record written before the origin mark existed is still kept against a live signal" {
  printf 'dots\n' > "$TEST_SKILL_DIR/run/install-terminal"
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$output" = "host: dots (named with --terminal, kept), also matched: claude-code-remote" ]
  [ "$(record)" = dots ]
}

@test "host identify: Muse wins over an inherited CLAUDE_CODE_REMOTE, and the other match is named" {
  JARVIS_HATCHLING_ID=hatch-1 CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$output" = "host: muse (detected, recorded now), also matched: claude-code-remote" ]
  [ "$(record)" = muse ]
}

@test "host identify: a record that cannot be written is said in the line" {
  chmod 500 "$TEST_SKILL_DIR/run"
  CLAUDE_CODE_REMOTE=1 run identify --write
  chmod 700 "$TEST_SKILL_DIR/run"
  [ "$output" = "host: plain (the live signal says claude-code-remote, but run/install-terminal could not be written, so later steps run as plain)" ]
  # With a record already there, the answer is that record, which is what later steps read.
  printf 'grokbot\n' > "$TEST_SKILL_DIR/run/install-terminal"
  chmod 500 "$TEST_SKILL_DIR/run"
  CLAUDE_CODE_REMOTE=1 run identify --write
  chmod 700 "$TEST_SKILL_DIR/run"
  [ "$output" = "host: grokbot (recorded; the live signal says claude-code-remote, but run/install-terminal could not be updated)" ]
  [ "$(record)" = grokbot ]
}

@test "host identify: an unusable record is said and the answer is plain" {
  printf 'no-such-host\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run identify
  [[ "$output" == "host: plain (no host signal; no terminal driver named 'no-such-host'"* ]]
}

@test "host identify: the approval prints the host line once, before the code request" {
  local out
  out="$(sed -n '/^_remote_host_line()/,/^}/p' "$SCRIPTS/remote.sh")"
  grep -Fq 'terminal-record.sh" identify --write' <<<"$out"
  # The three callers that build an approval body print it first: the first approval (connect or pull),
  # reapprove, and the repair that asks for one more approval naming a team.
  [ "$(grep -c '^  _remote_host_line$' "$SCRIPTS/remote.sh")" -eq 3 ]
}

# The cloud CLI calls the body builder directly, without remote.sh: the builder applies the same
# answer to the store it reads, so a store restored from a Duet onto a Muse is built as Muse.
@test "host identify: the body builder reconciles a stale record before the anchor, for direct callers too" {
  printf 'claude-code-remote\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run env JARVIS_HATCHLING_ID=hatch-1 AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" \
    "$SCRIPTS/internal/device-token.mjs" code-body "https://api.example.test" --features "machine-anchor"
  [ "$status" -eq 0 ]
  [ "$(jq -r .platform <<<"$output")" = muse ]
  [ "$(record)" = muse ]
}

@test "host identify: remote.sh identifies the store the body is built from (AGMSG_SYNC_CONNECTION_DIR)" {
  local out
  out="$(sed -n '/^_remote_host_line()/,/^}/p' "$SCRIPTS/remote.sh")"
  grep -Fq 'SKILL_DIR="$CONNECTION_ROOT" bash "$SCRIPT_DIR/terminal-record.sh" identify --write' <<<"$out"
  grep -Fq 'export AGMSG_HOST_RECONCILED="$CONNECTION_ROOT"' <<<"$out"
}
