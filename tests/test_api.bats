#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  # Pin bare instance-id keying (#93): no test here is about agent-pid
  # resolution, and with no agent ancestor (CI) the ps walk to pid 1 finds
  # nothing anyway, at about 30 ps calls per join.sh. Deterministic under an
  # agent process too.
  export AGMSG_AGENT_PID=""
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" testteam bob codex /tmp/project-b
}

teardown() {
  teardown_test_env
}

# Extract one JSON field's string value from a line via sqlite's own JSON
# parser rather than grep/sed — avoids false matches on substrings and
# validates the line is actually parseable JSON as a side effect. Escapes
# the line's own single quotes before embedding it as a SQL string literal
# (mirrors _agmsg_sqlesc in the scripts under test) — this is about safely
# handing arbitrary JSON *into* the test's own SQL, unrelated to whether
# api.sh itself escapes correctly.
json_field() {
  local escaped; escaped="$(printf %s "$1" | sed "s/'/''/g")"
  sqlite_mem "SELECT json_extract('$escaped', '\$.$2');"
}

# Same escaping as json_field, for a plain json_valid() check.
json_valid_line() {
  local escaped; escaped="$(printf %s "$1" | sed "s/'/''/g")"
  sqlite_mem "SELECT json_valid('$escaped');"
}

# --- get teams ---

@test "api: get teams lists joined teams as JSONL" {
  run bash "$SCRIPTS/api.sh" get teams
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(json_field "$output" name)" = "testteam" ]
}

@test "api: get teams is empty (not an error) when no teams exist" {
  teardown_test_env
  setup_test_env
  run bash "$SCRIPTS/api.sh" get teams
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "api: get teams emits valid JSON even for a team name containing a quote" {
  bash "$SCRIPTS/join.sh" "o'brien" carol claude-code /tmp/project-c
  run bash "$SCRIPTS/api.sh" get teams
  [ "$status" -eq 0 ]
  local line
  line="$(echo "$output" | grep "o'brien" || true)"
  [ -n "$line" ]
  [ "$(json_valid_line "$line")" = "1" ]
  [ "$(json_field "$line" name)" = "o'brien" ]
}

# --- get teams <team> members ---

@test "api: get teams <team> members lists members with type and project" {
  run bash "$SCRIPTS/api.sh" get teams testteam members
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 2 ]
  local alice_line
  alice_line="$(echo "$output" | grep '"alice"')"
  [ "$(json_field "$alice_line" project)" = "/tmp/project-a" ]
  # types stays a JSON array, not an array serialized into a string.
  local escaped; escaped="$(printf %s "$alice_line" | sed "s/'/''/g")"
  [ "$(sqlite_mem "SELECT json_type('$escaped', '\$.types');")" = array ]
}

@test "api: get teams <team> members is empty for a nonexistent team" {
  run bash "$SCRIPTS/api.sh" get teams ghost-team members
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "api: rejects a team name with path traversal (../) before it reaches the filesystem (#87 cluster)" {
  run bash "$SCRIPTS/api.sh" get teams "../../escape-api" members
  [ "$status" -eq 1 ]
  [[ "$output" =~ "path traversal" ]]
  [ ! -f "$(dirname "$TEST_SKILL_DIR")/escape-api/config.json" ]
}

# --- get teams <team> messages ---

@test "api: get teams <team> messages returns sent messages oldest-first" {
  bash "$SCRIPTS/send.sh" testteam alice bob "first"
  bash "$SCRIPTS/send.sh" testteam bob alice "second"
  run bash "$SCRIPTS/api.sh" get teams testteam messages
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 2 ]
  local first_line second_line
  first_line="$(echo "$output" | sed -n 1p)"
  second_line="$(echo "$output" | sed -n 2p)"
  [ "$(json_field "$first_line" body)" = "first" ]
  [ "$(json_field "$second_line" body)" = "second" ]
}

@test "api: get teams <team> messages id is a JSON string, not a number" {
  bash "$SCRIPTS/send.sh" testteam alice bob "hi"
  run bash "$SCRIPTS/api.sh" get teams testteam messages
  [ "$status" -eq 0 ]
  # json_type() reports "text" for a JSON string field, "integer" for a bare
  # number — this is the regression caught in review (#289): ids
  # must stay opaque strings, not JSON numbers, to match the driver
  # interface's legacy-id contract.
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.id');")" = "text" ]
}

@test "api: get teams <team> messages is empty for a nonexistent team" {
  run bash "$SCRIPTS/api.sh" get teams ghost-team messages
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "api: get teams <team> messages --agent filters to that agent's thread" {
  bash "$SCRIPTS/join.sh" testteam carol claude-code /tmp/project-c
  bash "$SCRIPTS/send.sh" testteam alice bob "to bob"
  bash "$SCRIPTS/send.sh" testteam alice carol "to carol"
  run bash "$SCRIPTS/api.sh" get teams testteam messages --agent bob
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(json_field "$output" body)" = "to bob" ]
}

@test "api: get teams <team> messages --limit caps to the most recent N" {
  bash "$SCRIPTS/send.sh" testteam alice bob "one"
  bash "$SCRIPTS/send.sh" testteam alice bob "two"
  bash "$SCRIPTS/send.sh" testteam alice bob "three"
  run bash "$SCRIPTS/api.sh" get teams testteam messages --limit 2
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 2 ]
  # oldest-first ordering still holds within the capped set — the 2 MOST
  # RECENT, not the first 2.
  [ "$(json_field "$(echo "$output" | sed -n 1p)" body)" = "two" ]
  [ "$(json_field "$(echo "$output" | sed -n 2p)" body)" = "three" ]
}

@test "api: get teams <team> messages --before-id pages further back" {
  bash "$SCRIPTS/send.sh" testteam alice bob "one"
  bash "$SCRIPTS/send.sh" testteam alice bob "two"
  bash "$SCRIPTS/send.sh" testteam alice bob "three"
  local first_page oldest_id
  first_page="$(bash "$SCRIPTS/api.sh" get teams testteam messages --limit 2)"
  oldest_id="$(json_field "$(echo "$first_page" | sed -n 1p)" id)"
  run bash "$SCRIPTS/api.sh" get teams testteam messages --before-id "$oldest_id"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(json_field "$output" body)" = "one" ]
}

@test "api: get teams <team> messages emits valid JSON for a body containing a quote" {
  bash "$SCRIPTS/send.sh" testteam alice bob "she said \"hi\""
  run bash "$SCRIPTS/api.sh" get teams testteam messages
  [ "$status" -eq 0 ]
  [ "$(json_valid_line "$output")" = "1" ]
  [ "$(json_field "$output" body)" = 'she said "hi"' ]
}

@test "api: get teams <team> messages --agent with a quote in the name doesn't break the query" {
  bash "$SCRIPTS/join.sh" testteam "o'brien" claude-code /tmp/project-o
  bash "$SCRIPTS/send.sh" testteam alice "o'brien" "hello"
  run bash "$SCRIPTS/api.sh" get teams testteam messages --agent "o'brien"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(json_field "$output" body)" = "hello" ]
}

# --- routing / error paths ---

# --- get teams <team> messages <id> (one message, plus on_server) ---

# A store that is bound to a server: the sync tables exist, one binding row, and the
# push rows the test names. Test stores only.
make_bound() {
  local db; db="$(bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; agmsg_db_path testteam' _ "$SCRIPTS")"
  # prepare is what creates the sync tables, the binding row and one push row per local message.
  SKILL_DIR="$TEST_SKILL_DIR" bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load
    printf "%s\n" "{\"type\":\"sync_prepare\",\"envelope_v\":1,\"cipher\":\"none\",\"key_id\":null,\"max_blob_bytes\":1048576,\"allow_new\":true}" |
      storage_sync_prepare_push testteam 018f3f7e-0000-7000-8000-000000000000 018f3f7e-0000-7000-8000-000000000001 1 100 >/dev/null' _ "$SCRIPTS"
  BOUND_DB="$db"
  # The team's current binding, as connecting records it in the team config.
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq --arg s "${1:-018f3f7e-0000-7000-8000-000000000000}" --arg r "${2:-018f3f7e-0000-7000-8000-000000000001}" \
    '.remote_binding={server_instance_id:$s,remote_team_id:$r}' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
}

push_row() {   # <local id> <server seq, or NULL for still queued>
  sqlite3 "$BOUND_DB" "UPDATE sync_messages SET server_seq=$2 WHERE local_team='testteam' AND local_id='$1' AND direction='push';"
  [ "$(sqlite3 "$BOUND_DB" "SELECT COUNT(*) FROM sync_messages WHERE local_team='testteam' AND local_id='$1' AND direction='push';")" -eq 1 ]
}

@test "api: the list form is as before: no on_server field" {
  bash "$SCRIPTS/send.sh" testteam alice bob "one"
  run bash "$SCRIPTS/api.sh" get teams testteam messages --agent alice
  [ "$status" -eq 0 ]
  [ "$(json_field "$output" on_server)" = "" ]
  [[ "$output" != *on_server* ]]
}

@test "api: messages <id> of a team that is not synced gives the list's fields and on_server null" {
  bash "$SCRIPTS/send.sh" testteam alice bob "hello"
  local row id
  row="$(bash "$SCRIPTS/api.sh" get teams testteam messages --limit 1)"
  id="$(json_field "$row" id)"
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$id"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(json_field "$output" body)" = hello ]
  [ "$(json_field "$output" from)" = alice ]
  [ "$(json_field "$output" id)" = "$id" ]
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = null ]
}

@test "api: messages <id> says true once the server has it and false while it is queued" {
  bash "$SCRIPTS/send.sh" testteam alice bob "taken"
  bash "$SCRIPTS/send.sh" testteam alice bob "queued"
  local ids taken queued
  ids="$(bash "$SCRIPTS/api.sh" get teams testteam messages)"
  taken="$(json_field "$(echo "$ids" | sed -n 1p)" id)"
  queued="$(json_field "$(echo "$ids" | sed -n 2p)" id)"
  make_bound
  push_row "$taken" "'7'"
  push_row "$queued" NULL
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$taken"
  [ "$status" -eq 0 ]
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = true ]
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$queued"
  [ "$status" -eq 0 ]
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = false ]
}

@test "api: messages <id> is true for a message received from the server (a pull row only)" {
  bash "$SCRIPTS/send.sh" testteam alice bob "from elsewhere"
  local id; id="$(json_field "$(bash "$SCRIPTS/api.sh" get teams testteam messages)" id)"
  make_bound
  sqlite3 "$BOUND_DB" "UPDATE sync_messages SET direction='pull', server_seq='5' WHERE local_id='$id';"
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$id"
  [ "$status" -eq 0 ]
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = true ]
}

@test "api: messages <id> is false when its row belongs to an earlier binding (another server or team id)" {
  bash "$SCRIPTS/send.sh" testteam alice bob "old binding"
  local id; id="$(json_field "$(bash "$SCRIPTS/api.sh" get teams testteam messages)" id)"
  make_bound
  push_row "$id" "'7'"
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$id"
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = true ]
  # Connected again to another server: the old row says nothing about the new one.
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq '.remote_binding.server_instance_id="018f3f7e-0000-7000-8000-0000000000ff"' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$id"
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = false ]
  # Same server, another team id.
  jq '.remote_binding.server_instance_id="018f3f7e-0000-7000-8000-000000000000" | .remote_binding.remote_team_id="018f3f7e-0000-7000-8000-0000000000aa"' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$id"
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = false ]
  # Disconnected (no binding in the config): not synced, whatever old rows say.
  jq 'del(.remote_binding)' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  run bash "$SCRIPTS/api.sh" get teams testteam messages "$id"
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = null ]
}

@test "api: messages <id> of an id nobody has prints nothing and exits 0, as the list does" {
  bash "$SCRIPTS/send.sh" testteam alice bob "one"
  run bash "$SCRIPTS/api.sh" get teams testteam messages 550e8400-e29b-41d4-a716-446655440000
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run bash "$SCRIPTS/api.sh" get teams testteam messages "x';drop table messages;--"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "api: messages <id> of a legacy integer id is a decimal string and works the same" {
  bash "$SCRIPTS/send.sh" testteam alice bob "seed"
  local db; db="$(bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; agmsg_db_path testteam' _ "$SCRIPTS")"
  sqlite3 "$db" "INSERT INTO messages (id,team,from_agent,to_agent,body) VALUES (9001,'testteam','alice','bob','legacy');"
  make_bound
  push_row 9001 "'12'"
  run bash "$SCRIPTS/api.sh" get teams testteam messages 9001
  [ "$status" -eq 0 ]
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.id');")" = text ]
  [ "$(json_field "$output" body)" = legacy ]
  [ "$(sqlite_mem "SELECT json_type('$output', '\$.on_server');")" = true ]
}

@test "api: unknown verb fails" {
  run bash "$SCRIPTS/api.sh" post teams
  [ "$status" -ne 0 ]
  [[ "$output" =~ "Unknown verb" ]]
}

@test "api: unknown top-level resource fails" {
  run bash "$SCRIPTS/api.sh" get bogus
  [ "$status" -ne 0 ]
  [[ "$output" =~ "Unknown resource" ]]
}

@test "api: unknown team sub-resource fails" {
  run bash "$SCRIPTS/api.sh" get teams testteam bogus
  [ "$status" -ne 0 ]
  [[ "$output" =~ "Unknown resource" ]]
}

@test "api: no arguments fails with a usage message" {
  run bash "$SCRIPTS/api.sh"
  [ "$status" -ne 0 ]
  [[ "$output" =~ "Usage" ]]
}
