#!/usr/bin/env bats
load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  LOCK_PID=""
  MOCK_PID=""
  PYTHON="$(command -v python3)"
}

teardown() {
  : > "$TEST_SKILL_DIR/release" 2>/dev/null || true
  stop_count_test_engines
  [ -z "$LOCK_PID" ] || agmsg_stop_pid "$LOCK_PID" || true
  [ -z "$MOCK_PID" ] || agmsg_stop_pid "$MOCK_PID" || true
  teardown_test_env
}

stop_count_test_engines() {
  local file pid command team
  source "$SCRIPTS/lib/compat.sh"
  for file in "$TEST_SKILL_DIR"/run/remote-sync.*.pid; do
    [ -f "$file" ] || continue
    pid="$(cat "$file" 2>/dev/null || true)"
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || continue
    team="${file##*/}"; team="${team#remote-sync.}"; team="${team%.pid}"
    command="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
    if agmsg_cmdline_names_path "$command" "$SCRIPTS/internal/remote-sync.mjs" &&
       case "$command" in *" run --team $team") true ;; *) false ;; esac; then
      kill "$pid" 2>/dev/null || true
      if ! wait_for_pid_exit "$pid"; then
        command="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
        if agmsg_cmdline_names_path "$command" "$SCRIPTS/internal/remote-sync.mjs" &&
           case "$command" in *" run --team $team") true ;; *) false ;; esac; then
          kill -KILL "$pid" 2>/dev/null || true
          wait_for_pid_exit "$pid" || true
        fi
      fi
      wait "$pid" 2>/dev/null || true
    fi
  done
}

pair() {
  bash "$SCRIPTS/join.sh" alpha alice claude-code /tmp/a >/dev/null
  bash "$SCRIPTS/join.sh" alpha bob codex /tmp/b >/dev/null
}

@test "team counts: shared history includes both directions and unmatched legacy rows exactly once" {
  pair
  bash "$SCRIPTS/join.sh" beta alice claude-code /tmp/a >/dev/null
  bash "$SCRIPTS/send.sh" alpha alice bob outbound >/dev/null
  bash "$SCRIPTS/send.sh" alpha bob alice inbound >/dev/null
  bash "$SCRIPTS/send.sh" beta alice alice other-team >/dev/null
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" "
    INSERT INTO messages(team,from_agent,to_agent,body) VALUES('alpha','alice','bob','legacy-only');
    INSERT INTO events(type,id,team,agent,at) VALUES('message_read','read-only','alpha','bob','2026-12-30T00:00:00Z');"
  run bash "$SCRIPTS/team-list.sh" --json --counts --scope all
  [ "$status" -eq 0 ]
  [ "$(jq '.schema_version' <<< "$output")" -eq 1 ]
  [ "$(jq '.teams[] | select(.name=="alpha") | .message_count' <<< "$output")" -eq 3 ]
  [ "$(jq '.teams[] | select(.name=="alpha") | .member_count' <<< "$output")" -eq 2 ]
  [ "$(jq '.teams[] | select(.name=="beta") | .message_count' <<< "$output")" -eq 1 ]
}

@test "team counts: a member with two registrations is counted once and scope still filters" {
  pair
  bash "$SCRIPTS/join.sh" alpha alice codex /tmp/another >/dev/null
  bash "$SCRIPTS/join.sh" beta carol codex /tmp/elsewhere >/dev/null
  run bash "$SCRIPTS/team-list.sh" --json --counts --scope project /tmp/another
  [ "$status" -eq 0 ]
  [ "$(jq '.teams|length' <<< "$output")" -eq 1 ]
  [ "$(jq '.teams[0].name' -r <<< "$output")" = alpha ]
  [ "$(jq '.teams[0].member_count' <<< "$output")" -eq 2 ]
}

@test "team counts: per-team and shared SQLite stores remain separate and unchanged" {
  pair
  bash "$SCRIPTS/join.sh" beta carol codex /tmp/b >/dev/null
  bash "$SCRIPTS/send.sh" alpha alice bob first >/dev/null
  bash "$SCRIPTS/send.sh" beta carol carol second >/dev/null
  bash "$SCRIPTS/internal/migrate-team-store.sh" alpha >/dev/null
  local before after
  before="$(shasum "$TEST_SKILL_DIR/db/messages.db" "$TEST_SKILL_DIR/db/teams/alpha/messages.db")"
  run bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '[.teams[].message_count]' -c <<< "$output")" = '[1,1]' ]
  after="$(shasum "$TEST_SKILL_DIR/db/messages.db" "$TEST_SKILL_DIR/db/teams/alpha/messages.db")"
  [ "$before" = "$after" ]
}

@test "team counts: missing stores are zero without creating a path" {
  pair
  local absent="$TEST_SKILL_DIR/not-created"
  run env AGMSG_STORAGE_PATH="$absent" bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" -eq 0 ]
  [ ! -e "$absent" ]
}

@test "team counts: a damaged store is null while known membership remains available" {
  pair
  mkdir -p "$TEST_SKILL_DIR/damaged"
  printf 'not a database\n' > "$TEST_SKILL_DIR/damaged/messages.db"
  run env AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/damaged" bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" = null ]
  [ "$(jq '.teams[0].member_count' <<< "$output")" -eq 2 ]
}

@test "team counts: an exclusive SQLite lock returns null instead of waiting indefinitely" {
  pair
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" 'PRAGMA journal_mode=DELETE;' >/dev/null
  "$PYTHON" - "$TEST_SKILL_DIR" <<'LOCK' 3>&- &
import pathlib,sqlite3,sys,time
root=pathlib.Path(sys.argv[1])
db=sqlite3.connect(root/"db/messages.db")
try:
    db.execute("BEGIN EXCLUSIVE")
    (root/"locked").write_text("ready")
    while not (root/"release").exists(): time.sleep(.01)
finally:
    db.close()
LOCK
  LOCK_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/locked" ready
  run "$PYTHON" - "$SCRIPTS/team-list.sh" <<'COUNT'
import json,subprocess,sys,time
start=time.monotonic()
p=subprocess.run(["bash",sys.argv[1],"--json","--counts"],capture_output=True,text=True,check=True)
print(json.dumps({"elapsed":time.monotonic()-start,"data":json.loads(p.stdout)}))
COUNT
  [ "$status" -eq 0 ]
  [ "$(jq '.data.teams[0].message_count' <<< "$output")" = null ]
  [ "$(jq '.elapsed < 3' <<< "$output")" = true ]
}

@test "team counts: JSONL counts both shared and per-team logs including imported messages" {
  export AGMSG_STORAGE_DRIVER=jsonl
  pair
  bash "$SCRIPTS/join.sh" beta carol codex /tmp/b >/dev/null
  jq '.drivers.partition="per-team"' "$TEST_SKILL_DIR/teams/beta/config.json" > "$TEST_SKILL_DIR/beta.new"
  mv "$TEST_SKILL_DIR/beta.new" "$TEST_SKILL_DIR/teams/beta/config.json"
  bash "$SCRIPTS/send.sh" alpha alice bob outbound >/dev/null
  bash "$SCRIPTS/send.sh" beta carol carol partitioned >/dev/null
  printf '%s\n' '{"type":"sync_pull_commit","messages":[{"status":"imported","local_event":{"type":"message_sent","team":"alpha","id":"incoming","from":"bob","to":"alice","body":"received"}},{"status":"unsupported_cipher"}]}' >> "$TEST_SKILL_DIR/db/events.jsonl"
  run bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '[.teams[].message_count]' -c <<< "$output")" = '[2,1]' ]
}

@test "team counts: a locked or malformed JSONL log is unknown, not an empty history" {
  export AGMSG_STORAGE_DRIVER=jsonl
  pair
  printf '%s\n' '{"type":"message_sent","team":"alpha"}' > "$TEST_SKILL_DIR/db/events.jsonl"
  mkdir "$TEST_SKILL_DIR/db/events.jsonl.lock"
  run bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" = null ]
  rmdir "$TEST_SKILL_DIR/db/events.jsonl.lock"
  printf '{"type":"message_sent","team":"alpha"}' > "$TEST_SKILL_DIR/db/events.jsonl"
  run bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" = null ]
}

@test "team counts: install configuration selects JSONL without a storage environment override" {
  pair
  unset AGMSG_STORAGE_DRIVER
  printf '{"storage":"jsonl"}\n' > "$TEST_SKILL_DIR/count-config.json"
  printf '%s\n' '{"type":"message_sent","id":"m","team":"alpha","from":"alice","to":"bob","body":"stored"}' > "$TEST_SKILL_DIR/db/events.jsonl"
  run env AGMSG_CONFIG="$TEST_SKILL_DIR/count-config.json" bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" -eq 1 ]
}

@test "team counts: a non-regular JSONL store cannot block the list" {
  pair
  command -v mkfifo >/dev/null || skip "named pipes unavailable"
  mkfifo "$TEST_SKILL_DIR/db/events.jsonl" 2>/dev/null || skip "named pipes unsupported"
  run env AGMSG_STORAGE_DRIVER=jsonl bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" = null ]
}

@test "team counts: unsupported partition counts are null and no storage code runs without the option" {
  pair
  jq '.drivers.partition="external-layout"' "$TEST_SKILL_DIR/teams/alpha/config.json" > "$TEST_SKILL_DIR/a.new"
  mv "$TEST_SKILL_DIR/a.new" "$TEST_SKILL_DIR/teams/alpha/config.json"
  run bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" = null ]
  printf 'exit 99\n' > "$SCRIPTS/internal/team-counts.sh"
  run bash "$SCRIPTS/team-list.sh" --json
  [ "$status" -eq 0 ]
  [ "$output" = '{"schema_version": 1, "teams": [{"binding_state": "none", "name": "alpha", "remote_team_id": null, "scope": "other"}]}' ]
  run bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  [ "$(jq '.teams[0].message_count' <<< "$output")" = null ]
  [ "$(jq '.teams[0].member_count' <<< "$output")" -eq 2 ]
}

@test "team counts: committed WAL messages are counted before the writer closes" {
  run "$PYTHON" - "$SCRIPTS/drivers/storage/team-counts.py" "$TEST_SKILL_DIR/db" <<'WAL'
import importlib.util,pathlib,sqlite3,sys
spec=importlib.util.spec_from_file_location("counts",sys.argv[1])
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
root=pathlib.Path(sys.argv[2]);db=sqlite3.connect(root/"messages.db")
try:
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("INSERT INTO messages(team,from_agent,to_agent,body) VALUES('alpha','alice','bob','in-wal')")
    db.commit()
    assert pathlib.Path(str(root/"messages.db")+"-wal").stat().st_size>0
    data_files=[root/"messages.db",pathlib.Path(str(root/"messages.db")+"-wal")]
    before=[path.read_bytes() for path in data_files]
    assert module.count_teams("sqlite",root,[{"name":"alpha","partition":"shared"}])=={"alpha":1}
    assert [path.read_bytes() for path in data_files]==before
    # SQLite may update -shm reader bookkeeping; it is not message data.
finally:
    db.close()
WAL
  [ "$status" -eq 0 ]
}

@test "team counts: bulk driver performs one grouped count for all teams sharing a store" {
  run "$PYTHON" - "$SCRIPTS/drivers/storage/team-counts.py" "$TEST_SKILL_DIR/db" <<'BULK'
import importlib.util,pathlib,sqlite3,sys,unittest.mock
spec=importlib.util.spec_from_file_location("counts",sys.argv[1])
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
connect=sqlite3.connect
calls=[];queries=[]
def traced(*args,**kwargs):
    calls.append(args[0]);db=connect(*args,**kwargs)
    db.set_trace_callback(queries.append)
    return db
requests=[{"name":"team"+str(n),"partition":"shared"} for n in range(30)]
with unittest.mock.patch("sqlite3.connect",traced):
    result=module.count_teams("sqlite",pathlib.Path(sys.argv[2]),requests)
assert set(result.values())=={0},result
assert len(calls)==1,calls
assert sum("SELECT team,COUNT(*)" in q for q in queries)==1,queries
print("30 teams: one connection, one schema read, one grouped count")
BULK
  [ "$status" -eq 0 ]
}

@test "team counts: earlier history equals messages posted by connect --with-history" {
  pair
  bash "$SCRIPTS/send.sh" alpha alice bob outbound >/dev/null
  bash "$SCRIPTS/send.sh" alpha bob alice inbound >/dev/null
  run bash "$SCRIPTS/team-list.sh" --json --counts
  [ "$status" -eq 0 ]
  local count
  count="$(jq '.teams[0].message_count' <<< "$output")"
  "$PYTHON" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 \
    </dev/null > "$TEST_SKILL_DIR/server.port" 2> "$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  local endpoint
  endpoint="http://127.0.0.1:$(cat "$TEST_SKILL_DIR/server.port")"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$endpoint" --with-history alpha
  [ "$status" -eq 0 ]
  # End only this test install's engine before the explicit final cycle.
  stop_count_test_engines
  run bash "$SCRIPTS/remote-sync.sh" once --team alpha
  [ "$status" -eq 0 ]
  local posted
  posted="$(curl -fsS "$endpoint/_test/pushed" | jq '[.messages[] | .envelope.blob | @base64d | fromjson | select(has("body") or has("body_b64"))] | length')"
  [ "$posted" -eq "$count" ]
  [ "$posted" -eq 2 ]
}
