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

@test "history-mark only lowers the marker, and history-bound reports it" {
  run storage_sync_history_mark demo "$SERVER_ID" "$TEAM_ID" 1 40
  [ "$status" -eq 0 ]
  run storage_sync_history_mark demo "$SERVER_ID" "$TEAM_ID" 1 30
  [ "$status" -eq 0 ]
  run storage_sync_history_mark demo "$SERVER_ID" "$TEAM_ID" 1 35
  [ "$status" -eq 0 ]
  run storage_sync_history_bound demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.marker')" = 30 ]
}

@test "history-mark refuses a value that is not a sequence" {
  run storage_sync_history_mark demo "$SERVER_ID" "$TEAM_ID" 1 "1; DROP TABLE events"
  [ "$status" -ne 0 ]
}
