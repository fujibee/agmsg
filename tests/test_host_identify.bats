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

isolate_cli_detection() {
  unset CODEX_SANDBOX CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID GEMINI_CLI GEMINI_API_KEY GROK_SESSION_ID
  # The real runner may itself be a detected CLI; make ancestors deterministic.
  printf '\ncompat_get_comm() { echo bash; }\ncompat_get_ppid() { echo 1; }\n' >> "$SCRIPTS/lib/compat.sh"
}

@test "host identify JSON: live host types come from manifests, with no record write" {
  JARVIS_HATCHLING_ID=hatch-1 CLAUDE_CODE_REMOTE=1 run identify --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"muse","agent_type":"muse"}' ]
  [ -z "$(record)" ]
  CLAUDE_CODE_REMOTE=1 run identify --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"claude-code-remote","agent_type":"claude-code"}' ]
  GROK_BOT_CLAIM_PRINCIPAL=p run identify --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"grokbot","agent_type":"grok-build"}' ]
}

@test "host identify JSON: write works in either option order and reconciles stale records" {
  printf 'grokbot\n' > "$TEST_SKILL_DIR/run/install-terminal"
  CLAUDE_CODE_REMOTE=1 run identify --write --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"claude-code-remote","agent_type":"claude-code"}' ]
  [ "$(record)" = claude-code-remote ]
  JARVIS_HATCHLING_ID=hatch-1 run identify --json --write
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"muse","agent_type":"muse"}' ]
  [ "$(record)" = muse ]
}

@test "host identify JSON: a named Dot stays Dot with null type despite CLI and live host signals" {
  bash "$SCRIPTS/terminal-record.sh" set dots
  CODEX_THREAD_ID=thread CLAUDE_CODE_REMOTE=1 run identify --json --write
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"dots","agent_type":null}' ]
  [ "$(record)" = dots ]
}

@test "host identify JSON: recorded hosts retain their manifest type without a live signal" {
  printf 'grokbot\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run identify --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"grokbot","agent_type":"grok-build"}' ]
}

@test "host identify JSON: plain uses actual CLI detection" {
  isolate_cli_detection
  CODEX_THREAD_ID=thread run identify --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"plain","agent_type":"codex"}' ]
  CLAUDE_CODE_SESSION_ID=session run identify --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"plain","agent_type":"claude-code"}' ]
}

@test "host identify JSON: plain without detected CLI reports null instead of the detector default" {
  isolate_cli_detection
  run identify --json --write
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version":1,"host":"plain","agent_type":null}' ]
  [ -z "$(record)" ]
}

@test "host identify JSON: manifest type is data, escaped without shell execution" {
  local value=$'type\\name\t"quotes"\r$(exit 3)'
  printf 'agent_type=%s\n' "$value" >> "$SCRIPTS/drivers/terminals/dots/terminal.conf"
  printf 'dots\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run identify --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .agent_type <<<"$output")" = "$value" ]
}

@test "host identify JSON: unknown options fail before writing a record" {
  CLAUDE_CODE_REMOTE=1 run identify --json --write --unknown
  [ "$status" -eq 2 ]
  [ "$output" = 'terminal-record.sh: unknown identify option: --unknown' ]
  [ -z "$(record)" ]
}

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

# Muse is named by a dir line and a record line in env-markers.conf; a host is record-only only when
# its id has a record line and no dir/env line, whatever the order of the lines. The directory itself
# (/opt/muse/skills) cannot be made in a test; the live signal stands for the live side.
_muse_answers() {   # the five answers of a Muse that has a live signal and a record line
  JARVIS_HATCHLING_ID=hatch-1 run identify --write
  [ "$status" -eq 0 ]
  grep -q "^host: muse (detected, recorded now)" <<<"$output"
  [ "$(record)" = muse ]
  # a detected record, another host live (no Muse signal): the record is corrected to the live one
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$status" -eq 0 ]
  grep -q "^host: claude-code-remote (detected; was recorded as muse, record updated)" <<<"$output"
  [ "$(record)" = claude-code-remote ]
  # a record named with --terminal muse stays, the live host is named as also matched
  bash "$SCRIPTS/terminal-record.sh" set muse
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$status" -eq 0 ]
  grep -q "^host: muse (named with --terminal, kept), also matched: claude-code-remote" <<<"$output"
  [ "$(record)" = muse ]
  # a Dot is still record-only: named, it stays against a live signal
  bash "$SCRIPTS/terminal-record.sh" set dots
  CLAUDE_CODE_REMOTE=1 run identify --write
  [ "$status" -eq 0 ]
  [ "$(record)" = dots ]
}

@test "muse record line: a live Muse is detected, a detected record is corrected, a named one is kept, a Dot stays record-only" {
  grep -qxF "muse record muse" "$SCRIPTS/drivers/env-markers.conf"
  _muse_answers
}

@test "muse record line: the same answers with the two muse lines in the other order" {
  local conf="$SCRIPTS/drivers/env-markers.conf" line
  while IFS= read -r line; do
    case "$line" in
      "muse dir "*) ;;
      "muse record muse") printf 'muse record muse\n%s\n' "muse dir /opt/muse/skills" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$conf" > "$conf.tmp"
  mv "$conf.tmp" "$conf"
  [ "$(grep -n "^muse " "$conf" | head -1 | cut -d: -f2)" = "muse record muse" ]
  _muse_answers
}
