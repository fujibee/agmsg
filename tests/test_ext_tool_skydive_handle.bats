#!/usr/bin/env bats

# scripts/drivers/ext-tools/skydive/{handle,setup}. The UI step (osascript +
# submit.js) is replaced by tests/helpers/fake_skydive.sh; the task record is
# read with the REAL sqlite3 from a fixture database built here. Nothing
# touches a real Skydive.

HANDLE="$BATS_TEST_DIRNAME/../scripts/drivers/ext-tools/skydive/handle"
SETUP="$BATS_TEST_DIRNAME/../scripts/drivers/ext-tools/skydive/setup"

setup() {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) skip "the skydive adapter is macOS only" ;; esac
  T="$BATS_TEST_TMPDIR"
  D="$T/fake"
  HEX="$(printf 'a%.0s' $(seq 1 64))"
  mkdir -p "$D" "$T/cfg" "$T/store/$HEX"
  cp "$BATS_TEST_DIRNAME/helpers/fake_skydive.sh" "$D/osascript"
  DB="$T/store/$HEX/primary.sqlite3"
  sqlite3 "$DB" "PRAGMA user_version=4; CREATE TABLE tasks(id INTEGER PRIMARY KEY, record BLOB);"
  export AGMSG_SKYDIVE_OSASCRIPT="$D/osascript"
  export AGMSG_SKYDIVE_STORE_ROOT="$T/store"
  export AGMSG_SKYDIVE_WAIT_LIMIT="${WAIT_LIMIT:-10}"
  export AGMSG_SKYDIVE_MACOS_VERSION=26.1
  export AGMSG_SKYDIVE_PROCESS_CHAIN="/Applications/Terminal.app/Contents/MacOS/Terminal"
  CONFIG="$T/cfg/skydive-bot.conf"
  printf 'checked=2026-12-29\n' > "$CONFIG"
  LEDGER="$T/cfg/skydive-bot.skydive/ledger"
}

# ask <from> <body> [message_id]
ask() {
  local input
  input="$(jq -cn --arg f "$1" --arg b "$2" --arg m "${3:-m-1}" --arg cp "$CONFIG" \
    '{team: "t", from: $f, to: "skydive-bot", body: $b, message_id: $m, config_path: $cp}')"
  run bash "$HANDLE" <<<"$input"
}

# has <text>: $output contains <text> (a plain command, so it fails the test anywhere).
has() {
  case "$output" in *"$1"*) return 0 ;; esac
  printf 'expected to contain: %s\ngot: %s\n' "$1" "$output" >&2
  return 1
}

submits() { grep -c '^submit.js submit' "$D/calls.log" 2>/dev/null || true; }
ticket() { printf '%s' "$output" | grep -o 'SD[0-9]\{6\}' | head -1; }
tag_of() { grep -o 'agmsg-[0-9a-f]\{16\}' "$D/last_request" | head -1; }

# Make the record of the last submitted task finish with <title>.
finish_with() {
  sqlite3 "$DB" "UPDATE tasks SET record = CAST(json_set(CAST(record AS TEXT), '\$.state', 'done', '\$.title', '$1') AS BLOB);"
}

start_hanging() {   # <body> <message_id>
  local input
  input="$(jq -cn --arg b "$1" --arg m "$2" --arg cp "$CONFIG" \
    '{team: "t", from: "alice", to: "skydive-bot", body: $b, message_id: $m, config_path: $cp}')"
  rm -f "$D/hang.pid"
  bash "$HANDLE" <<<"$input" > "$T/bg.out" 2>&1 &
  BG_PID=$!
  local i
  for i in $(seq 1 50); do
    [ -s "$D/hang.pid" ] && break
    sleep 0.2
  done
  [ -s "$D/hang.pid" ]
}
kill_hanging() {
  kill -9 "$(cat "$D/hang.pid")" 2>/dev/null || true
  kill -9 "$BG_PID" 2>/dev/null || true
  wait "$BG_PID" 2>/dev/null || true
}

@test "skydive handle: a finished task replies with the result, marked as the model's claim" {
  ask alice "add 246 and 137"
  [ "$status" -eq 0 ]
  has "skydive result (SD"
  has "): 383"
  has "model's own claim"
  [ "$(submits)" -eq 1 ]
  grep -q 'add 246 and 137' "$D/last_request"
}

@test "skydive handle: a task the record reports as FAIL is a stated failure" {
  printf 'FAIL app not found AGTAG' > "$D/record_title"
  # the fake writes the title as given; put the real tag in after the submit
  printf 'running' > "$D/record_state"
  WAIT_LIMIT=6
  export AGMSG_SKYDIVE_WAIT_LIMIT=6
  ( sleep 2; finish_with "FAIL app not found $(tag_of)" ) &
  ask alice "do a thing"
  wait
  has "skydive: failed (SD"
  has "app not found"
}

@test "skydive handle: not finished inside the wait: still running, with the ticket ID" {
  printf 'running' > "$D/record_state"
  export AGMSG_SKYDIVE_WAIT_LIMIT=2
  ask alice "slow task"
  [ "$status" -eq 0 ]
  has "still running. Ticket SD"
  has "'result SD"
}

@test "skydive handle: a finished task whose title is not in the expected form is final: unverified" {
  printf 'DONE-but-wrong' > "$D/record_title"
  ask alice "task" unv-1
  has "did not come back in the expected form"
  ask alice "pending"
  [ "$output" = "skydive: no open messages from you." ]
}

@test "skydive handle: each refusal by the UI step is a stated not-submitted and closes the row" {
  local r
  for r in closed twice busy draft accessibility_denied automation_denied no_composer; do
    printf 'refused' > "$D/submit_mode"
    printf '%s' "$r" > "$D/refuse_reason"
    ask alice "task $r" "m-$r"
    has "skydive: not submitted."
  done
  [ "$(submits)" -eq 7 ]
  ask alice "task busy" m-busy
  has "skydive: not submitted."
  [ "$(submits)" -eq 7 ]
}

@test "skydive handle: a refusal after the text may be in the box says so" {
  printf 'refused' > "$D/submit_mode"
  printf 'value_mismatch' > "$D/refuse_reason"
  printf 'true' > "$D/text_left"
  ask alice "task"
  has "may still be in Skydive's input box"
  has "Return was not pressed"
}

@test "skydive handle: an uncertain UI step is followed through the record, never resubmitted" {
  printf 'uncertain' > "$D/submit_mode"
  ask alice "task"
  has "skydive result (SD"
  [ "$(submits)" -eq 1 ]
}

@test "skydive handle: a UI step with garbage output and no record is unknown, once" {
  printf 'garbage' > "$D/submit_mode"
  ask alice "task" garb-1
  has "skydive: unknown (ticket SD"
  has "no record of it"
  ask alice "task" garb-1
  has "skydive: unknown (ticket SD"
  [ "$(submits)" -eq 1 ]
}

@test "skydive handle: a task store that is missing or not schema 4 stops before anything is typed" {
  sqlite3 "$DB" "PRAGMA user_version=5;"
  ask alice "task"
  has "not the version this adapter knows"
  [ ! -e "$D/calls.log" ]
  sqlite3 "$DB" "PRAGMA user_version=4; ALTER TABLE tasks RENAME TO tasks_old;"
  ask alice "task" m-2
  has "not the version this adapter knows"
  AGMSG_SKYDIVE_STORE_ROOT="$T/nowhere" ask alice "task" m-3
  has "task store was not found"
  [ ! -e "$D/calls.log" ]
}

@test "skydive handle: a task that is not one clean line, or too long, is refused before anything runs" {
  ask alice $'line one\nline two'
  has "must be one line"
  ask alice ""
  has "task is empty"
  ask alice "$(printf 'x%.0s' $(seq 1 801))"
  has "at most 800 characters"
  [ ! -e "$D/calls.log" ]
}

@test "skydive handle: 'result ID' fetches a later answer with one store read and no UI step" {
  printf 'running' > "$D/record_state"
  export AGMSG_SKYDIVE_WAIT_LIMIT=2
  ask alice "slow task"
  local id
  id="$(ticket)"
  finish_with "DONE 42 $(tag_of)"
  ask alice "result $id"
  has "skydive result ($id): 42"
  [ "$(submits)" -eq 1 ]
  ask alice "result SD999999"
  has "unknown ticket SD999999"
}

@test "skydive handle: the same message delivered twice is submitted once" {
  ask alice "add 246 and 137" same-id
  has "skydive result (SD"
  ask alice "add 246 and 137" same-id
  has "skydive result (SD"
  [ "$(submits)" -eq 1 ]
}

@test "skydive handle: one task at a time: a live lock is an immediate busy reply" {
  mkdir -p "$T/cfg/skydive-bot.skydive/lock"
  sleep 30 &
  local holder=$!
  printf '%s\n' "$holder" > "$T/cfg/skydive-bot.skydive/lock/pid"
  ask alice "task"
  kill "$holder" 2>/dev/null || true
  has "busy. Another task is being handled"
  [ ! -e "$D/calls.log" ]
}

@test "skydive handle: a lock left by a dead run does not block, and a lock with no pid is busy unless old" {
  mkdir -p "$T/cfg/skydive-bot.skydive/lock"
  printf '999999\n' > "$T/cfg/skydive-bot.skydive/lock/pid"
  ask alice "task" m-dead
  has "skydive result (SD"
  mkdir -p "$T/cfg/skydive-bot.skydive/lock"
  ask alice "task" m-nopid
  has "busy. Another task is being handled"
  touch -t 202001010000 "$T/cfg/skydive-bot.skydive/lock"
  ask alice "task" m-old
  has "skydive result (SD"
}

@test "skydive handle: killed during the UI step after the record exists: the next reply lists it, and result fetches it" {
  printf 'crash_after_record' > "$D/submit_mode"
  printf 'running' > "$D/record_state"
  start_hanging "first task" kill1
  kill_hanging
  printf 'submitted' > "$D/submit_mode"
  printf 'done' > "$D/record_state"
  ask alice "second task" msg-2
  has "skydive result (SD"
  has "earlier message kill1: still open, ticket SD"
  [ "$(submits)" -eq 2 ]
  local id
  id="$(printf '%s' "$output" | grep -o 'earlier message kill1: still open, ticket SD[0-9]*' | grep -o 'SD[0-9]*')"
  sqlite3 "$DB" "UPDATE tasks SET record = CAST(json_set(CAST(record AS TEXT), '\$.state', 'done', '\$.title', 'DONE first-answer ' || substr(json_extract(CAST(record AS TEXT), '\$.request'), -32, 0) || '$(grep -o 'agmsg-[0-9a-f]\{16\}' "$LEDGER/kill1" | head -1)') AS BLOB) WHERE id = 1;"
  ask alice "result $id"
  has "skydive result ($id): first-answer"
  ask alice "pending"
  [ "$output" = "skydive: no open messages from you." ]
}

@test "skydive handle: killed before any record exists: stated unknown once on the next reply, never resubmitted" {
  printf 'crash_before_record' > "$D/submit_mode"
  start_hanging "first task" none1
  kill_hanging
  printf 'submitted' > "$D/submit_mode"
  ask alice "second task" msg-2
  has "earlier message none1: no record in Skydive, unknown"
  ask alice "second task again" msg-3
  [ "${output#*none1}" = "$output" ]
  [ "$(submits)" -eq 3 ]
}

@test "skydive handle: pending lists only the asking sender's own open messages" {
  printf 'running' > "$D/record_state"
  export AGMSG_SKYDIVE_WAIT_LIMIT=2
  ask alice "slow task" own-1
  ask alice "pending"
  has "earlier message own-1: still open, ticket SD"
  ask bob "pending"
  [ "$output" = "skydive: no open messages from you." ]
}

@test "skydive handle: closed rows older than 30 days are pruned; an open row older than 7 days is closed as unknown, once" {
  mkdir -p "$LEDGER"
  printf 'state=submitted\nid=SD111111\nfrom=alice\nanswered=1\ntask=old\n' > "$LEDGER/old-closed"
  printf 'state=submitted\nid=SD222222\nfrom=alice\nanswered=0\ntask=old\n' > "$LEDGER/stuck"
  touch -t 202001010000 "$LEDGER/old-closed" "$LEDGER/stuck"
  ask alice "a task" fresh-1
  [ ! -e "$LEDGER/old-closed" ]
  has "earlier message stuck: open for more than 7 days, closed as unknown (ticket SD222222)"
  ask alice "a task" fresh-2
  [ "${output#*stuck}" = "$output" ]
}

# ---- the reader, against the real sqlite3 -----------------------------------

@test "skydive reader: two records matching our request make the answer unknown, not a guess" {
  printf 'running' > "$D/record_state"
  export AGMSG_SKYDIVE_WAIT_LIMIT=2
  ask alice "task" dup-1
  local req
  req="$(cat "$D/last_request")"
  req="${req%$'\n'}"
  sqlite3 "$DB" "INSERT INTO tasks(id, record) SELECT max(id)+1, record FROM tasks;"
  ask alice "result $(ticket)"
  has "could not be matched for certain"
}

@test "skydive reader: a record with the right tag but another request, or a source that is not typed, is not accepted" {
  printf 'running' > "$D/record_state"
  export AGMSG_SKYDIVE_WAIT_LIMIT=2
  ask alice "task" src-1
  local id
  id="$(ticket)"
  sqlite3 "$DB" "UPDATE tasks SET record = CAST(json_set(CAST(record AS TEXT), '\$.source', 'scheduled') AS BLOB);"
  ask alice "result $id"
  has "could not be matched for certain"
  ask alice "task two" req-1
  sqlite3 "$DB" "UPDATE tasks SET record = CAST(json_set(CAST(record AS TEXT), '\$.request', 'something else') AS BLOB) WHERE id = 2;"
  ask alice "result $(ticket)"
  has "still running (no record of it is visible"
}

@test "skydive reader: a record seen once is bound; a different submission id later is unknown" {
  printf 'running' > "$D/record_state"
  export AGMSG_SKYDIVE_WAIT_LIMIT=2
  ask alice "task" bind-1
  local id
  id="$(ticket)"
  sqlite3 "$DB" "UPDATE tasks SET record = CAST(json_set(CAST(record AS TEXT), '\$.submission_id', 'another') AS BLOB);"
  ask alice "result $id"
  has "changed after it was first seen"
}

@test "skydive reader: a record that appears while waiting is picked up" {
  printf 'running' > "$D/record_state"
  export AGMSG_SKYDIVE_WAIT_LIMIT=8
  ( sleep 2; finish_with "DONE late $(tag_of)" ) &
  ask alice "task" late-1
  wait
  has "skydive result (SD"
  has "): late"
}

# ---- setup ------------------------------------------------------------------

@test "skydive setup: status reports what is missing; save refuses until both checks pass" {
  local c="$T/new/skydive-x.conf"
  run bash "$SETUP" status "$c"
  [ "$(jq -r '.missing[0]' <<<"$output")" = "checked" ]
  printf '%s\n' '{"mode":"probe","processes":1,"ui":{"reason":"accessibility_denied","detail":"-25211"}}' > "$D/probe_out"
  run bash "$SETUP" save "$c"
  [ "$status" -ne 0 ]
  [ ! -e "$c" ]
  rm "$D/probe_out"
  run bash "$SETUP" save "$c"
  [ "$status" -eq 0 ]
  grep -q '^checked=' "$c"
  [ "$(stat -c %a "$c" 2>/dev/null || stat -f %Lp "$c")" = "600" ]
  run bash "$SETUP" status "$c"
  [ "$(jq -c '.missing' <<<"$output")" = "[]" ]
}

@test "skydive setup: check app names each thing that is wrong" {
  run bash "$SETUP" check app
  [ "$status" -eq 0 ]
  [ "$(jq -r .ok <<<"$output")" = "true" ]
  AGMSG_SKYDIVE_MACOS_VERSION=15.4 run bash "$SETUP" check app
  [ "$status" -ne 0 ]
  has "needs macOS 26"
  printf '%s\n' '{"installed":true,"processes":2,"pid":null}' > "$D/app_out"
  run bash "$SETUP" check app
  has "exactly once"
  printf '%s\n' '{"installed":false,"processes":0,"pid":null}' > "$D/app_out"
  run bash "$SETUP" check app
  has "not installed"
  rm "$D/app_out"
  sqlite3 "$DB" "PRAGMA user_version=3;"
  run bash "$SETUP" check app
  has "not the version this adapter knows"
}

@test "skydive setup: check accessibility names the host app and the reason when denied" {
  run bash "$SETUP" check accessibility
  [ "$status" -eq 0 ]
  [ "$(jq -r .ok <<<"$output")" = "true" ]
  [ "$(jq 'has("host_app")' <<<"$output")" = "true" ]
  printf '%s\n' '{"mode":"probe","processes":1,"ui":{"reason":"automation_denied","detail":"-1743"}}' > "$D/probe_out"
  run bash "$SETUP" check accessibility
  [ "$status" -ne 0 ]
  [ "$(jq -r .reason <<<"$output")" = "automation_denied" ]
}

@test "skydive setup: test runs one real task through the same path and shows the answer" {
  run bash "$SETUP" test "$CONFIG"
  [ "$status" -eq 0 ]
  [ "$(jq -r .ok <<<"$output")" = "true" ]
  [ "$(jq -r .reply <<<"$output" | head -1 | cut -c1-15)" = "skydive result " ]
  grep -q 'Reply with exactly the word ready' "$D/last_request"
}

@test "skydive setup: check accessibility says plainly that a session under ssh cannot hold the permission" {
  AGMSG_SKYDIVE_PROCESS_CHAIN=$'/usr/local/bin/herdr\n/usr/sbin/sshd-session\n/sbin/launchd' run bash "$SETUP" check accessibility
  [ "$status" -ne 0 ]
  [ "$(jq -r .reason <<<"$output")" = "ssh_session" ]
  has "cannot be driven from this session"
  AGMSG_SKYDIVE_PROCESS_CHAIN=$'/usr/local/bin/herdr\n/sbin/launchd' run bash "$SETUP" check accessibility
  [ "$(jq -r .reason <<<"$output")" = "no_host_app" ]
  [ "$(jq -r .ok <<<"$output")" = "false" ]
  run bash "$SETUP" save "$T/new/skydive-y.conf"
  [ "$status" -eq 0 ]
}

@test "skydive handle: Return posted but not taken is never a plain not-submitted: may not have been submitted, not resubmitted" {
  printf 'refused' > "$D/submit_mode"
  printf 'return_not_taken' > "$D/refuse_reason"
  printf 'true' > "$D/text_left"
  ask alice "task" rnt-1
  has "may not have been submitted (ticket SD"
  has "may be left in the input box"
  [ "${output#*skydive: not submitted}" = "$output" ]
  ask alice "task" rnt-1
  has "skydive: unknown (ticket SD"
  [ "$(submits)" -eq 1 ]
}
