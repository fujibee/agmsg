#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export AGMSG_STORAGE_DRIVER=sqlite
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_init demo >/dev/null
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
  PREPARE='{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":true}'
}

teardown() { teardown_test_env; }

prepare_push() {
  printf '%s\n' "$PREPARE" | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 "${1:-100}"
}

@test "sync contract: prepare reads a valid age-v1 record and refuses a key_id with a line break or a non-string" {
  local ok bad
  ok='{"type":"sync_prepare","envelope_v":1,"cipher":"age-v1","key_id":"epoch-1","recipients":["age1abc"],"max_blob_bytes":1048576,"allow_new":true}'
  run bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; printf "%s\n" "$2" | storage_sync_prepare_push demo "$3" "$4" 1 100' _ "$SCRIPTS" "$ok" "$SERVER_ID" "$TEAM_ID"
  [ "$status" -eq 0 ]
  for bad in \
    '{"type":"sync_prepare","envelope_v":1,"cipher":"age-v1","key_id":"epoch-1\n","recipients":["age1abc"],"max_blob_bytes":1048576,"allow_new":true}' \
    '{"type":"sync_prepare","envelope_v":1,"cipher":"age-v1","key_id":"epoch\n1","recipients":["age1abc"],"max_blob_bytes":1048576,"allow_new":true}' \
    '{"type":"sync_prepare","envelope_v":1,"cipher":"age-v1","key_id":"epoch-1\r","recipients":["age1abc"],"max_blob_bytes":1048576,"allow_new":true}' \
    '{"type":"sync_prepare","envelope_v":1,"cipher":"age-v1","key_id":123,"recipients":["age1abc"],"max_blob_bytes":1048576,"allow_new":true}'; do
    run bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; printf "%s\n" "$2" | storage_sync_prepare_push demo "$3" "$4" 1 100' _ "$SCRIPTS" "$bad" "$SERVER_ID" "$TEAM_ID"
    [ "$status" -eq 13 ] || { printf 'accepted: %s (status %s)\n' "$bad" "$status" >&2; return 1; }
  done
}

@test "sync contract: the builtin quote and the forking quote agree on adversarial input (#908)" {
  # storage_sync_apply_pull quotes its eleven per-message fields through
  # _sqlite_sync_lit_into (a bash expansion) where it used to fork
  # _sqlite_lit (printf|sed) at every use site. A speed change that alters
  # one quoted byte corrupts rows, so the two are held equal here on the
  # inputs that matter to SQL quoting: a quote alone, doubled, leading,
  # trailing; a newline; a backslash, and one next to a quote; empty;
  # sed's and printf's own metacharacters.
  local input expected actual
  while IFS= read -r -d '' input; do
    expected="$(_sqlite_lit "$input")"
    _sqlite_sync_lit_into "$input"
    actual="$_SQLITE_SYNC_LIT"
    [ "$actual" = "$expected" ] || {
      printf 'quote mismatch for %q: builtin %q, helper %q\n' "$input" "$actual" "$expected" >&2
      return 1
    }
  done < <(printf '%s\0' \
    "plain" "it's" "two''quotes" "'leading" "trailing'" "'" "''" "" \
    $'line one\nline two' $'tab\there' 'back\slash' "back\\'slash quote" \
    '100% $HOME' 'and & ampersand' 'a/b' 'dots...')
  # And the shape SQL needs: every single quote doubled, nothing else touched.
  _sqlite_sync_lit_into "a'b''c"
  [ "$_SQLITE_SYNC_LIT" = "a''b''''c" ]
}

@test "sync contract: a field containing U+0000 is refused by name, not stored mangled (#940)" {
  # The old pipeline reported success for a body holding U+0000 and stored
  # DIFFERENT bytes (the NUL re-spelled by jq -r and the shell's own
  # NUL-stripping on the way to the store). A value the store cannot hold
  # verbatim is refused now, with the record and the field named, and the
  # page commits nothing.
  local nul_body page db
  nul_body=$(jq -nc '"x" + ([0]|implode) + "y"')
  page=$(jq -nc --argjson b "$nul_body" '
    {type:"sync_pull_message",server_seq:"1",id:"550e8400-e29b-41d4-a716-446655440040",
     server_received_at:"2026-07-20T13:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:($b|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:$b,created_at:"2026-07-20T13:00:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 \
    <<<"$(printf '%s\n%s\n' "$page" '{"type":"sync_pull_cursor","next_after":"1"}')"
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q 'record 1: field projection.body contains U+0000'
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM messages;" | tr -d '\r')" -eq 0 ]
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_quarantine;" | tr -d '\r')" -eq 0 ]
}

@test "sync contract: apply refuses a wire id that is not a canonical UUIDv4 (#908)" {
  # The shape check moved from `printf | grep -Eq` to `[[ =~ ]]` with the
  # pattern in a variable; the acceptance set must not move with it. One
  # accepted id and the near-misses: wrong version nibble, wrong variant
  # nibble, uppercase, too short, and empty.
  local good='{"type":"sync_pull_message","server_seq":"1","id":"550e8400-e29b-41d4-a716-446655440000","server_received_at":"2026-07-20T13:00:00.000000Z","envelope":{"v":1,"cipher":"none","key_id":null,"blob":"e30="},"status":"malformed","policy_revision":"0","local_security_revision":"0","reason":"fixture"}'
  local page cursor='{"type":"sync_pull_cursor","next_after":"1"}'
  page=$(printf '%s\n%s\n' "$good" "$cursor")
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local bad
  for bad in \
    "550e8400-e29b-51d4-a716-446655440000" \
    "550e8400-e29b-41d4-c716-446655440000" \
    "550E8400-E29B-41D4-A716-446655440000" \
    "550e8400-e29b-41d4-a716-44665544000" \
    ""; do
    page=$(printf '%s\n%s\n' "${good/550e8400-e29b-41d4-a716-446655440000/$bad}" "$cursor")
    run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$page"
    [ "$status" -eq 13 ]
  done
}

@test "sync contract: prepare is re-entrant and byte-stable before reconcile" {
  storage_send demo alice bob "preserve these exact bytes" >/dev/null
  local first second
  first=$(prepare_push)
  second=$(prepare_push)
  [ "$first" = "$second" ]
  [ "$(printf '%s\n' "$first" | jq -s '[.[] | select(.type=="sync_push_candidate")] | length')" -eq 1 ]
  printf '%s\n' "$first" | jq -e 'select(.type=="sync_push_candidate")
    | (.id | test("^[0-9a-f]{8}-[0-9a-f]{4}-4"))
      and (.envelope.cipher=="none") and (.envelope.key_id==null)' >/dev/null
}

@test "sync contract: a body cut in the middle of a multibyte character still prepares and is offered for push" {
  # In a UTF-8 locale the byte-stream tools on this path (the sed in
  # agmsg_sqlite, the tr and paste around the row reads) rejected such a body
  # ("illegal byte sequence"), prepare failed, and the sync engine stopped.
  export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
  storage_send demo alice bob "first ok" >/dev/null
  storage_send demo alice bob "result=$(printf '\xe3\x81')" >/dev/null
  storage_send demo alice bob "result=$(printf '\x80\x82')" >/dev/null
  storage_send demo alice bob "last ok" >/dev/null
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -s '[.[] | select(.type=="sync_push_candidate")] | length')" -eq 4 ]
}

@test "sync contract: a crash after sealing publishes neither wire nor envelope" {
  storage_send demo alice bob "seal once after recovery" >/dev/null
  export AGMSG_SYNC_TEST_WIRE_LOG="$BATS_TEST_TMPDIR/private-wires.log"
  export AGMSG_SYNC_REAL_CIPHER_HELPER="$SCRIPTS/internal/sync-cipher-cli.mjs"
  export AGMSG_SYNC_CIPHER_HELPER="$BATS_TEST_DIRNAME/fixtures/sync-cipher-capture.mjs"
  export AGMSG_SYNC_TEST_ABORT_AFTER_SEAL=1
  run prepare_push
  [ "$status" -eq 75 ]
  local db
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_messages;" | tr -d '\r')" -eq 0 ]

  unset AGMSG_SYNC_TEST_ABORT_AFTER_SEAL
  run prepare_push
  [ "$status" -eq 0 ]
  local published first_private second_private
  published=$(printf '%s\n' "$output" | jq -r 'select(.type=="sync_push_candidate") | .id')
  first_private=$(sed -n '1p' "$AGMSG_SYNC_TEST_WIRE_LOG")
  second_private=$(sed -n '2p' "$AGMSG_SYNC_TEST_WIRE_LOG")
  [ -n "$first_private" ]
  [ -n "$second_private" ]
  [ "$first_private" != "$second_private" ]
  [ "$published" = "$second_private" ]
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_messages;" | tr -d '\r')" -eq 1 ]
}

@test "sync contract: reconcile advances only the acknowledged contiguous prefix" {
  storage_send demo alice bob one >/dev/null
  storage_send demo alice bob two >/dev/null
  storage_send demo alice bob three >/dev/null
  local candidates late early result
  candidates=$(prepare_push 3)
  late=$(printf '%s\n' "$candidates" | jq -c '
    select(.type=="sync_push_candidate" and (.local_position|tonumber)>1)
    | {type:"sync_push_ack",local_position,id,server_seq:.local_position,disposition:"stored"}')
  result=$(printf '%s\n' "$late" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = 0 ]
  early=$(printf '%s\n' "$candidates" | jq -c '
    select(.type=="sync_push_candidate" and .local_position=="1")
    | {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  result=$(printf '%s\n' "$early" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = 3 ]
}

# The existing contiguous-prefix test has exactly ONE gap, and with one gap the
# first gap and the last gap are the same row -- so it cannot tell "stop at the
# first gap" from "stop at the last one". Two gaps separate them, and that is
# the whole correctness question for how the run's end is found.
# An earlier revision bounded the candidate scan with 9223372036854775807 as
# though it were infinity. It is the largest value `events.seq` can hold, so a
# message sitting exactly there was accepted before and refused after -- a
# changed acceptance set at one value, which a differential run over ordinary
# fixtures never visits. The bound is now `IS NULL OR <`, which has no such
# value; this pins that it stays that way.
@test "sync contract: a message at the maximum seq still advances the cursor (#912)" {
  local db candidates acks result max=9223372036854775807
  storage_send demo alice bob one >/dev/null
  db=$(agmsg_db_path demo)
  # Move the second message to the top of the seq space. AUTOINCREMENT permits
  # an explicit value, and this is the only one the old sentinel collided with.
  storage_send demo alice bob two >/dev/null
  sqlite3 "$db" "UPDATE events SET seq=$max WHERE body='two';"

  candidates=$(prepare_push 5)
  acks=$(printf '%s\n' "$candidates" | jq -c '
    select(.type=="sync_push_candidate")
    | {type:"sync_push_ack",local_position,id,server_seq:.local_position,disposition:"stored"}')
  result=$(printf '%s\n' "$acks" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = "$max" ]
}

@test "sync contract: reconcile stops at the FIRST gap, not the last (#912)" {
  local i candidates acks result
  for i in one two three four five; do storage_send demo alice bob "$i" >/dev/null; done
  candidates=$(prepare_push 5)

  # Acknowledge 2 and 4. Gaps at 1, 3 and 5.
  acks=$(printf '%s\n' "$candidates" | jq -c '
    select(.type=="sync_push_candidate" and ((.local_position|tonumber)==2 or (.local_position|tonumber)==4))
    | {type:"sync_push_ack",local_position,id,server_seq:.local_position,disposition:"stored"}')
  result=$(printf '%s\n' "$acks" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  # Nothing contiguous from the cursor: the first gap is position 1.
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = 0 ]

  # Fill position 1. The run is now 1..2 and stops at the gap at 3 -- bounding by
  # the LAST gap instead would carry the cursor to 4, straight over that gap.
  acks=$(printf '%s\n' "$candidates" | jq -c '
    select(.type=="sync_push_candidate" and (.local_position|tonumber)==1)
    | {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  result=$(printf '%s\n' "$acks" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = 2 ]
}

@test "sync contract: pull reconciles echoes, imports wire IDs once, and keeps read state separate" {
  storage_send demo alice bob "outgoing" >/dev/null
  local prepared candidate ack envelope echo remote page result
  prepared=$(prepare_push)
  candidate=$(printf '%s\n' "$prepared" | jq -c 'select(.type=="sync_push_candidate")')
  ack=$(printf '%s\n' "$candidate" | jq -c \
    '{type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$ack" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  envelope=$(printf '%s\n' "$candidate" | jq -c '.envelope')
  echo=$(jq -nc --argjson envelope "$envelope" --arg id "$(printf '%s\n' "$candidate" | jq -r '.id')" '
    {type:"sync_pull_message",server_seq:"1",id:$id,
     server_received_at:"2026-07-20T13:00:00.000000Z",envelope:$envelope,
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"outgoing",created_at:"2026-07-20T13:00:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  remote=$(jq -nc '
    {type:"sync_pull_message",server_seq:"2",
     id:"550e8400-e29b-41d4-a716-446655440000",
     server_received_at:"2026-07-20T13:00:01.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"incoming",created_at:"2026-07-20T13:00:01.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"incoming",created_at:"2026-07-20T13:00:01.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n%s\n' "$echo" "$remote" '{"type":"sync_pull_cursor","next_after":"2"}')
  result=$(printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].transport_cursor')" = 2 ]
  [ "$(storage_history demo | jq -s 'length')" -eq 2 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="outgoing")]|length')" -eq 1 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="incoming")]|length')" -eq 1 ]
  [ "$(storage_list_unread demo bob | jq -s '[.[]|select(.body=="incoming")]|length')" -eq 1 ]
  # Re-applying a durable page cannot create a second local event.
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(storage_history demo | jq -s 'length')" -eq 2 ]
}

@test "sync contract: a server sequence reused by another wire ID is durably corrupt" {
  local first second first_page second_page result db
  first=$(jq -nc '
    {type:"sync_pull_message",server_seq:"1",id:"550e8400-e29b-41d4-a716-446655440010",
     server_received_at:"2026-07-20T13:01:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"malformed",
     policy_revision:"0",local_security_revision:"0",reason:"fixture"}')
  first_page=$(printf '%s\n%s\n' "$first" '{"type":"sync_pull_cursor","next_after":"1"}')
  printf '%s\n' "$first_page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  second=$(printf '%s\n' "$first" | jq -c '.id="550e8400-e29b-41d4-a716-446655440011"')
  second_page=$(printf '%s\n%s\n' "$second" '{"type":"sync_pull_cursor","next_after":"1"}')
  result=$(printf '%s\n' "$second_page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -s '.[0].corrupt_count')" -ge 1 ]
  [ "$(printf '%s\n' "$result" | jq -s '[.[]|select(.id=="550e8400-e29b-41d4-a716-446655440011" and .status=="corrupt_state")]|length')" -eq 1 ]
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_conflicts;" | tr -d '\r')" -eq 1 ]
}

# The acknowledgement of a push can be lost (the reply cut by the bound, the engine stopped after the server
# stored the message). The row then has no server_seq, and the cursor must not pass the message's own sequence
# without writing it: the echo of the message in a LATER page is what writes it.
_echo_page() {  # <server_seq> <candidate json> <status>
  local page_envelope
  page_envelope=$(printf '%s\n' "$2" | jq -c '.envelope')
  jq -nc --argjson envelope "$page_envelope" --arg id "$(printf '%s\n' "$2" | jq -r '.id')" --arg s "$1" --arg st "$3" '
    {type:"sync_pull_message",server_seq:$s,id:$id,
     server_received_at:"2026-07-20T13:00:00.000000Z",envelope:$envelope,
     status:$st,policy_revision:"0",local_security_revision:"0"}
    + (if $st=="importable" then {projection:{body:"outgoing",created_at:"2026-07-20T13:00:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}} else {reason:"fixture"} end)'
}

@test "sync contract: a message pushed without its acknowledgement gets its server_seq from its own echo in a later page" {
  storage_send demo alice bob "ack lost" >/dev/null
  local prepared candidate other echo page db
  prepared=$(prepare_push)
  candidate=$(printf '%s\n' "$prepared" | jq -c 'select(.type=="sync_push_candidate")')
  db=$(agmsg_db_path demo)
  # No acknowledgement. The server stored the message at sequence 5; the first page ends at 4.
  other=$(jq -nc '
    {type:"sync_pull_message",server_seq:"4",id:"550e8400-e29b-41d4-a716-446655440077",
     server_received_at:"2026-07-20T13:00:01.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:({body:"incoming",created_at:"2026-07-20T13:00:01.000000Z",
       from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"incoming",created_at:"2026-07-20T13:00:01.000000Z",from_agent:"carol",to_agent:"bob"}}')
  printf '%s\n%s\n' "$other" '{"type":"sync_pull_cursor","next_after":"4"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ -z "$(agmsg_sqlite "$db" "SELECT COALESCE(server_seq,'') FROM sync_messages WHERE direction='push';" | tr -d '\r')" ]
  echo=$(_echo_page 5 "$candidate" importable)
  printf '%s\n%s\n' "$echo" '{"type":"sync_pull_cursor","next_after":"5"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(agmsg_sqlite "$db" "SELECT server_seq FROM sync_messages WHERE direction='push';" | tr -d '\r')" = 5 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="ack lost")]|length')" -eq 1 ]
}

@test "sync contract: an echo that is refused leaves the pushed row without a server_seq, as a quarantine row at that sequence" {
  storage_send demo alice bob "echo refused" >/dev/null
  local prepared candidate echo db
  prepared=$(prepare_push)
  candidate=$(printf '%s\n' "$prepared" | jq -c 'select(.type=="sync_push_candidate")')
  db=$(agmsg_db_path demo)
  echo=$(_echo_page 5 "$candidate" policy_violation)
  printf '%s\n%s\n' "$echo" '{"type":"sync_pull_cursor","next_after":"5"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_quarantine WHERE server_seq='5';" | tr -d '\r')" -eq 1 ]
  [ -z "$(agmsg_sqlite "$db" "SELECT COALESCE(server_seq,'') FROM sync_messages WHERE direction='push';" | tr -d '\r')" ]
}

@test "sync contract: pull conflicts with an acked mapping before its echo arrives" {
  storage_send demo alice bob "acked without echo" >/dev/null
  local prepared candidate ack remote page result db
  prepared=$(prepare_push)
  candidate=$(printf '%s\n' "$prepared" | jq -c 'select(.type=="sync_push_candidate")')
  ack=$(printf '%s\n' "$candidate" | jq -c \
    '{type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$ack" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  remote=$(jq -nc '
    {type:"sync_pull_message",server_seq:"1",
     id:"550e8400-e29b-41d4-a716-446655440012",
     server_received_at:"2026-07-20T13:01:30.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"conflicting remote",created_at:"2026-07-20T13:01:30.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"conflicting remote",created_at:"2026-07-20T13:01:30.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n' "$remote" '{"type":"sync_pull_cursor","next_after":"1"}')
  result=$(printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].corrupt_count')" -ge 1 ]
  [ "$(printf '%s\n' "$result" | jq -sr '[.[]|select(.id=="550e8400-e29b-41d4-a716-446655440012")][0].status')" = corrupt_state ]
  [ "$(storage_history demo | jq -s 'length')" -eq 1 ]
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_messages WHERE server_seq='1';" | tr -d '\r')" -eq 1 ]
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_conflicts;" | tr -d '\r')" -eq 1 ]
}

@test "sync contract: a mapped echo keeps its blocking policy evaluation" {
  storage_send demo alice bob "mapped" >/dev/null
  local prepared candidate ack blocked page result db wire
  prepared=$(prepare_push)
  candidate=$(printf '%s\n' "$prepared" | jq -c 'select(.type=="sync_push_candidate")')
  ack=$(printf '%s\n' "$candidate" | jq -c \
    '{type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$ack" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  wire=$(printf '%s\n' "$candidate" | jq -r '.id')
  blocked=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_pull_message",server_seq:"1",id,
     server_received_at:"2026-07-20T13:02:00.000000Z",envelope,
     status:"policy_violation",policy_revision:"2",local_security_revision:"1",
     reason:"E2EE required"}')
  page=$(printf '%s\n%s\n' "$blocked" '{"type":"sync_pull_cursor","next_after":"1"}')
  result=$(printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr --arg wire "$wire" '[.[]|select(.id==$wire)][0].status')" = policy_violation ]
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT status FROM sync_quarantine WHERE wire_id='$wire';" | tr -d '\r')" = policy_violation ]
  [ "$(storage_history demo | jq -s 'length')" -eq 1 ]
}

@test "sync contract: explicit reprocess imports quarantine without rewinding transport" {
  local blocked page pending candidate reevaluated result db
  blocked=$(jq -nc '
    {type:"sync_pull_message",server_seq:"1",
     id:"550e8400-e29b-41d4-a716-446655440020",
     server_received_at:"2026-07-20T13:03:00.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdlLWZpeHR1cmU="},
     status:"pending_key",policy_revision:"0",local_security_revision:"0",
     reason:"identity not installed"}')
  page=$(printf '%s\n%s\n' "$blocked" '{"type":"sync_pull_cursor","next_after":"1"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  pending=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$pending" | jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 1 ]
  [ "$(printf '%s\n' "$pending" | jq -r 'select(.type=="sync_state")|.transport_cursor')" = 1 ]
  candidate=$(printf '%s\n' "$pending" | jq -c 'select(.type=="sync_reprocess_candidate")')
  reevaluated=$(printf '%s\n' "$candidate" | jq -c '
    .type="sync_pull_message" | .status="importable" | .policy_revision="0"
    | .local_security_revision="0" | del(.prior_status)
    | .projection={body:"opened later",created_at:"2026-07-20T13:03:00.000000Z",
                   from_agent:"alice",to_agent:"bob"}')
  result=$(printf '%s\n%s\n' "$reevaluated" \
    '{"type":"sync_pull_cursor","next_after":"1"}' \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].transport_cursor')" = 1 ]
  [ "$(printf '%s\n' "$result" | jq -sr '[.[]|select(.status=="imported")]|length')" -eq 1 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="opened later")]|length')" -eq 1 ]
  db=$(agmsg_db_path demo)
  # Imported and stored under its wire id; the quarantine row that only repeated
  # it is cleaned up (#1966).
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_messages WHERE wire_id='550e8400-e29b-41d4-a716-446655440020';" | tr -d '\r')" -eq 1 ]
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_quarantine WHERE wire_id='550e8400-e29b-41d4-a716-446655440020';" | tr -d '\r')" -eq 0 ]
}

@test "sync contract: reprocess acknowledges a roster projection without making a message" {
  local wire blocked page reevaluated result db
  wire=550e8400-e29b-41d4-a716-446655440021
  blocked=$(jq -nc --arg id "$wire" '
    {type:"sync_pull_message",server_seq:"1",id:$id,
     server_received_at:"2026-07-30T20:33:33.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
     status:"unsupported_cipher",reason:"age-v1 is not configured",
     policy_revision:"0",local_security_revision:"0"}')
  page=$(printf '%s\n%s\n' "$blocked" '{"type":"sync_pull_cursor","next_after":"1"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  reevaluated=$(printf '%s\n' "$blocked" | jq -c '
    .status="importable" | .reason="" |
    .projection={kind:"member_joined",
      mutation_id:"019fb4bb-7948-7520-8c16-ab64753e2012",
      member_id:"019fb4bb-7948-7ce9-8e4f-61229dc726cf",
      name:"dana",occurred_at:"2026-07-30T20:33:33.000000Z"}')
  result=$(printf '%s\n%s\n' "$reevaluated" \
    '{"type":"sync_pull_cursor","next_after":"1"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r --arg id "$wire" \
    'select(.type=="sync_apply_outcome" and .id==$id)|.status')" = imported ]
  [ "$(storage_history demo | jq -s 'length')" -eq 0 ]
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT status FROM sync_quarantine WHERE wire_id='$wire';" | tr -d '\r')" = imported ]
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 0 ]
}

@test "sync contract: reprocess scope=malformed recovers only receiver-misunderstanding rows, and every kind check reads the one definition (#1284)" {
  local malformed_wire=550e8400-e29b-41d4-a716-446655440030
  local auth_wire=550e8400-e29b-41d4-a716-446655440031
  local malformed_row auth_row page reevaluated result db stray

  # Seeded the way #1284's automatic (cmd_sync_start) and explicit
  # (remote.sh reprocess) paths find it: a row THIS client's own earlier
  # parser rejected while parsing (status=malformed), stored intact.
  malformed_row=$(jq -nc --arg id "$malformed_wire" '
    {type:"sync_pull_message",server_seq:"1",id:$id,
     server_received_at:"2026-07-20T13:05:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"ZmlndHVyZQ=="},
     status:"malformed",reason:"roster mutation projection is invalid",
     policy_revision:"0",local_security_revision:"0"}')
  # A row a NEWER PARSER cannot fix -- authentication failed, not parsing --
  # so scope=malformed must never return it as a candidate.
  auth_row=$(jq -nc --arg id "$auth_wire" '
    {type:"sync_pull_message",server_seq:"2",id:$id,
     server_received_at:"2026-07-20T13:05:01.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
     status:"authentication_failed",reason:"age authentication failed",
     policy_revision:"0",local_security_revision:"0"}')
  page=$(printf '%s\n%s\n%s\n' "$malformed_row" "$auth_row" \
    '{"type":"sync_pull_cursor","next_after":"2"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null

  # scope=malformed: only the malformed row is a candidate.
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 "" malformed |
    jq -sc '[.[]|select(.type=="sync_reprocess_candidate")|.id]')" \
    = "$(jq -nc --arg id "$malformed_wire" '[$id]')" ]

  # cmd_unlock's own scope is unchanged: the default (no scope argument)
  # still reprocesses both statuses.
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 2 ]

  # An unrecognized scope is refused, never silently treated as the default.
  run storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 "" bogus
  [ "$status" -eq 13 ]

  # The current parser now understands the row (the shape an update ships):
  # reprocess re-applies it through the real open/parse/apply path, and it
  # becomes imported and unread -- the authentication_failed row is
  # untouched, proving scope actually excluded it rather than the row
  # merely not coming up first.
  reevaluated=$(printf '%s\n' "$malformed_row" | jq -c '
    .status="importable" | .reason="" |
    .projection={body:"recovered by the newer parser",
      created_at:"2026-07-20T13:05:00.000000Z",from_agent:"alice",to_agent:"bob"}')
  result=$(printf '%s\n%s\n' "$reevaluated" '{"type":"sync_pull_cursor","next_after":"2"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].transport_cursor')" = 2 ]
  [ "$(storage_history demo |
    jq -s '[.[]|select(.body=="recovered by the newer parser")]|length')" -eq 1 ]
  db=$(agmsg_db_path demo)
  # Recovered and stored; its quarantine row only repeated it and is cleaned up (#1966).
  [ "$(agmsg_sqlite "$db" \
    "SELECT COUNT(*) FROM sync_messages WHERE wire_id='$malformed_wire';" | tr -d '\r')" -eq 1 ]
  [ "$(agmsg_sqlite "$db" \
    "SELECT COUNT(*) FROM sync_quarantine WHERE wire_id='$malformed_wire';" | tr -d '\r')" -eq 0 ]
  [ "$(agmsg_sqlite "$db" \
    "SELECT status FROM sync_quarantine WHERE wire_id='$auth_wire';" | tr -d '\r')" = authentication_failed ]

  # cmd_sync_start's local, network-free pre-check (_remote_quarantine_has_malformed)
  # must tell "confirmed nothing pending" apart from "could not determine",
  # never collapsing an unreadable local state into a silent skip. Exercised
  # directly, the way test_remote_status_liveness.bats already reaches other
  # cmd_sync_start internals (#762: sourcing is what makes them testable at
  # all).
  run bash -c 'source "$1/remote.sh"; AGMSG_STORAGE_DRIVER=jsonl _remote_quarantine_has_malformed demo' \
    _ "$SCRIPTS"
  [ "$status" -eq 2 ]
  grep -qF "does not support storage driver 'jsonl'" <<<"$output"

  local empty_store_path="$BATS_TEST_TMPDIR/no-such-team-store"
  run bash -c 'source "$1/remote.sh"; AGMSG_STORAGE_PATH="$2" _remote_quarantine_has_malformed noteam' \
    _ "$SCRIPTS" "$empty_store_path"
  [ "$status" -eq 1 ]
  [ -z "$output" ]

  local corrupt_dir="$BATS_TEST_TMPDIR/corrupt-store/teams/corruptteam"
  mkdir -p "$corrupt_dir"
  printf 'not a sqlite database' > "$corrupt_dir/messages.db"
  run bash -c 'source "$1/remote.sh"; AGMSG_STORAGE_PATH="$2" _remote_quarantine_has_malformed corruptteam' \
    _ "$SCRIPTS" "$BATS_TEST_TMPDIR/corrupt-store"
  [ "$status" -eq 2 ]
  grep -qF "cannot inspect local store" <<<"$output"

  # An undetermined local state (2) must not reach the real reprocess from
  # cmd_sync_start: that path reopened the exact hang a test double with no
  # server behind it used to cause. Driven through the real command, with a
  # fake node/ps pair, the same fixture shape test_install.bats's #963 test
  # uses, and AGMSG_STORAGE_DRIVER=jsonl to force 2 without touching a file.
  local sync_home="$BATS_TEST_TMPDIR/sync-start-rc2" cfg escaped updated \
    fake_node fake_bin reprocess_marker
  mkdir -p "$sync_home/scripts" "$sync_home/teams" "$sync_home/run" "$sync_home/db"
  cp -R "$SCRIPTS/." "$sync_home/scripts/"
  bash "$sync_home/scripts/join.sh" synctestteam alice claude-code /tmp/sync-start-rc2-proj \
    >/dev/null
  cfg="$sync_home/teams/synctestteam/config.json"
  escaped="$(sed "s/'/''/g" "$cfg")"
  updated="$(agmsg_sqlite_mem "
    SELECT json_set('$escaped', '\$.remote_binding', json_object(
      'endpoint', 'https://remote.example',
      'server_instance_id', '018f0000-0000-7000-8000-000000000001',
      'remote_team_id', '018f0000-0000-7000-8000-000000000002',
      'protocol_version', 1,
      'capabilities', json_object('write_allowed_ciphers', json_array('none')),
      'connected_at', '2026-07-20T00:00:00Z',
      'disconnected_at', null
    ));")"
  printf '%s\n' "$updated" > "$cfg"

  reprocess_marker="$sync_home/reprocess-was-called"
  fake_node="$sync_home/fake-node"
  fake_bin="$sync_home/fake-node-bin"
  # argv here is node's own: $1 is the script path remote.sh hands it (or
  # "--version" for the plain version probe), $2 is remote-sync.mjs's own
  # subcommand ("run" for the engine, "reprocess" for the call this test
  # must never see).
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' 'if [ "${1:-}" = "--version" ]; then echo v23.0.0; exit 0; fi'
    printf 'if [ "${2:-}" = "reprocess" ]; then : > %q; exit 0; fi\n' "$reprocess_marker"
    printf '%s\n' 'echo "{\"event\":\"capabilities\",\"startup_nonce\":\"${AGMSG_SYNC_START_NONCE:-}\"}"'
    printf '%s\n' 'trap "exit 0" TERM INT'
    printf '%s\n' 'while :; do sleep 1; done'
  } > "$fake_node"
  chmod +x "$fake_node"
  mkdir -p "$fake_bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'args=0' \
    'case " $* " in *" -o args= "*) args=1 ;; esac' \
    '[ "$args" = 1 ] || exec /bin/ps "$@"' \
    "printf '%s\\n' 'bash $sync_home/scripts/internal/remote-sync.mjs run --team synctestteam'" \
    > "$fake_bin/ps"
  chmod +x "$fake_bin/ps"

  run env PATH="$fake_bin:$PATH" AGMSG_NODE="$fake_node" SKILL_DIR="$sync_home" \
    AGMSG_STORAGE_DRIVER=jsonl AGMSG_TEST_SYNC_START_READY_CEILING=400 \
    bash "$sync_home/scripts/remote.sh" sync start synctestteam
  local start_pid
  start_pid="$(cat "$sync_home/run/remote-sync.synctestteam.pid" 2>/dev/null || true)"
  # Registered for teardown's reaper immediately, before the assertions below
  # can end the test (#1288/#1292 lesson): teardown_test_env's rm -rf on
  # $TEST_SKILL_DIR does not reach $sync_home, a separate directory, so this
  # engine needs its own stop.
  if [ -n "$start_pid" ] && kill -0 "$start_pid" 2>/dev/null; then
    kill "$start_pid" 2>/dev/null || true
  fi
  [ "$status" -eq 0 ]
  grep -qF "does not support storage driver 'jsonl'" <<<"$output"
  grep -qF "reprocess 'synctestteam'" <<<"$output"
  [ ! -e "$reprocess_marker" ]
  rm -rf "$sync_home" 2>/dev/null || true

  # KIND-S: the accepted roster-mutation kinds live in exactly one place
  # (scripts/internal/wire-kinds.mjs). Mutation (run by hand, not
  # committed): putting a literal kind list back at any of the ten former
  # sites turns this from empty to non-empty.
  stray="$(grep -rn '"member_joined"' "$SCRIPTS"/internal/*.mjs "$SCRIPTS"/drivers/storage/*.sh 2>/dev/null |
    grep -v '/wire-kinds\.mjs:')" || true
  [ -z "$stray" ]
}

@test "sync contract: reprocess candidate body and trailer share one keyset page" {
  local records="" page first token second index wire
  for index in 1 2 3; do
    wire=$(printf '550e8400-e29b-41d4-a716-%012d' "$((40 + index))")
    records="${records}$(jq -nc --arg seq "$index" --arg id "$wire" '
      {type:"sync_pull_message",server_seq:$seq,id:$id,
       server_received_at:"2026-07-20T13:04:00.000000Z",
       envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
       status:"authentication_failed",reason:"blocked",
       policy_revision:"0",local_security_revision:"0"}')"$'\n'
  done
  page="${records}{\"type\":\"sync_pull_cursor\",\"next_after\":\"3\"}"
  printf '%s\n' "$page" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  first=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 2)
  [ "$(printf '%s\n' "$first" | jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 2 ]
  token=$(printf '%s\n' "$first" | jq -r 'select(.type=="sync_reprocess_page")|.next_after')
  [ "$token" = "2:550e8400-e29b-41d4-a716-000000000042" ]
  [ "$(printf '%s\n' "$first" | jq -r 'select(.type=="sync_reprocess_page")|.has_more')" = true ]
  second=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 2 "$token")
  [ "$(printf '%s\n' "$second" | jq -sr '[.[]|select(.type=="sync_reprocess_candidate")][0].server_seq')" = 3 ]
  [ "$(printf '%s\n' "$second" | jq -r 'select(.type=="sync_reprocess_page")|.has_more')" = false ]
}

@test "sync contract: retention resync records one immutable gap and preserves local state" {
  storage_send demo alice bob "local survives retention" >/dev/null
  local prepared status input result repeated db wire
  prepared=$(prepare_push)
  wire=$(printf '%s\n' "$prepared" | jq -r 'select(.type=="sync_push_candidate")|.id')
  status=$(storage_sync_resync_status demo "$SERVER_ID" "$TEAM_ID" 1 5)
  printf '%s\n' "$status" | jq -e '
    keys==["audit","driver_generation","transport_cursor","type"]
    and .type=="sync_resync_status" and .transport_cursor=="0" and .audit==null' >/dev/null

  input='{"type":"sync_resync","expected_transport_cursor":"0","min_available_seq":"5","current_seq":"7","reason":"retention-gap-accepted"}'
  result=$(storage_sync_resync demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$input")
  printf '%s\n' "$result" | jq -e '
    keys==["accepted_floor","driver_generation","expected_transport_cursor","gap_end","gap_start","reason","transport_cursor","type"]
    and .type=="sync_resync_result" and .expected_transport_cursor=="0"
    and .transport_cursor=="5" and .accepted_floor=="5"
    and .gap_start=="1" and .gap_end=="5"
    and .reason=="retention-gap-accepted"' >/dev/null

  status=$(storage_sync_resync_status demo "$SERVER_ID" "$TEAM_ID" 1 5)
  printf '%s\n' "$status" | jq -e '
    .transport_cursor=="5" and .audit=={
      expected_transport_cursor:"0",accepted_floor:"5",gap_start:"1",gap_end:"5",
      reason:"retention-gap-accepted"}' >/dev/null
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_resync_audits;" | tr -d '\r')" -eq 1 ]
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM events WHERE body='local survives retention';" | tr -d '\r')" -eq 1 ]
  [ "$(agmsg_sqlite "$db" "SELECT wire_id FROM sync_messages WHERE direction='push';" | tr -d '\r')" = "$wire" ]

  run storage_sync_resync demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$input"
  [ "$status" -ne 0 ]
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_resync_audits;" | tr -d '\r')" -eq 1 ]
}

@test "sync contract: resync status is read-only and absent bindings fail closed" {
  local before after other
  prepare_push >/dev/null
  before=$(agmsg_sqlite "$(agmsg_db_path demo)" "SELECT total_changes();" | tr -d '\r')
  storage_sync_resync_status demo "$SERVER_ID" "$TEAM_ID" 1 10 >/dev/null
  after=$(agmsg_sqlite "$(agmsg_db_path demo)" "SELECT total_changes();" | tr -d '\r')
  [ "$before" = "$after" ]
  other=018f3f7e-0000-7000-8000-000000000002
  # --separate-stderr so the two halves can be asserted apart. "Fail closed" is
  # about not emitting a status RECORD, and that is stdout; asserting the pair
  # was silent also pinned "says nothing about why", which is the defect being
  # fixed here. Both are checked, so neither can be lost by the other changing.
  run --separate-stderr storage_sync_resync_status demo "$SERVER_ID" "$other" 1 10
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  grep -q 'storage_sync_resync_status failed at sqlite-sync\.sh:[0-9]' <<<"$stderr"
}

@test "sync contract: resync input rejects duplicate keys and later records" {
  prepare_push >/dev/null
  local duplicate multiple db
  duplicate='{"type":"sync_resync","expected_transport_cursor":"0","min_available_seq":"4","min_available_seq":"5","current_seq":"7","reason":"retention-gap-accepted"}'
  run storage_sync_resync demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$duplicate"
  [ "$status" -ne 0 ]
  multiple=$'{"type":"sync_resync","expected_transport_cursor":"0","min_available_seq":"5","current_seq":"7","reason":"retention-gap-accepted"}\n\n{"type":"sync_resync","expected_transport_cursor":"0","min_available_seq":"6","current_seq":"7","reason":"retention-gap-accepted"}'
  run storage_sync_resync demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$multiple"
  [ "$status" -ne 0 ]
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_resync_audits;" | tr -d '\r')" -eq 0 ]
  [ "$(agmsg_sqlite "$db" "SELECT transport_cursor FROM sync_bindings;" | tr -d '\r')" = 0 ]
}

@test "sync contract: resync uses the resolved Node runtime when literal node is unavailable" {
  prepare_push >/dev/null
  local resolved_node input result
  resolved_node=$(command -v node)
  [ -x "$resolved_node" ]
  input='{"type":"sync_resync","expected_transport_cursor":"0","min_available_seq":"5","current_seq":"7","reason":"retention-gap-accepted"}'
  node() { return 127; }
  export AGMSG_SYNC_NODE_BIN="$resolved_node"
  unset AGMSG_NODE
  result=$(storage_sync_resync demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$input")
  unset -f node
  [ "$(printf '%s\n' "$result" | jq -r '.transport_cursor')" = 5 ]
}

@test "Stage-2 sync exports exact reads across holes and applies remote frontier separately" {
  local first second page ids second_local context prepared applied db
  first=$(jq -nc '
    {type:"sync_pull_message",server_seq:"1",id:"550e8400-e29b-41d4-a716-446655440031",
     server_received_at:"2026-07-21T06:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{body:"leave unread",created_at:"2026-07-21T06:00:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  second=$(jq -nc '
    {type:"sync_pull_message",server_seq:"2",id:"550e8400-e29b-41d4-a716-446655440032",
     server_received_at:"2026-07-21T06:00:01.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{body:"read out of order",created_at:"2026-07-21T06:00:01.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n%s\n' "$first" "$second" \
    '{"type":"sync_pull_cursor","next_after":"2"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  ids=$(storage_history demo | jq -r 'select(.to=="bob")|.id')
  second_local=$(printf '%s\n' "$ids" | sed -n '2p')
  storage_read_cursor_consume demo bob "$(storage_watch_tip demo:bob)" "$second_local" >/dev/null
  context=$(jq -nc --arg member "018f3f7e-0000-7000-8000-000000000010" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:"2",local_agents:["bob"],
     members:[{member_id:$member,name:"bob"}]}')
  prepared=$(printf '%s\n' "$context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$prepared" | jq -r 'select(.type=="sync_read_frontier")|.server_seq')" = 0 ]
  [ "$(printf '%s\n' "$prepared" | jq -r 'select(.type=="sync_read_exact")|.wire_id')" = \
    550e8400-e29b-41d4-a716-446655440032 ]

  applied=$(printf '%s\n%s\n' \
    '{"type":"sync_read_snapshot","min_available_seq":"0","current_seq":"2"}' \
    '{"type":"sync_read_frontier","member_id":"018f3f7e-0000-7000-8000-000000000010","server_seq":"2"}' |
    storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$applied" | jq -r '.member_count')" = 1 ]
  [ "$(storage_list_unread demo bob | jq -s 'length')" -eq 0 ]
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT transport_cursor FROM sync_bindings;" | tr -d '\r')" = 2 ]
}

@test "Stage-2 read frontier: each member stops at a hole with mail above it, at its own unread mail, and nowhere else" {
  # The frontier is computed for every member in one statement. It pins the
  # frontier rules member by member, so a rewrite of how that statement walks
  # the held sequences (it held the store for 8 s at 64 members over 48,766
  # messages) cannot move any of them.
  local page prepared bob_ids
  page=$(jq -nc '
    def msg($s; $to): {type:"sync_pull_message",server_seq:($s|tostring),
      id:("550e8400-e29b-41d4-a716-44665544010" + ($s|tostring)),
      server_received_at:"2026-07-21T06:00:00.000000Z",
      envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
      policy_revision:"0",local_security_revision:"0",
      projection:{body:("m" + ($s|tostring)),created_at:"2026-07-21T06:00:00.000000Z",
                  from_agent:"alice",to_agent:$to}};
    msg(1;"bob"), msg(2;"bob"), msg(3;"bob"), msg(5;"carol"), msg(6;"carol"),
    {type:"sync_pull_cursor",next_after:"6"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  bob_ids=$(storage_history demo | jq -r 'select(.to=="bob")|.id' | sed -n '1,2p')
  # shellcheck disable=SC2086
  storage_read_cursor_consume demo bob "$(storage_watch_tip demo:bob)" $bob_ids >/dev/null
  prepared=$(jq -nc '
    {type:"sync_read_context",min_available_seq:"0",current_seq:"6",
     local_agents:["alice","bob","carol"],
     members:[{member_id:"018f3f7e-0000-7000-8000-000000000020",name:"alice"},
              {member_id:"018f3f7e-0000-7000-8000-000000000021",name:"bob"},
              {member_id:"018f3f7e-0000-7000-8000-000000000022",name:"carol"}]}' |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  frontier() {
    printf '%s\n' "$prepared" | jq -r --arg m "$1" \
      'select(.type=="sync_read_frontier" and .member_id==$m)|.server_seq'
  }
  # alice has no mail: 1..3 are held and 4 is a hole with 5 held above it.
  [ "$(frontier 018f3f7e-0000-7000-8000-000000000020)" = 3 ]
  # bob read 1 and 2; 3 is his and unread.
  [ "$(frontier 018f3f7e-0000-7000-8000-000000000021)" = 2 ]
  # carol's unread mail is past the hole, so the hole is what stops her.
  [ "$(frontier 018f3f7e-0000-7000-8000-000000000022)" = 3 ]
}

_max_pull() {
  # $1 = status, $2 = to_agent: one message at the largest sequence.
  local message
  message=$(jq -nc --arg st "$1" --arg to "$2" '
    {type:"sync_pull_message",server_seq:"9223372036854775807",
     id:"550e8400-e29b-41d4-a716-446655440200",
     server_received_at:"2026-07-21T06:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:$st,
     policy_revision:"0",local_security_revision:"0"}
    + (if $st=="importable" then {projection:{body:"last",created_at:"2026-07-21T06:00:00.000000Z",
         from_agent:"alice",to_agent:$to}} else {reason:"fixture"} end)')
  printf '%s\n%s\n' "$message" '{"type":"sync_pull_cursor","next_after":"9223372036854775807"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
}

_max_prepare() {
  jq -nc '{type:"sync_read_context",min_available_seq:"9223372036854775806",
    current_seq:"9223372036854775807",local_agents:["bob"],
    members:[{member_id:"018f3f7e-0000-7000-8000-000000000010",name:"bob"}]}' |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 |
    jq -r 'select(.type=="sync_read_frontier")|.server_seq'
}

_rq_pull() {   # <first> <last>: importable messages first..last, alternating bob/carol
  jq -nc --argjson a "$1" --argjson b "$2" '
    range($a; $b + 1) as $s |
    {type:"sync_pull_message",server_seq:($s|tostring),
     id:("550e8400-e29b-41d4-a716-" + ("000000000000" + ($s|tostring))[-12:]),
     server_received_at:"2026-07-21T06:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{body:("m" + ($s|tostring)),created_at:"2026-07-21T06:00:00.000000Z",
                 from_agent:"alice",to_agent:(if $s % 2 == 0 then "bob" else "carol" end)}}'
  printf '{"type":"sync_pull_cursor","next_after":"%s"}\n' "$2"
}

_rq_prepare() {
  jq -nc '{type:"sync_read_context",min_available_seq:"0",current_seq:"8",
     local_agents:["bob","carol"],
     members:[{member_id:"018f3f7e-0000-7000-8000-000000000021",name:"bob"},
              {member_id:"018f3f7e-0000-7000-8000-000000000022",name:"carol"}]}' |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 |
    jq -c 'select(.type=="sync_read_frontier")' | LC_ALL=C sort
}

@test "read frontier: a message whose quarantine row was swept is held by its mapping, as before the sweep" {
  # A store filled before the #1966 sweep and drained part of the way: the same
  # messages, some with quarantine rows and some without. The frontier must not
  # depend on which.
  local before after db
  export AGMSG_SYNC_SWEEP_MS=0   # keep every quarantine row, as before the sweep
  _rq_pull 1 8 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" 'SELECT count(*) FROM sync_quarantine;' | tr -d '\r')" -eq 8 ]
  before=$(_rq_prepare)
  [ -n "$before" ]
  agmsg_sqlite "$db" "DELETE FROM sync_quarantine WHERE server_seq IN ('1','2','3','4');"
  [ "$(agmsg_sqlite "$db" 'SELECT count(*) FROM sync_quarantine;' | tr -d '\r')" -eq 4 ]
  after=$(_rq_prepare)
  [ "$after" = "$before" ]
}

@test "read-prepare finds each quarantine row by its sequence through the index, not by a scan" {
  # The statement that builds the held set asks, for every mapped message and
  # every roster sequence, whether a quarantine row has the same sequence. With
  # CAST(q.server_seq AS INTEGER) on the left that question could not use
  # UNIQUE(server_instance_id,remote_team_id,protocol_version,server_seq), so
  # each row walked the team's whole quarantine inside the write transaction:
  # 548 s on a 32,000-message store with half its quarantine swept, every send
  # failing meanwhile. The plan of the shipped statement is checked here, so a
  # rewrite that loses the index fails without a slow store.
  local db stmt plan
  _rq_pull 1 2 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  db=$(agmsg_db_path demo)
  stmt=$(awk '/^    INSERT INTO read_held\(seq,viol,to_agent,local_position,msg_id\)/{p=1}
              p{print}
              /^    SELECT seq,viol,to_agent,local_position,msg_id FROM joined;/{exit}' \
    "$SCRIPTS/drivers/storage/sqlite-sync.sh" |
    sed -e "s/\\\$tl/demo/g" -e "s/\\\$server/$SERVER_ID/g" -e "s/\\\$remote/$TEAM_ID/g" \
        -e "s/\\\$protocol/1/g" -e "s/\\\$generation/g/g")
  grep -Fq 'INSERT INTO read_held' <<<"$stmt"
  grep -Fq 'FROM joined;' <<<"$stmt"
  plan=$(sqlite3 "$db" "CREATE TEMP TABLE roster_read_seqs(server_seq INTEGER PRIMARY KEY);
    CREATE TEMP TABLE mb(v INTEGER);
    CREATE TEMP TABLE read_held(seq INTEGER NOT NULL,viol INTEGER NOT NULL,
      to_agent TEXT,local_position INTEGER,msg_id TEXT);
    EXPLAIN QUERY PLAN $stmt")
  # The two per-row lookups: by sequence, through the unique index.
  [ "$(grep -c 'SEARCH q USING INDEX sqlite_autoindex_sync_quarantine_2 (.*server_seq=?)' <<<"$plan")" -eq 2 ]
  refute grep -Eq 'SCAN q( |$)' <<<"$plan"
  # The held set above the lowest base is a range read of the two expression indexes, not a scan
  # of the history: that is what keeps a cycle's cost with the span and not with the store.
  grep -Fq 'USING INDEX sync_quarantine_seq_int' <<<"$plan"
  grep -Fq 'USING INDEX sync_messages_seq_int' <<<"$plan"
  refute grep -Eq 'SCAN m( |$)' <<<"$plan"
}

@test "read frontier at the largest sequence: a message that fails on its own still stops it" {
  # A held run that reaches 9223372036854775807 has no next sequence, so there
  # is no hole to bound it; the checks inside the run must still apply up to top.
  _max_pull malformed bob
  [ "$(_max_prepare)" = 9223372036854775806 ]
}

@test "read frontier at the largest sequence: the member's own unread mail stops it, and reading it lets it through" {
  _max_pull importable bob
  [ "$(_max_prepare)" = 9223372036854775806 ]
  storage_read_cursor_consume demo bob "$(storage_watch_tip demo:bob)" \
    "$(storage_history demo | jq -r 'select(.to=="bob")|.id')" >/dev/null
  [ "$(_max_prepare)" = 9223372036854775807 ]
}

@test "Stage-2 rename mismatch blocks remote frontier in either ordering" {
  local old_context new_context local_first_context prepared db member
  member=018f3f7e-0000-7000-8000-000000000010
  storage_send demo alice bob "local bob authority" >/dev/null
  old_context=$(jq -nc --arg member "$member" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:"0",local_agents:["bob"],
     members:[{member_id:$member,name:"bob"}]}')
  new_context=$(jq -nc --arg member "$member" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:"0",local_agents:["bob"],
     members:[{member_id:$member,name:"robert"}]}')
  local_first_context=$(jq -nc --arg member "$member" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:"0",local_agents:["robert"],
     members:[{member_id:$member,name:"bob"}]}')

  printf '%s\n' "$old_context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  prepared=$(printf '%s\n' "$new_context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$prepared" | jq -r 'select(.type=="sync_read_blocked")|.reason')" = \
    member-name-mismatch ]
  [ "$(printf '%s\n' "$prepared" | jq -s '[.[]|select(.type=="sync_read_frontier")]|length')" -eq 0 ]

  db=$(agmsg_db_path demo)
  agmsg_sqlite "$db" "UPDATE events SET to_agent='robert' WHERE team='demo' AND to_agent='bob';" >/dev/null
  agmsg_sqlite "$db" "UPDATE sync_read_members SET agent='robert',
    name_mismatch=CASE WHEN remote_agent='robert' THEN 0 ELSE 1 END
    WHERE local_team='demo' AND member_id='$member';" >/dev/null
  prepared=$(printf '%s\n' "$local_first_context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$prepared" | jq -r 'select(.type=="sync_read_blocked")|.reason')" = \
    member-name-mismatch ]
  [ "$(printf '%s\n' "$prepared" | jq -s '[.[]|select(.type=="sync_read_frontier")]|length')" -eq 0 ]
}

@test "Stage-2 initial remote name without local authority is blocked" {
  local context prepared member
  member=018f3f7e-0000-7000-8000-000000000010
  storage_send demo bob alice "local alice only" >/dev/null
  storage_send demo alice bob "remote projection cannot self-authorize bob" >/dev/null
  context=$(jq -nc --arg member "$member" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:"0",local_agents:["alice"],
     members:[{member_id:$member,name:"bob"}]}')
  prepared=$(printf '%s\n' "$context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$prepared" | jq -r 'select(.type=="sync_read_blocked")|.reason')" = \
    member-name-mismatch ]
  [ "$(printf '%s\n' "$prepared" | jq -s '[.[]|select(.type=="sync_read_frontier" or .type=="sync_read_exact")]|length')" -eq 0 ]
}

@test "Stage-2 exact limit block persists while the frontier stays where it was refused, and an operator unblock still clears it" {
  local context member db result prepared
  member=018f3f7e-0000-7000-8000-000000000010
  storage_send demo alice bob "local bob authority" >/dev/null
  context=$(jq -nc --arg member "$member" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:"0",local_agents:["bob"],
     members:[{member_id:$member,name:"bob"}]}')
  printf '%s\n' "$context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  result=$(jq -nc --arg member "$member" '
    {type:"sync_read_block",member_id:$member,reason:"read-state-limit-exceeded"}' |
    storage_sync_block_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.reason')" = read-state-limit-exceeded ]
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT blocked_reason FROM sync_read_members WHERE member_id='$member';" | tr -d '\r')" = \
    read-state-limit-exceeded ]
  prepared=$(printf '%s\n' "$context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$prepared" | jq -r 'select(.type=="sync_read_blocked")|.reason')" = \
    read-state-limit-exceeded ]
  result=$(jq -nc --arg member "$member" '{type:"sync_read_unblock",member_id:$member}' |
    storage_sync_unblock_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.type')" = sync_read_unblocked ]
  prepared=$(printf '%s\n' "$context" |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$prepared" | jq -s '[.[]|select(.type=="sync_read_frontier")]|length')" -eq 1 ]
}

# Exact-read limit recovery (#2467). Messages 1..N go to bob (and, for _xl_pull2, alternate
# bob/carol); a member is refused with a small limit, then reads the message that held it back.
_xl_bob=018f3f7e-0000-7000-8000-000000000021
_xl_carol=018f3f7e-0000-7000-8000-000000000022
_xl_pull() {   # <last> [alternate]: importable messages 1..last to bob, or alternating bob/carol
  jq -nc --argjson b "$1" --arg alt "${2:-}" '
    range(1; $b + 1) as $s |
    {type:"sync_pull_message",server_seq:($s|tostring),
     id:("550e8400-e29b-41d4-a716-" + ("000000000000" + ($s|tostring))[-12:]),
     server_received_at:"2026-07-21T06:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{body:("m" + ($s|tostring)),created_at:"2026-07-21T06:00:00.000000Z",
                 from_agent:"alice",
                 to_agent:(if $alt == "" or $s % 2 == 0 then "bob" else "carol" end)}}' |
    { cat; printf '{"type":"sync_pull_cursor","next_after":"%s"}\n' "$1"; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
}
_xl_read() {   # <agent> <body>...: mark those messages read
  local agent="$1" body id; shift
  for body in "$@"; do
    id=$(storage_history demo | jq -r --arg b "$body" --arg a "$agent" 'select(.to==$a and .body==$b)|.id')
    [ -n "$id" ]
    storage_read_cursor_consume demo "$agent" "$(storage_watch_tip "demo:$agent")" "$id" >/dev/null
  done
}
_xl_prepare() {   # <current_seq>
  jq -nc --arg cur "$1" --arg b "$_xl_bob" --arg c "$_xl_carol" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:$cur,
     local_agents:["bob","carol"],
     members:[{member_id:$b,name:"bob"},{member_id:$c,name:"carol"}]}' |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1
}
_xl_block() {   # <member> <limit>
  jq -nc --arg m "$1" --argjson l "$2" \
    '{type:"sync_read_block",member_id:$m,reason:"read-state-limit-exceeded",limit:$l}' |
    storage_sync_block_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
}
_xl_blocked() { printf '%s\n' "$1" | jq -r 'select(.type=="sync_read_blocked")|.member_id' | LC_ALL=C sort | paste -sd, -; }
_xl_frontier() { printf '%s\n' "$1" | jq -r --arg m "$2" 'select(.type=="sync_read_frontier" and .member_id==$m)|.server_seq'; }

@test "exact limit: a refused member is sent again by itself once it reads the message that held it back (#2467)" {
  local prepared db
  _xl_pull 6
  _xl_read bob m2 m3 m4 m5 m6
  prepared=$(_xl_prepare 6)
  [ "$(_xl_frontier "$prepared" "$_xl_bob")" = 0 ]
  _xl_block "$_xl_bob" 3
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT blocked_frontier||' '||blocked_limit FROM sync_read_members WHERE member_id='$_xl_bob';" | tr -d '\r')" = "0 3" ]
  prepared=$(_xl_prepare 6)
  [ "$(_xl_blocked "$prepared")" = "$_xl_bob" ]
  [ -z "$(_xl_frontier "$prepared" "$_xl_bob")" ]
  # No command is run: reading the held message is all it takes.
  _xl_read bob m1
  prepared=$(_xl_prepare 6)
  [ -z "$(_xl_blocked "$prepared")" ]
  [ "$(_xl_frontier "$prepared" "$_xl_bob")" = 6 ]
  [ "$(agmsg_sqlite "$db" "SELECT COALESCE(blocked_reason,'-')||COALESCE(blocked_frontier,'-') FROM sync_read_members WHERE member_id='$_xl_bob';" | tr -d '\r')" = "--" ]
}

@test "exact limit: refused again it stays out until its frontier moves again, and a move that leaves it over the limit does not let it through (#2467)" {
  local prepared
  _xl_pull 8
  _xl_read bob m3 m4 m5 m6 m7 m8
  _xl_prepare 8 >/dev/null
  _xl_block "$_xl_bob" 3
  # m1 read: the frontier moves to 1, but six exact reads above it are still over the limit of 3.
  _xl_read bob m1
  prepared=$(_xl_prepare 8)
  [ "$(_xl_blocked "$prepared")" = "$_xl_bob" ]
  # m2 read: under the limit, sent again; the server refuses again (another member's reads, say).
  _xl_read bob m2
  prepared=$(_xl_prepare 8)
  [ "$(_xl_frontier "$prepared" "$_xl_bob")" = 8 ]
  _xl_block "$_xl_bob" 3
  # Nothing moved since that refusal: every later cycle leaves it out, so it is not refused again
  # and again.
  prepared=$(_xl_prepare 8)
  [ "$(_xl_blocked "$prepared")" = "$_xl_bob" ]
  prepared=$(_xl_prepare 8)
  [ "$(_xl_blocked "$prepared")" = "$_xl_bob" ]
  [ -z "$(_xl_frontier "$prepared" "$_xl_bob")" ]
}

@test "exact limit: exactly as many exact reads as the limit is accepted, so the member is sent again (#2467)" {
  local prepared
  _xl_pull 7
  _xl_read bob m2 m3 m5 m6 m7
  _xl_prepare 7 >/dev/null
  _xl_block "$_xl_bob" 3
  # m1 read: the frontier moves to 3 (held at m4), leaving m5, m6, m7: three exact reads, which
  # the server accepts for a limit of 3.
  _xl_read bob m1
  prepared=$(_xl_prepare 7)
  [ -z "$(_xl_blocked "$prepared")" ]
  [ "$(_xl_frontier "$prepared" "$_xl_bob")" = 3 ]
  [ "$(printf '%s\n' "$prepared" | jq -s '[.[]|select(.type=="sync_read_exact")]|length')" -eq 3 ]
}

@test "exact limit: two refused members recover each on its own read (#2467)" {
  local prepared
  # bob gets the even messages, carol the odd ones; each leaves its first one unread.
  _xl_pull 12 alternate
  _xl_read bob m4 m6 m8 m10 m12
  _xl_read carol m3 m5 m7 m9 m11
  _xl_prepare 12 >/dev/null
  _xl_block "$_xl_bob" 3
  _xl_block "$_xl_carol" 3
  prepared=$(_xl_prepare 12)
  [ "$(_xl_blocked "$prepared")" = "$_xl_bob,$_xl_carol" ]
  _xl_read bob m2
  prepared=$(_xl_prepare 12)
  [ "$(_xl_blocked "$prepared")" = "$_xl_carol" ]
  [ -n "$(_xl_frontier "$prepared" "$_xl_bob")" ]
  _xl_read carol m1
  prepared=$(_xl_prepare 12)
  [ -z "$(_xl_blocked "$prepared")" ]
  [ "$(_xl_frontier "$prepared" "$_xl_carol")" = 12 ]
}

@test "exact limit: a member refused under a build without the new columns recovers on the first cycle after the update (#2467)" {
  local prepared db
  _xl_pull 6
  _xl_read bob m2 m3 m4 m5 m6
  _xl_prepare 6 >/dev/null
  # The older build's refusal, then the member read the held message, and the stored answer was
  # worked out again (still refused, under that build) and is current: the next cycle would reuse it.
  db=$(agmsg_db_path demo)
  agmsg_sqlite "$db" "UPDATE sync_read_members SET blocked_reason='read-state-limit-exceeded' WHERE member_id='$_xl_bob';" >/dev/null
  _xl_read bob m1
  _xl_prepare 6 >/dev/null
  agmsg_sqlite "$db" "UPDATE sync_read_members SET blocked_reason='read-state-limit-exceeded' WHERE member_id='$_xl_bob';
    ALTER TABLE sync_read_members DROP COLUMN blocked_frontier;
    ALTER TABLE sync_read_members DROP COLUMN blocked_limit;
    DELETE FROM storage_metadata WHERE key='sync_schema_rev';
    UPDATE sync_read_mark SET n=(SELECT n FROM sync_read_dirty WHERE local_team='demo'),
      n_low=(SELECT n_low FROM sync_read_dirty WHERE local_team='demo');" >/dev/null
  # The update: the next cycle adds the columns, sets the stored answer aside, and sends the member.
  prepared=$(_xl_prepare 6)
  [ -z "$(_xl_blocked "$prepared")" ]
  [ "$(_xl_frontier "$prepared" "$_xl_bob")" = 6 ]
  [ "$(agmsg_sqlite "$db" "SELECT count(*) FROM pragma_table_info('sync_read_members') WHERE name IN ('blocked_frontier','blocked_limit');" | tr -d '\r')" = 2 ]
}

@test "exact limit: a block request with a malformed limit is refused and writes nothing (#2467)" {
  local db
  _xl_pull 2
  _xl_prepare 2 >/dev/null
  local bad rc
  for bad in '"4096; DROP"' 0 -1 4096.5 1000000000; do
    rc=0
    jq -nc --arg m "$_xl_bob" --argjson l "$bad" \
      '{type:"sync_read_block",member_id:$m,reason:"read-state-limit-exceeded",limit:$l}' |
      storage_sync_block_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 13 ]
  done
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT COALESCE(blocked_reason,'-') FROM sync_read_members WHERE member_id='$_xl_bob';" | tr -d '\r')" = "-" ]
}

# A store that predates the event log keeps its history in the legacy `messages`
# table; nothing writes that table any more, and the phase-3 adoption marked
# every row delivered. Connecting such a team has to upload that history — the
# failure mode is silent (zero candidates, no error), so it is pinned here.
_seed_legacy_history() {
  local db; db=$(agmsg_db_path demo)
  # An old store also predates the schema-revision stamp (#1001): reset it,
  # or the simulated pre-cursor store would fast-path around the adoption
  # this seeder exists to exercise. No product path deletes the marker; only
  # this simulation does.
  agmsg_sqlite "$db" "
    PRAGMA user_version=0;
    DELETE FROM storage_metadata WHERE key='read_cursor_v1';
    INSERT INTO messages(team,from_agent,to_agent,body,created_at) VALUES
      ('demo','alice','bob','legacy one','2026-01-01T00:00:00Z'),
      ('demo','bob','alice','legacy two','2026-01-02T00:00:00Z'),
      ('demo','alice','bob','legacy three','2026-01-03T00:00:00Z');
  " >/dev/null
  # The new build initialising an old store: this is what marks them delivered.
  storage_init demo >/dev/null
}

@test "sync contract: a legacy-only team pushes its whole history, in order" {
  _seed_legacy_history
  local out positions
  out=$(prepare_push)
  [ "$(printf '%s\n' "$out" | jq -s '[.[] | select(.type=="sync_push_candidate")] | length')" -eq 3 ]
  positions=$(printf '%s\n' "$out" | jq -rs '[.[] | select(.type=="sync_push_candidate") | .local_id] | join(",")')
  [ "$positions" = "1,2,3" ]
}

@test "sync contract: pushing a legacy-only team twice is byte-identical" {
  _seed_legacy_history
  local first second
  first=$(prepare_push)
  second=$(prepare_push)
  # Non-vacuity first: two empty pages are byte-identical too, and that would
  # pass this test while proving nothing about wire id stability.
  [ "$(printf '%s\n' "$first" | jq -s '[.[] | select(.type=="sync_push_candidate")] | length')" -eq 3 ]
  [ "$first" = "$second" ]
}

@test "sync contract: projecting legacy history does not resurface it as unread" {
  _seed_legacy_history
  local before after
  before=$(storage_list_unread demo bob | wc -l)
  # Non-vacuity: the projection must actually have happened, or "the inbox did
  # not change" is trivially true and this guards nothing.
  [ "$(prepare_push | jq -s '[.[] | select(.type=="sync_push_candidate")] | length')" -eq 3 ]
  after=$(storage_list_unread demo bob | wc -l)
  [ "$before" = "$after" ]
  [ "$after" -eq 0 ]
}

@test "sync contract: a legacy history acknowledged once is never offered again" {
  _seed_legacy_history
  local candidates acks result second
  candidates=$(prepare_push)
  # The server stores each blob under its wire id and answers with a sequence.
  acks=$(printf '%s\n' "$candidates" | jq -c '
    select(.type=="sync_push_candidate")
    | {type:"sync_push_ack",local_position,id,
       server_seq:((.local_position|tonumber)+1000000000|tostring),
       disposition:"stored"}')
  result=$(printf '%s\n' "$acks" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = "-999999997" ]

  # Connecting again offers nothing: this is what "doing it twice leaves the
  # server unchanged" means locally, and it holds because the reservation keyed
  # on the projected position carries the same wire id both times.
  second=$(prepare_push)
  [ "$(printf '%s\n' "$second" | jq -s '[.[] | select(.type=="sync_push_candidate")] | length')" -eq 0 ]
}

# Feeds one hand-built ack through reconcile in THIS shell. Going through
# `bash -c` would start a shell where the driver functions are undefined, and
# the 127 that produces looks exactly like the rejection being asserted.
_reconcile_one_ack() {
  local pos="$1" seq="$2"
  printf '{"type":"sync_push_ack","local_position":"%s","id":"%s","server_seq":"%s","disposition":"stored"}\n' \
    "$pos" "00000000-0000-4000-8000-000000000000" "$seq" \
    | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1
}

# The #780 guard, on the ACK path. The existing "two JSON values on one line"
# test drives `sync_pull_message`, so the same guard on reconcile was carried by
# nothing: a second value on the line would emit a second full set of
# assignments, `jq_ok` included, and the last one would win.
@test "sync contract: reconcile refuses two JSON values on one ack line (#780)" {
  _seed_legacy_history
  prepare_push >/dev/null
  local one two
  one='{"type":"sync_push_ack","local_position":"1","id":"00000000-0000-4000-8000-000000000000","server_seq":"1","disposition":"stored"}'
  # Second value hides a different position on the same line.
  two='{"type":"sync_push_ack","local_position":"2","id":"00000000-0000-4000-8000-000000000001","server_seq":"2","disposition":"stored"}'
  # Drive it in THIS shell, for the reason _reconcile_one_ack documents: a 127
  # from an undefined function would look like the rejection being asserted.
  run printf_two_acks_through_reconcile "$one" "$two"
  [ "$status" -eq 13 ]
}

printf_two_acks_through_reconcile() {
  printf '%s %s\n' "$1" "$2" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1
}

# `@sh` turns an ARRAY into a list of shell WORDS, so an array-typed field does
# not merely slip past the whitelist -- it changes what `eval` is handed.
# `"local_position": ["1","<name>"]` expands to `pos='1' '<name>'`, which is a
# command-prefix assignment: it RUNS `<name>`, leaves `pos` holding the previous
# line's value, and still reaches `jq_ok=1`, so the line is accepted.
#
# Two assertions, because "refused" and "did not execute" are different claims
# and only one of them is about the exit status.
@test "sync contract: an array-typed ack field is refused and does not execute (#780)" {
  _seed_legacy_history
  prepare_push >/dev/null
  local marker shim good
  marker="$BATS_TEST_TMPDIR/executed"
  shim="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$shim"
  printf '#!/bin/sh\ntouch %s\n' "$marker" > "$shim/agmsg-exec-probe"
  chmod +x "$shim/agmsg-exec-probe"

  # The probe must be runnable, or "it did not run" proves nothing.
  PATH="$shim:$PATH" agmsg-exec-probe
  [ -f "$marker" ]
  rm -f "$marker"

  good='{"type":"sync_push_ack","local_position":"1","id":"00000000-0000-4000-8000-000000000000","server_seq":"1","disposition":"stored"}'
  run _reconcile_array_position "$good"
  # Execution first: it is the more severe of the two claims, and asserting the
  # exit status ahead of it would stop the test before this ever ran.
  refute test -f "$marker"
  [ "$status" -eq 13 ]
}

_reconcile_array_position() {
  local bad
  bad='{"type":"sync_push_ack","local_position":["1","agmsg-exec-probe"],"id":"00000000-0000-4000-8000-000000000001","server_seq":"2","disposition":"stored"}'
  # PATH is exported for the WHOLE function, not prefixed to `printf`. A prefix
  # assignment would scope it to the left side of the pipe, while the `eval` that
  # could run the probe is on the right -- so the "did not execute" assertion
  # would hold because the probe was unreachable, not because nothing ran it.
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf '%s\n%s\n' "$1" "$bad" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1
}

# The sentinel, driven the only way that can fail. A single unparseable line is
# caught anyway -- with no assignments the fields are empty and the position
# whitelist refuses "" -- so the shape that separates a working sentinel from a
# broken one is a GOOD line followed by a BAD one: without it the bad line
# silently re-uses the good line's position, wire id and sequence, and is
# counted a second time.
@test "sync contract: an unparseable ack line does not inherit the previous line (#780)" {
  _seed_legacy_history
  prepare_push >/dev/null
  local good
  good='{"type":"sync_push_ack","local_position":"1","id":"00000000-0000-4000-8000-000000000000","server_seq":"1","disposition":"stored"}'
  run _reconcile_good_then_garbage "$good"
  [ "$status" -eq 13 ]
}

_reconcile_good_then_garbage() {
  printf '%s\n{not json\n' "$1" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1
}

# The wire-id check stopped being a `grep -Eq '^[0-9a-f-]{36}$'` and became two
# builtin `case` patterns. Same whitelist or not is the question, and `$wire`
# goes straight into SQL, so it is asked with the shapes that separate the two:
# right length wrong charset, right charset wrong length, and an injection that
# is neither.
@test "sync contract: an ack wire id stays a whitelist after the grep was removed" {
  _seed_legacy_history
  prepare_push >/dev/null
  local bad
  for bad in \
    "00000000-0000-4000-8000-00000000000" \
    "00000000-0000-4000-8000-0000000000000" \
    "00000000-0000-4000-8000-00000000000g" \
    "00000000-0000-4000-8000-00000000000'" \
    "'; DROP TABLE sync_messages; --" \
    "" \
    "00000000-0000-4000-8000-0000000000 0"; do
    run _reconcile_one_ack_wire "$bad"
    [ "$status" -eq 13 ]
  done
}

_reconcile_one_ack_wire() {
  printf '{"type":"sync_push_ack","local_position":"1","id":"%s","server_seq":"1","disposition":"stored"}\n' \
    "$1" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1
}

@test "sync contract: an ack position stays a whitelist after allowing negatives" {
  # local_position is interpolated straight into SQL, so widening it to accept
  # projected (negative) positions must not widen it to anything else.
  _seed_legacy_history
  prepare_push >/dev/null
  local bad
  for bad in "-" "" "1;DROP TABLE events" "-1 OR 1=1" "--1" "1-1" "0x10" " 1" "+1" "1.0"; do
    run _reconcile_one_ack "$bad" 1
    # 13 specifically: a "command not found" 127 would also be non-zero and
    # would pass a laxer check while testing nothing.
    [ "$status" -eq 13 ]
  done
  # A server sequence is assigned by the server and is never negative, so it
  # did not get the same widening.
  run _reconcile_one_ack -999999999 -1
  [ "$status" -eq 13 ]
  # The events table is still there: nothing above reached a statement.
  [ "$(agmsg_sqlite "$(agmsg_db_path demo)" "SELECT COUNT(*) FROM events;" | tr -d '\r')" -gt 0 ]
}

# The legacy `messages` table is a read interface other software still opens
# (#689). A message that arrives from another machine lands here and nowhere
# else, so mirroring only local sends would leave those readers seeing one side
# of a conversation -- and the side they could not see is the reason this was
# worth doing at all.
@test "sync contract: a pulled message is mirrored into the legacy table, once" {
  local remote page db
  remote=$(jq -nc '
    {type:"sync_pull_message",server_seq:"1",
     id:"550e8400-e29b-41d4-a716-4466554400a1",
     server_received_at:"2026-07-20T13:00:01.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"arrived from elsewhere",created_at:"2026-07-20T13:00:01.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"arrived from elsewhere",created_at:"2026-07-20T13:00:01.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n' "$remote" '{"type":"sync_pull_cursor","next_after":"1"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null

  db=$(agmsg_db_path demo)
  # Visible to a reader of the legacy table — queried the way such a reader
  # would, with no agmsg code in between.
  [ "$(sqlite3 "$db" "SELECT count(*) FROM messages WHERE body='arrived from elsewhere';" | tr -d '\r')" -eq 1 ]
  # And linked, so the readers that union the two tables see one message.
  [ "$(sqlite3 "$db" "SELECT count(*) FROM events e JOIN messages m ON m.id=e.legacy_id WHERE e.type='message_sent' AND e.body='arrived from elsewhere';" | tr -d '\r')" -eq 1 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="arrived from elsewhere")]|length')" -eq 1 ]
  [ "$(storage_list_unread demo bob | jq -s '[.[]|select(.body=="arrived from elsewhere")]|length')" -eq 1 ]

  # Re-applying the same durable page must not add a second legacy row either.
  # The event is guarded against duplication; the mirror has to inherit that
  # guard rather than carry its own copy of it.
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(sqlite3 "$db" "SELECT count(*) FROM messages WHERE body='arrived from elsewhere';" | tr -d '\r')" -eq 1 ]
}

# Regression: a successful apply used to leave storage-sync-driver.sh's own
# AGMSG_SQLITE_OUTCOME_FILE (a bare `mktemp`, default name) on disk forever.
# storage_sync_apply_pull sets its OWN `trap ... EXIT INT TERM HUP` for its sql
# file partway through, and bash traps for one signal replace the previous
# handler rather than stacking -- so the driver's outer trap, installed before
# calling into here, was silently discarded on every call that reached this
# function, not only on a crash or a kill. Run through the real driver
# process (not a direct function call, like every other test in this file) so
# this exercises the exact trap that was lost.
@test "sync contract: a successful apply through the real driver process does not leak its own outcome file" {
  # No override surface added to the driver for this: a `mktemp` wrapper is
  # put ahead of it on PATH instead, recording the one BARE (no-template)
  # call -- storage-sync-driver.sh's own AGMSG_SQLITE_OUTCOME_FILE -- while
  # passing every call through to the real mktemp unchanged, templated ones
  # (sqlite-sync.sh's own sql/jq temp files) included. Scanning the real
  # system temp directory for an unrelated bare-named file afterward cannot
  # be done reliably on a shared machine, and a bare `mktemp` ignores
  # $TMPDIR entirely on macOS, so redirecting TMPDIR would not even reach
  # the real leak this regresses (that leak landed in the real $TMPDIR on
  # macOS too).
  local wrap_dir real_mktemp bare_log outcome_file remote page
  wrap_dir="$(mktemp -d)"
  real_mktemp="$(command -v mktemp)"
  bare_log="$wrap_dir/bare.log"
  cat > "$wrap_dir/mktemp" <<EOF
#!/usr/bin/env bash
if [ "\$#" -eq 0 ]; then
  result="\$("$real_mktemp")" || exit 1
  printf '%s\n' "\$result" >> "$bare_log"
  printf '%s\n' "\$result"
else
  exec "$real_mktemp" "\$@"
fi
EOF
  chmod +x "$wrap_dir/mktemp"
  remote=$(jq -nc '
    {type:"sync_pull_message",server_seq:"1",
     id:"550e8400-e29b-41d4-a716-4466554400a2",
     server_received_at:"2026-07-20T13:00:01.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"driver process apply",created_at:"2026-07-20T13:00:01.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"driver process apply",created_at:"2026-07-20T13:00:01.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n' "$remote" '{"type":"sync_pull_cursor","next_after":"1"}')
  # 3>&- 4>&-: fd 3 is bats' own TAP pipe under this runner; a subprocess that
  # inherits it (here, through the pipeline inside the `bash -c`) holds it
  # open past this test, which is what broke every test after this one the
  # first time (`3: Bad file descriptor`, from a later test's own `run`
  # finding fd 3 already gone).
  run env PATH="$wrap_dir:$PATH" bash -c \
    'printf "%s" "$1" | "$2" apply demo "$3" "$4" 1' \
    _ "$page" "$SCRIPTS/internal/storage-sync-driver.sh" "$SERVER_ID" "$TEAM_ID" 3>&- 4>&-
  [ "$status" -eq 0 ]
  [ -s "$bare_log" ]
  # Exactly one bare mktemp call is expected (the outcome file). More than
  # one would mean this wrapper, or the driver's own behavior, changed in a
  # way this test no longer accounts for -- not something to average over.
  [ "$(wc -l < "$bare_log" | tr -d ' ')" -eq 1 ]
  outcome_file="$(cat "$bare_log")"
  [ ! -e "$outcome_file" ]
}

# A partial commit is the failure this batch has to be incapable of. It now
# spans the event, its legacy mirror, the sync mapping and the transport cursor,
# and the CLI's default is to report a statement error and keep going — so
# without -bail a failing mirror still reaches COMMIT and leaves an event with
# no copy, plus a cursor that says the page was applied. A non-zero exit
# afterwards does not undo any of that.
#
# Success and replay tests cannot see this; only a forced failure inside the
# batch can.
@test "sync contract: a failure inside the apply commits nothing (#689)" {
  local first second db before_cursor
  db=$(agmsg_db_path demo)

  # Apply one page for real first, so the sync mapping and the transport cursor
  # hold a value that a partial commit could move. Asserting against a store
  # where they do not exist yet cannot tell "did not advance" from "was never
  # there".
  first=$(jq -nc '
    {type:"sync_pull_message",server_seq:"1",
     id:"550e8400-e29b-41d4-a716-4466554400c1",
     server_received_at:"2026-07-20T13:00:01.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"first arrival",created_at:"2026-07-20T13:00:01.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"first arrival",created_at:"2026-07-20T13:00:01.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  printf '%s\n%s\n' "$first" '{"type":"sync_pull_cursor","next_after":"1"}' \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  before_cursor=$(sqlite3 "$db" "SELECT transport_cursor FROM sync_bindings WHERE local_team='demo';" | tr -d '\r')
  [ -n "$before_cursor" ]

  # Now make the mirror — and only the mirror — fail. Removing the table does
  # not work: storage_init recreates it before the batch runs, so the mirror
  # succeeds and the test proves nothing. A trigger survives that and aborts
  # exactly the statement under test.
  sqlite3 "$db" "CREATE TRIGGER block_mirror BEFORE INSERT ON messages
                 BEGIN SELECT RAISE(ABORT,'mirror blocked for this test'); END;"

  second=$(jq -nc '
    {type:"sync_pull_message",server_seq:"2",
     id:"550e8400-e29b-41d4-a716-4466554400c2",
     server_received_at:"2026-07-20T13:00:02.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"must not survive",created_at:"2026-07-20T13:00:02.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"must not survive",created_at:"2026-07-20T13:00:02.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  local rc=0
  printf '%s\n%s\n' "$second" '{"type":"sync_pull_cursor","next_after":"2"}' \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]

  # All three, not just the event. Asserting the event alone would also pass for
  # an implementation that deleted the event afterwards and left the mapping and
  # the cursor advanced -- which is the state that silently loses a message.
  [ "$(sqlite3 "$db" "SELECT count(*) FROM events WHERE body='must not survive';" | tr -d '\r')" -eq 0 ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM sync_messages WHERE wire_id='550e8400-e29b-41d4-a716-4466554400c2';" | tr -d '\r')" -eq 0 ]
  [ "$(sqlite3 "$db" "SELECT transport_cursor FROM sync_bindings WHERE local_team='demo';" | tr -d '\r')" = "$before_cursor" ]
}

# The other direction of the same correspondence. A row that was in the legacy
# table before any of this gets projected into the event log when a team is
# prepared for push; if that projection does not record which legacy row it is,
# the readers see the message from both branches and list it twice — the
# duplicate this change exists to remove, arriving from the other side.
@test "sync contract: a projected legacy row is not listed twice (#689)" {
  local db
  db=$(agmsg_db_path demo)
  sqlite3 "$db" "INSERT INTO messages (team,from_agent,to_agent,body,created_at)
                 VALUES ('demo','carol','bob','older than the event log','2026-07-01T00:00:00Z');"
  local legacy_id
  legacy_id=$(sqlite3 "$db" "SELECT id FROM messages WHERE body='older than the event log';" | tr -d '\r')

  prepare_push >/dev/null

  # Projected, and carrying the link back to the row it came from.
  [ "$(sqlite3 "$db" "SELECT COALESCE(legacy_id,-1) FROM events WHERE type='message_sent' AND body='older than the event log';" | tr -d '\r')" = "$legacy_id" ]

  # And therefore counted once by each reader.
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="older than the event log")]|length')" -eq 1 ]
  [ "$(storage_list_unread demo bob | jq -s '[.[]|select(.body=="older than the event log")]|length')" -eq 1 ]
}

# The single read is only possible because the shell `eval`s what jq emits, so
# the safety of that eval is this change's load-bearing claim. `@sh` is jq's
# shell-quoting filter and exists for exactly this — but a claim about a
# quoting filter is worth what its adversarial case is worth, and there was no
# adversarial case here before.
#
# The body carries every character class a shell acts on: command substitution
# in both spellings, a quote, a semicolon with a destructive command behind it,
# a backslash. Plus the tab and the newline, which is the other half — a reader
# that joined the fields with a delimiter would split this body into pieces.
#
# Asserted from both ends: nothing executed, and the value arrived unchanged.
# Either one alone passes for an implementation that is wrong in the other
# direction — a mangled body proves no injection, and a safe eval says nothing
# about whether the tab survived.
@test "sync contract: a projection body reaches the store verbatim, whatever it contains" {
  local canary body remote db got
  canary="$BATS_TEST_TMPDIR/should-not-exist"
  body="it's \$(touch $canary) \`touch $canary\`; rm -rf . \\ end
second line	after a tab"

  remote=$(jq -nc --arg b "$body" '
    {type:"sync_pull_message",server_seq:"1",
     id:"550e8400-e29b-41d4-a716-4466554400d1",
     server_received_at:"2026-07-20T13:00:01.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:$b,created_at:"2026-07-20T13:00:01.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:$b,created_at:"2026-07-20T13:00:01.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  printf '%s\n%s\n' "$remote" '{"type":"sync_pull_cursor","next_after":"1"}' \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null

  [ ! -e "$canary" ]

  db=$(agmsg_db_path demo)
  # Reached through the wire mapping rather than by matching on the body, which
  # is the value under test and cannot also be the key that finds it.
  got=$(sqlite3 "$db" "SELECT e.body FROM events e JOIN sync_messages m
          ON m.local_id=e.id
        WHERE m.wire_id='550e8400-e29b-41d4-a716-4466554400d1';" | tr -d '\r')
  [ "$got" = "$body" ]
}

# Every line of a page now carries a next_after, not just the cursor line,
# because all the fields are read in one pass. So the cursor has to be taken
# from the line whose TYPE says it is the cursor — assigning it from whatever
# the last read produced lets a message line arriving afterwards blank it, and
# the apply then either fails with no cursor or rewinds the transport.
#
# Position is not significant in the format, and this is the assertion that
# says so.
@test "sync contract: a message line after the cursor line does not blank the cursor" {
  local remote db
  db=$(agmsg_db_path demo)
  remote=$(jq -nc '
    {type:"sync_pull_message",server_seq:"9",
     id:"550e8400-e29b-41d4-a716-4466554400d2",
     server_received_at:"2026-07-20T13:00:09.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"after the cursor",created_at:"2026-07-20T13:00:09.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"after the cursor",created_at:"2026-07-20T13:00:09.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  printf '%s\n%s\n' '{"type":"sync_pull_cursor","next_after":"9"}' "$remote" \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null

  [ "$(sqlite3 "$db" "SELECT transport_cursor FROM sync_bindings WHERE local_team='demo';" | tr -d '\r')" = 9 ]
}

# A line jq cannot parse produces NO output, and an eval of nothing is not an
# error — it leaves every field holding the previous line's value. So the read
# has to say whether it happened, and the last thing jq emits is that flag.
#
# The garbage line is placed AFTER the cursor line on purpose. Before it, the
# stale fields still say "sync_pull_message" and the page fails at the end for
# want of a cursor, so the bug is invisible. After it, the stale fields say
# "sync_pull_cursor", the loop skips the line as if it had been one, and the
# page COMMITS — an unparseable line accepted as a page terminator.
# Every field of a pulled line reaches `eval` through `@sh`, and `@sh` emits one
# quoted word per element of an ARRAY. A line of several words is an assignment
# prefixed to a COMMAND, so an array-valued field both fails to assign -- leaving
# the previous value in place -- and gets a word from the input resolved and run.
# This input comes from the sync server.
#
# Two claims, asserted separately because they fail separately, and the more
# severe one first: nothing from the line ran, and the page was refused.
@test "sync contract: an array-valued pull field is refused and does not execute" {
  local marker shim rc=0 bad
  marker="$BATS_TEST_TMPDIR/executed"
  shim="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$shim"
  printf '#!/bin/sh\ntouch %s\n' "$marker" > "$shim/agmsg-exec-probe"
  chmod +x "$shim/agmsg-exec-probe"

  # The probe has to be runnable, or "it did not run" would hold because it was
  # unreachable and this test would pass against any implementation.
  PATH="$shim:$PATH" agmsg-exec-probe
  [ -f "$marker" ]
  rm -f "$marker"

  bad=$(jq -nc '
    {type:["sync_pull_message","agmsg-exec-probe"],server_seq:"4",
     id:"550e8400-e29b-41d4-a716-4466554400d9",
     server_received_at:"2026-07-20T13:00:04.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"array field",created_at:"2026-07-20T13:00:04.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"array field",created_at:"2026-07-20T13:00:04.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  # Exported, not prefixed: a prefix assignment would scope PATH to the left of
  # the pipe, while the `eval` that could run the probe is on the right.
  export PATH="$shim:$PATH"
  printf '%s\n' "$bad" \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null 2>&1 || rc=$?

  refute test -f "$marker"
  [ "$rc" -ne 0 ]
}

@test "sync contract: an unparseable line fails the page, wherever it sits" {
  local remote db rc=0
  db=$(agmsg_db_path demo)
  remote=$(jq -nc '
    {type:"sync_pull_message",server_seq:"4",
     id:"550e8400-e29b-41d4-a716-4466554400d3",
     server_received_at:"2026-07-20T13:00:04.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"before the garbage",created_at:"2026-07-20T13:00:04.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"before the garbage",created_at:"2026-07-20T13:00:04.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  printf '%s\n%s\n%s\n' "$remote" '{"type":"sync_pull_cursor","next_after":"4"}' \
    'this is not json' \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]
  # And nothing from the page reached the store, including the message that
  # came before the bad line. Asserting only the exit status passes for an
  # implementation that committed and then reported the failure.
  [ "$(sqlite3 "$db" "SELECT count(*) FROM events WHERE body='before the garbage';" | tr -d '\r')" -eq 0 ]
}

# `.envelope.v` leaves jq with no default on purpose: absent, it reads "null",
# and the arity check rejects that. An empty-string default would let
# "$seq:$v" hold nothing but digits and a colon and walk straight past it.
#
# This test does NOT bind that choice, and saying so is the point of the
# paragraph. Run it against the empty-string default and it still passes —
# because an empty `envelope_v` interpolates into the batch as `,,`, which is a
# SQLite syntax error, so the page is refused a second time further down. Two
# rejections, one exit status, and the suite cannot see which one fired.
#
# What it does pin is the outcome for an input that has no envelope at all:
# refused, and nothing left behind in either table. The reason for preferring
# the check over the syntax error is in the driver, where a reader deciding
# whether the `tostring` matters will be standing.
@test "sync contract: a message with no envelope is refused, not defaulted" {
  local remote db rc=0
  db=$(agmsg_db_path demo)
  remote=$(jq -nc '
    {type:"sync_pull_message",server_seq:"5",
     id:"550e8400-e29b-41d4-a716-4466554400d4",
     server_received_at:"2026-07-20T13:00:05.000000Z",
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"no envelope",created_at:"2026-07-20T13:00:05.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  printf '%s\n%s\n' "$remote" '{"type":"sync_pull_cursor","next_after":"5"}' \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM events WHERE body='no envelope';" | tr -d '\r')" -eq 0 ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM sync_quarantine WHERE wire_id='550e8400-e29b-41d4-a716-4466554400d4';" | tr -d '\r')" -eq 0 ]
}

# One line is not one JSON value to jq. Given two concatenated objects it parses
# both, and a filter that emits assignments emits the whole list twice — the
# eval runs both and the second overwrites the first, `jq_ok` included. A page
# could put anything it liked in front of a well-formed message and have it
# vanish.
#
# The per-field reads this replaced refused it by accident: each substitution
# came back holding two lines, and the type and arity checks rejected the
# embedded newline. Raised in review of the single-read change.
#
# The leading object here is a VALID message with its own wire id, not garbage,
# so the assertion cannot pass merely because the line failed to parse — and the
# ids are checked separately, because "the page was refused" and "the right one
# was refused" are different claims.
@test "sync contract: two JSON values on one line are refused, not resolved to the last" {
  local first second db rc=0
  db=$(agmsg_db_path demo)
  first=$(jq -nc '
    {type:"sync_pull_message",server_seq:"6",
     id:"550e8400-e29b-41d4-a716-4466554400e1",
     server_received_at:"2026-07-20T13:00:06.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"hidden in front",created_at:"2026-07-20T13:00:06.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"hidden in front",created_at:"2026-07-20T13:00:06.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')
  second=$(jq -nc '
    {type:"sync_pull_message",server_seq:"7",
     id:"550e8400-e29b-41d4-a716-4466554400e2",
     server_received_at:"2026-07-20T13:00:07.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:(
       {body:"the visible one",created_at:"2026-07-20T13:00:07.000000Z",
        from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"the visible one",created_at:"2026-07-20T13:00:07.000000Z",
                 from_agent:"carol",to_agent:"bob"}}')

  printf '%s %s\n%s\n' "$first" "$second" '{"type":"sync_pull_cursor","next_after":"7"}' \
    | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]

  # Neither of them, and neither wire id. The dangerous outcome is the SECOND
  # one landing while the first disappears without trace, so both are named.
  [ "$(sqlite3 "$db" "SELECT count(*) FROM events WHERE body IN ('hidden in front','the visible one');" | tr -d '\r')" -eq 0 ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM sync_quarantine WHERE wire_id IN ('550e8400-e29b-41d4-a716-4466554400e1','550e8400-e29b-41d4-a716-4466554400e2');" | tr -d '\r')" -eq 0 ]
}

# Builds a pull page of N distinct importable messages, so the only thing that
# varies between two runs of the case below is how many ids the apply carries.
_sync_page_of() {
  local n="$1" i seq id
  i=0
  while [ "$i" -lt "$n" ]; do
    seq=$((i + 1))
    id="$(printf '550e8400-e29b-41d4-a716-4466%08x' "$seq")"
    jq -nc --arg id "$id" --arg seq "$seq" '
      {type:"sync_pull_message",server_seq:$seq,id:$id,
       server_received_at:"2026-07-20T13:00:00.000000Z",
       envelope:{v:1,cipher:"none",key_id:null,blob:(
         {body:("m" + $seq),created_at:"2026-07-20T13:00:00.000000Z",
          from_agent:"carol",to_agent:"bob"}|tojson|@base64)},
       status:"importable",policy_revision:"0",local_security_revision:"0",
       projection:{body:("m" + $seq),created_at:"2026-07-20T13:00:00.000000Z",
                   from_agent:"carol",to_agent:"bob"}}'
    i=$((i + 1))
  done
  jq -nc --arg after "$n" '{type:"sync_pull_cursor",next_after:$after}'
}

# Records the length of every sqlite3 command line, then runs the real one.
# Measuring the ARGUMENT LENGTH rather than waiting for an operating system to
# refuse it is what makes this case mean the same thing on every platform: the
# limit that broke #882 is Windows' 32,767 characters, and a test that only
# went red where the limit is small would be green on the machines that run it.
_sqlite_argv_recorder() {
  local dir="$TEST_SKILL_DIR/argv-probe" real
  real="$(command -v sqlite3)"
  mkdir -p "$dir"
  : > "$dir/lengths"
  printf '%s\n' '#!/usr/bin/env bash' \
    'joined="$*"' \
    "printf '%s\\n' \"\${#joined}\" >> $(printf '%q' "$dir/lengths")" \
    "exec $(printf '%q' "$real") \"\$@\"" > "$dir/sqlite3"
  chmod +x "$dir/sqlite3"
  printf '%s\n' "$dir"
}

_longest_argv() {
  sort -n "$TEST_SKILL_DIR/argv-probe/lengths" | tail -1
}

@test "sync contract: applying a pull page does not grow the command line (#882)" {
  # A Windows machine could not pull a team past a few hundred messages: the
  # apply put one wire id per message into the SQL that reads the outcomes back,
  # twice, and handed it to sqlite3 as an ARGUMENT. Measured on Windows, sqlite3
  # took 827 uuids and refused 837; the command line caps at 32,767 characters.
  # Nothing in the product chose that number, and the team that hit it was 2,079
  # messages.
  local probe short long
  probe="$(_sqlite_argv_recorder)"

  _sync_page_of 5 | PATH="$probe:$PATH" storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  short="$(_longest_argv)"

  : > "$TEST_SKILL_DIR/argv-probe/lengths"
  _sync_page_of 120 | PATH="$probe:$PATH" storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  long="$(_longest_argv)"

  # The page really did get bigger -- without this the case would pass if both
  # runs had silently applied nothing.
  # The second page is a superset of the first, so the store holds 120 -- what
  # this pins is that the larger apply really did import, which is what makes
  # the length comparison above about anything.
  [ "$(storage_history demo | jq -s 'length')" -eq 120 ]

  # Before the fix this difference was 115 messages x 78 characters. The bound
  # is deliberately loose: what must not happen is growth PER MESSAGE, and a
  # cursor or a count moving by a few characters is not that.
  [ "$long" -lt "$((short + 200))" ]
}

@test "sync contract: a store another writer holds is busy (11), not a failed check (13)" {
  # #910: an unlock's reprocess died on the page where an engine's first prepare
  # held the store past the busy timeout, and the 13 it got read as "this page
  # cannot be processed". The adapter tells the two apart -- and only the
  # adapter: the driver function still returns 13 and still names the site, the
  # adapter reads the last statement's outcome and exits 11 with its own line.
  prepare_push >/dev/null
  local db adapter holder
  db=$(agmsg_db_path demo)
  adapter="$SCRIPTS/internal/storage-sync-driver.sh"
  # The call has to write: a binding that already exists is only read, which a held writer lock does
  # not stop, so remove it and let the call have to create it again.
  sqlite3 "$db" "DELETE FROM sync_bindings;"
  # Another process holds the write lock for longer than the busy timeout.
  ( printf 'BEGIN IMMEDIATE;\nSELECT 1;\n'; sleep 3; printf 'COMMIT;\n' ) | sqlite3 "$db" >/dev/null &
  holder=$!
  sleep 0.5
  export AGMSG_BUSY_TIMEOUT=200
  run --separate-stderr bash "$adapter" reprocess demo "$SERVER_ID" "$TEAM_ID" 1 10
  unset AGMSG_BUSY_TIMEOUT
  wait "$holder"
  [ "$status" -eq 11 ]
  [ -z "$output" ]
  grep -q 'failed at sqlite-sync\.sh:[0-9]' <<<"$stderr"
  grep -q 'reprocess: the store is busy' <<<"$stderr"
  # The same call once the writer is gone: the input was never the problem.
  run --separate-stderr bash "$adapter" reprocess demo "$SERVER_ID" "$TEAM_ID" 1 10
  [ "$status" -eq 0 ]
  grep -q '"type":"sync_reprocess_page"' <<<"$output"
  # A refused input still exits 13: the two are told apart, not merged.
  run --separate-stderr bash "$adapter" reprocess demo "$SERVER_ID" "$TEAM_ID" 1 0
  [ "$status" -eq 13 ]
  grep -q 'failed at sqlite-sync\.sh:[0-9]' <<<"$stderr"
}

@test "sync schema: the conflict guard's server_seq lookup on sync_messages is a search, not a scan (#910)" {
  # The apply conflict guard asks whether a server_seq already maps to a
  # different wire id. sync_messages' UNIQUE serves wire_id lookups only, so
  # this came in by server_seq as a walk of every row of the binding, once
  # per imported message -- 68.6 ms per message on a 21,471-row store, and
  # the reason import time grew with the store. Schema setup now carries the
  # index, on new stores and on any store the next sync call touches.
  prepare_push >/dev/null
  local db
  db=$(agmsg_db_path demo)
  [ "$(sqlite3 "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND tbl_name='sync_messages' AND name='sync_messages_server_seq';" | tr -d '\r')" -eq 1 ]
  sqlite3 "$db" "EXPLAIN QUERY PLAN SELECT 1 FROM sync_messages mx
    WHERE mx.server_instance_id='s' AND mx.remote_team_id='r'
      AND mx.protocol_version=1 AND mx.server_seq='7' AND mx.wire_id<>'w';" |
    grep -q 'USING INDEX sync_messages_server_seq\|USING COVERING INDEX sync_messages_server_seq'
  # A store whose sync schema predates the index picks it up on the next call. Such a store carries
  # an older sync schema revision, or none.
  sqlite3 "$db" "DROP INDEX sync_messages_server_seq; DELETE FROM storage_metadata WHERE key='sync_schema_rev';"
  prepare_push >/dev/null
  [ "$(sqlite3 "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='sync_messages_server_seq';" | tr -d '\r')" -eq 1 ]
}

# Piped `agmsg_sqlite` sites under <root>/scripts with no warm within the two
# lines above the pipe, one "file:line" per line. Comment lines are not sites:
# the rule is about processes, and a comment starts none. A whole file is never
# excluded -- a real pipeline added to any file must be seen (review finding on
# #904: the earlier file-level skip would have hidden one).
_462_unwarmed_under() {
  local root="$1" file n line stripped prev
  while IFS=: read -r file n line; do
    stripped="${line#"${line%%[![:space:]]*}"}"
    case "$stripped" in \#*) continue ;; esac
    prev="$(sed -n "$((n > 2 ? n - 2 : 1)),$((n))p" "$root/$file")"
    case "$prev" in *agmsg_sqlite_warm*) continue ;; esac
    printf '%s:%s\n' "$file" "$n"
  done < <(cd "$root" && grep -rn '| agmsg_sqlite' scripts/)
}

# Executable (non-comment) piped sites under <root>/scripts: the population
# the scan judges, counted the same way the scan reads them.
_462_piped_sites_under() {
  local root="$1" file n line stripped count=0
  while IFS=: read -r file n line; do
    stripped="${line#"${line%%[![:space:]]*}"}"
    case "$stripped" in \#*) continue ;; esac
    count=$((count + 1))
  done < <(cd "$root" && grep -rn '| agmsg_sqlite' scripts/)
  printf '%s\n' "$count"
}

@test "storage: every piped agmsg_sqlite warms the escape probe first (#462)" {
  # THE SET IS DERIVED, NOT LISTED. `agmsg_sqlite` memoises the escape probe so
  # it costs one sqlite3 process per shell rather than one per call, and the
  # right-hand side of a pipeline is a subshell: it inherits a memo but cannot
  # leave one behind. A process whose first database access is piped therefore
  # probes on every call, forever -- the cost #462 removed. A redirection
  # (`agmsg_sqlite db < file`) runs in the current shell and is fine.
  #
  # Written as a scan rather than as one case per site because the sites move:
  # three were added the day this was found, by a change that was reviewed and
  # cleared without anyone noticing the shell rule underneath it. A statement
  # inside a helper that warms is reached through the helper, so the scan looks
  # two lines up rather than one.
  local root unwarmed
  root="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  unwarmed="$(_462_unwarmed_under "$root")"
  [ -z "$unwarmed" ] || {
    printf 'piped agmsg_sqlite with no warm above it:\n%s\n' "$unwarmed"
    false
  }
  # The scan can see something: a positive control on the instrument itself,
  # counting only executable sites (a comment mentioning the pipe is not one).
  [ "$(_462_piped_sites_under "$root")" -ge 8 ]
}

@test "storage: the #462 scan goes red when a helper loses its warm (mutation control)" {
  # A guard that stays green under the break it exists for is not a guard.
  # Copy the tree, delete the warm from the stdin helper -- the central path
  # every driver batch goes through -- and the scan must name that pipe.
  local root copy target
  root="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  copy="$BATS_TEST_TMPDIR/scan-mutant"
  mkdir -p "$copy"
  cp -R "$root/scripts" "$copy/scripts"
  target="$copy/scripts/drivers/storage/sqlite.sh"
  grep -q 'agmsg_sqlite_warm' "$target"
  # Remove exactly the warm line inside _sqlite_exec_stdin.
  awk 'BEGIN{inside=0} /^_sqlite_exec_stdin\(\) \{/{inside=1} inside && /agmsg_sqlite_warm/{inside=0; next} /^}/{inside=0} {print}' "$target" > "$target.mutant"
  mv "$target.mutant" "$target"
  # The mutation took: one fewer warm in the file.
  [ "$(grep -c 'agmsg_sqlite_warm' "$target")" -eq "$(( $(grep -c 'agmsg_sqlite_warm' "$root/scripts/drivers/storage/sqlite.sh") - 1 ))" ]
  local unwarmed
  unwarmed="$(_462_unwarmed_under "$copy")"
  printf '%s\n' "$unwarmed" | grep -q '^scripts/drivers/storage/sqlite.sh:[0-9][0-9]*$'
  # And ONLY that site: the mutant differs from the tree in one place.
  [ "$(printf '%s\n' "$unwarmed" | grep -c .)" -eq 1 ]
}

# ---- #968: roster sequences and the read frontier ----

_968_apply_messages() {
  # Apply messages to bob at the given server sequences and mark them all read.
  local page="" i=0 seq last
  for seq in "$@"; do
    i=$((i+1))
    page="${page}$(jq -nc --arg s "$seq" --arg n "$i" '
      {type:"sync_pull_message",server_seq:$s,
       id:("550e8400-e29b-41d4-a716-4466554409"+(if ($n|length)==1 then "0"+$n else $n end)),
       server_received_at:"2026-07-21T06:00:00.000000Z",
       envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
       policy_revision:"0",local_security_revision:"0",
       projection:{body:("msg "+$n),created_at:"2026-07-21T06:00:00.000000Z",
                   from_agent:"alice",to_agent:"bob"}}')
"
  done
  last="${!#}"
  page="${page}{\"type\":\"sync_pull_cursor\",\"next_after\":\"$last\"}"
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local id
  for id in $(storage_history demo | jq -r 'select(.to=="bob")|.id'); do
    storage_read_cursor_consume demo bob "$(storage_watch_tip demo:bob)" "$id" >/dev/null
  done
}

_968_prepare() {
  # $1 = current_seq, $2 = roster_seqs as a JSON array, or the word none.
  local roster="$2" context
  context=$(jq -nc --arg cur "$1" --arg roster "$roster" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:$cur,local_agents:["bob"],
     members:[{member_id:"018f3f7e-0000-7000-8000-000000000010",name:"bob"}]}
    + (if $roster=="none" then {} else {roster_seqs:($roster|fromjson)} end)')
  printf '%s\n' "$context" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1
}

_968_frontier() { printf '%s\n' "$1" | jq -r 'select(.type=="sync_read_frontier")|.server_seq'; }
_968_exact_count() { printf '%s\n' "$1" | jq -r 'select(.type=="sync_read_exact")|.wire_id' | grep -c . || true; }

@test "read-state: a frontier advances across roster sequences the engine names, and stays pinned when it does not (#968)" {
  # The reported shape: seq 1 and 2 were member_joined (never messages), the
  # messages start at 3. Everything is imported and read.
  _968_apply_messages 3 4 5 6
  local prepared
  prepared=$(_968_prepare 6 '["1","2"]')
  [ "$(_968_frontier "$prepared")" = 6 ]
  [ "$(_968_exact_count "$prepared")" -eq 0 ]
  # Without the roster list the check has no evidence for seq 1 and 2, and a
  # frontier is never advanced on evidence that was not supplied: this is the
  # pre-#968 behavior, pinned at 0 with every read message shipped as an
  # exception. Kept as the documented fail-safe direction.
  prepared=$(_968_prepare 6 none)
  [ "$(_968_frontier "$prepared")" = 0 ]
  [ "$(_968_exact_count "$prepared")" -eq 4 ]
}

@test "read-state: a lost MESSAGE still pins the frontier; the roster list exempts only its own sequences (#968)" {
  # Seq 4 is a message that never arrived. The roster list says 1 and 2 only.
  _968_apply_messages 3 5 6
  local prepared
  prepared=$(_968_prepare 6 '["1","2"]')
  [ "$(_968_frontier "$prepared")" = 3 ]
  # The two read messages past the hole travel as exact exceptions, as before.
  [ "$(_968_exact_count "$prepared")" -eq 2 ]
  # The one way this check goes green while something is wrong, named: a
  # roster list that claims a sequence which was really a message. The journal
  # is written from the same records the server labelled as roster mutations,
  # so this needs the label to be wrong first; it is recorded here as the
  # residual, not hidden.
  prepared=$(_968_prepare 6 '["1","2","4"]')
  [ "$(_968_frontier "$prepared")" = 6 ]
}

@test "read-state: a roster row that IS in quarantine (bootstrap path) is exempt only when the roster list names it (#968)" {
  # The bootstrap path quarantines roster records and marks them imported
  # without a message mapping. Imported-and-unmapped is NOT by itself the
  # exemption: only the roster list is, so a message row that somehow lost its
  # mapping still reads as a hole.
  local wire=550e8400-e29b-41d4-a716-446655440921 roster
  roster=$(jq -nc --arg id "$wire" '
    {type:"sync_pull_message",server_seq:"1",id:$id,
     server_received_at:"2026-07-21T05:59:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{kind:"member_joined",mutation_id:"019fb4bb-7948-7520-8c16-ab64753e2012",
       member_id:"019fb4bb-7948-7ce9-8e4f-61229dc726cf",name:"dana",occurred_at:"2026-07-21T05:59:00.000000Z"}}')
  printf '%s\n%s\n' "$roster" '{"type":"sync_pull_cursor","next_after":"1"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local db
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT status FROM sync_quarantine WHERE wire_id='$wire';" | tr -d '\r')" = imported ]
  [ "$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_messages WHERE wire_id='$wire';" | tr -d '\r')" -eq 0 ]
  _968_apply_messages 2 3
  local prepared
  prepared=$(_968_prepare 3 '["1"]')
  [ "$(_968_frontier "$prepared")" = 3 ]
  [ "$(_968_exact_count "$prepared")" -eq 0 ]
  prepared=$(_968_prepare 3 '[]')
  [ "$(_968_frontier "$prepared")" = 0 ]
}

@test "read-state: a malformed roster list is refused, not partially trusted (#968)" {
  _968_apply_messages 1 2
  run _968_prepare 2 '["1","x"]'
  [ "$status" -eq 13 ]
  run _968_prepare 2 '[1]'
  [ "$status" -eq 13 ]
  run _968_prepare 2 '"1"'
  [ "$status" -eq 13 ]
}

@test "read-state: the roster list bound is swept on both sides -- 10,000 pass and advance the frontier, 10,001 are refused and it does not move (#968)" {
  # Messages sit past ten thousand roster sequences; all are read.
  _968_apply_messages 10001 10002 10003 10004
  local ten_k prepared db
  ten_k=$(jq -nc '[range(1;10001) | tostring]')
  prepared=$(_968_prepare 10004 "$ten_k")
  # Passing is not the claim -- the frontier landing on the right value is.
  [ "$(_968_frontier "$prepared")" = 10004 ]
  [ "$(_968_exact_count "$prepared")" -eq 0 ]
  # One past the bound: refused, and told apart from every other context
  # refusal by its own message (the #911 line number would differ as well).
  run _968_prepare 10004 "$(jq -nc '[range(1;10002) | tostring]')"
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -Fq "roster_seqs is not a list of at most 10000"
  # And nothing moved: the frontier recorded by the accepted call is still
  # the one on disk, not a partially trusted one.
  db=$(agmsg_db_path demo)
  [ "$(agmsg_sqlite "$db" "SELECT server_seq FROM sync_read_prepared;" | tr -d '\r')" = 10004 ]
}

@test "read-state: a roster sequence is validated against the sequence DOMAIN, not just its shape (#968)" {
  # 9223372036854775808 through 9999999999999999999 are canonical-looking
  # 19-digit decimals past MAX_SEQUENCE. Handed to the INTEGER PRIMARY KEY
  # temp table they are refused with a datatype mismatch that takes the whole
  # read-prepare transaction down -- no 13, no reason (measured in review).
  # MAX itself is a legal sequence.
  _968_apply_messages 1 2
  local prepared
  prepared=$(_968_prepare 2 '["9223372036854775807"]')
  [ "$(_968_frontier "$prepared")" = 2 ]
  run _968_prepare 2 '["9223372036854775808"]'
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -Fq "not a canonical sequence"
  run _968_prepare 2 '["9999999999999999999"]'
  [ "$status" -eq 13 ]
}

@test "read-state: a roster entry with a trailing newline is refused at the shape check, and the frontier does not move (#968)" {
  # jq's regex engine lets $ match before one trailing newline, so an entry
  # of "1\n" passed a ^..$ shape test; the line-framed per-entry loop then
  # validated "1" and the SQL received (1\n), which SQLite accepts as 1 -- a
  # malformed entry exempting a real sequence (review finding, measured).
  # The shape test is anchored \A..\z now. Each control proves the frontier
  # did not move, because the danger here is advancing, not failing.
  _968_apply_messages 3 4
  local prepared db
  prepared=$(_968_prepare 4 '["1","2"]')
  [ "$(_968_frontier "$prepared")" = 4 ]
  db=$(agmsg_db_path demo)
  run _968_prepare 4 "$(jq -nc '["1\n","2"]')"
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -Fq "canonical sequences"
  [ "$(agmsg_sqlite "$db" "SELECT server_seq FROM sync_read_prepared;" | tr -d '\r')" = 4 ]
  run _968_prepare 4 "$(jq -nc '["1\n2"]')"
  [ "$status" -eq 13 ]
  [ "$(agmsg_sqlite "$db" "SELECT server_seq FROM sync_read_prepared;" | tr -d '\r')" = 4 ]
  run _968_prepare 4 '[""]'
  [ "$status" -eq 13 ]
  [ "$(agmsg_sqlite "$db" "SELECT server_seq FROM sync_read_prepared;" | tr -d '\r')" = 4 ]
}

# A message body is data: what machine A's store holds is what machine B's
# store holds, byte for byte, including a body that is not valid UTF-8 (cut
# mid-character, a stray 0xff). One such message in a batch used to fail the
# whole push (a UTF-8 locale's sed) and, with the text tools made byte-wise,
# still arrived changed (jq turned the bad bytes into U+FFFD).
#
# This drives the real pipeline end to end except the HTTP hop, which carries
# the envelope untouched: A's store -> prepare (driver + seal helper) -> the
# receiving helper opens each envelope -> B's store through apply.
bodies_through_sync() {  # prints B's bodies, hex, in sequence order, one per line
  local a_store="$BATS_TEST_TMPDIR/store" b_store="$BATS_TEST_TMPDIR/store-b"
  local candidates records seq=0 line
  candidates=$(prepare_push | grep '"type":"sync_push_candidate"')
  [ "$(printf '%s\n' "$candidates" | wc -l | tr -d ' ')" = "$1" ]
  records=$(printf '%s\n' "$candidates" | node -e '
    const { openEnvelope } = await import(process.argv[1]);
    const lines = (await new Promise((resolve) => { let s = ""; process.stdin.on("data", (c) => s += c);
      process.stdin.on("end", () => resolve(s.split("\n").filter(Boolean))); }));
    let seq = 0;
    for (const line of lines) {
      const c = JSON.parse(line);
      const projection = await openEnvelope({ envelope: c.envelope, max_blob_bytes: 1048576 });
      seq += 1;
      console.log(JSON.stringify({ type: "sync_pull_message", server_seq: String(seq), id: c.id,
        server_received_at: "2026-07-20T13:00:01.000000Z", envelope: c.envelope,
        status: "importable", policy_revision: "0", local_security_revision: "0", projection }));
    }
    console.log(JSON.stringify({ type: "sync_pull_cursor", next_after: String(seq) }));
  ' --input-type=module "$SCRIPTS/internal/sync-cipher.mjs")
  AGMSG_STORAGE_PATH="$b_store" storage_init demo >/dev/null
  AGMSG_STORAGE_PATH="$b_store" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load
    printf "%s\n" "$2" | storage_sync_apply_pull demo "$3" "$4" 1' _ "$SCRIPTS" "$records" "$SERVER_ID" "$TEAM_ID" >/dev/null
  sqlite3 "$(AGMSG_STORAGE_PATH="$b_store" agmsg_db_path demo)" \
    "SELECT lower(hex(CAST(body AS BLOB))) FROM events WHERE type='message_sent' ORDER BY seq"
}

@test "sync contract: a body that is not valid UTF-8 reaches the other machine as the same bytes" {
  local db a_hex b_hex
  storage_send demo alice bob "first, plain" >/dev/null
  storage_send demo alice bob "placeholder-middle" >/dev/null
  storage_send demo alice bob "third — ünïcode 日本語" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "UPDATE events SET body=CAST(x'61e381' AS TEXT) WHERE body='placeholder-middle'"
  a_hex=$(sqlite3 "$db" "SELECT lower(hex(CAST(body AS BLOB))) FROM events ORDER BY seq")
  [ "$(printf '%s\n' "$a_hex" | sed -n 2p)" = "61e381" ]

  b_hex=$(bodies_through_sync 3)
  [ "$b_hex" = "$a_hex" ]
}

@test "sync contract: every shape of broken or awkward UTF-8 survives, and a batch with one of them still sends the rest" {
  local db a_hex b_hex i
  # The last three are valid UTF-8 that a text pipeline still mishandles: a
  # byte order mark (stripped by a default decoder), a mark alone, and a NUL
  # (the apply frame's own separator).
  local -a shapes=(ff 80 c080 eda080 f4908080 e38182e3 6162ff6364 efbbbf68656c6c6f efbbbf 610062)
  for i in "${!shapes[@]}"; do storage_send demo alice bob "slot-$i" >/dev/null; done
  storage_send demo alice bob "last, plain" >/dev/null
  db="$(_sqlite_db demo)"
  for i in "${!shapes[@]}"; do
    sqlite3 "$db" "UPDATE events SET body=CAST(x'${shapes[$i]}' AS TEXT) WHERE body='slot-$i'"
  done
  a_hex=$(sqlite3 "$db" "SELECT lower(hex(CAST(body AS BLOB))) FROM events ORDER BY seq")

  b_hex=$(bodies_through_sync $(( ${#shapes[@]} + 1 )))
  [ "$b_hex" = "$a_hex" ]
}

@test "sync contract: a body that is valid UTF-8 is sealed exactly as before" {
  # The golden: the bytes inside the envelope for text are the JSON the earlier
  # releases wrote, with `body` a string and no `body_b64`/`body_hex` field.
  local blob inner
  storage_send demo alice bob 'plain "quoted" \ back — 日本語' >/dev/null
  blob=$(prepare_push | grep '"type":"sync_push_candidate"' | jq -r '.envelope.blob')
  inner=$(printf '%s' "$blob" | base64 -d)
  [ "$(printf '%s' "$inner" | jq -r 'keys_unsorted | join(",")')" = "body,created_at,from_agent,to_agent" ]
  [ "$(printf '%s' "$inner" | jq -r '.body')" = 'plain "quoted" \ back — 日本語' ]
}

# One local row the seal helper refuses (an agent name the wire cannot carry, a
# timestamp it cannot read) must not stop the rest of the batch. It used to fail
# the whole prepare (sealed != pending) every cycle, forever: the same row came
# back first each time.
@test "sync contract: a row the seal helper refuses is reported and skipped, the rest of the batch is prepared" {
  local db out
  storage_send demo alice bob "first" >/dev/null
  storage_send demo alice bob "middle" >/dev/null
  storage_send demo alice bob "third" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "UPDATE events SET from_agent='bad/name' WHERE body='middle'"

  run prepare_push
  [ "$status" -eq 0 ]
  out="$output"
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_push_candidate"')" = 2 ]
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_skipped"')" = 1 ]
  printf '%s\n' "$out" | grep '"type":"sync_skipped"' | jq -e '.local_position == "2" and (.reason | length > 0) and (has("body") | not)' >/dev/null
}

# The point of "skip, do not drop": a row left out of a page is still owed. The
# cursor may not pass it while rows behind it are acknowledged, so that once it
# can be sealed the next prepare offers it again. The engine's own exclusion
# list (skip_positions) only keeps it from taking a page slot meanwhile.
@test "sync contract: a skipped row is still owed after the rows behind it are acknowledged" {
  local db out acks result
  storage_send demo alice bob "first" >/dev/null
  storage_send demo alice bob "middle" >/dev/null
  storage_send demo alice bob "third" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "UPDATE events SET from_agent='bad/name' WHERE body='middle'"

  out=$(prepare_push)
  acks=$(printf '%s\n' "$out" | jq -c 'select(.type=="sync_push_candidate")
    | {type:"sync_push_ack",local_position,id,server_seq:.local_position,disposition:"stored"}')
  result=$(printf '%s\n' "$acks" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  # Rows 1 and 3 are acknowledged; the cursor stops at 1, under the skipped row.
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = 1 ]

  # Still broken: it comes back as skipped, nothing else is offered again.
  out=$(prepare_push)
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_push_candidate"')" = 0 ]
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_skipped"')" = 1 ]

  # Fixed: it is sent.
  sqlite3 "$db" "UPDATE events SET from_agent='alice' WHERE body='middle'"
  out=$(prepare_push)
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_skipped"')" = 0 ]
  [ "$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_push_candidate") | .local_position')" = 2 ]
}

@test "sync contract: positions the engine asks to leave out do not take a page slot" {
  local db out
  storage_send demo alice bob "bad one" >/dev/null
  storage_send demo alice bob "good" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "UPDATE events SET from_agent='bad/name' WHERE body='bad one'"
  # A page of one: without the exclusion the bad row is all it would hold.
  out=$(printf '%s\n' '{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":true,"skip_positions":[1]}' \
    | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 1)
  [ "$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_push_candidate") | .local_position')" = 2 ]
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_skipped"')" = 0 ]
  # And a malformed list is refused, not interpolated into SQL.
  prepare_with_bad_list() {
    printf '%s\n' '{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":true,"skip_positions":["1) OR (1"]}' \
      | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 1
  }
  run prepare_with_bad_list
  [ "$status" -ne 0 ]
}

@test "sync contract: an empty body is skipped with the rest of the batch, not fatal to it" {
  local db out
  storage_send demo alice bob "first" >/dev/null
  storage_send demo alice bob "empty" >/dev/null
  storage_send demo alice bob "third" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "UPDATE events SET body='' WHERE body='empty'"
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '"type":"sync_push_candidate"')" = 2 ]
  [ "$(printf '%s\n' "$output" | grep -c '"type":"sync_skipped"')" = 1 ]
}

@test "sync contract: a retry looks at every position it names, whatever the page limit" {
  local db out
  storage_send demo alice bob "bad one" >/dev/null
  storage_send demo alice bob "bad two" >/dev/null
  storage_send demo alice bob "good" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "UPDATE events SET from_agent='bad/name' WHERE body IN ('bad one','bad two')"
  # A page of one, but both remembered positions are named: both are examined.
  out=$(printf '%s\n' '{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":true,"recheck_positions":[1,2]}' \
    | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 1)
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_skipped"')" = 2 ]
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_resolved"')" = 0 ]
}

@test "sync contract: a position that can be sent now is reported resolved, one that is still bad is not" {
  local db out
  storage_send demo alice bob "fixed" >/dev/null
  storage_send demo alice bob "still bad" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "UPDATE events SET from_agent='bad/name' WHERE body='still bad'"
  out=$(printf '%s\n' '{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":true,"recheck_positions":[1,2]}' \
    | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_resolved") | .local_position')" = 1 ]
  [ "$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_skipped") | .local_position')" = 2 ]
}

@test "sync contract: with sends not allowed nothing is examined, so nothing is claimed resolved" {
  local out
  storage_send demo alice bob "anything" >/dev/null
  out=$(printf '%s\n' '{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":false,"recheck_positions":[1]}' \
    | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_resolved"')" = 0 ]
}

@test "sync contract: a failure that is true of every row fails the call, it is not skipped as one bad row" {
  # age-v1 with no age binary: nothing about row 1 is wrong, and "skipped" would
  # report a healthy message and let prepare succeed with nothing sealed.
  local recipient out
  recipient=$(jq -r '.recipient_sets.team_a.recipient' "$BATS_TEST_DIRNAME/../docs/spec/vectors/age-v1-vectors.json")
  storage_send demo alice bob "a perfectly good message" >/dev/null
  age_prepare() {
    printf '%s\n' "{\"type\":\"sync_prepare\",\"envelope_v\":1,\"cipher\":\"age-v1\",\"key_id\":\"epoch-1\",\"recipients\":[\"$recipient\"],\"max_blob_bytes\":1048576,\"allow_new\":true}" \
      | AGMSG_AGE_BIN=/nonexistent/agmsg-test-age storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100
  }
  run age_prepare
  [ "$status" -ne 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '"type":"sync_skipped"')" = 0 ]
}

@test "sync contract: more known bad rows than a page holds do not keep the good row behind them out" {
  # 1100 rows the wire cannot carry, then one good row, a page of 100. Every known
  # bad position is left out, however many there are, so the page reaches the
  # good row; with a cap on the list the page fills with bad rows again.
  local db out
  storage_send demo alice bob "seed" >/dev/null
  db="$(_sqlite_db demo)"
  sqlite3 "$db" "
    WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i<1100)
    INSERT INTO events(type,id,team,from_agent,to_agent,body,at)
    SELECT 'message_sent','bulk-'||i,'demo','bad/name','bob','x','2026-11-08T00:00:00Z' FROM c;
    UPDATE events SET from_agent='bad/name' WHERE id='bulk-1' OR body='seed';"
  storage_send demo alice bob "the good one" >/dev/null
  local good bad_list
  good=$(sqlite3 "$db" "SELECT seq FROM events WHERE body='the good one'")
  bad_list=$(sqlite3 "$db" "SELECT json_group_array(seq) FROM events WHERE from_agent='bad/name'")
  [ "$(printf '%s' "$bad_list" | jq 'length')" -gt 1100 ]
  out=$(printf '%s\n' "{\"type\":\"sync_prepare\",\"envelope_v\":1,\"cipher\":\"none\",\"key_id\":null,\"max_blob_bytes\":1048576,\"allow_new\":true,\"skip_positions\":$bad_list}" \
    | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_push_candidate") | .local_position')" = "$good" ]
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_skipped"')" = 0 ]
}

# ---- #1966: imported and reconciled quarantine rows that only repeat a stored message ----

_1966_page() {
  # A pull page of importable messages to bob at the given server sequences.
  local page="" i=0 seq last
  for seq in "$@"; do
    i=$((i+1))
    page="${page}$(jq -nc --arg s "$seq" --arg n "$i" '
      {type:"sync_pull_message",server_seq:$s,
       id:("550e8400-e29b-41d4-a716-4466554409"+(if ($n|length)==1 then "0"+$n else $n end)),
       server_received_at:"2026-07-21T06:00:00.000000Z",
       envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
       policy_revision:"0",local_security_revision:"0",
       projection:{body:("msg "+$n),created_at:"2026-07-21T06:00:00.000000Z",
                   from_agent:"alice",to_agent:"bob"}}')
"
  done
  last="${!#}"
  printf '%s{"type":"sync_pull_cursor","next_after":"%s"}\n' "$page" "$last"
}

_1966_sql() { agmsg_sqlite "$(agmsg_db_path demo)" "$1" | tr -d '\r'; }

_1966_restore_rows() {
  # Put back the quarantine rows the cleanup removed, as a store that has not
  # been cleaned yet holds them.
  _1966_sql "INSERT OR IGNORE INTO sync_quarantine
    SELECT local_team,server_instance_id,remote_team_id,protocol_version,
           driver_generation,server_seq,wire_id,'2026-07-21T06:00:00.000000Z',
           envelope_v,cipher,key_id,blob,
           CASE WHEN direction='pull' THEN 'imported' ELSE 'reconciled' END,
           '0','0',NULL FROM sync_messages;" >/dev/null
}

_1966_cursor_only() {
  printf '%s\n' "{\"type\":\"sync_pull_cursor\",\"next_after\":\"$1\"}" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
}

@test "quarantine cleanup: a page that imports messages leaves no duplicate of them in quarantine (#1966)" {
  _1966_page 1 2 3 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_messages;")" -eq 3 ]
  [ "$(_1966_sql "SELECT COUNT(*) FROM events WHERE type='message_sent';")" -eq 3 ]
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 0 ]
}

@test "quarantine cleanup: only imported/reconciled rows with no reason and an identical mapping go (#1966)" {
  _1966_page 1 2 3 4 5 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  _1966_restore_rows
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 5 ]
  local w
  w() { _1966_sql "SELECT wire_id FROM sync_messages WHERE server_seq='$1';"; }
  _1966_sql "UPDATE sync_quarantine SET reason='kept for review' WHERE wire_id='$(w 2)';
    UPDATE sync_quarantine SET status='corrupt_state' WHERE wire_id='$(w 3)';
    UPDATE sync_quarantine SET blob='e31=' WHERE wire_id='$(w 4)';
    UPDATE sync_quarantine SET status='reconciled' WHERE wire_id='$(w 5)';
    INSERT INTO sync_quarantine SELECT local_team,server_instance_id,remote_team_id,
      protocol_version,driver_generation,'90','aaaaaaaa-0000-4000-8000-000000000090',
      server_received_at,envelope_v,cipher,key_id,blob,'imported','0','0',NULL
      FROM sync_quarantine WHERE server_seq='1';
    INSERT INTO sync_quarantine SELECT local_team,server_instance_id,remote_team_id,
      protocol_version,driver_generation,'91','aaaaaaaa-0000-4000-8000-000000000091',
      server_received_at,envelope_v,cipher,key_id,blob,'malformed','0','0','bad'
      FROM sync_quarantine WHERE server_seq='1';" >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 7 ]
  _1966_cursor_only 5
  # Gone: seq 1 (imported) and seq 5 (reconciled). Kept: the reason row, the
  # corrupt_state row, the row whose envelope differs from its mapping, the row
  # with no mapping, and the malformed one.
  [ "$(_1966_sql "SELECT group_concat(server_seq) FROM (SELECT server_seq FROM sync_quarantine ORDER BY CAST(server_seq AS INTEGER));")" = 2,3,4,90,91 ]
}

@test "quarantine cleanup: pulling the same page again after the cleanup imports nothing twice and finds no conflict (#1966)" {
  _1966_page 1 2 3 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 0 ]
  local before
  before=$(_1966_sql "SELECT (SELECT COUNT(*) FROM events), (SELECT COUNT(*) FROM messages),
    (SELECT COUNT(*) FROM sync_messages), (SELECT group_concat(wire_id||':'||server_seq) FROM sync_messages);")
  # The same page delivered again, with the rows gone ...
  _1966_page 1 2 3 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT (SELECT COUNT(*) FROM events), (SELECT COUNT(*) FROM messages),
    (SELECT COUNT(*) FROM sync_messages), (SELECT group_concat(wire_id||':'||server_seq) FROM sync_messages);")" = "$before" ]
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_conflicts;")" -eq 0 ]
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 0 ]
  # ... and with the rows still there (a store not cleaned yet).
  _1966_restore_rows
  _1966_page 1 2 3 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT (SELECT COUNT(*) FROM events), (SELECT COUNT(*) FROM messages),
    (SELECT COUNT(*) FROM sync_messages), (SELECT group_concat(wire_id||':'||server_seq) FROM sync_messages);")" = "$before" ]
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_conflicts;")" -eq 0 ]
  [ "$(storage_list_unread demo bob | jq -s 'length')" -eq 3 ]
}

@test "quarantine cleanup: a server sequence already mapped still conflicts with another wire id after the cleanup (#1966)" {
  _1966_page 1 2 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 0 ]
  # Sequence 2 arrives again under a different wire id, and wire id 1 under a
  # different envelope: both must still be refused, answered by the mapping.
  local other
  other=$(jq -nc '
    {type:"sync_pull_message",server_seq:"2",id:"550e8400-e29b-41d4-a716-4466554409ff",
     server_received_at:"2026-07-21T06:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{body:"impostor",created_at:"2026-07-21T06:00:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  printf '%s\n%s\n' "$other" '{"type":"sync_pull_cursor","next_after":"2"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_conflicts WHERE wire_id='550e8400-e29b-41d4-a716-4466554409ff';")" -eq 1 ]
  [ "$(_1966_sql "SELECT COUNT(*) FROM events WHERE type='message_sent';")" -eq 2 ]
  local changed
  changed=$(_1966_page 1 | sed 's/"blob":"e30="/"blob":"e31="/')
  printf '%s\n' "$changed" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_conflicts WHERE wire_id='550e8400-e29b-41d4-a716-446655440901';")" -eq 1 ]
  [ "$(_1966_sql "SELECT COUNT(*) FROM events WHERE type='message_sent';")" -eq 2 ]
}

@test "quarantine cleanup: the read frontier is the same with the rows removed as with them there (#1966)" {
  _968_apply_messages 3 4 5 6
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 0 ]
  local cleaned with_rows
  cleaned=$(_968_prepare 6 '["1","2"]')
  [ "$(_968_frontier "$cleaned")" = 6 ]
  _1966_restore_rows
  with_rows=$(_968_prepare 6 '["1","2"]')
  [ "$cleaned" = "$with_rows" ]
  # A message that never arrived still pins it, cleaned or not.
  _1966_sql "DELETE FROM sync_quarantine; DELETE FROM sync_messages WHERE server_seq='4';" >/dev/null
  [ "$(_968_frontier "$(_968_prepare 6 '["1","2"]')")" = 3 ]
}

@test "quarantine cleanup: a read frontier from the server marks cleaned messages read (#1966)" {
  _1966_page 1 2 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 0 ]
  [ "$(storage_list_unread demo bob | jq -s 'length')" -eq 2 ]
  printf '%s\n' '{"type":"sync_read_context","min_available_seq":"0","current_seq":"2","local_agents":["bob"],"members":[{"member_id":"018f3f7e-0000-7000-8000-000000000010","name":"bob"}]}' |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  printf '%s\n%s\n' \
    '{"type":"sync_read_snapshot","min_available_seq":"0","current_seq":"2"}' \
    '{"type":"sync_read_frontier","member_id":"018f3f7e-0000-7000-8000-000000000010","server_seq":"2"}' |
    storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(storage_list_unread demo bob | jq -s 'length')" -eq 0 ]
}

@test "quarantine cleanup: a backlog is taken over several pulls, each bounded by time (#1966)" {
  _1966_page 1 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  _1966_sql "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<10500)
    INSERT INTO sync_messages
      (local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
       local_position,local_id,wire_id,envelope_v,cipher,key_id,blob,server_seq,direction)
    SELECT m.local_team,m.server_instance_id,m.remote_team_id,m.protocol_version,
           m.driver_generation,1000000+i,'bulk-'||i,'bulk-wire-'||i,1,'none',NULL,'e30=',
           CAST(1000+i AS TEXT),'pull'
      FROM n, (SELECT * FROM sync_messages LIMIT 1) m;
    INSERT INTO sync_quarantine
    SELECT local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
           server_seq,wire_id,'2026-07-21T06:00:00.000000Z',1,'none',NULL,'e30=','imported','0','0',NULL
      FROM sync_messages WHERE wire_id LIKE 'bulk-wire-%';" >/dev/null
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 10500 ]
  # With no time to spend a call removes nothing, and the pull still succeeds:
  # the bound is on how long the call may keep the store, not on a row count.
  AGMSG_SYNC_SWEEP_MS=0 _1966_cursor_only 1
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 10500 ]
  # With the default bound each pull removes some, and the backlog is gone after
  # a few. Whatever the speed of the machine, every pull makes progress.
  local before after pulls=0
  before=10500
  while [ "$before" -gt 0 ] && [ "$pulls" -lt 200 ]; do
    _1966_cursor_only 1
    after="$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")"
    [ "$after" -lt "$before" ]
    before="$after"
    pulls=$((pulls + 1))
  done
  [ "$before" -eq 0 ]
}

@test "quarantine cleanup: past its deadline a call visits no candidate rows (#1966)" {
  _1966_page 1 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # 2,000 rows the cleanup must keep (malformed): each batch would walk all of them.
  _1966_sql "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<2000)
    INSERT INTO sync_quarantine
    SELECT local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
           CAST(900000+i AS TEXT),'keep-'||i,'2026-07-21T06:00:00.000000Z',1,'none',NULL,'e30=',
           'malformed','0','0',NULL
      FROM n, (SELECT * FROM sync_messages LIMIT 1);" >/dev/null
  local db steps_none steps_all
  db="$(agmsg_db_path demo)"
  # SQLite's own count of the work each statement did, not a clock.
  steps_none="$(_sqlite_sync_quarantine_sweep_sql 0 | sqlite3 -cmd '.stats vmstep' "$db" 2>&1 | awk '/VM-steps/ {n+=$2} END {print n+0}')"
  steps_all="$(_sqlite_sync_quarantine_sweep_sql 600000 | sqlite3 -cmd '.stats vmstep' "$db" 2>&1 | awk '/VM-steps/ {n+=$2} END {print n+0}')"
  [ "$steps_none" -lt 500 ]
  [ "$steps_all" -gt 100000 ]
  # And the call itself treats running out of time as the end of the call, not a failure.
  AGMSG_SYNC_SWEEP_MS=0 run _1966_cursor_only 1
  [ "$status" -eq 0 ]
  [[ "$output" != *"could not clean up"* ]]
}

@test "quarantine cleanup: a cleanup that fails is reported, does not fail the pull, and is retried (#1966)" {
  _1966_page 1 2 | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  _1966_restore_rows
  _1966_sql "CREATE TRIGGER no_delete BEFORE DELETE ON sync_quarantine
    BEGIN SELECT RAISE(ABORT,'no delete'); END;" >/dev/null
  run _1966_cursor_only 2
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "could not clean up imported quarantine rows"
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 2 ]
  _1966_sql "DROP TRIGGER no_delete;" >/dev/null
  _1966_cursor_only 2
  [ "$(_1966_sql "SELECT COUNT(*) FROM sync_quarantine;")" -eq 0 ]
}

# --- start after a position -------------------------------------------------

_candidate_count() {
  printf '%s\n' "$1" | jq -s '[.[] | select(.type=="sync_push_candidate")] | length'
}

@test "sync contract: history position is 0 for an empty team and grows with each message" {
  [ "$(storage_sync_history_position demo)" = 0 ]
  storage_send demo alice bob "one" >/dev/null
  first=$(storage_sync_history_position demo)
  [ "$first" -ge 1 ]
  storage_send demo alice bob "two" >/dev/null
  [ "$(storage_sync_history_position demo)" -gt "$first" ]
}

@test "sync contract: a binding started after a position offers only what came later" {
  local pos
  storage_send demo alice bob "old one" >/dev/null
  storage_send demo alice bob "old two" >/dev/null
  pos=$(storage_sync_history_position demo)
  storage_sync_start_after demo "$SERVER_ID" "$TEAM_ID" 1 "$pos"
  # Non-vacuity: without a start the same store offers both.
  [ "$(_candidate_count "$(prepare_push)")" -eq 0 ]
  storage_send demo alice bob "new one" >/dev/null
  [ "$(_candidate_count "$(prepare_push)")" -eq 1 ]
}

@test "sync contract: without start-after the same history is offered (the control)" {
  storage_send demo alice bob "old one" >/dev/null
  storage_send demo alice bob "old two" >/dev/null
  [ "$(_candidate_count "$(prepare_push)")" -eq 2 ]
}

@test "sync contract: start-after is idempotent and never moves back" {
  local pos
  storage_send demo alice bob "old" >/dev/null
  pos=$(storage_sync_history_position demo)
  storage_sync_start_after demo "$SERVER_ID" "$TEAM_ID" 1 "$pos"
  storage_send demo alice bob "newer" >/dev/null
  # A second call with an older position must not bring "old" back into view.
  storage_sync_start_after demo "$SERVER_ID" "$TEAM_ID" 1 0
  [ "$(_candidate_count "$(prepare_push)")" -eq 1 ]
}

@test "sync contract: start-after keeps legacy history out too (the rewind does not undo it)" {
  _seed_legacy_history
  local pos
  pos=$(storage_sync_history_position demo)
  storage_sync_start_after demo "$SERVER_ID" "$TEAM_ID" 1 "$pos"
  [ "$(_candidate_count "$(prepare_push)")" -eq 0 ]
  storage_send demo alice bob "after the start" >/dev/null
  [ "$(_candidate_count "$(prepare_push)")" -eq 1 ]
}

@test "sync contract: start-after refuses a position that is not a number" {
  run storage_sync_start_after demo "$SERVER_ID" "$TEAM_ID" 1 "12;drop"
  [ "$status" -eq 13 ]
  run storage_sync_start_after demo "$SERVER_ID" "$TEAM_ID" 1 ""
  [ "$status" -eq 13 ]
}

push_fingerprint() {
  storage_sync_push_fingerprint demo "$SERVER_ID" "$TEAM_ID" 1
}

# mtime and size of each file, or "absent": on Linux the sqlite3 CLI removes
# the -wal file when its last connection closes, on macOS it leaves it empty.
store_file_stats() {
  local f
  for f in "$@"; do
    if [ -e "$f" ]; then
      stat -c '%Y %s' "$f" 2>/dev/null || stat -f '%m %z' "$f"
    else
      echo "$f absent"
    fi
  done
}

@test "sync contract: the push fingerprint stays put across idle prepares and moves on a send and on an ack (#1836)" {
  local db first again after_send after_ack stats_before stats_after
  db="$AGMSG_STORAGE_PATH/messages.db"
  # Before the first prepare there is no binding (nor sync tables): no
  # fingerprint, which the engine reads as unknown and answers with a prepare.
  [ -z "$(push_fingerprint 2>/dev/null)" ]

  prepare_push >/dev/null
  first=$(push_fingerprint | jq -c '.fingerprint')
  [ -n "$first" ]
  prepare_push >/dev/null
  again=$(push_fingerprint | jq -c '.fingerprint')
  [ "$again" = "$first" ]

  # Reading it writes nothing: the store's files are as they were.
  stats_before=$(store_file_stats "$db" "$db-wal")
  push_fingerprint >/dev/null
  stats_after=$(store_file_stats "$db" "$db-wal")
  [ "$stats_after" = "$stats_before" ]

  storage_send demo alice bob "new" >/dev/null
  after_send=$(push_fingerprint | jq -c '.fingerprint')
  [ "$after_send" != "$first" ]

  local candidates acks
  candidates=$(prepare_push)
  acks=$(printf '%s\n' "$candidates" | jq -c 'select(.type=="sync_push_candidate")
    | {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  [ -n "$acks" ]
  printf '%s\n' "$acks" | storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  after_ack=$(push_fingerprint | jq -c '.fingerprint')
  [ "$after_ack" != "$after_send" ]
  prepare_push >/dev/null
  [ "$(push_fingerprint | jq -c '.fingerprint')" = "$after_ack" ]
}

@test "sync contract: reprocess does not offer a row refused for an older key, and still finds the recoverable rows behind a page of them" {
  local final_ids=() i row page pending
  page=""
  for i in 1 2 3; do
    row=$(jq -nc --arg id "550e8400-e29b-41d4-a716-4466554400a$i" --arg seq "$i" '
      {type:"sync_pull_message",server_seq:$seq,id:$id,
       server_received_at:"2026-07-20T13:05:00.000000Z",
       envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
       status:"policy_violation",reason:"key-older-than-in-force",
       policy_revision:"0",local_security_revision:"0"}')
    page="$page$row"$'\n'
  done
  # Not in force HERE yet: a change may still be missing, so it stays a candidate.
  page="$page$(jq -nc '{type:"sync_pull_message",server_seq:"4",id:"550e8400-e29b-41d4-a716-4466554400b4",
     server_received_at:"2026-07-20T13:05:01.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-2",blob:"YWdl"},
     status:"policy_violation",reason:"epoch-not-in-force",
     policy_revision:"0",local_security_revision:"0"}')"$'\n'
  page="$page$(jq -nc '{type:"sync_pull_message",server_seq:"5",id:"550e8400-e29b-41d4-a716-4466554400b5",
     server_received_at:"2026-07-20T13:05:02.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-2",blob:"YWdl"},
     status:"pending_key",reason:"age identity missing",
     policy_revision:"0",local_security_revision:"0"}')"$'\n'
  page="$page"'{"type":"sync_pull_cursor","next_after":"5"}'
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # One row per page: the first page must not be the final-only rows.
  pending=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 1)
  [ "$(printf '%s\n' "$pending" | jq -sc '[.[]|select(.type=="sync_reprocess_candidate")|.server_seq]')" = '["4"]' ]
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 |
    jq -sc '[.[]|select(.type=="sync_reprocess_candidate")|.server_seq]')" = '["4","5"]' ]
}

@test "sync contract: a row marked as older-key can be undone by a new pull of the team that opens it" {
  local wire=550e8400-e29b-41d4-a716-4466554400c1 marked reopened
  marked=$(jq -nc --arg id "$wire" '
    {type:"sync_pull_message",server_seq:"1",id:$id,
     server_received_at:"2026-07-20T13:05:00.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
     status:"policy_violation",reason:"key-older-than-in-force",
     policy_revision:"0",local_security_revision:"0"}')
  printf '%s\n%s\n' "$marked" '{"type":"sync_pull_cursor","next_after":"1"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 </dev/null |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 0 ]
  # The same wire id read again and now openable: the mark gives way.
  reopened=$(printf '%s\n' "$marked" | jq -c '
    .status="importable" | .reason="" |
    .projection={body:"opened by a new pull",
      created_at:"2026-07-20T13:05:00.000000Z",from_agent:"alice",to_agent:"bob"}')
  printf '%s\n%s\n' "$reopened" '{"type":"sync_pull_cursor","next_after":"1"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="opened by a new pull")]|length')" -eq 1 ]
}

@test "sync contract: a row stored before the older-key mark is a candidate once and leaves the blocking count when reprocessing marks it" {
  local wire=550e8400-e29b-41d4-a716-4466554400d1 old marked count
  old=$(jq -nc --arg id "$wire" '
    {type:"sync_pull_message",server_seq:"1",id:$id,
     server_received_at:"2026-07-20T13:05:00.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
     status:"policy_violation",reason:"envelope key_id violates effective epoch",
     policy_revision:"0",local_security_revision:"0"}')
  printf '%s\n%s\n' "$old" '{"type":"sync_pull_cursor","next_after":"1"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  count=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 </dev/null |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')
  [ "$count" -eq 1 ]
  # Reprocessing evaluates it again; the epochs now say the key is older, so it is marked.
  marked=$(printf '%s\n' "$old" | jq -c '.reason="key-older-than-in-force"')
  printf '%s\n%s\n' "$marked" '{"type":"sync_pull_cursor","next_after":"1"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  count=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 </dev/null |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')
  [ "$count" -eq 0 ]
}

@test "sync contract: a store put back behind the server seals nothing; after reading, the message goes out with the NEW key (two real age keys)" {
  local vectors="$BATS_TEST_DIRNAME/../docs/spec/vectors/age-v1-vectors.json" old_key new_key behind_out ready_out
  old_key=$(jq -nc --arg r "$(jq -r '.recipient_sets.team_a.recipient' "$vectors")" '
    {type:"sync_prepare",envelope_v:1,cipher:"age-v1",key_id:"epoch-1",recipients:[$r],
     max_blob_bytes:1048576,allow_new:true,server_current_seq:"5"}')
  new_key=$(jq -nc --arg r "$(jq -r '.recipient_sets.team_b.recipient' "$vectors")" '
    {type:"sync_prepare",envelope_v:1,cipher:"age-v1",key_id:"epoch-2",recipients:[$r],
     max_blob_bytes:1048576,allow_new:true,server_current_seq:"5"}')
  storage_send demo alice bob waiting >/dev/null
  # Cycle 1: the store was resynced (cursor 0) while the server is at 5. The key in force
  # on this computer is still the old one, because the change record is in the unread part.
  behind_out=$(printf '%s\n' "$old_key" | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$behind_out" | jq -s '.[0].behind')" = true ]
  [ "$(printf '%s\n' "$behind_out" | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 0 ]
  # Between the cycles, look into the store: no sealed row, no reservation.
  [ "$(agmsg_sqlite "$(agmsg_db_path demo)" "SELECT COUNT(*) FROM sync_messages;" | tr -d "\r")" -eq 0 ]
  # The read (here: the cursor reaching 5), then cycle 2 with the key now in force.
  printf '%s\n' '{"type":"sync_pull_cursor","next_after":"5"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  ready_out=$(printf '%s\n' "$new_key" | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$ready_out" | jq -s '.[0].behind')" = false ]
  [ "$(printf '%s\n' "$ready_out" | jq -sr '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 1 ]
  [ "$(printf '%s\n' "$ready_out" | jq -sr '[.[]|select(.type=="sync_push_candidate")][0].envelope.key_id')" = epoch-2 ]
  [ "$(agmsg_sqlite "$(agmsg_db_path demo)" "SELECT COUNT(*) FROM sync_messages;" | tr -d "\r")" -eq 1 ]
}

@test "sync contract: a cursor put back between the row selection and the write leaves no reservation" {
  local input out count db
  storage_send demo alice bob pending >/dev/null
  printf '%s\n' '{"type":"sync_pull_cursor","next_after":"3"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  db="$(agmsg_db_path demo)"
  PROBE_DB="$db"
  # The seam: the cursor goes back to 0 right after the rows were selected and before the
  # sealed rows are written (the bulk id source is the first thing the loop uses).
  eval "$(declare -f _sqlite_sync_uuid4_bulk | sed '1s/_sqlite_sync_uuid4_bulk/_saved_uuid_bulk/')"
  _sqlite_sync_uuid4_bulk() {
    agmsg_sqlite "$PROBE_DB" "UPDATE sync_bindings SET transport_cursor='0' WHERE local_team='demo';"
    _saved_uuid_bulk "$@"
  }
  input="$(jq -nc '{type:"sync_prepare",envelope_v:1,cipher:"none",key_id:null,recipients:[],max_blob_bytes:1048576,allow_new:true,server_current_seq:"3"}')"
  out="$(printf '%s\n' "$input" | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)"
  count="$(agmsg_sqlite "$db" "SELECT count(*) FROM sync_messages WHERE local_team='demo' AND direction='push';")"
  [ "$count" = 0 ]
  [ "$(printf '%s\n' "$out" | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 0 ]
}

@test "sync contract: reprocess scope=unconfigured offers only rows stored while the sync was not set up, and a row no key opens leaves it once evaluated" {
  local owed=550e8400-e29b-41d4-a716-446655440040
  local other=550e8400-e29b-41d4-a716-446655440041
  local waiting=550e8400-e29b-41d4-a716-446655440042
  local row page
  row() { # <seq> <id> <status> <reason>
    jq -nc --arg seq "$1" --arg id "$2" --arg status "$3" --arg reason "$4" \
      '{type:"sync_pull_message",server_seq:$seq,id:$id,
        server_received_at:"2026-07-20T13:05:00.000000Z",
        envelope:{v:1,cipher:"age-v1",key_id:"epoch-nobody-holds",blob:"YWdl"},
        status:$status,reason:$reason,policy_revision:"0",local_security_revision:"0"}'
  }
  page=$(printf '%s\n%s\n%s\n%s\n' \
    "$(row 1 "$owed" unsupported_cipher 'age-v1 is not configured')" \
    "$(row 2 "$other" unsupported_cipher 'some other reason')" \
    "$(row 3 "$waiting" pending_key 'no key')" \
    '{"type":"sync_pull_cursor","next_after":"3"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null

  # Only the row stored while the sync was not set up is owed.
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 "" unconfigured |
    jq -sc '[.[]|select(.type=="sync_reprocess_candidate")|.id]')" = "$(jq -nc --arg id "$owed" '[$id]')" ]

  # Evaluated with the sync set up, a row no held key opens is waiting for a key (pending_key),
  # not "not configured": it leaves the owed scope, so it cannot keep sending waiting.
  printf '%s\n%s\n' "$(row 1 "$owed" pending_key 'no key')" '{"type":"sync_pull_cursor","next_after":"3"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 "" unconfigured |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 0 ]
  # It is still a candidate of the key-material scope (unlock), unchanged.
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 3 ]
  # The driver states the scope among its capabilities.
  [[ "$(storage_describe)" == *reprocess-unconfigured* ]]
}
