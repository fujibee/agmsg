#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" testteam bob codex /tmp/project-b
}

teardown() {
  teardown_test_env
}

# One JSON line on stdout; what is meant for people stays on stderr.
send_json() {  # args as for send.sh; fills $output (stdout) and $stderr_text
  local err="$BATS_TEST_TMPDIR/err.txt"
  output="$("$@" 2>"$err")" || return $?
  stderr_text="$(cat "$err")"
}

json_get() {  # <json> <path>
  local escaped; escaped="$(printf %s "$1" | sed "s/'/''/g")"
  sqlite_mem "SELECT json_extract('$escaped', '\$.$2');"
}

json_kind() {  # <json> <path> -> true|false|null|text|integer ...
  local escaped; escaped="$(printf %s "$1" | sed "s/'/''/g")"
  sqlite_mem "SELECT json_type('$escaped', '\$.$2');"
}

# A team bound to a server: the sync tables and one push row per local message from the real
# driver, and the binding in the team config as connecting records it.
bind_team() {
  SKILL_DIR="$TEST_SKILL_DIR" bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load
    printf "%s\n" "{\"type\":\"sync_prepare\",\"envelope_v\":1,\"cipher\":\"none\",\"key_id\":null,\"max_blob_bytes\":1048576,\"allow_new\":true}" |
      storage_sync_prepare_push testteam 018f3f7e-0000-7000-8000-000000000000 018f3f7e-0000-7000-8000-000000000001 1 100 >/dev/null' _ "$SCRIPTS"
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq '.remote_binding={server_instance_id:"018f3f7e-0000-7000-8000-000000000000",remote_team_id:"018f3f7e-0000-7000-8000-000000000001"}' \
    "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
}

db_path() {
  bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; agmsg_db_path testteam' _ "$SCRIPTS"
}

@test "send --json: a plain send prints one JSON line on stdout and the human line on stderr" {
  send_json bash "$SCRIPTS/send.sh" testteam alice bob "hello" --json
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(json_get "$output" schema_version)" = 1 ]
  [ "$(json_get "$output" team)" = testteam ]
  [ "$(json_get "$output" to)" = bob ]
  [ "$(json_kind "$output" id)" = text ]
  [ "$(json_get "$output" id)" = "$(bash "$SCRIPTS/api.sh" get teams testteam messages --limit 1 | jq -r .id)" ]
  # A local team: not synced, unknown.
  [ "$(json_kind "$output" on_server)" = null ]
  [[ "$stderr_text" == *"Sent to bob in team testteam"* ]]
}

@test "send without --json is as today: the human line on stdout, nothing on stderr" {
  run bash "$SCRIPTS/send.sh" testteam alice bob "hello"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team testteam" ]
}

@test "send --json: body from a file and from stdin" {
  printf 'from a file' > "$BATS_TEST_TMPDIR/body.txt"
  send_json bash "$SCRIPTS/send.sh" testteam alice bob --body-file "$BATS_TEST_TMPDIR/body.txt" --json
  [ "$(json_get "$output" to)" = bob ]
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$(json_get "$output" id)" | jq -r .body)" = "from a file" ]
  out2="$(printf 'from stdin' | bash "$SCRIPTS/send.sh" testteam alice bob --body - --json 2>/dev/null)"
  [ "$(printf '%s\n' "$out2" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$(json_get "$out2" id)" | jq -r .body)" = "from stdin" ]
}

@test "send --json: together with --force, in either order, and a sender outside the roster" {
  send_json bash "$SCRIPTS/send.sh" testteam alice nobody "to a role not yet joined" --json --force
  [ "$(json_get "$output" to)" = nobody ]
  out2="$(bash "$SCRIPTS/send.sh" testteam alice nobody "again" --force --json 2>/dev/null)"
  [ "$(json_get "$out2" to)" = nobody ]
  # A name with a quote is escaped in the JSON.
  out3="$(bash "$SCRIPTS/send.sh" testteam alice "o'x" "quoted" --force --json 2>/dev/null)"
  [ "$(json_get "$out3" to)" = "o'x" ]
}

@test "send --json: a body with a NUL byte" {
  out="$(printf 'ab\0cd' | bash "$SCRIPTS/send.sh" testteam alice bob --body - --json 2>/dev/null)"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(json_kind "$out" id)" = text ]
}

@test "send --json: a team bound to a server says true once acknowledged and false while queued" {
  bash "$SCRIPTS/send.sh" testteam alice bob "first" >/dev/null
  bind_team
  # The first message is already in the store; send two more after the rows were reserved.
  out_a="$(bash "$SCRIPTS/send.sh" testteam alice bob "taken" --json 2>/dev/null)"
  out_b="$(bash "$SCRIPTS/send.sh" testteam alice bob "waiting" --json 2>/dev/null)"
  SKILL_DIR="$TEST_SKILL_DIR" bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load
    printf "%s\n" "{\"type\":\"sync_prepare\",\"envelope_v\":1,\"cipher\":\"none\",\"key_id\":null,\"max_blob_bytes\":1048576,\"allow_new\":true}" |
      storage_sync_prepare_push testteam 018f3f7e-0000-7000-8000-000000000000 018f3f7e-0000-7000-8000-000000000001 1 100 >/dev/null' _ "$SCRIPTS"
  sqlite3 "$(db_path)" "UPDATE sync_messages SET server_seq='5' WHERE local_id='$(json_get "$out_a" id)' AND direction='push';"
  # The answer a later lookup gives is the one --json gave for a message that was not yet on the server.
  [ "$(json_kind "$out_b" on_server)" = false ]
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$(json_get "$out_a" id)" | jq -c .on_server)" = true ]
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$(json_get "$out_b" id)" | jq -c .on_server)" = false ]
}

@test "send --json: a failed send prints no JSON" {
  run bash -c 'bash "$1/send.sh" testteam alice stranger "x" --json 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "send --json: a body file whose path is literally --json is still a path" {
  cd "$BATS_TEST_TMPDIR"
  printf 'odd name' > ./--json
  run bash "$SCRIPTS/send.sh" testteam alice bob --body-file --json
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team testteam" ]
  out="$(bash "$SCRIPTS/send.sh" testteam alice bob --body-file --json --json 2>/dev/null)"
  [ "$(json_get "$out" to)" = bob ]
}
