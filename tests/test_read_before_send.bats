#!/usr/bin/env bats
load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export SKILL_DIR="$TEST_SKILL_DIR"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  SERVER=018f0000-0000-7000-8000-000000000001
  REMOTE=018f0000-0000-7000-8000-000000000002
  CFG="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq --arg s "$SERVER" --arg r "$REMOTE" '.remote_binding={
    endpoint:"https://remote.example",server_instance_id:$s,remote_team_id:$r,
    protocol_version:1,cipher_profile:"age-v1",capabilities:{write_allowed_ciphers:["age-v1"]},
    connected_at:"2026-12-29T00:00:00Z",disconnected_at:null}' "$CFG" > "$CFG.new"
  mv "$CFG.new" "$CFG"
  mkdir -p "$TEST_SKILL_DIR/run"
  # A live lifecycle fixture; the progress reader must still match its PID.
  printf '%s\n' '#!/usr/bin/env bash' 'trap "exit 0" TERM INT' 'while :; do sleep 1; done' > "$SCRIPTS/internal/remote-sync.mjs"
  bash "$SCRIPTS/internal/remote-sync.mjs" run --team testteam 3>&- &
  ENGINE_PID=$!
  printf '%s\n' "$ENGINE_PID" > "$TEST_SKILL_DIR/run/remote-sync.testteam.pid"
  STAMP="$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
  write_stamp 12000 30000 1
}
teardown() {
  if [ -n "${ENGINE_PID:-}" ]; then
    case "$(ps -ww -o args= -p "$ENGINE_PID" 2>/dev/null || true)" in
      *"$TEST_SKILL_DIR/"*) kill "$ENGINE_PID" 2>/dev/null || true; wait "$ENGINE_PID" 2>/dev/null || true ;;
    esac
  fi
  teardown_test_env
}
write_stamp() {
  node - "$STAMP" "$SERVER" "$REMOTE" "$ENGINE_PID" "$1" "$2" "$3" <<'JS'
const [path, server, team, pid, read, total, waiting] = process.argv.slice(2);
require("node:fs").writeFileSync(path, JSON.stringify({read_before_send:{
  pid:Number(pid),server_instance_id:server,remote_team_id:team,
  at:new Date().toISOString(),entries_read:read,entries_total:total==="null"?null:total,
  messages_waiting:Number(waiting)}}));
JS
}

@test "status text and JSON show the same relative progress and exact waiting count" {
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  if [[ "$output" != *"reading earlier messages before sending: 12,000 of 30,000 read, 1 message waiting to be sent"* ]]; then
    cat "$STAMP" >&2
    node "$SCRIPTS/internal/read-before-send.mjs" "$TEST_SKILL_DIR" testteam json "$ENGINE_PID" >&2
    return 1
  fi
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.read_before_send' <<< "$output")" = '{"entries_read":"12000","entries_total":"30000","messages_waiting":1}' ]
}
@test "status supports unknown total and plural without a time promise" {
  write_stamp 12000 null 2
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  grep -qF "12,000 read so far, 2 messages waiting to be sent" <<< "$output"
}
@test "zero waiting shows no progress in either status format" {
  write_stamp 12000 30000 0
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "reading earlier messages" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("read_before_send")' <<< "$output")" = false ]
}
@test "stopped engine never shows its old progress" {
  kill "$ENGINE_PID"
  wait "$ENGINE_PID" 2>/dev/null || true
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "reading earlier messages" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("read_before_send")' <<< "$output")" = false ]
}
@test "stale progress from a still living engine is hidden" {
  jq '.read_before_send.at="2000-01-01T00:00:00Z"' "$STAMP" > "$STAMP.new"
  mv "$STAMP.new" "$STAMP"
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "reading earlier messages" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("read_before_send")' <<< "$output")" = false ]
}
@test "plain teams never show the encrypted read-before-send line" {
  jq '.remote_binding.cipher_profile="none"' "$CFG" > "$CFG.new"
  mv "$CFG.new" "$CFG"
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "reading earlier messages" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("read_before_send")' <<< "$output")" = false ]
}
@test "send uses the active reading reason instead of a round trip that sent nothing" {
  printf 'fetch\nfrom-now\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  # The round-trip boundary is the only double: the actual send stores this
  # message and asks its own binding whether it has been acknowledged.
  printf '%s\n' 'agmsg_fetch_round() { AGMSG_FETCH_REASON=""; return 0; }' >> "$SCRIPTS/lib/fetch-team.sh"
  bash "$SCRIPTS/internal/storage-sync-driver.sh" start-after testteam "$SERVER" "$REMOTE" 1 0 >/dev/null
  run bash "$SCRIPTS/send.sh" testteam alice bob waiting
  [ "$status" -eq 0 ]
  grep -qF "queued on this machine, not sent yet: reading earlier messages before sending: 12,000 of 30,000 read, 1 message waiting to be sent" <<< "$output"
  refute grep -qF "round trip sent nothing" <<< "$output"
}
@test "clearing the progress in the existing cycle stamp removes both status views" {
  printf '%s\n' '{"type":"sync_cycle_stamp","last_success_at":"2026-12-29T00:00:00Z"}' > "$STAMP"
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "reading earlier messages" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("read_before_send")' <<< "$output")" = false ]
}
@test "the real SQLite behind prepare and progress-page apply return queued-count's exact message total" {
  . "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_send testteam alice bob one >/dev/null
  storage_send testteam alice bob two >/dev/null
  local input result expected
  input=$(jq -nc --arg r "$(jq -r '.recipient_sets.team_a.recipient' "$BATS_TEST_DIRNAME/../docs/spec/vectors/age-v1-vectors.json")" '
    {type:"sync_prepare",envelope_v:1,cipher:"age-v1",key_id:"epoch-1",recipients:[$r],
     max_blob_bytes:1048576,allow_new:true,server_current_seq:"20"}')
  result=$(printf '%s\n' "$input" | storage_sync_prepare_push testteam "$SERVER" "$REMOTE" 1 100)
  expected=$(storage_sync_queued_count testteam "$SERVER" "$REMOTE" 1 | jq '.queued')
  [ "$expected" -eq 2 ]
  [ "$(jq -s '.[0].queued_messages' <<< "$result")" = "$expected" ]
  [ "$(jq -s '.[0].behind' <<< "$result")" = true ]
  storage_send testteam bob alice three >/dev/null
  result=$(printf '%s\n' '{"type":"sync_pull_cursor","next_after":"5"}' |
    storage_sync_apply_pull testteam "$SERVER" "$REMOTE" 1 report-queued)
  expected=$(storage_sync_queued_count testteam "$SERVER" "$REMOTE" 1 | jq '.queued')
  [ "$expected" -eq 3 ]
  [ "$(jq -s '.[0].queued_messages' <<< "$result")" = "$expected" ]
  result=$(printf '%s\n' '{"type":"sync_pull_cursor","next_after":"6"}' |
    storage_sync_apply_pull testteam "$SERVER" "$REMOTE" 1)
  [ "$(jq -s '.[0]|has("queued_messages")' <<< "$result")" = false ]
}

@test "agmsgd status uses the same live engine progress and hides a stopped supervisor record" {
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
  local state="$TEST_SKILL_DIR/run/sync-supervisor/testteam.json"
  node - "$state" "$ENGINE_PID" "$$" <<'JS'
const [path,pid,parent]=process.argv.slice(2);
require("node:fs").writeFileSync(path,JSON.stringify({type:"sync_supervisor_state",
 team:"testteam",state:"running",pid:Number(pid),supervisor_pid:Number(parent),
 updated_at:new Date().toISOString()}));
JS
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  grep -qF "12,000 of 30,000 read, 1 message waiting to be sent" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq -r '.read_before_send.entries_read' <<< "$output")" = 12000 ]
  jq '.state="stopped"' "$state" > "$state.new"
  mv "$state.new" "$state"
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "reading earlier messages" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("read_before_send")' <<< "$output")" = false ]
}
@test "a reused pidfile pointing at a live foreign process cannot make a progress claim" {
  jq --argjson p "$$" '.read_before_send.pid=$p' "$STAMP" > "$STAMP.new"
  mv "$STAMP.new" "$STAMP"
  printf '%s\n' "$$" > "$TEST_SKILL_DIR/run/remote-sync.testteam.pid"
  run node "$SCRIPTS/internal/read-before-send.mjs" "$TEST_SKILL_DIR" testteam json
  [ "$status" -eq 0 ]
  [ "$output" = null ]
}

count_reader_starts() {
  local real_node
  real_node="$(command -v node)"
  export READER_STARTS="$BATS_TEST_TMPDIR/reader-starts"
  export AGMSG_NODE="$BATS_TEST_TMPDIR/count-node"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' 'case "${1:-}" in */internal/read-before-send.mjs) printf "reader\\n" >> "$READER_STARTS" ;; esac'
    printf 'exec %q "$@"\n' "$real_node"
  } > "$AGMSG_NODE"
  chmod +x "$AGMSG_NODE"
}
@test "an ordinary cycle stamp adds zero reader processes to status and a queued send" {
  count_reader_starts
  printf '%s\n' '{"type":"sync_cycle_stamp","last_success_at":"2026-12-29T00:00:00Z"}' > "$STAMP"
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  [ ! -e "$READER_STARTS" ]
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ ! -e "$READER_STARTS" ]
  printf 'fetch\nfrom-now\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  printf '%s\n' 'agmsg_fetch_round() { AGMSG_FETCH_REASON=""; return 0; }' >> "$SCRIPTS/lib/fetch-team.sh"
  bash "$SCRIPTS/internal/storage-sync-driver.sh" start-after testteam "$SERVER" "$REMOTE" 1 0 >/dev/null
  run bash "$SCRIPTS/send.sh" testteam alice bob waiting
  [ "$status" -eq 0 ]
  grep -qF "queued on this machine, not sent yet:" <<< "$output"
  [ ! -e "$READER_STARTS" ]
}
@test "the invocation counter observes one reader when the stamp carries active progress" {
  count_reader_starts
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  grep -qF "reading earlier messages before sending:" <<< "$output"
  [ "$(wc -l < "$READER_STARTS" | tr -d ' ')" -eq 1 ]
}
