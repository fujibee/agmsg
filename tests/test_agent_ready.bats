#!/usr/bin/env bats

# agmsg_agent_role_ready (lib/agent-ready.sh): the always-on-host readiness
# gate called right before inbox.sh's agent-role client calls (the always-on
# --check, and --wait), not at the top of every run. A PC must never take
# the wait/start path -- that is the property this file exists to pin,
# along with the intent-off / backoff rules.

load test_helper

setup() {
  setup_test_env
  SKILL="$TEST_SKILL_DIR"
  mkdir -p "$SKILL/run" "$SKILL/.install-op"
  sqlite3 "$SKILL/run/install.db" < "$SCRIPTS/daemon/schema.sql"
  sqlite3 "$SKILL/run/install.db" "UPDATE meta SET install_id = 'agent-ready-test', node_path = '$(command -v node)';"
  # shellcheck disable=SC1091
  . "$SKILL/scripts/lib/terminal-registry.sh"
  # shellcheck disable=SC1091
  . "$SKILL/scripts/lib/sqlite-output.sh"
  # shellcheck disable=SC1091
  . "$SKILL/scripts/lib/agent-ready.sh"
  # A stub launcher and a stub heartbeat.mjs so both an attempted start and
  # a liveness check are observable without a real agmsgd.
  cat > "$SKILL/scripts/agmsg" <<'EOF'
#!/usr/bin/env bash
echo "called: $*" >> "${AGMSG_READY_TEST_LOG:?}"
exit 0
EOF
  chmod +x "$SKILL/scripts/agmsg"
  export AGMSG_READY_TEST_LOG="$BATS_TEST_TMPDIR/daemon-start.log"
  : > "$AGMSG_READY_TEST_LOG"
  export AGMSG_HEARTBEAT_ANSWER_FILE="$BATS_TEST_TMPDIR/heartbeat-answer"
  printf 'not_running\n' > "$AGMSG_HEARTBEAT_ANSWER_FILE"
  cat > "$SKILL/scripts/daemon/heartbeat.mjs" <<'EOF'
import { readFileSync } from "node:fs";
console.log(readFileSync(process.env.AGMSG_HEARTBEAT_ANSWER_FILE, "utf8").trim());
EOF
}

teardown() { teardown_test_env; }

@test "no run/install-terminal record: returns 1, never attempts a start" {
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 1 ]
  [ ! -s "$AGMSG_READY_TEST_LOG" ]
}

@test "a PC terminal (host not declared, default 0): returns 1, never attempts a start" {
  printf '%s\n' plain > "$SKILL/run/install-terminal"
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 1 ]
  [ ! -s "$AGMSG_READY_TEST_LOG" ]
}

@test "a host terminal already running (heartbeat.mjs says running): returns 0, never attempts a start" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  printf 'running:socket\n' > "$AGMSG_HEARTBEAT_ANSWER_FILE"
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 0 ]
  [ ! -s "$AGMSG_READY_TEST_LOG" ]
}

@test "a host terminal not running, no install.db at all (never turned on): returns 2, never starts, writes no backoff stamp" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  rm -f "$SKILL/run/install.db"
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 2 ]
  [ ! -s "$AGMSG_READY_TEST_LOG" ]
  [ ! -e "$SKILL/run/agent-ready-backoff" ]
}

# inbox.sh and send.sh run under set -u. With no backoff stamp yet (the first call on a host), the
# stamp read fails and must leave an empty value behind, not an unset one that aborts the caller.
@test "no backoff stamp yet, under set -u: the answer is the answer, not an unbound-variable abort" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  rm -f "$SKILL/run/install.db" "$SKILL/run/agent-ready-backoff"
  run bash -uc '
    . "'"$SKILL"'/scripts/lib/terminal-registry.sh"
    . "'"$SKILL"'/scripts/lib/sqlite-output.sh"
    . "'"$SKILL"'/scripts/lib/agent-ready.sh"
    agmsg_agent_role_ready "'"$SKILL"'"
  '
  [ "$status" -eq 2 ]
  refute grep -q 'unbound variable' <<<"$output"
}

@test "a host terminal not running, intent off: returns 2 (not 1), never starts, writes no backoff stamp" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  sqlite3 "$SKILL/run/install.db" "UPDATE daemon_intent SET desired='off';"
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 2 ]
  [ ! -s "$AGMSG_READY_TEST_LOG" ]
  [ ! -e "$SKILL/run/agent-ready-backoff" ]
}

@test "a host terminal not running, intent read fails (corrupt install.db): returns 1 (not 2, silently), never starts, writes a backoff stamp" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  printf 'not a sqlite file' > "$SKILL/run/install.db"
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 1 ]
  [ ! -s "$AGMSG_READY_TEST_LOG" ]
  [ -s "$SKILL/run/agent-ready-backoff" ]
}

@test "a host terminal not running, intent on, agmsgd never comes up: one start attempt, returns 1, writes a backoff stamp" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  sqlite3 "$SKILL/run/install.db" "UPDATE daemon_intent SET desired='on';"
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$AGMSG_READY_TEST_LOG")" -eq 1 ]
  grep -q "daemon start" "$AGMSG_READY_TEST_LOG"
  [ -s "$SKILL/run/agent-ready-backoff" ]
}

@test "a host terminal not running, intent on, agmsgd comes up after the start: returns 0" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  sqlite3 "$SKILL/run/install.db" "UPDATE daemon_intent SET desired='on';"
  cat > "$SKILL/scripts/agmsg" <<EOF
#!/usr/bin/env bash
echo "called: \$*" >> "$AGMSG_READY_TEST_LOG"
printf 'running:socket\n' > "$AGMSG_HEARTBEAT_ANSWER_FILE"
exit 0
EOF
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$AGMSG_READY_TEST_LOG")" -eq 1 ]
}

@test "backoff window: a second call right after a failed attempt returns 1 at once, no start, no sqlite3 read" {
  printf '%s\n' claude-code-remote > "$SKILL/run/install-terminal"
  sqlite3 "$SKILL/run/install.db" "UPDATE daemon_intent SET desired='on';"
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$AGMSG_READY_TEST_LOG")" -eq 1 ]
  run agmsg_agent_role_ready "$SKILL"
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$AGMSG_READY_TEST_LOG")" -eq 1 ]
}
