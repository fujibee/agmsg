#!/usr/bin/env bats

# Storage-driver half of `history --before`: the apply never lowers the transport
# cursor, and history-bound / history-mark say where local history begins.

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export AGMSG_STORAGE_DRIVER=sqlite
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_init demo >/dev/null
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
}

teardown() { teardown_test_env; }

# A page of <count> plain messages starting at server sequence <from>, then a
# cursor record carrying <cursor>.
page() {
  local from="$1" count="$2" cursor="$3"
  jq -nc --argjson from "$from" --argjson count "$count" '
    range($from; $from + $count) as $seq |
    {type:"sync_pull_message",server_seq:($seq|tostring),
     id:("550e8400-e29b-41d4-a716-" + (("000000000000" + ($seq|tostring))[-12:])),
     server_received_at:"2026-07-20T13:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:("blob-" + ($seq|tostring))},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:("body-" + ($seq|tostring)),from_agent:"alice",to_agent:"bob",
       created_at:("2026-07-" + (($seq + 10)|tostring) + "T13:00:00.000000Z")}}'
  printf '{"type":"sync_pull_cursor","next_after":"%s"}\n' "$cursor"
}

cursor_of() {
  agmsg_sqlite "$(agmsg_db_path demo)" "SELECT transport_cursor FROM sync_bindings;" | tr -d '\r'
}

@test "an apply never lowers the transport cursor, so an older page lands without moving it" {
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(page 11 5 15)"
  [ "$status" -eq 0 ]
  [ "$(cursor_of)" = 15 ]
  # an older page, handed back the cursor it was read at
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(page 6 5 15)"
  [ "$status" -eq 0 ]
  [ "$(cursor_of)" = 15 ]
  [ "$(agmsg_sqlite "$(agmsg_db_path demo)" "SELECT count(*) FROM sync_messages;" | tr -d '\r')" -eq 10 ]
  # even a cursor record below the held one cannot move it back
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(page 1 5 5)"
  [ "$status" -eq 0 ]
  [ "$(cursor_of)" = 15 ]
}

@test "an apply still advances the cursor forward" {
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(page 1 3 3)"
  [ "$status" -eq 0 ]
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(page 4 3 6)"
  [ "$status" -eq 0 ]
  [ "$(cursor_of)" = 6 ]
}

@test "history-bound names the cursor, the lowest held sequence and its date" {
  run storage_sync_history_bound demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.transport_cursor')" = 0 ]
  [ "$(printf '%s' "$output" | jq -r '.held_low')" = null ]
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(page 11 5 15)"
  [ "$status" -eq 0 ]
  run storage_sync_history_bound demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.transport_cursor')" = 15 ]
  [ "$(printf '%s' "$output" | jq -r '.held_low')" = 11 ]
  [ "$(printf '%s' "$output" | jq -r '.held_low_at')" = "2026-07-21T13:00:00.000000Z" ]
  [ "$(printf '%s' "$output" | jq -r '.marker')" = null ]
}

# A page of older history carries the lowest sequence it reached, in the same
# transaction as its rows.
marked_page() {  # <from> <count> <cursor> <low>
  page "$1" "$2" "$3" | sed '$d'
  printf '{"type":"sync_pull_cursor","next_after":"%s","history_low":"%s"}\n' "$3" "$4"
}

@test "an apply records the history marker with its rows, and only ever lowers it" {
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(marked_page 31 5 40 31)"
  [ "$status" -eq 0 ]
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(marked_page 21 5 40 21)"
  [ "$status" -eq 0 ]
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(marked_page 26 5 40 26)"
  [ "$status" -eq 0 ]
  run storage_sync_history_bound demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.marker')" = 21 ]
}

@test "a page that fails to apply leaves no marker behind" {
  bad="$(marked_page 31 3 40 31 | sed 's/"status":"importable"/"status":"bogus"/')"
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$bad"
  [ "$status" -ne 0 ]
  run storage_sync_history_bound demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$(printf '%s' "$output" | jq -r '.marker')" = null ]
  [ "$(agmsg_sqlite "$(agmsg_db_path demo)" "SELECT count(*) FROM sync_messages;" | tr -d '\r')" -eq 0 ]
}

@test "an apply refuses a history marker that is not a sequence" {
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(marked_page 31 2 40 "1;DROP")"
  [ "$status" -ne 0 ]
}

@test "history-bound on a store that does not exist answers empty and writes nothing" {
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/empty-store"
  mkdir -p "$AGMSG_STORAGE_PATH"
  agmsg_storage_load
  run storage_sync_history_bound nosuchteam "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.transport_cursor')" = 0 ]
  [ "$(printf '%s' "$output" | jq -r '.held_low')" = null ]
  [ ! -e "$(agmsg_db_path nosuchteam)" ]
}

@test "history-bound gives sequences as canonical decimal text, even above 2^53" {
  big=9007199254740993
  # jq's range works in doubles, so the one record is built from strings
  record="$(jq -nc --arg seq "$big" '
    {type:"sync_pull_message",server_seq:$seq,id:"550e8400-e29b-41d4-a716-000000000001",
     server_received_at:"2026-07-20T13:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"blob"},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"big",from_agent:"alice",to_agent:"bob",created_at:"2026-07-20T13:00:00.000000Z"}}')"
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$record"$'\n''{"type":"sync_pull_cursor","next_after":"9007199254740995"}'
  [ "$status" -eq 0 ]
  run storage_sync_history_bound demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.held_low | type')" = string ]
  [ "$(printf '%s' "$output" | jq -r '.held_low')" = 9007199254740993 ]
  [ "$(printf '%s' "$output" | jq -r '.transport_cursor')" = 9007199254740995 ]
}

@test "history-range lists the rows held for a sequence range, optionally for one agent" {
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(page 11 5 15)"
  [ "$status" -eq 0 ]
  run storage_sync_history_range demo 12 14
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r '.body' | paste -sd, -)" = "body-12,body-13,body-14" ]
  run storage_sync_history_range demo 12 14 nobody
  [ -z "$output" ]
  run storage_sync_history_range demo 12 "x"
  [ "$status" -ne 0 ]
}
