#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export AGMSG_STORAGE_DRIVER=jsonl
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_init demo >/dev/null
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
  PREPARE='{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"recipients":[],"max_blob_bytes":1048576,"allow_new":true}'
}

teardown() { teardown_test_env; }

prepare_push() {
  printf '%s\n' "$PREPARE" |
    storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 "${1:-100}"
}

candidate_of() { printf '%s\n' "$1" | jq -c 'select(.type=="sync_push_candidate")'; }

@test "jsonl sync advertises Stage-1 only when its runtime seam is available" {
  run storage_describe
  [ "$status" -eq 0 ]
  [[ "$output" == *"capabilities=stage1-sync"* ]]
}

@test "jsonl prepare publishes a byte-stable age-v1 envelope through the cipher seam" {
  local age_bin="${AGMSG_AGE_BIN:-age}"
  command -v "$age_bin" >/dev/null 2>&1 || agmsg_age_unavailable "age CLI is not installed"
  local recipient age_prepare first second
  recipient=$(jq -r '.recipient_sets.team_a.recipient' \
    "$BATS_TEST_DIRNAME/../docs/spec/vectors/age-v1-vectors.json")
  age_prepare=$(jq -nc --arg recipient "$recipient" '
    {type:"sync_prepare",envelope_v:1,cipher:"age-v1",key_id:"epoch-1",
     recipients:[$recipient],max_blob_bytes:1048576,allow_new:true}')
  storage_send demo alice bob encrypted >/dev/null
  first=$(printf '%s\n' "$age_prepare" |
    storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  second=$(printf '%s\n' "$age_prepare" |
    storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(candidate_of "$first" | jq -c '{local_id,id,envelope}')" = \
    "$(candidate_of "$second" | jq -c '{local_id,id,envelope}')" ]
  candidate_of "$first" | jq -e '
    .envelope.cipher=="age-v1" and .envelope.key_id=="epoch-1" and
    (.envelope.blob|type)=="string" and (.envelope.blob|length)>0' >/dev/null
}

@test "jsonl sync publishes one byte-stable reservation and abandons a pre-commit seal" {
  storage_send demo alice bob stable >/dev/null
  local first second log
  first=$(prepare_push)
  second=$(prepare_push)
  [ "$(candidate_of "$first" | jq -c '{local_position,local_id,id,envelope}')" = \
    "$(candidate_of "$second" | jq -c '{local_position,local_id,id,envelope}')" ]

  storage_send demo alice bob crash-before-publish >/dev/null
  export AGMSG_SYNC_TEST_ABORT_AFTER_SEAL=1
  run prepare_push
  [ "$status" -eq 75 ]
  unset AGMSG_SYNC_TEST_ABORT_AFTER_SEAL
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  [ "$(jq -s '[.[]|select(.type=="sync_prepare_commit")|.reservations[]|
    select(.local_id as $id | $id != null)]|length' "$log")" -eq 1 ]
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 2 ]
}

@test "jsonl append rollback removes a partial transition before releasing the lock" {
  storage_send demo alice bob partial-append >/dev/null
  local log before after
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  before=$(cksum "$log")
  export AGMSG_SYNC_TEST_PARTIAL_APPEND_BYTES=17
  run prepare_push
  [ "$status" -eq 75 ]
  unset AGMSG_SYNC_TEST_PARTIAL_APPEND_BYTES
  after=$(cksum "$log")
  [ "$before" = "$after" ]
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 1 ]
}

@test "jsonl sync rejects duplicate-key input and journal records before mutation" {
  storage_send demo alice bob strict >/dev/null
  local log input; log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  input="$BATS_TEST_TMPDIR/duplicate-input.jsonl"
  printf '%s\n' '{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"recipients":[],"max_blob_bytes":1048576,"allow_new":true,"allow_new":false}' > "$input"
  run storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100 < "$input"
  [ "$status" -ne 0 ]
  [ "$(jq -s '[.[]|select(.type|startswith("sync_"))]|length' "$log")" -eq 0 ]

  printf '%s\n' '{"type":"sync_generation","generation":"550e8400-e29b-41d4-a716-446655440000","generation":"550e8400-e29b-41d4-a716-446655440001"}' >> "$log"
  run prepare_push
  [ "$status" -ne 0 ]
  [ "$(grep -c '"type":"sync_prepare_commit"' "$log" || true)" -eq 0 ]
}

@test "jsonl fold accepts pre-integration commits without conflict or digest fields" {
  storage_send demo alice bob legacy >/dev/null
  local prepared candidate ack log rewritten later
  prepared=$(prepare_push); candidate=$(candidate_of "$prepared")
  ack=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$ack" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  rewritten="$BATS_TEST_TMPDIR/legacy-events.jsonl"
  jq -c 'if .type=="sync_prepare_commit" then del(.conflicts) |
      .reservations |= map(del(.payload_digest))
    elif .type=="sync_reconcile_commit" then del(.conflicts) else . end' \
    "$log" > "$rewritten"
  mv "$rewritten" "$log"
  storage_send demo alice bob after-upgrade >/dev/null
  run prepare_push
  [ "$status" -eq 0 ]
  later=$(candidate_of "$output")
  [ "$(printf '%s\n' "$later" | jq -r .local_id)" != \
    "$(printf '%s\n' "$candidate" | jq -r .local_id)" ]
}

@test "jsonl reconcile advances only an acknowledged contiguous byte-offset prefix" {
  storage_send demo alice bob one >/dev/null
  storage_send demo alice bob two >/dev/null
  storage_send demo alice bob three >/dev/null
  local prepared first later result last_position
  prepared=$(prepare_push 3)
  first=$(printf '%s\n' "$prepared" | jq -c 'select(.type=="sync_push_candidate")' | sed -n '1p')
  later=$(printf '%s\n' "$prepared" | jq -cs '
    [ .[] | select(.type=="sync_push_candidate") ][1:]
    | to_entries[]
    | {type:"sync_push_ack",local_position:.value.local_position,id:.value.id,
       server_seq:((.key + 2)|tostring),disposition:"stored"}')
  result=$(printf '%s\n' "$later" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = 0 ]
  result=$(printf '%s\n' "$first" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}' |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  last_position=$(printf '%s\n' "$prepared" |
    jq -r 'select(.type=="sync_push_candidate")|.local_position' | tail -n 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = "$last_position" ]
}

@test "jsonl reconcile durably records a conflicting immutable server sequence" {
  storage_send demo alice bob conflict >/dev/null
  local prepared candidate first second log before_cursor after_cursor
  prepared=$(prepare_push); candidate=$(candidate_of "$prepared")
  first=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  before_cursor=$(printf '%s\n' "$first" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 | jq -r .push_cursor)
  second=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"2",disposition:"stored"}')
  after_cursor=$(printf '%s\n' "$second" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 | jq -r .push_cursor)
  [ "$after_cursor" = "$before_cursor" ]
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  [ "$(jq -s '[.[]|select(.type=="sync_reconcile_commit")|.conflicts[]|
    select(.kind=="ack_sequence_conflict" and .expected_server_seq=="1" and
           .observed_server_seq=="2")]|length' "$log")" -eq 1 ]
  [ "$(jq -s '[.[]|select(.type=="sync_reconcile_commit")]|length' "$log")" -eq 2 ]
  printf '%s\n' "$second" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(jq -s '[.[]|select(.type=="sync_reconcile_commit")]|length' "$log")" -eq 2 ]
}

@test "jsonl reconcile atomically keeps valid acks beside a conflicting ack" {
  storage_send demo alice bob first >/dev/null
  local first first_candidate first_ack second second_candidate batch result log
  first=$(prepare_push); first_candidate=$(candidate_of "$first")
  first_ack=$(printf '%s\n' "$first_candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$first_ack" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  storage_send demo alice bob second >/dev/null
  second=$(prepare_push); second_candidate=$(candidate_of "$second")
  batch=$(printf '%s\n%s\n' \
    "$(printf '%s\n' "$second_candidate" | jq -c '
      {type:"sync_push_ack",local_position,id,server_seq:"2",disposition:"stored"}')" \
    "$(printf '%s\n' "$first_candidate" | jq -c '
      {type:"sync_push_ack",local_position,id,server_seq:"3",disposition:"duplicate"}')")
  result=$(printf '%s\n' "$batch" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r .push_cursor)" = \
    "$(printf '%s\n' "$second_candidate" | jq -r .local_position)" ]
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  jq -e -s '[.[]|select(.type=="sync_reconcile_commit")][-1] |
    (.acks|length)==1 and (.acks[0].server_seq=="2") and
    (.conflicts|length)==1 and (.conflicts[0].observed_server_seq=="3")' "$log" >/dev/null
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 0 ]
}

@test "jsonl prepare durably rejects one local id with different payloads" {
  local id log first_at
  id=$(storage_send demo alice bob first-payload)
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  first_at=$(jq -r --arg id "$id" 'select(.id==$id)|.at' "$log")
  jq -nc --arg id "$id" --arg at "$first_at" '
    {type:"message_sent",id:$id,team:"demo",from:"alice",to:"bob",
     body:"different-payload",at:$at}' >> "$log"
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 0 ]
  [ "$(jq -s '[.[]|select(.type=="sync_prepare_commit")|.conflicts[]|
    select(.kind=="local_payload_conflict")]|length' "$log")" -eq 1 ]
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(jq -s '[.[]|select(.type=="sync_prepare_commit")]|length' "$log")" -eq 1 ]
}

@test "jsonl prepare commits clean reservations and payload conflicts in one transition" {
  local clean conflict_id at log before
  clean=$(storage_send demo alice bob clean)
  conflict_id=$(storage_send demo alice bob first)
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  at=$(jq -r --arg id "$conflict_id" 'select(.id==$id)|.at' "$log")
  jq -nc --arg id "$conflict_id" --arg at "$at" '
    {type:"message_sent",id:$id,team:"demo",from:"alice",to:"bob",body:"second",at:$at}' >> "$log"
  before=$(cksum "$log")
  export AGMSG_SYNC_TEST_PARTIAL_APPEND_BYTES=31
  run prepare_push
  [ "$status" -eq 75 ]
  unset AGMSG_SYNC_TEST_PARTIAL_APPEND_BYTES
  [ "$(cksum "$log")" = "$before" ]
  run prepare_push
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -sr '[.[]|select(.type=="sync_push_candidate")][0].local_id')" = "$clean" ]
  [ "$(jq -s '[.[]|select(.type=="sync_prepare_commit")]|length' "$log")" -eq 1 ]
  jq -e -s '[.[]|select(.type=="sync_prepare_commit")][0] |
    (.reservations|length)==1 and (.conflicts|length)==1' "$log" >/dev/null
}

@test "jsonl reconcile validates every ack before creating sync state" {
  local log
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  run storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 <<'EOF'
{"type":"sync_push_ack","local_position":"1","id":"not-a-wire-id","server_seq":"1","disposition":"stored"}
EOF
  [ "$status" -ne 0 ]
  [ "$(jq -s '[.[]|select(.type|startswith("sync_"))]|length' "$log")" -eq 0 ]
  run storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 <<'EOF'
{"type":"sync_push_ack","local_position":"1","id":"550e8400-e29b-41d4-a716-446655440099","server_seq":"1","disposition":"stored"}
EOF
  [ "$status" -ne 0 ]
  [ "$(jq -s '[.[]|select(.type|startswith("sync_"))]|length' "$log")" -eq 0 ]
}

@test "jsonl pull atomically reconciles echo, imports once, and projects normal local views" {
  storage_send demo alice bob outgoing >/dev/null
  local prepared candidate ack echo remote page result log
  prepared=$(prepare_push); candidate=$(candidate_of "$prepared")
  ack=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$ack" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  echo=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_pull_message",server_seq:"1",id,envelope,
     server_received_at:"2026-07-22T11:00:00.000000Z",status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{body:"outgoing",created_at:"2026-07-22T11:00:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  remote=$(jq -nc '{type:"sync_pull_message",server_seq:"2",
    id:"550e8400-e29b-41d4-a716-446655440000",
    server_received_at:"2026-07-22T11:00:01.000000Z",
    envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
    policy_revision:"0",local_security_revision:"0",
    projection:{body:"incoming",created_at:"2026-07-22T11:00:01.000000Z",
                from_agent:"carol",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n%s\n' "$echo" "$remote" \
    '{"type":"sync_pull_cursor","next_after":"2"}')
  result=$(printf '%s\n' "$page" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].transport_cursor')" = 2 ]
  [ "$(storage_history demo | jq -s 'length')" -eq 2 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="incoming")]|length')" -eq 1 ]
  [ "$(storage_list_unread demo bob | jq -s '[.[]|select(.body=="incoming")]|length')" -eq 1 ]
  local fake_bin="$BATS_TEST_TMPDIR/fake-bin" marker="$BATS_TEST_TMPDIR/duckdb-called"
  mkdir -p "$fake_bin"
  printf '#!/usr/bin/env bash\n: > %q\nexit 99\n' "$marker" > "$fake_bin/duckdb"
  chmod +x "$fake_bin/duckdb"
  run env PATH="$fake_bin:$PATH" AGMSG_JSONL_ENGINE=duckdb bash -c '
    source "$1"; agmsg_storage_load; storage_list_unread demo bob
  ' _ "$SCRIPTS/lib/storage.sh"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -s '[.[]|select(.body=="incoming")]|length')" -eq 1 ]
  [ ! -e "$marker" ]
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="incoming")]|length')" -eq 1 ]
  [ "$(prepare_push | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 0 ]
  storage_compact demo >/dev/null
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="incoming")]|length')" -eq 1 ]
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  jq -e -s '[.[]|select(.type=="sync_pull_commit")][0]
    | (.transport_cursor=="2" and ([.messages[]|select(.local_event!=null)]|length)==1)' \
    "$log" >/dev/null
}

@test "jsonl reprocess promotes a durable blocking envelope without moving transport" {
  local blocked page pending reevaluated result
  blocked=$(jq -nc '{type:"sync_pull_message",server_seq:"1",
    id:"550e8400-e29b-41d4-a716-446655440020",
    server_received_at:"2026-07-22T11:03:00.000000Z",
    envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
    status:"pending_key",reason:"identity unavailable",
    policy_revision:"0",local_security_revision:"0"}')
  page=$(printf '%s\n%s\n' "$blocked" '{"type":"sync_pull_cursor","next_after":"1"}')
  printf '%s\n' "$page" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  pending=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$pending" | jq -sr '[.[]|select(.type=="sync_state")][0].transport_cursor')" = 1 ]
  [ "$(printf '%s\n' "$pending" | jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 1 ]
  reevaluated=$(printf '%s\n' "$pending" | jq -c '
    select(.type=="sync_reprocess_candidate") |
    {type:"sync_pull_message",server_seq,id,server_received_at,envelope,
     status:"importable",policy_revision:"0",local_security_revision:"0",
     projection:{body:"decrypted",created_at:"2026-07-22T11:03:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  result=$(printf '%s\n%s\n' "$reevaluated" \
    '{"type":"sync_pull_cursor","next_after":"1"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].transport_cursor')" = 1 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="decrypted")]|length')" -eq 1 ]
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 0 ]
}

@test "jsonl reprocess acknowledges a roster projection without making a message" {
  local wire blocked page reevaluated result
  wire=550e8400-e29b-41d4-a716-446655440021
  blocked=$(jq -nc --arg id "$wire" '{type:"sync_pull_message",server_seq:"1",id:$id,
    server_received_at:"2026-07-30T20:33:33.000000Z",
    envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
    status:"unsupported_cipher",reason:"age-v1 is not configured",
    policy_revision:"0",local_security_revision:"0"}')
  page=$(printf '%s\n%s\n' "$blocked" '{"type":"sync_pull_cursor","next_after":"1"}')
  printf '%s\n' "$page" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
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
  [ "$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 100 |
    jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 0 ]
}

@test "jsonl reprocess keyset pages reach candidates beyond a permanent first page" {
  local records="" page first token second
  local index wire
  for index in 1 2 3; do
    wire=$(printf '550e8400-e29b-41d4-a716-%012d' "$((30 + index))")
    records="${records}$(jq -nc --arg seq "$index" --arg id "$wire" '
      {type:"sync_pull_message",server_seq:$seq,id:$id,
       server_received_at:"2026-07-22T11:04:00.000000Z",
       envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
       status:"authentication_failed",reason:"permanent in this round",
       policy_revision:"0",local_security_revision:"0"}')"$'\n'
  done
  page="${records}{\"type\":\"sync_pull_cursor\",\"next_after\":\"3\"}"
  printf '%s\n' "$page" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  first=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 2)
  [ "$(printf '%s\n' "$first" | jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 2 ]
  token=$(printf '%s\n' "$first" | jq -r 'select(.type=="sync_reprocess_page")|.next_after')
  [ "$(printf '%s\n' "$first" | jq -r 'select(.type=="sync_reprocess_page")|.has_more')" = true ]
  second=$(storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 2 "$token")
  [ "$(printf '%s\n' "$second" | jq -s '[.[]|select(.type=="sync_reprocess_candidate")]|length')" -eq 1 ]
  [ "$(printf '%s\n' "$second" | jq -r 'select(.type=="sync_reprocess_candidate")|.server_seq')" = 3 ]
  [ "$(printf '%s\n' "$second" | jq -r 'select(.type=="sync_reprocess_page")|.has_more')" = false ]
}

@test "jsonl reprocess rejects a malformed page token before state initialization" {
  local log before
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  before=$(cksum "$log")
  run storage_sync_reprocess demo "$SERVER_ID" "$TEAM_ID" 1 2 malformed-token
  [ "$status" -ne 0 ]
  [ "$(cksum "$log")" = "$before" ]
}

@test "jsonl pull durably rejects a pre-echo server sequence conflict" {
  storage_send demo alice bob outgoing >/dev/null
  local prepared candidate ack conflict page result
  prepared=$(prepare_push); candidate=$(candidate_of "$prepared")
  ack=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$ack" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  conflict=$(jq -nc '{type:"sync_pull_message",server_seq:"1",
    id:"550e8400-e29b-41d4-a716-446655440010",
    server_received_at:"2026-07-22T11:01:00.000000Z",
    envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
    policy_revision:"0",local_security_revision:"0",
    projection:{body:"must-not-import",created_at:"2026-07-22T11:01:00.000000Z",
                from_agent:"mallory",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n' "$conflict" \
    '{"type":"sync_pull_cursor","next_after":"1"}')
  result=$(printf '%s\n' "$page" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r 'select(.type=="sync_apply_outcome")|.status')" = \
    corrupt_state ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="must-not-import")]|length')" -eq 0 ]
}

@test "jsonl pull accepts the holes roster mutations leave in the sequence" {
  # Roster rows consume team_seq but the engine routes them to the roster
  # driver, so this driver legitimately sees a page that starts above its
  # cursor, ends on a row it was never handed, or carries no rows at all.
  # Contiguity belongs to the engine, which still sees the whole page.
  local roster_only gapped result
  roster_only='{"type":"sync_pull_cursor","next_after":"2"}'
  result=$(printf '%s\n' "$roster_only" |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].transport_cursor')" = 2 ]
  gapped=$(jq -nc '{type:"sync_pull_message",server_seq:"4",
    id:"550e8400-e29b-41d4-a716-446655440020",
    server_received_at:"2026-07-22T11:02:00.000000Z",
    envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
    policy_revision:"0",local_security_revision:"0",
    projection:{body:"after-a-roster-gap",created_at:"2026-07-22T11:02:00.000000Z",
                from_agent:"carol",to_agent:"bob"}}')
  result=$(printf '%s\n%s\n' "$gapped" \
    '{"type":"sync_pull_cursor","next_after":"6"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -sr '.[0].transport_cursor')" = 6 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="after-a-roster-gap")]|length')" -eq 1 ]
  printf '%s\n' '{"type":"sync_pull_cursor","next_after":"5"}' \
    > "$BATS_TEST_TMPDIR/backwards.jsonl"
  run storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 \
    < "$BATS_TEST_TMPDIR/backwards.jsonl"
  [ "$status" -ne 0 ]
  [[ "$output" == *"pull cursor cannot move backwards"* ]]
}

@test "jsonl pull echo before POST acknowledgement durably reconciles the reservation" {
  storage_send demo alice bob early-echo >/dev/null
  local prepared candidate echo page after
  prepared=$(prepare_push); candidate=$(candidate_of "$prepared")
  echo=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_pull_message",server_seq:"1",id,envelope,
     server_received_at:"2026-07-22T11:02:00.000000Z",status:"importable",
     policy_revision:"0",local_security_revision:"0",
     projection:{body:"early-echo",created_at:"2026-07-22T11:02:00.000000Z",
                 from_agent:"alice",to_agent:"bob"}}')
  page=$(printf '%s\n%s\n' "$echo" \
    '{"type":"sync_pull_cursor","next_after":"1"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  after=$(prepare_push)
  [ "$(printf '%s\n' "$after" | jq -s '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 0 ]
  [ "$(storage_history demo | jq -s '[.[]|select(.body=="early-echo")]|length')" -eq 1 ]
}

@test "jsonl compaction rotates generation but preserves in-flight wire acknowledgement" {
  storage_send demo alice bob compact-safe >/dev/null
  local before candidate old_generation after new_candidate new_generation ack result
  before=$(prepare_push); candidate=$(candidate_of "$before")
  old_generation=$(printf '%s\n' "$before" | jq -r 'select(.type=="sync_state")|.driver_generation')
  storage_compact demo >/dev/null
  after=$(prepare_push); new_candidate=$(candidate_of "$after")
  new_generation=$(printf '%s\n' "$after" | jq -r 'select(.type=="sync_state")|.driver_generation')
  [ "$old_generation" != "$new_generation" ]
  [ "$(printf '%s\n' "$candidate" | jq -c '{local_id,id,envelope}')" = \
    "$(printf '%s\n' "$new_candidate" | jq -c '{local_id,id,envelope}')" ]
  ack=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  result=$(printf '%s\n' "$ack" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r '.push_cursor')" = \
    "$(printf '%s\n' "$new_candidate" | jq -r '.local_position')" ]
}

@test "jsonl compaction does not reuse a physical push offset as the new generation cursor" {
  storage_send demo alice bob before-compact >/dev/null
  local first candidate ack second later result
  first=$(prepare_push); candidate=$(candidate_of "$first")
  ack=$(printf '%s\n' "$candidate" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"1",disposition:"stored"}')
  printf '%s\n' "$ack" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  storage_compact demo >/dev/null
  storage_send demo alice bob after-compact >/dev/null
  second=$(prepare_push); later=$(candidate_of "$second")
  [ "$(printf '%s\n' "$later" | jq -r .local_id)" != "$(printf '%s\n' "$candidate" | jq -r .local_id)" ]
  ack=$(printf '%s\n' "$later" | jq -c '
    {type:"sync_push_ack",local_position,id,server_seq:"2",disposition:"stored"}')
  result=$(printf '%s\n' "$ack" |
    storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$result" | jq -r .push_cursor)" = \
    "$(printf '%s\n' "$later" | jq -r .local_position)" ]
}

@test "jsonl rewrite crash after new generation append leaves the original journal untouched" {
  storage_send demo alice bob rewrite-crash >/dev/null
  prepare_push >/dev/null
  local log before after
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  before=$(cksum "$log")
  export AGMSG_SYNC_TEST_ABORT_AFTER_ROTATE_APPEND=1
  run storage_compact demo
  [ "$status" -eq 13 ]
  unset AGMSG_SYNC_TEST_ABORT_AFTER_ROTATE_APPEND
  after=$(cksum "$log")
  [ "$before" = "$after" ]
  run prepare_push
  [ "$status" -eq 0 ]
}

@test "jsonl concurrent prepare converges on one journal winner" {
  storage_send demo alice bob concurrent >/dev/null
  # Model mkdir implementations that report success for a racing EEXIST.
  # Both contenders must reach mkdir before either enters the journal helper.
  local shim="$BATS_TEST_TMPDIR/mkdir-shim"
  export JSONL_REAL_MKDIR="$(command -v mkdir)"
  export JSONL_MKDIR_ARRIVALS="$BATS_TEST_TMPDIR/mkdir-arrivals"
  mkdir -p "$shim" "$JSONL_MKDIR_ARRIVALS"
  cat > "$shim/mkdir" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *events.jsonl.lock)
    "$JSONL_REAL_MKDIR" -p "$@" || exit $?
    : > "$JSONL_MKDIR_ARRIVALS/$$"
    for ((i=0; i<500; i++)); do
      arrivals=("$JSONL_MKDIR_ARRIVALS"/*)
      [ "${#arrivals[@]}" -ge 16 ] && exit 0
      sleep 0.01
    done
    exit 1 ;;
  *) exec "$JSONL_REAL_MKDIR" "$@" ;;
esac
SH
  chmod +x "$shim/mkdir"
  export PATH="$shim:$PATH"
  local first="$BATS_TEST_TMPDIR/prepare-0" log i pid expected wait_rc=0
  local pids=()
  for ((i=0; i<16; i++)); do
    (printf '%s\n' "$PREPARE" |
      storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100 >"$BATS_TEST_TMPDIR/prepare-$i") 3>&- 4>&- &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || wait_rc=$?; done
  [ "$wait_rc" -eq 0 ]
  expected="$(candidate_of "$(cat "$first")" | jq -c '{local_id,id,envelope}')"
  [ -n "$expected" ]
  for ((i=1; i<16; i++)); do
    [ "$(candidate_of "$(cat "$BATS_TEST_TMPDIR/prepare-$i")" | jq -c '{local_id,id,envelope}')" = "$expected" ]
  done
  log="$(dirname "$(agmsg_db_path demo)")/events.jsonl"
  [ "$(jq -s '[.[]|select(.type=="sync_prepare_commit")]|length' "$log")" -eq 1 ]
}

@test "jsonl team rename rotates offsets and preserves the durable wire mapping" {
  storage_send demo alice bob rename-safe >/dev/null
  local before candidate after rebound
  before=$(prepare_push); candidate=$(candidate_of "$before")
  storage_rename_team demo renamed >/dev/null
  after=$(printf '%s\n' "$PREPARE" |
    storage_sync_prepare_push renamed "$SERVER_ID" "$TEAM_ID" 1 100)
  rebound=$(candidate_of "$after")
  [ "$(printf '%s\n' "$candidate" | jq -c '{local_id,id,envelope}')" = \
    "$(printf '%s\n' "$rebound" | jq -c '{local_id,id,envelope}')" ]
  [ "$(storage_history renamed | jq -s '[.[]|select(.body=="rename-safe")]|length')" -eq 1 ]
}

# A body that is not valid UTF-8 is kept in the log as `body_b64` (its exact
# bytes) beside a lossy `body`. The sync must seal, and write back, the bytes.

# Seal A's messages, open the envelopes the way the other machine does, apply
# them to a second jsonl store, and print that store's message bodies as hex.
_jsonl_bodies_through_sync() {
  local b_store="$BATS_TEST_TMPDIR/store-b" candidates records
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
  # The bytes B's log holds for each message: body_b64 decoded when it has one.
  AGMSG_STORAGE_PATH="$b_store" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load
    storage_history demo' _ "$SCRIPTS" |
    while IFS= read -r l; do
      b64=$(printf '%s' "$l" | jq -r '.body_b64 // empty')
      if [ -n "$b64" ]; then printf '%s' "$b64" | base64 -d | od -An -v -tx1 | tr -d ' \n'
      else printf '%s' "$l" | jq -j '.body' | od -An -v -tx1 | tr -d ' \n'; fi
      printf '\n'
    done
}

@test "jsonl sync: a body that is not valid UTF-8 reaches the other machine as the same bytes" {
  storage_send demo alice bob "first, plain" >/dev/null
  printf 'a\0\xff\0b' > "$BATS_TEST_TMPDIR/mixed"
  storage_send demo alice bob "" "$BATS_TEST_TMPDIR/mixed" >/dev/null
  storage_send demo alice bob "x=$(printf '\xe3\x81')" >/dev/null
  [ "$(_jsonl_bodies_through_sync 3)" = "$(printf '%s\n%s\n%s' "$(printf 'first, plain' | od -An -v -tx1 | tr -d ' \n')" "6100ff0062" "783de381")" ]
}

@test "jsonl sync: the payload digest names the exact bytes, so two bodies that differ only in a bad byte are not the same message" {
  storage_send demo alice bob "x=$(printf '\xff')" >/dev/null
  storage_send demo alice bob "x=$(printf '\xfe')" >/dev/null
  local out
  out=$(prepare_push | grep '"type":"sync_push_candidate"')
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = "2" ]
  [ "$(printf '%s\n' "$out" | jq -s '[.[].envelope.blob] | unique | length')" = "2" ]
}

@test "sqlite import: a jsonl export with body_b64 lands as the same bytes" {
  local out="$BATS_TEST_TMPDIR/export.jsonl" sqlite_store="$BATS_TEST_TMPDIR/store-s"
  storage_send demo alice bob "x=$(printf '\xff\xfe')y" >/dev/null
  storage_history demo > "$out"
  AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$sqlite_store" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load
    storage_init demo >/dev/null; storage_import demo "$2"' _ "$SCRIPTS" "$out"
  [ "$(sqlite3 "$(AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$sqlite_store" bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; agmsg_db_path demo' _ "$SCRIPTS")" \
    "SELECT lower(hex(CAST(body AS BLOB))) FROM events WHERE type='message_sent'")" = "783dfffe79" ]
}

# Import into the sqlite store from a jsonl export (storage_import).
_import_into_sqlite() {  # <file>; prints the store's body hexes
  local store="$BATS_TEST_TMPDIR/store-imp"
  AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$store" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load
    storage_init demo >/dev/null; storage_import demo "$2"' _ "$SCRIPTS" "$1"
}
_imported_hexes() {
  AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store-imp" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load
    sqlite3 "$(agmsg_db_path demo)" "SELECT lower(hex(CAST(body AS BLOB))) FROM events WHERE type='"'"'message_sent'"'"' ORDER BY seq"' _ "$SCRIPTS"
}

@test "sqlite import: a body that is valid UTF-8 and holds a NUL lands with the NUL" {
  printf 'a\0b' > "$BATS_TEST_TMPDIR/nulbody"
  storage_send demo alice bob "" "$BATS_TEST_TMPDIR/nulbody" >/dev/null
  storage_history demo > "$BATS_TEST_TMPDIR/e.jsonl"
  _import_into_sqlite "$BATS_TEST_TMPDIR/e.jsonl"
  [ "$(_imported_hexes)" = "610062" ]
}

@test "sqlite import: a body_b64 that is not base64 is an error for that message, not a quiet fallback to the lossy text" {
  printf '%s\n' '{"type":"message_sent","id":"01a1bda1-6750-7046-807d-dc8104d1bfd1","team":"demo","from":"alice","to":"bob","body":"fallback","at":"2026-11-09T00:07:14Z","body_b64":"%%%"}' > "$BATS_TEST_TMPDIR/bad.jsonl"
  run _import_into_sqlite "$BATS_TEST_TMPDIR/bad.jsonl"
  [ "$status" -ne 0 ]
  LC_ALL=C grep -qF "not valid base64" <<<"$output"
  [ -z "$(_imported_hexes)" ]
}

@test "sqlite import: a failing insert is still the import's status, with or without a body file" {
  printf '%s\n' '{"type":"message_sent","id":"01a1bda1-6750-7046-807d-dc8104d1bfd1","team":"demo","from":"alice","to":"bob","body":"plain","at":"2026-11-09T00:07:14Z"}' > "$BATS_TEST_TMPDIR/one.jsonl"
  run env AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store-imp" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load; storage_init demo >/dev/null
    agmsg_sqlite() { return 13; }
    storage_import demo "$2"' _ "$SCRIPTS" "$BATS_TEST_TMPDIR/one.jsonl"
  [ "$status" -eq 13 ]
}

_two_plain_lines() {
  printf '%s\n' \
    '{"type":"message_sent","id":"01a1bda1-6750-7046-807d-dc8104d1bfd1","team":"demo","from":"alice","to":"bob","body":"one","at":"2026-11-09T00:07:14Z"}' \
    '{"type":"message_sent","id":"01a1bda1-6750-7046-807d-dc8104d1bfd2","team":"demo","from":"alice","to":"bob","body":"two","at":"2026-11-09T00:07:15Z"}' \
    > "$1"
}

@test "sqlite import: one failed insert fails the import even when a later one succeeds" {
  _two_plain_lines "$BATS_TEST_TMPDIR/two.jsonl"
  run env AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store-imp" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load; storage_init demo >/dev/null
    eval "_real_$(declare -f agmsg_sqlite)"
    _n=0
    agmsg_sqlite() {
      if [ "${1:-}" = -bail ]; then _n=$((_n + 1)); [ "$_n" -ne 1 ] || { cat >/dev/null; return 13; }; fi
      _real_agmsg_sqlite "$@"
    }
    storage_import demo "$2"' _ "$SCRIPTS" "$BATS_TEST_TMPDIR/two.jsonl"
  [ "$status" -eq 13 ]
}

@test "sqlite import: a body file sqlite cannot write is a failure, never an empty message" {
  printf 'a\0b' > "$BATS_TEST_TMPDIR/nulbody"
  storage_send demo alice bob "" "$BATS_TEST_TMPDIR/nulbody" >/dev/null
  storage_history demo > "$BATS_TEST_TMPDIR/e.jsonl"
  local shim="$BATS_TEST_TMPDIR/ro-mktemp" real
  real="$(command -v mktemp)"
  mkdir -p "$shim"
  printf '#!/usr/bin/env bash\nf="$("%s" "$@")" || exit $?\nchmod 400 "$f"\nprintf "%%s\\n" "$f"\n' "$real" > "$shim/mktemp"
  chmod +x "$shim/mktemp"
  PATH="$shim:$PATH" run _import_into_sqlite "$BATS_TEST_TMPDIR/e.jsonl"
  [ "$status" -ne 0 ]
  [ -z "$(_imported_hexes)" ]
}

@test "sqlite import: a body_b64 of '-' is checked like any other, not taken for a marker" {
  printf '%s\n' '{"type":"message_sent","id":"01a1bda1-6750-7046-807d-dc8104d1bfd1","team":"demo","from":"alice","to":"bob","body":"fallback","at":"2026-11-09T00:07:14Z","body_b64":"-"}' > "$BATS_TEST_TMPDIR/dash.jsonl"
  run _import_into_sqlite "$BATS_TEST_TMPDIR/dash.jsonl"
  [ "$status" -ne 0 ]
  [ -z "$(_imported_hexes)" ]
}

@test "sqlite import: a line that is not JSON stops the import with a message" {
  printf '%s\n' 'this is not json' > "$BATS_TEST_TMPDIR/junk.jsonl"
  run _import_into_sqlite "$BATS_TEST_TMPDIR/junk.jsonl"
  [ "$status" -ne 0 ]
  LC_ALL=C grep -qF "not valid JSON" <<<"$output"
}

@test "sqlite storage_send: a body file that is not there is a failed send, not a made-up id with no message" {
  run env AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store-imp" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load; storage_init demo >/dev/null
    storage_send demo alice bob "" /nonexistent/body-file' _ "$SCRIPTS"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  [ -z "$(_imported_hexes)" ]
}

@test "sqlite import: a failed read-mark returns the SQL status itself, not the status of the test after it" {
  printf '%s\n' '{"type":"message_read","id":"01a1bda1-6750-7046-807d-dc8104d1bfd9","team":"demo","agent":"bob","msg_id":"01a1bda1-6750-7046-807d-dc8104d1bfd1","at":"2026-11-09T00:07:16Z"}' > "$BATS_TEST_TMPDIR/read.jsonl"
  run env AGMSG_STORAGE_DRIVER=sqlite AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store-imp" bash -c '
    source "$1/lib/storage.sh"; agmsg_storage_load; storage_init demo >/dev/null
    agmsg_sqlite() { return 13; }
    storage_import demo "$2"' _ "$SCRIPTS" "$BATS_TEST_TMPDIR/read.jsonl"
  [ "$status" -eq 13 ]
}

@test "jsonl reprocess does not offer a row refused for an older key, and still finds the recoverable rows behind a page of them" {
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

@test "jsonl a row marked as older-key can be undone by a new pull of the team that opens it" {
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

@test "jsonl a row stored before the older-key mark is a candidate once and leaves the blocking count when reprocessing marks it" {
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

@test "jsonl a store put back behind the server seals nothing; after reading, the message goes out with the NEW key (two real age keys)" {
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
  [ "$(jq -s '[.[]|select(.type=="sync_prepare_commit")|.reservations|length]|add // 0' "$(find "$AGMSG_STORAGE_PATH" -name events.jsonl | head -n 1)")" -eq 0 ]
  # The read (here: the cursor reaching 5), then cycle 2 with the key now in force.
  printf '%s\n' '{"type":"sync_pull_cursor","next_after":"5"}' |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  ready_out=$(printf '%s\n' "$new_key" | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100)
  [ "$(printf '%s\n' "$ready_out" | jq -s '.[0].behind')" = false ]
  [ "$(printf '%s\n' "$ready_out" | jq -sr '[.[]|select(.type=="sync_push_candidate")]|length')" -eq 1 ]
  [ "$(printf '%s\n' "$ready_out" | jq -sr '[.[]|select(.type=="sync_push_candidate")][0].envelope.key_id')" = epoch-2 ]
  [ "$(jq -s '[.[]|select(.type=="sync_prepare_commit")|.reservations|length]|add // 0' "$(find "$AGMSG_STORAGE_PATH" -name events.jsonl | head -n 1)")" -eq 1 ]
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
