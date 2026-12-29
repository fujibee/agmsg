#!/usr/bin/env bats
# `remote.sh status` and the count of messages refused because they were sealed with a key
# OLDER than the one in force: asked of the storage driver, so it holds for every store.

load test_helper

SERVER=018f0000-0000-7000-8000-000000000001
REMOTE=018f0000-0000-7000-8000-000000000002

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a >/dev/null
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" escaped updated
  escaped="$(sed "s/'/''/g" "$cfg")"
  updated="$(sqlite_mem "
    SELECT json_set('$escaped', '\$.remote_binding', json_object(
      'endpoint', 'https://remote.example', 'server_instance_id', '$SERVER',
      'remote_team_id', '$REMOTE', 'protocol_version', 1,
      'capabilities', json_object('write_allowed_ciphers', json_array('none')),
      'connected_at', '2026-07-30T00:00:00Z', 'disconnected_at', null));")"
  printf '%s\n' "$updated" > "$cfg"
  mkdir -p "$TEST_SKILL_DIR/run"
}

teardown() { teardown_test_env; }

# One stored row: <seq> <wire id> <status> <reason>
store_row() {
  local row
  row=$(jq -nc --arg seq "$1" --arg id "$2" --arg status "$3" --arg reason "$4" '
    {type:"sync_pull_message",server_seq:$seq,id:$id,
     server_received_at:"2026-07-20T13:05:00.000000Z",
     envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
     status:$status,reason:$reason,policy_revision:"0",local_security_revision:"0"}')
  printf '%s\n%s\n' "$row" "$(jq -nc --arg n "$1" '{type:"sync_pull_cursor",next_after:$n}')" |
    bash "$SCRIPTS/internal/storage-sync-driver.sh" apply testteam "$SERVER" "$REMOTE" 1 >/dev/null
}

# A key change known on this computer: a key_rotated line in the roster journal.
know_key_change() {
  printf '%s\n' '{"type":"key_rotated","id":"018f0000-0000-7000-8000-0000000000a1","epoch":"1","key_id":"epoch-2","fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","at":"2026-07-30T00:00:00Z"}' \
    >> "$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
}

final_count() {
  bash -c '. "$1/remote.sh" 2>/dev/null; _remote_quarantine_final_count testteam' _ "$SCRIPTS" </dev/null
}

json_count() {
  bash "$SCRIPTS/remote.sh" status testteam --json 2>/dev/null </dev/null | jq -r '.messages_sealed_with_older_key'
}

@test "the count is 0 and the JSON field is present when nothing was refused for an older key" {
  [ -z "$(final_count)" ]
  [ "$(json_count)" = 0 ]
}

@test "sqlite store (default shared file): final rows are counted, a missing-key row is not" {
  know_key_change
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  store_row 2 550e8400-e29b-41d4-a716-4466554400e2 pending_key "age identity missing"
  store_row 3 550e8400-e29b-41d4-a716-4466554400e3 policy_violation epoch-not-in-force
  [ "$(final_count)" = 1 ]
  [ "$(json_count)" = 1 ]
}

@test "jsonl store: final rows are counted, a missing-key row is not" {
  export AGMSG_STORAGE_DRIVER=jsonl AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/jsonl-store"
  know_key_change
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  store_row 2 550e8400-e29b-41d4-a716-4466554400e2 pending_key "age identity missing"
  store_row 3 550e8400-e29b-41d4-a716-4466554400e4 policy_violation key-older-than-in-force
  [ "$(final_count)" = 2 ]
  [ "$(json_count)" = 2 ]
}

@test "sqlite per-team store: final rows are counted from the team's own file" {
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq '.drivers.partition="per-team"' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  know_key_change
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  [ -f "$TEST_SKILL_DIR/db/teams/testteam/messages.db" ] || [ -n "$(find "$TEST_SKILL_DIR" -path '*testteam*' -name messages.db | head -n 1)" ]
  [ "$(final_count)" = 1 ]
  [ "$(json_count)" = 1 ]
}

# A look at status must not change the store: no log is made, and an old store that has no
# read-cursor marker does not get one (that migration belongs to a writer).
tree_sum() {
  (cd "$1" 2>/dev/null && find . -type f | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s %s\n' "$f" "$(cksum < "$f")"; done; find . | LC_ALL=C sort)
}

@test "jsonl store: status creates nothing when there is no log" {
  export AGMSG_STORAGE_DRIVER=jsonl AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/jsonl-store"
  [ -z "$(final_count)" ]
  [ "$(json_count)" = 0 ]
  [ ! -e "$AGMSG_STORAGE_PATH" ] || [ -z "$(find "$AGMSG_STORAGE_PATH" -type f | head -n 1)" ]
}

@test "jsonl store: status leaves an old store without a read-cursor marker byte for byte as it was" {
  export AGMSG_STORAGE_DRIVER=jsonl AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/jsonl-store"
  local before after log
  know_key_change
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  log=$(find "$AGMSG_STORAGE_PATH" -name events.jsonl | head -n 1)
  [ -n "$log" ]
  rm -f "$(dirname "$log")/.read-cursor-v1" "$(dirname "$log")"/read-cursors.tsv
  [ ! -e "$(dirname "$log")/.read-cursor-v1" ]
  [ ! -e "$(dirname "$log")/read-cursors.tsv" ]
  before=$(tree_sum "$(dirname "$log")")
  [ "$(final_count)" = 1 ]
  [ "$(json_count)" = 1 ]
  after=$(tree_sum "$(dirname "$log")")
  [ "$before" = "$after" ]
}

@test "a team with no key change known here is not asked at all, even with a final row in its store" {
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  [ -z "$(final_count)" ]
  know_key_change
  [ "$(final_count)" = 1 ]
}

# key.sh writes the first epoch twice: as remote_key.current and as remote_key.epochs[0].
set_epochs() {
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" first="$1" second="${2:-}"
  jq --argjson e1 "$first" --argjson e2 "${second:-null}" '
    .remote_key = {current: (if $e2 == null then $e1 else $e2 end),
                   epochs: (if $e2 == null then [$e1] else [$e1, $e2] end)}' "$cfg" > "$cfg.new"
  mv "$cfg.new" "$cfg"
}

@test "a config as key.sh writes it for one epoch (current and epochs[0] the same) does not ask the store" {
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  set_epochs '{"key_id":"epoch-1","epoch_revision":0,"writer_generation":1,"recipient":"age1x","previous_snapshot_sha256":null,"created_at":"2026-07-30T00:00:00Z"}'
  [ -z "$(final_count)" ]
}

@test "a snapshot start (two different epochs, no journal line) asks the store and counts" {
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  set_epochs '{"key_id":"epoch-1","epoch_revision":0,"writer_generation":1,"recipient":"age1x","previous_snapshot_sha256":null,"created_at":"2026-07-30T00:00:00Z"}' \
             '{"key_id":"epoch-2","epoch_revision":1,"writer_generation":1,"recipient":"age1y","previous_snapshot_sha256":"00","created_at":"2026-07-30T00:01:00Z"}'
  [ "$(final_count)" = 1 ]
}

skip_if_no_age() {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 ||
    skip "age/age-keygen not installed"
}

@test "a team key made by key.sh itself (one epoch, no journal line) does not ask the store" {
  skip_if_no_age
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  bash "$SCRIPTS/join.sh" keyteam alice claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/key.sh" generate keyteam
  [ "$status" -eq 0 ]
  # The key block exactly as key.sh wrote it, moved onto the team under test.
  jq --slurpfile k "$TEST_SKILL_DIR/teams/keyteam/config.json" '.remote_key = $k[0].remote_key' "$cfg" > "$cfg.new"
  mv "$cfg.new" "$cfg"
  [ "$(jq -r '.remote_key.epochs | length' "$cfg")" = 1 ]
  [ "$(jq -r '.remote_key.current.epoch_revision' "$cfg")" = "$(jq -r '.remote_key.epochs[0].epoch_revision' "$cfg")" ]
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  [ -z "$(final_count)" ]
}

# The gate reads the whole config and journal with the shell's own read. A replace over the
# whole text is quadratic in bash 3.2 (13 s on a 6 KB config of 40 members), so the gate
# must stay linear: a big indented config and a long journal end within seconds on /bin/bash.
@test "the gate is fast on a config of 200 members and a journal of 5000 lines (/bin/bash)" {
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" t0 t1 i
  jq '.agents = ([range(200) | {key: ("member-\(.)"), value: {member_id: "018f0000-0000-7000-8000-000000000\(.)", registrations: [{type: "codex", project: "/tmp/p"}]}}] | from_entries)
      | .remote_key = {current: {key_id: "epoch-1", epoch_revision: 0, recipient: "age1x"}, epochs: [{key_id: "epoch-1", epoch_revision: 0, recipient: "age1x"}]}' "$cfg" > "$cfg.new"
  mv "$cfg.new" "$cfg"
  [ "$(wc -c < "$cfg")" -gt 20000 ]
  : > "$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
  for i in $(seq 1 5000); do
    printf '%s\n' '{"type":"member_joined","id":"018f0000-0000-7000-8000-000000000001","member_id":"m","name":"a","at":"2026-07-30T00:00:00Z"}'
  done >> "$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
  t0=$(date +%s)
  run /bin/bash -c '. "$1/remote.sh" 2>/dev/null; _remote_quarantine_final_count testteam' _ "$SCRIPTS" </dev/null
  t1=$(date +%s)
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $((t1 - t0)) -le 3 ]
}

@test "a snapshot start whose epochs are in the sync configuration only (team config has revision 0 alone) asks the store" {
  local dir
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  set_epochs '{"key_id":"epoch-1","epoch_revision":0,"writer_generation":1,"recipient":"age1x","previous_snapshot_sha256":null,"created_at":"2026-07-30T00:00:00Z"}'
  [ -z "$(final_count)" ]
  dir="$(bash -c '. "$1/lib/storage.sh"; agmsg_storage_dir' _ "$SCRIPTS")"
  mkdir -p "$dir/remote-sync"
  printf '%s\n' '{"age_v1":{"epoch_snapshots":[{"history":[{"epoch_revision":"0","key_id":"epoch-1"},{"epoch_revision":"1","key_id":"epoch-2"}]}]}}' > "$dir/remote-sync/testteam.json"
  [ "$(final_count)" = 1 ]
}

@test "the sync config path: an ordinary name is built without a process and equals the long way; other names still go the long way" {
  local dir name want got
  dir="$(bash -c '. "$1/lib/storage.sh"; agmsg_storage_dir' _ "$SCRIPTS")"
  for name in testteam team-1 a.b_c; do
    want="$dir/remote-sync/$(python3 -c "import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=\"-_.!~*'()\"))" "$name").json"
    got="$(bash -c '. "$1/remote.sh" 2>/dev/null; _remote_sync_config_file "$2"' _ "$SCRIPTS" "$name")"
    [ "$got" = "$want" ]
  done
  got="$(bash -c '. "$1/remote.sh" 2>/dev/null; _remote_sync_config_file "$2"' _ "$SCRIPTS" "my team")"
  [ "$got" = "$dir/remote-sync/my%20team.json" ]
  got="$(bash -c '. "$1/remote.sh" 2>/dev/null; _remote_sync_config_file "$2"' _ "$SCRIPTS" "チーム")"
  [ "$got" = "$dir/remote-sync/%E3%83%81%E3%83%BC%E3%83%A0.json" ]
}
