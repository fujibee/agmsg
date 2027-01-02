#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  # Pin bare instance-id keying (#93): no test here is about agent-pid
  # resolution, and with no agent ancestor (CI) the ps walk to pid 1 finds
  # nothing anyway, at about 30 ps calls per join.sh. Deterministic under an
  # agent process too.
  export AGMSG_AGENT_PID=""
  # Create a team and two agents
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b
}

teardown() {
  teardown_test_env
}

# --- send.sh ---

@test "send: delivers a message" {
  run bash "$SCRIPTS/send.sh" testteam alice bob "hello"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Sent to bob" ]]
}

@test "send: fails without required args" {
  run bash "$SCRIPTS/send.sh"
  [ "$status" -ne 0 ]
}

# --- send.sh: roster validation (#355) ---

@test "send: rejects an unregistered from agent and does not insert" {
  run bash "$SCRIPTS/send.sh" testteam dummy bob "hi"
  [ "$status" -ne 0 ]
  [[ "$output" =~ "from agent 'dummy' is not registered" ]]
  local n
  n=$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages;")
  [ "$n" -eq 0 ]
}

@test "send: rejects an unregistered to agent and does not insert" {
  run bash "$SCRIPTS/send.sh" testteam alice dummy "hi"
  [ "$status" -ne 0 ]
  [[ "$output" =~ "to agent 'dummy' is not registered" ]]
  local n
  n=$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages;")
  [ "$n" -eq 0 ]
}

@test "send: rejection lists the currently registered roster" {
  run bash "$SCRIPTS/send.sh" testteam alice dummy "hi"
  [ "$status" -ne 0 ]
  [[ "$output" =~ "registered: alice, bob" ]]
}

@test "send: --force bypasses the roster check even with no team config at all" {
  run bash "$SCRIPTS/send.sh" brandnewteam ghost nobody "hi" --force
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Sent to nobody" ]]
  local n
  n=$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM events WHERE type='message_sent' AND team='brandnewteam';")
  [ "$n" -eq 1 ]
}

# --- send.sh: --body-file / flag-shaped body (#1101) ---

@test "send: --body-file delivers a body that begins with a hyphen, intact (#1101)" {
  # The exact trap #1101 filed: a caller reaches for poke's flag on send, and the
  # body here IS a flag string. It must arrive as content, not be consumed. Through
  # the supported route (--body-file) the recipient receives it whole.
  printf -- '--body-file is the literal message here' > "$TEST_SKILL_DIR/body.txt"
  run bash "$SCRIPTS/send.sh" testteam alice bob --body-file "$TEST_SKILL_DIR/body.txt"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"--body-file is the literal message here"* ]]
}

@test "send: a bare --body-file with no path is refused, not sent (#1101)" {
  run bash "$SCRIPTS/send.sh" testteam alice bob --body-file
  [ "$status" -ne 0 ]
  grep -qF -- "takes exactly one path" <<<"$output"
  # Nothing was delivered: the refusal happens at parse, before any write.
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [[ "$output" == *"No new messages"* ]]
}

@test "send: a flag-shaped message is refused rather than sent as content (#1101)" {
  # Before the fix, send took a leading-flag string as the body and exited zero, so a
  # mistyped flag landed silently as a one-word message. It must be refused, and the
  # recipient must receive nothing (not the string "--nope").
  run bash "$SCRIPTS/send.sh" testteam alice bob --nope
  [ "$status" -ne 0 ]
  grep -qF -- "unrecognized option" <<<"$output"
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [[ "$output" == *"No new messages"* ]]
}

@test "send: --body-file rides alongside a trailing --force (#1101)" {
  printf 'delivered from a file' > "$TEST_SKILL_DIR/b2.txt"
  run bash "$SCRIPTS/send.sh" brandnewteam ghost nobody --body-file "$TEST_SKILL_DIR/b2.txt" --force
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Sent to nobody" ]]
}

@test "send: --body - reads the message from stdin (#1101)" {
  run bash -c "printf 'from stdin, intact' | bash '$SCRIPTS/send.sh' testteam alice bob --body -"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [[ "$output" == *"from stdin, intact"* ]]
}

# --- send.sh: team-name validation (#414) ---

@test "send: rejects a team name with path traversal (../) and never consults a config outside teams/" {
  local escape_dir
  escape_dir="$(dirname "$TEST_SKILL_DIR")/escape-send"
  mkdir -p "$escape_dir"
  echo '{"agents":{"alice":{},"bob":{}}}' >"$escape_dir/config.json"
  run bash "$SCRIPTS/send.sh" "../../escape-send" alice bob "hi"
  [ "$status" -eq 1 ]
  [[ "$output" =~ "path traversal" ]]
  local n
  n=$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages;")
  [ "$n" -eq 0 ]
  rm -rf "$escape_dir"
}

@test "send: rejects '..' and '.' as team names" {
  run bash "$SCRIPTS/send.sh" ".." alice bob "hi"
  [ "$status" -eq 1 ]
  [[ "$output" =~ "not allowed" ]]
  run bash "$SCRIPTS/send.sh" "." alice bob "hi"
  [ "$status" -eq 1 ]
}

@test "send: rejects a team name starting with '-'" {
  run bash "$SCRIPTS/send.sh" "-rf" alice bob "hi"
  [ "$status" -eq 1 ]
  [[ "$output" =~ "must not start with" ]]
}

@test "send: rejects an invalid team name even when --force is supplied" {
  run bash "$SCRIPTS/send.sh" "../../escape-force" alice bob "hi" --force
  [ "$status" -eq 1 ]
  [[ "$output" =~ "path traversal" ]]
  local n
  n=$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages;")
  [ "$n" -eq 0 ]
}

@test "send: still accepts a UTF-8 (Japanese) team name" {
  bash "$SCRIPTS/join.sh" "テストチーム" alice claude-code /tmp/project-jp
  bash "$SCRIPTS/join.sh" "テストチーム" bob claude-code /tmp/project-jp2
  run bash "$SCRIPTS/send.sh" "テストチーム" alice bob "hello"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Sent to bob" ]]
}

# --- inbox.sh ---

@test "inbox: shows no messages when empty" {
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  [[ "$output" =~ "No new messages" ]]
}

@test "inbox: shows received message" {
  bash "$SCRIPTS/send.sh" testteam alice bob "hello bob"
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  [[ "$output" =~ "hello bob" ]]
  [[ "$output" =~ "alice" ]]
}

@test "inbox: marks messages as read" {
  bash "$SCRIPTS/send.sh" testteam alice bob "read me"
  bash "$SCRIPTS/inbox.sh" testteam bob >/dev/null
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  [[ "$output" =~ "No new messages" ]]
}

@test "inbox: --quiet suppresses output when no messages" {
  run bash "$SCRIPTS/inbox.sh" testteam alice --quiet
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "inbox: --quiet shows output when messages exist" {
  bash "$SCRIPTS/send.sh" testteam bob alice "ping"
  run bash "$SCRIPTS/inbox.sh" testteam alice --quiet
  [ "$status" -eq 0 ]
  [[ "$output" =~ "ping" ]]
}

@test "inbox: handles multiline message body" {
  bash "$SCRIPTS/send.sh" testteam alice bob "line1
line2
line3"
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  grep -qF "1 new message" <<<"$output"
  grep -qF "alice" <<<"$output"
  # Line breaks are shown as line breaks, indented under the header (#1780).
  grep -q "^  \[.*\] alice: line1$" <<<"$output"
  grep -qx "      line2" <<<"$output"
  grep -qx "      line3" <<<"$output"
  refute grep -qF 'line1\nline2' <<<"$output"
  # Still one message, marked read as one.
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [[ "$output" =~ "No new messages" ]]
}

@test "inbox: a crafted agent arg cannot inject SQL to delete other messages (#87)" {
  bash "$SCRIPTS/send.sh" testteam alice bob "keepme"
  run bash "$SCRIPTS/inbox.sh" testteam "bob' AND read_at IS NULL; DELETE FROM messages; --"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [[ "$output" =~ "keepme" ]]
}

@test "inbox: an agent name containing a quote still receives its own messages (#87)" {
  bash "$SCRIPTS/join.sh" testteam "o'brien" claude-code /tmp/project-c
  bash "$SCRIPTS/send.sh" testteam alice "o'brien" "for quote"
  run bash "$SCRIPTS/inbox.sh" testteam "o'brien"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "for quote" ]]
}

@test "check-inbox: a team name containing a quote still delivers without a SQL error (#87)" {
  local project; project="$(mktemp -d)"
  bash "$SCRIPTS/join.sh" "te'am" alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" "te'am" carol claude-code "$project"
  bash "$SCRIPTS/send.sh" "te'am" alice carol "quoted team delivery"
  run bash -c "echo '{}' | bash '$SCRIPTS/check-inbox.sh' claude-code '$project'"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "quoted team delivery" ]]
}

@test "history: handles multiline message body" {
  bash "$SCRIPTS/send.sh" testteam alice bob "multi
line"
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  grep -qF "alice" <<<"$output"
  grep -qF "bob" <<<"$output"
  grep -q "alice → bob: multi$" <<<"$output"
  grep -qx "      line" <<<"$output"
  refute grep -qF 'multi\nline' <<<"$output"
}

# --- history.sh ---

@test "history: shows message history" {
  bash "$SCRIPTS/send.sh" testteam alice bob "msg1"
  bash "$SCRIPTS/send.sh" testteam bob alice "msg2"
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  [[ "$output" =~ "msg1" ]]
  [[ "$output" =~ "msg2" ]]
}

@test "history: uses batch mode for redirected sqlite input on Windows" {
  bash "$SCRIPTS/send.sh" testteam alice bob "batch-required"

  # Reproduce the Windows sqlite3.exe behavior: redirected stdin without
  # -batch exits successfully without evaluating the SQL. Other invocations
  # are delegated to the real sqlite3 binary.
  local real_stub="$BATS_TEST_TMPDIR/sqlite3"
  local real_sqlite; real_sqlite="$(command -v sqlite3)"
  cat >"$real_stub" <<EOF
#!/usr/bin/env bash
has_batch=0
has_sql_arg=0
for arg in "\$@"; do
  [ "\$arg" = -batch ] && has_batch=1
  case "\$arg" in *SELECT*|*PRAGMA*|*INSERT*|*CREATE*) has_sql_arg=1 ;; esac
done
if [ "\$has_batch" -eq 0 ] && [ "\$has_sql_arg" -eq 0 ] && [ ! -t 0 ]; then
  exit 0
fi
exec "$real_sqlite" "\$@"
EOF
  chmod +x "$real_stub"
  PATH="$BATS_TEST_TMPDIR:$PATH"

  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  # The body comes from the ROWS query's own -batch (first site); the ●
  # (unread) marker comes from the SEPARATE ids=$(...) query a few lines
  # below in history.sh (second site) -- dropping -batch from THAT query
  # alone still lets ROWS through untouched, so body-only used to stay
  # green while every message silently read back as ○ (review finding:
  # the first version of this test covered only the first site).
  [[ "$output" == *"● "*"batch-required"* ]]
}

@test "history: a failed read-state lookup shows unknown, not the hollow read circle" {
  bash "$SCRIPTS/send.sh" testteam alice bob "to bob" >/dev/null
  bash "$SCRIPTS/send.sh" testteam bob alice "to alice" >/dev/null
  # bob's lookup works (unread, filled circle); alice's fails (unknown, never read-looking)
  AGMSG_TEST_UNREAD_LOOKUP_FAIL=alice run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  grep -qE "● .*to bob" <<<"$output"
  grep -qE "\? .*to alice" <<<"$output"
  refute grep -qE "○ .*to alice" <<<"$output"
  grep -qF "the read state could not be looked up" <<<"$output"
}

@test "history: a working lookup shows the usual markers and no unknown line" {
  bash "$SCRIPTS/send.sh" testteam alice bob "to bob" >/dev/null
  bash "$SCRIPTS/inbox.sh" testteam bob >/dev/null
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  grep -qE "○ .*to bob" <<<"$output"
  refute grep -qF "could not be looked up" <<<"$output"
}

@test "history: filters by agent" {
  bash "$SCRIPTS/send.sh" testteam alice bob "for bob"
  bash "$SCRIPTS/send.sh" testteam bob alice "for alice"
  run bash "$SCRIPTS/history.sh" testteam alice
  [ "$status" -eq 0 ]
  [[ "$output" =~ "for" ]]
}

@test "history: respects limit" {
  bash "$SCRIPTS/send.sh" testteam alice bob "msg1"
  bash "$SCRIPTS/send.sh" testteam alice bob "msg2"
  bash "$SCRIPTS/send.sh" testteam alice bob "msg3"
  # limit=1 should return exactly 1 line with arrow
  run bash "$SCRIPTS/history.sh" testteam "" 1
  [ "$status" -eq 0 ]
  local count=$(echo "$output" | grep -c "→")
  [ "$count" -eq 1 ]
}

@test "history: shows no history message when empty" {
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  [[ "$output" =~ "No message history" ]]
}

@test "history: a non-numeric limit falls back to the default instead of injecting SQL (#87)" {
  bash "$SCRIPTS/send.sh" testteam alice bob "msg1"
  bash "$SCRIPTS/send.sh" testteam alice bob "msg2"
  run bash "$SCRIPTS/history.sh" testteam bob "1; DELETE FROM messages; --"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/history.sh" testteam
  [[ "$output" =~ "msg1" ]]
  [[ "$output" =~ "msg2" ]]
}

@test "history: a team/agent name containing a quote does not break the query (#87)" {
  bash "$SCRIPTS/join.sh" testteam "o'brien" claude-code /tmp/project-c
  bash "$SCRIPTS/send.sh" testteam alice "o'brien" "for quote"
  run bash "$SCRIPTS/history.sh" testteam "o'brien"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "for quote" ]]
}

@test "history ends with one legend line for the read circles" {
  bash "$SCRIPTS/join.sh" legendteam alice claude-code /tmp/legend-a
  bash "$SCRIPTS/join.sh" legendteam bob claude-code /tmp/legend-a
  bash "$SCRIPTS/send.sh" legendteam alice bob "hello" >/dev/null
  run bash "$SCRIPTS/history.sh" legendteam
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "● = not yet read by its recipient, ○ = read"
  run bash -c "bash '$SCRIPTS/history.sh' legendteam 2>/dev/null"
  refute bash -c 'printf "%s\n" "$1" | grep -qF "= read"' _ "$output"
}
