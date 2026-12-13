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

@test "host identify: Muse wins over an inherited CLAUDE_CODE_REMOTE, and the other match is named" {
  JARVIS_HATCHLING_ID=hatch-1 CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$output" = "host: muse (detected, recorded now), also matched: claude-code-remote" ]
  [ "$(record)" = muse ]
}

@test "host identify: a record that cannot be written is said in the line" {
  chmod 500 "$TEST_SKILL_DIR/run"
  CLAUDE_CODE_REMOTE=1 run identify --write
  chmod 700 "$TEST_SKILL_DIR/run"
  [[ "$output" == "host: claude-code-remote (detected, but run/install-terminal could not be written"* ]]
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
  # Both callers that build a first approval body print it first.
  [ "$(grep -c '^  _remote_host_line$' "$SCRIPTS/remote.sh")" -eq 2 ]
}
