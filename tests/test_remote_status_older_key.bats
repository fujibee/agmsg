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
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  store_row 2 550e8400-e29b-41d4-a716-4466554400e2 pending_key "age identity missing"
  store_row 3 550e8400-e29b-41d4-a716-4466554400e3 policy_violation epoch-not-in-force
  [ "$(final_count)" = 1 ]
  [ "$(json_count)" = 1 ]
}

@test "jsonl store: final rows are counted, a missing-key row is not" {
  export AGMSG_STORAGE_DRIVER=jsonl AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/jsonl-store"
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  store_row 2 550e8400-e29b-41d4-a716-4466554400e2 pending_key "age identity missing"
  store_row 3 550e8400-e29b-41d4-a716-4466554400e4 policy_violation key-older-than-in-force
  [ "$(final_count)" = 2 ]
  [ "$(json_count)" = 2 ]
}

@test "sqlite per-team store: final rows are counted from the team's own file" {
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq '.drivers.partition="per-team"' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  store_row 1 550e8400-e29b-41d4-a716-4466554400e1 policy_violation key-older-than-in-force
  [ -f "$TEST_SKILL_DIR/db/teams/testteam/messages.db" ] || [ -n "$(find "$TEST_SKILL_DIR" -path '*testteam*' -name messages.db | head -n 1)" ]
  [ "$(final_count)" = 1 ]
  [ "$(json_count)" = 1 ]
}
