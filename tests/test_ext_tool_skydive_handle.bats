#!/usr/bin/env bats

# scripts/drivers/ext-tools/skydive/{handle,setup}, against a fake CLI
# (tests/helpers/fake_skydive.sh). Nothing here touches a real Skydive.

HANDLE="$BATS_TEST_DIRNAME/../scripts/drivers/ext-tools/skydive/handle"
SETUP="$BATS_TEST_DIRNAME/../scripts/drivers/ext-tools/skydive/setup"

setup() {
  D="$BATS_TEST_TMPDIR/fake"
  mkdir -p "$D" "$BATS_TEST_TMPDIR/cfg"
  cp "$BATS_TEST_DIRNAME/helpers/fake_skydive.sh" "$D/skydive"
  CONFIG="$BATS_TEST_TMPDIR/cfg/skydive-bot.conf"
  {
    printf 'allowed_senders=alice bob\n'
    printf 'skydive_bin=%s\n' "$D/skydive"
    printf 'ticket_dir=%s\n' "$D/tickets"
    printf 'wait_limit=%s\n' "${WAIT_LIMIT:-20}"
  } > "$CONFIG"
  LEDGER="$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive/ledger"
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

count() { grep -c "^$1" "$D/calls.log" 2>/dev/null || true; }

# Start handle in the background for message $2 and wait until the fake has
# recorded the pid of its hanging process.
start_hanging() {
  local input
  input="$(jq -cn --arg b "$1" --arg m "$2" --arg cp "$CONFIG" \
    '{team: "t", from: "alice", to: "skydive-bot", body: $b, message_id: $m, config_path: $cp}')"
  rm -f "$D/hang.pid"
  bash "$HANDLE" <<<"$input" > "$BATS_TEST_TMPDIR/bg.out" 2>&1 &
  BG_PID=$!
  local i
  for i in $(seq 1 50); do
    [ -s "$D/hang.pid" ] && break
    sleep 0.2
  done
  [ -s "$D/hang.pid" ]
}

# Kill the background handle and the CLI process it was waiting on, by PID.
kill_hanging() {
  kill -9 "$(cat "$D/hang.pid")" 2>/dev/null || true
  kill -9 "$BG_PID" 2>/dev/null || true
  wait "$BG_PID" 2>/dev/null || true
}

@test "skydive handle: a finished task replies with the result, marked as the model's claim" {
  ask alice "add 246 and 137"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "skydive result (ZK100001): 383" ]
  has "model's own claim"
  [ "$(count status)" -eq 1 ]
  [ "$(count send)" -eq 1 ]
  [ "$(count wait)" -eq 1 ]
}

@test "skydive handle: a task the CLI reports failed is a stated failure" {
  printf '%s\n' '{"id":"ZK100001","state":"failed","text":"app not found","request_matched":true}' > "$D/wait_out"
  printf '2' > "$D/wait_rc"
  ask alice "do a thing"
  [ "$status" -eq 0 ]
  [ "$output" = "skydive: failed (ZK100001): app not found" ]
}

@test "skydive handle: not finished inside the wait: still running, with the ticket ID" {
  printf '%s\n' '{"id":"ZK100001","state":"timeout","warning":"x"}' > "$D/wait_out"
  printf '2' > "$D/wait_rc"
  ask alice "slow task"
  [ "$status" -eq 0 ]
  has "still running. Ticket ZK100001"
  has "result ZK100001"
}

@test "skydive handle: paused and unconfirmed need a person and are never retried" {
  local st
  for st in paused unconfirmed; do
    rm -rf "$D/calls.log" "$D/tickets" "$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive"
    printf '{"id":"ZK100001","state":"%s"}\n' "$st" > "$D/wait_out"
    printf '2' > "$D/wait_rc"
    ask alice "task $st" "m-$st"
    [ "$status" -eq 0 ]
    has "needs a person (state: $st)"
    has "Ticket ZK100001"
    [ "$(count send)" -eq 1 ]
  done
}

@test "skydive handle: Skydive closed, busy, or with a draft: an immediate reply, nothing sent, no ledger row" {
  printf '%s\n' '{"state":"closed","accessibility":true,"ready":false,"composer":false,"result_store":true}' > "$D/status_out"
  ask alice "x" m-closed
  has "not ready. Skydive is closed"
  printf '%s\n' '{"state":"working","ready":false,"draft":false,"result_store":true}' > "$D/status_out"
  ask alice "x" m-busy
  has "busy. Skydive is working"
  printf '%s\n' '{"state":"idle","ready":false,"draft":true,"result_store":true}' > "$D/status_out"
  ask alice "x" m-draft
  has "A draft is sitting"
  [ "$(count send)" -eq 0 ]
  [ ! -e "$LEDGER/m-closed" ]
  [ ! -e "$LEDGER/m-busy" ]
}

@test "skydive handle: output that is not JSON is returned as marked text" {
  printf 'Segmentation fault garbage\n' > "$D/wait_out"
  printf '2' > "$D/wait_rc"
  ask alice "task"
  has "output was not JSON; shown as text"
  has "Segmentation fault garbage"
}

@test "skydive handle: a sender who is not allowed gets a refusal and Skydive is not touched" {
  ask mallory "do it"
  [ "$status" -eq 0 ]
  has "refused. 'mallory' is not an allowed sender"
  [ ! -e "$D/calls.log" ]
}

@test "skydive handle: a task that is not one clean line is refused before anything runs" {
  ask alice $'line one\nline two'
  has "must be one line"
  ask alice "--help"
  has "cannot start with --"
  ask alice ""
  has "task is empty"
  [ ! -e "$D/calls.log" ]
}

@test "skydive handle: 'result ID' fetches a later answer with one CLI call and no ledger" {
  ask alice "result ZK100001"
  [ "${lines[0]}" = "skydive result (ZK100001): 383" ]
  [ "$(cat "$D/calls.log")" = "result ZK100001" ]
}

@test "skydive handle: the same message delivered twice is submitted once" {
  ask alice "add 246 and 137" same-id
  ask alice "add 246 and 137" same-id
  [ "${lines[0]}" = "skydive result (ZK100001): 383" ]
  [ "$(count send)" -eq 1 ]
  [ "$(count status)" -eq 1 ]
}

@test "skydive handle: the CLI refusing before it types is a stated not-submitted, and a repeat does not resubmit" {
  printf '%s\n' '{"error":"already a draft"}' > "$D/send_out"
  printf '1' > "$D/send_rc"
  ask alice "task" refused-id
  has "not submitted. The CLI refused: already a draft"
  has "may still be in Skydive's input box"
  ask alice "task" refused-id
  [ "$output" = "skydive: not submitted. already a draft" ]
  [ "$(count send)" -eq 1 ]
}

@test "skydive handle: one task at a time: a live lock is an immediate busy reply" {
  mkdir -p "$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive/lock"
  sleep 30 &
  local holder=$!
  printf '%s\n' "$holder" > "$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive/lock/pid"
  ask alice "task"
  kill "$holder" 2>/dev/null || true
  has "busy. Another task is being handled"
  [ ! -e "$D/calls.log" ]
}

@test "skydive handle: a lock left by a dead run does not block" {
  mkdir -p "$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive/lock"
  printf '999999\n' > "$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive/lock/pid"
  ask alice "task"
  [ "${lines[0]}" = "skydive result (ZK100001): 383" ]
}

@test "skydive handle: reply url passes --url" {
  ask alice '{"task":"find the page","reply":"url"}'
  [ "$(grep -c '^send --url find the page$' "$D/calls.log")" -eq 1 ]
}

@test "skydive handle: killed mid-wait, the same message again does not submit again" {
  printf 'hang' > "$D/wait_mode"
  start_hanging "task" kill-wait
  kill_hanging
  printf 'ok' > "$D/wait_mode"
  ask alice "task" kill-wait
  [ "${lines[0]}" = "skydive result (ZK100001): 383" ]
  [ "$(count send)" -eq 1 ]
  [ "$(count wait)" -eq 2 ]
}

@test "skydive handle: crash after the CLI made its ticket but before the ID reached us: the ticket is matched, no second submit" {
  printf 'crash_after_ticket' > "$D/send_mode"
  start_hanging "task" crash-ticket
  kill_hanging
  [ -z "$(grep '^ticket=.' "$LEDGER/crash-ticket" || true)" ]
  printf 'ok' > "$D/send_mode"
  ask alice "task" crash-ticket
  [ "${lines[0]}" = "skydive result (ZK100001): 383" ]
  [ "$(count send)" -eq 1 ]
  grep -q '^ticket=ZK100001$' "$LEDGER/crash-ticket"
}

@test "skydive handle: crash with no ticket anywhere: unknown, never resubmitted, also on a third delivery" {
  printf 'crash_no_ticket' > "$D/send_mode"
  start_hanging "task" crash-none
  kill_hanging
  printf 'ok' > "$D/send_mode"
  ask alice "task" crash-none
  has "unknown."
  ask alice "task" crash-none
  has "unknown."
  [ "$(count send)" -eq 1 ]
}

@test "skydive handle: a ticket made for a different task is not taken as this message's" {
  printf 'crash_no_ticket' > "$D/send_mode"
  start_hanging "task one" crash-other
  kill_hanging
  # Another caller's ticket appears after the row, for different text.
  mkdir -p "$D/tickets"
  printf '{"id":"ZK100001","profile":"p","before":0,"requestHash":"AAAA","tag":"0123456789abcdef","url":false}\n' > "$D/tickets/ZK100001.json"
  ask alice "task one" crash-other
  has "unknown."
  [ "$(count send)" -eq 1 ]
}

@test "skydive handle: the adapter's own wait limit ends a hung CLI with still running and the ticket ID" {
  WAIT_LIMIT=2
  setup
  printf 'hang' > "$D/wait_mode"
  ask alice "task"
  [ "$status" -eq 0 ]
  has "still running. Ticket ZK100001"
  kill -9 "$(cat "$D/hang.pid")" 2>/dev/null || true
}

@test "skydive setup: check cli reports a missing, wrong-version and pinned CLI" {
  run bash "$SETUP" check cli "$BATS_TEST_TMPDIR/nope"
  [ "$status" -eq 1 ]
  has "not found"
  printf '0.2.1' > "$D/version"
  run bash "$SETUP" check cli "$D/skydive"
  [ "$status" -eq 1 ]
  has "0.2.1"
  rm "$D/version"
  run bash "$SETUP" check cli "$D/skydive"
  [ "$status" -eq 0 ]
  [ "$(jq -r .ok <<<"$output")" = "true" ]
}

@test "skydive setup: save writes the senders (0600), status lists what is missing, test submits nothing" {
  local c="$BATS_TEST_TMPDIR/new/skydive-x.conf"
  run bash "$SETUP" status "$c"
  [ "$(jq -r '.missing[0]' <<<"$output")" = "allowed_senders" ]
  run bash "$SETUP" save "$c" alice bob
  [ "$status" -eq 0 ]
  [ "$(cat "$c")" = "allowed_senders=alice bob" ]
  [ "$(stat -c %a "$c" 2>/dev/null || stat -f %Lp "$c")" = "600" ]
  run bash "$SETUP" save "$c" 'bad name'
  [ "$status" -eq 1 ]
  run bash "$SETUP" test "$CONFIG"
  [ "$status" -eq 0 ]
  [ "$(jq -r .ok <<<"$output")" = "true" ]
  [ "$(cat "$D/calls.log")" = "status" ]
}

@test "skydive handle: as 1.10.1 runs it (handle killed, never redelivered): the sender's next reply lists the open message" {
  printf 'hang' > "$D/wait_mode"
  start_hanging "first task" kill1
  kill_hanging
  printf 'ok' > "$D/wait_mode"
  printf 'ZK100002' > "$D/ticket_id"
  ask alice "second task" msg-2
  has "skydive result (ZK100002): 383"
  has "earlier message kill1: still open, ticket ZK100001. Send 'result ZK100001'"
}

@test "skydive handle: a killed submit with no ticket anywhere is stated unknown once on the next reply, then closed" {
  printf 'crash_no_ticket' > "$D/send_mode"
  start_hanging "first task" crash1
  kill_hanging
  printf 'ok' > "$D/send_mode"
  ask alice "second task" msg-2
  has "earlier message crash1: no ticket, unknown"
  ask alice "pending"
  [ "$output" = "skydive: no open messages from you." ]
  [ "$(count send)" -eq 2 ]
}

@test "skydive handle: pending finds the CLI's ticket for a killed submit, submits nothing, and a fetched result closes the row" {
  printf 'crash_after_ticket' > "$D/send_mode"
  start_hanging "first task" crash2
  kill_hanging
  ask alice "pending"
  has "open messages from you:"
  has "earlier message crash2: still open, ticket ZK100001. Send 'result ZK100001'"
  [ "$(count send)" -eq 1 ]
  ask alice "result ZK100001"
  has "skydive result (ZK100001): 383"
  ask alice "pending"
  [ "$output" = "skydive: no open messages from you." ]
}

@test "skydive handle: pending shows only the asking sender's own rows" {
  printf 'hang' > "$D/wait_mode"
  start_hanging "first task" kill-own
  kill_hanging
  input="$(jq -cn --arg cp "$CONFIG" '{team: "t", from: "bob", to: "skydive-bot", body: "pending", message_id: "p-1", config_path: $cp}')"
  run bash "$HANDLE" <<<"$input"
  [ "$output" = "skydive: no open messages from you." ]
}

@test "skydive handle: closed rows older than 30 days are pruned, an old open row is closed not deleted" {
  mkdir -p "$LEDGER"
  printf 'state=submitted\nticket=ZK100009\nurl=0\nreason=\nfrom=alice\nanswered=1\ntask=old\n' > "$LEDGER/old-closed"
  printf 'state=submitted\nticket=ZK100008\nurl=0\nreason=\nfrom=alice\nanswered=0\ntask=old\n' > "$LEDGER/old-open"
  touch -t 202001010000 "$LEDGER/old-closed" "$LEDGER/old-open"
  ask alice "a task" fresh
  [ ! -e "$LEDGER/old-closed" ]
  [ -e "$LEDGER/old-open" ]
  has "earlier message old-open: open for more than 7 days, closed as unknown (ticket ZK100008)"
}

@test "skydive handle: a lock with no pid yet is busy, unless the lock is old" {
  mkdir -p "$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive/lock"
  ask alice "task"
  has "busy. Another task is being handled"
  [ ! -e "$D/calls.log" ]
  touch -t 202001010000 "$BATS_TEST_TMPDIR/cfg/skydive-bot.skydive/lock"
  ask alice "task" m-after
  has "skydive result (ZK100001): 383"
}

@test "skydive handle: unverified is final: stated plainly, not a prompt to deal with, and the row closes" {
  printf '%s\n' '{"id":"ZK100001","state":"unverified"}' > "$D/wait_out"
  printf '2' > "$D/wait_rc"
  ask alice "task" unv-1
  has "did not come back in the expected form"
  [ "${output#*needs a person}" = "$output" ]
  ask alice "pending"
  [ "$output" = "skydive: no open messages from you." ]
}

@test "skydive handle: a CLI error while the ticket file exists is temporary: the row stays open and is listed" {
  printf 'hang' > "$D/wait_mode"
  start_hanging "first task" temp1
  kill_hanging
  printf '%s\n' '{"error":"Skydive task store unavailable"}' > "$D/result_out"
  printf '1' > "$D/result_rc"
  ask alice "result ZK100001"
  has "unknown for now (CLI said: Skydive task store unavailable)"
  ask alice "pending"
  has "earlier message temp1: still open, ticket ZK100001"
}

@test "skydive handle: a ticket the CLI no longer has closes its row as unknown, once" {
  printf 'hang' > "$D/wait_mode"
  start_hanging "first task" gone1
  kill_hanging
  rm "$D/tickets/ZK100001.json"
  printf '%s\n' '{"error":"ticket record is missing"}' > "$D/result_out"
  printf '1' > "$D/result_rc"
  ask alice "result ZK100001"
  has "unknown. CLI said: ticket record is missing"
  has "no longer has this ticket"
  ask alice "pending"
  [ "$output" = "skydive: no open messages from you." ]
}

@test "skydive handle: an open row older than 7 days is closed as unknown, stated once" {
  mkdir -p "$LEDGER"
  printf 'state=submitted\nticket=ZK100007\nurl=0\nreason=\nfrom=alice\nanswered=0\ntask=old\n' > "$LEDGER/stuck"
  touch -t 202001010000 "$LEDGER/stuck"
  ask alice "a task" fresh-1
  has "earlier message stuck: open for more than 7 days, closed as unknown (ticket ZK100007)"
  ask alice "a task" fresh-2
  [ "${output#*stuck}" = "$output" ]
}
