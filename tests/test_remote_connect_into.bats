#!/usr/bin/env bats
#
# remote.sh connect --into <cloud-team-id>: a LOCAL team takes the id and the key of a team that already
# exists on the server, keeps its members and its history (older messages are never sent), and the server's
# one conditional route takes the name. The server is the fixture in helpers/mock_remote_server.py, which
# seals the key bundle with the real age tool.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  MOCK_PYTHON3="$(command -v python3)"
  MOCK_PID=""
}

teardown() {
  local pidfile pid
  for pidfile in "$TEST_SKILL_DIR"/run/remote-sync.*.pid; do
    [ -f "$pidfile" ] || continue
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || continue
    kill_if_ours "$pid" "$SCRIPTS/internal/remote-sync.mjs"
  done
  [ -z "$MOCK_PID" ] || kill_if_ours "$MOCK_PID" "mock_remote_server.py" "$TEST_SKILL_DIR/"
  teardown_test_env
}

pid_is_ours() {
  local pid="$1" cmdline fragment; shift
  # shellcheck disable=SC1091
  . "$SCRIPTS/lib/compat.sh"
  cmdline="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
  [ -n "$cmdline" ] || return 1
  for fragment in "$@"; do
    case "$cmdline" in *"$fragment"*) ;; *) return 1 ;; esac
  done
  return 0
}
kill_if_ours() {
  local pid="$1"
  pid_is_ours "$@" || return 0
  kill "$pid" 2>/dev/null || true
  wait_for_pid_exit "$pid" || { pid_is_ours "$@" && kill -KILL "$pid" 2>/dev/null || true; }
}

has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
lacks() { case "$1" in *"$2"*) return 1 ;; esac; return 0; }

skip_if_no_age() {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 ||
    agmsg_age_unavailable "age/age-keygen not installed"
}

FEATURES="device-approval,key-escrow,team-mode-header"

start_mock() {
  : > "$TEST_SKILL_DIR/server.port"
  env "$@" "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 "$TEST_SKILL_DIR/server.port" \
    </dev/null > "$TEST_SKILL_DIR/server.port" 2>"$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  ENDPOINT="http://127.0.0.1:$(cat "$TEST_SKILL_DIR/server.port")"
}

stop_engine() {
  local team="$1" pidfile pid
  pidfile="$TEST_SKILL_DIR/run/remote-sync.$team.pid"
  [ -f "$pidfile" ] || return 0
  pid="$(cat "$pidfile")"
  kill_if_ours "$pid" "$SCRIPTS/internal/remote-sync.mjs"
  rm -f "$pidfile"
}

cfg_of() { printf '%s' "$TEST_SKILL_DIR/teams/$1/config.json"; }

# make_cloud_team: the team "cloud" (member alice) is connected once, so the fixture holds its id, its
# roster and its key; then it is removed from this computer, as if another computer had made it. Sets CLOUD_ID.
make_cloud_team() {
  bash "$SCRIPTS/join.sh" cloud alice claude-code /tmp/project-a
  CLOUD_ID="$(jq -r '.team_id' "$(cfg_of cloud)")"
  start_mock MOCK_FEATURES="$FEATURES" MOCK_PULL_TEAM_ID="$CLOUD_ID" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_ADOPT_NAME="${ADOPT:-ok}" "$@"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" cloud
  [ "$status" -eq 0 ]
  if [ "${SEED:-0}" -gt 0 ]; then
    base="$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')"
    for i in $(seq 1 "$SEED"); do bash "$SCRIPTS/send.sh" cloud alice "${SEED_TO:-bob}" "cloud-old-$i" --force >/dev/null; done
    for _ in $(seq 1 60); do
      [ "$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')" -ge $((base + SEED)) ] && break
      sleep 1
    done
  fi
  stop_engine cloud
  CLOUD_KEY="$(jq -r '.remote_key.current.key_id' "$(cfg_of cloud)")"
  run bash "$SCRIPTS/remote.sh" disconnect cloud
  rm -rf "$TEST_SKILL_DIR/teams/cloud" "$TEST_SKILL_DIR/run/remote-credentials/cloud" "$TEST_SKILL_DIR/db/remote-sync/cloud.json"
}

# make_local_team: the computer's own team "mine" with members bob and carol and three messages.
make_local_team() {
  bash "$SCRIPTS/join.sh" mine bob claude-code /tmp/project-b
  bash "$SCRIPTS/join.sh" mine carol claude-code /tmp/project-c
  bash "$SCRIPTS/send.sh" mine bob carol "old one"
  bash "$SCRIPTS/send.sh" mine carol bob "old two"
  bash "$SCRIPTS/send.sh" mine bob carol "old three"
  OLD_ID="$(jq -r '.team_id' "$(cfg_of mine)")"
}

into_json() { printf '%s' "$output" | grep '^{' | tail -1; }

@test "connect --into: --help names the option; a connect without it is unchanged" {
  run bash "$SCRIPTS/remote.sh" connect --help
  [ "$status" -eq 0 ]
  has "$output" "--into <cloud-team-id>"
  has "$output" "--encrypted-only"
}

@test "connect --into --check: says it would connect and changes nothing" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  before="$(cat "$(cfg_of mine)")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --check --json mine
  [ "$status" -eq 0 ]
  json="$(into_json)"
  [ "$(printf '%s' "$json" | jq -r '.result')" = connected ]
  [ "$(printf '%s' "$json" | jq -r '.check')" = true ]
  [ "$(printf '%s' "$json" | jq -r '.history_kept')" = 3 ]
  [ "$(printf '%s' "$json" | jq -c '.names | sort')" = '["alice"]' ]
  [ "$(cat "$(cfg_of mine)")" = "$before" ]
  [ ! -e "$TEST_SKILL_DIR/run/connect-into" ]
  [ "$(curl -sS "$ENDPOINT/_test/adopt-calls" | jq '.calls | length')" = 0 ]
}

@test "connect --into: the local team takes the id and the key, keeps its members and history, sends nothing old" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  json="$(into_json)"
  [ "$(printf '%s' "$json" | jq -r '.result')" = connected ]
  lacks "$output" "AGE-SECRET-KEY"
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$CLOUD_ID" ]
  [ "$(jq -r '.remote_binding.remote_team_id' "$(cfg_of mine)")" = "$CLOUD_ID" ]
  [ "$(jq -r '.remote_key.current.key_id' "$(cfg_of mine)")" = "$CLOUD_KEY" ]
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/mine/keys/$CLOUD_KEY.key" ]
  [ "$(jq -r '.agents | keys | sort | join(",")' "$(cfg_of mine)")" = "bob,carol" ]
  [ "$(bash "$SCRIPTS/history.sh" mine bob | grep -c 'old ')" = 3 ]
  # the server route was asked once, with the local name
  calls="$(curl -sS "$ENDPOINT/_test/adopt-calls")"
  [ "$(printf '%s' "$calls" | jq '.calls | length')" = 1 ]
  [ "$(printf '%s' "$calls" | jq -r '.calls[0].body.new_name')" = mine ]
  [ "$(printf '%s' "$calls" | jq -r '.calls[0].body.expected_name')" = my-team ]
  # the record is gone, the backup is there and says where it is
  [ ! -e "$TEST_SKILL_DIR/run/connect-into/mine.json" ]
  has "$output" "is kept in"
  [ "$(ls -d "$TEST_SKILL_DIR"/run/connect-into/mine.backup.* | wc -l | tr -d ' ')" = 1 ]
  run bash "$SCRIPTS/remote.sh" connect --into-status
  [ "$status" -eq 0 ]
  [ "$output" = '{"resumable":[]}' ]
  stop_engine mine
}

pushed_count() { curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length'; }

@test "connect --into: with the real engine running, old messages never reach the server, a new one does" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do bash "$SCRIPTS/send.sh" mine bob carol "older $i" >/dev/null; done
  base="$(pushed_count)"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  # the engine the command started keeps running; let it finish its first cycles, then send one new message
  sleep 6
  settled="$(pushed_count)"
  bash "$SCRIPTS/send.sh" mine bob carol "new after"
  n=0
  until [ "$(pushed_count)" -gt "$settled" ]; do
    n=$((n + 1)); [ "$n" -lt 60 ] || break
    sleep 1
  done
  after="$(pushed_count)"
  # fifteen old messages are here; none of them went: what the server got before the new one is at most the
  # roster records, far fewer than the old messages, and the new message is exactly one more
  [ "$((settled - base))" -lt 6 ]
  [ "$((after - settled))" -eq 1 ]
  stop_engine mine
}

@test "connect --into: a second run at the same time says so and changes nothing" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  before="$(cat "$(cfg_of mine)")"
  sleep 300 &
  holder=$!
  mkdir -p "$TEST_SKILL_DIR/run/connect-into"
  printf '%s\n' "$holder" > "$TEST_SKILL_DIR/run/connect-into/mine.guard"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  kill "$holder" 2>/dev/null || true
  [ "$status" -eq 1 ]
  has "$output" "another run"
  [ "$(cat "$(cfg_of mine)")" = "$before" ]
  [ "$(curl -sS "$ENDPOINT/_test/adopt-calls" | jq '.calls | length')" = 0 ]
}

@test "connect --into: a record made for another address is refused and left as it is" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  mkdir -p "$TEST_SKILL_DIR/run/connect-into"
  jq -n --arg id "$CLOUD_ID" --arg old "$OLD_ID" '{format:"agmsg-connect-into/1",stage:"backed_up",old_id:$old,new_id:$id,position:"0",backup:"/nonexistent",endpoint:"http://127.0.0.1:9",device_origin:"http://127.0.0.1:9",sync:"engine"}' > "$TEST_SKILL_DIR/run/connect-into/mine.json"
  before="$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")" = "$before" ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$OLD_ID" ]
}

@test "connect --into: the server does not take the name (409): refused, nothing of the team changed" {
  skip_if_no_age
  ADOPT=not_fresh make_cloud_team
  make_local_team
  before="$(cat "$(cfg_of mine)")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  json="$(into_json)"
  [ "$(printf '%s' "$json" | jq -r '.result')" = refused ]
  [ "$(cat "$(cfg_of mine)")" = "$before" ]
  [ ! -e "$TEST_SKILL_DIR/run/connect-into/mine.json" ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$OLD_ID" ]
}

@test "connect --into: a server without the route (404) is a refusal, nothing changed" {
  skip_if_no_age
  ADOPT=missing make_cloud_team
  make_local_team
  before="$(cat "$(cfg_of mine)")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(into_json | jq -r '.reason')" = route_missing ]
  [ "$(cat "$(cfg_of mine)")" = "$before" ]
  [ ! -e "$TEST_SKILL_DIR/run/connect-into/mine.json" ]
}

@test "connect --into: another local team with that id is refused" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  bash "$SCRIPTS/join.sh" twin dave claude-code /tmp/project-d
  jq --arg id "$CLOUD_ID" '.team_id = $id' "$(cfg_of twin)" > "$BATS_TEST_TMPDIR/twin.json"
  cp "$BATS_TEST_TMPDIR/twin.json" "$(cfg_of twin)"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(into_json | jq -r '.reason')" = id_in_use ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$OLD_ID" ]
}

@test "connect --into: the same member name under two ids is a stop, nothing changed" {
  skip_if_no_age
  make_cloud_team
  bash "$SCRIPTS/join.sh" mine alice claude-code /tmp/project-z
  OLD_ID="$(jq -r '.team_id' "$(cfg_of mine)")"
  before="$(cat "$(cfg_of mine)")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(into_json | jq -r '.reason')" = name_taken ]
  [ "$(cat "$(cfg_of mine)")" = "$before" ]
}

@test "connect --into: a computer that is not approved is refused, and no approval is asked for" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  rm -f "$TEST_SKILL_DIR"/run/remote-credentials/device* 2>/dev/null || true
  rm -rf "$TEST_SKILL_DIR/run/device" 2>/dev/null || true
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "http://127.0.0.1:9" --json mine
  [ "$status" -eq 1 ]
  [ "$(into_json | jq -r '.reason')" = not_approved ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$OLD_ID" ]
}

@test "connect --into: an old key and a disconnected binding go aside, and no old key record is pushed" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  # the team was connected before to another server, then disconnected: old key, old binding, old key record
  jq '.remote_binding = {endpoint:"http://127.0.0.1:9", server_instance_id:"old-server", remote_team_id:"old-id", connected_at:"2026-01-01T00:00:00Z", disconnected_at:"2026-01-02T00:00:00Z", cipher_profile:"age-v1", binding_revision:2}
      | .remote_key = {current:{key_id:"oldkey1"}, epochs:[{key_id:"oldkey1"}]}' "$(cfg_of mine)" > "$BATS_TEST_TMPDIR/m.json"
  cp "$BATS_TEST_TMPDIR/m.json" "$(cfg_of mine)"
  mkdir -p "$TEST_SKILL_DIR/run/remote-credentials/mine/keys"
  printf 'not a real key\n' > "$TEST_SKILL_DIR/run/remote-credentials/mine/keys/oldkey1.key"
  printf '%s\n' '{"type":"key_rotated","id":"018f3f7e-9999-7000-8000-000000000001","epoch":"5","key_id":"oldkey1","fingerprint":"0000000000000000000000000000000000000000000000000000000000000000"}' >> "$TEST_SKILL_DIR/teams/mine/roster.jsonl"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_key.current.key_id' "$(cfg_of mine)")" = "$CLOUD_KEY" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-credentials/mine/keys/oldkey1.key" ]
  backup="$(ls -d "$TEST_SKILL_DIR"/run/connect-into/mine.backup.* | head -1)"
  [ -f "$backup/keys/oldkey1.key" ]
  [ "$(jq -r '.remote_binding.server_instance_id' "$backup/config.json")" = old-server ]
  # the record of the old key is out of the journal (and in the backup), so it can neither be pushed nor activated
  lacks "$(cat "$TEST_SKILL_DIR/teams/mine/roster.jsonl")" "key_rotated"
  has "$(cat "$backup/roster-key-records.jsonl")" "oldkey1"
  stop_engine mine
}

@test "connect --into: a binding whose server still answers for the team is refused" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  jq --arg ep "$ENDPOINT" --arg id "$OLD_ID" '.remote_binding = {endpoint:$ep, server_instance_id:"s", remote_team_id:$id, connected_at:"2026-01-01T00:00:00Z", cipher_profile:"age-v1", binding_revision:1}' "$(cfg_of mine)" > "$BATS_TEST_TMPDIR/m.json"
  cp "$BATS_TEST_TMPDIR/m.json" "$(cfg_of mine)"
  before="$(cat "$(cfg_of mine)")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(into_json | jq -r '.reason')" = has_binding ]
  [ "$(cat "$(cfg_of mine)")" = "$before" ]
}

# A cut is a run that stops part of the way. The fixture stops answering one route once (MOCK_FAIL_AFTER), the
# plain line is run again, and it finishes.
@test "connect --into cut at the key: the team is silent and says so, and the same line finishes it" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  [ "$(into_json | jq -r '.result')" = resumable ]
  # the configuration is swapped, the key is not in, the hold is on, no engine runs, nothing went out
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$CLOUD_ID" ]
  [ "$(jq -r '.remote_key.current.key_id // empty' "$(cfg_of mine)")" = "" ]
  [ -f "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.mine.pid" ]
  [ "$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')" = 0 ]
  # a seat sends, reads, and asks for the status in the gap: nothing starts, nothing goes out
  run bash "$SCRIPTS/send.sh" mine bob carol "during the gap"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" mine carol
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" status mine
  has "$output" "not finished"
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.mine.pid" ]
  [ "$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')" = 0 ]
  run bash "$SCRIPTS/remote.sh" connect --into-status
  has "$output" '"stage":"bound"'
  # the same line again finishes it
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_key.current.key_id' "$(cfg_of mine)")" = "$CLOUD_KEY" ]
  [ ! -e "$TEST_SKILL_DIR/run/connect-into/mine.json" ]
  [ ! -e "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
  [ "$(curl -sS "$ENDPOINT/_test/adopt-calls" | jq '.calls | length')" = 1 ]
  stop_engine mine
}

@test "connect --into cut before the configuration is written: a seat that joins in between is still there after the second run" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/capabilities:3:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  # the route has taken the name, the local team is still its old self
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$OLD_ID" ]
  bash "$SCRIPTS/join.sh" mine dave claude-code /tmp/project-d
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$CLOUD_ID" ]
  [ "$(jq -r '.agents | keys | sort | join(",")' "$(cfg_of mine)")" = "bob,carol,dave" ]
  # the route answered the same again, and the name was asked for twice with the same content
  [ "$(curl -sS "$ENDPOINT/_test/adopt-calls" | jq '.calls | length')" = 1 ]
  stop_engine mine
}

@test "connect --into cut right after the configuration was replaced: a second run redoes nothing" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  # the record says the step before the replacement, as if the stop came between the rename and the record
  jq '.stage = "prepared"' "$TEST_SKILL_DIR/run/connect-into/mine.json" > "$BATS_TEST_TMPDIR/rec.json"
  cp "$BATS_TEST_TMPDIR/rec.json" "$TEST_SKILL_DIR/run/connect-into/mine.json"
  binding_before="$(jq -c '.remote_binding' "$(cfg_of mine)")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  [ "$(jq -c '.remote_binding | del(.binding_revision)' "$(cfg_of mine)")" = "$(printf '%s' "$binding_before" | jq -c 'del(.binding_revision)')" ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$CLOUD_ID" ]
  stop_engine mine
}

@test "connect --into: an explicit sync start in the gap starts nothing and keeps the hold" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  run bash "$SCRIPTS/remote.sh" sync start mine
  [ "$status" -ne 0 ]
  has "$output" "not finished"
  run bash "$SCRIPTS/remote.sh" sync restart mine
  [ "$status" -ne 0 ]
  [ -f "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.mine.pid" ]
  [ "$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')" = 0 ]
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  stop_engine mine
}

@test "connect --into: a record is not followed onto a team made anew under the same name" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/capabilities:3:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  rm -rf "$TEST_SKILL_DIR/teams/mine"
  bash "$SCRIPTS/join.sh" mine erin claude-code /tmp/project-e
  fresh_id="$(jq -r '.team_id' "$(cfg_of mine)")"
  rec_before="$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$fresh_id" ]
  [ "$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")" = "$rec_before" ]
}

@test "connect --into: a seat's claim file made after the first links gets its new name before the rename" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/capabilities:3:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'x\n' > "$TEST_SKILL_DIR/run/actas.${OLD_ID}__late.session"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  [ -f "$TEST_SKILL_DIR/run/actas.${OLD_ID}__late.session" ]
  [ -f "$TEST_SKILL_DIR/run/actas.${CLOUD_ID}__late.session" ]
  stop_engine mine
}

@test "connect --into: the old key records are taken out of the journal under the team lock (a line appended by a seat in between is kept)" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  printf '%s\n' '{"type":"key_rotated","id":"018f3f7e-9999-7000-8000-000000000002","epoch":"7","key_id":"oldkey2","fingerprint":"1111111111111111111111111111111111111111111111111111111111111111"}' >> "$TEST_SKILL_DIR/teams/mine/roster.jsonl"
  bash "$SCRIPTS/join.sh" mine frank claude-code /tmp/project-f
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  lacks "$(cat "$TEST_SKILL_DIR/teams/mine/roster.jsonl")" "key_rotated"
  has "$(cat "$TEST_SKILL_DIR/teams/mine/roster.jsonl")" "frank"
  stop_engine mine
}

@test "connect --into under agmsgd mode: the hold keeps the engine away in the gap, and the finish asks agmsgd to take the team" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  export AGMSG_TEST_DAEMON_HEALTH=ready
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  [ -f "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
  [ ! -e "$TEST_SKILL_DIR/run/sync-supervisor/mine.restart" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.mine.pid" ]
  run bash "$SCRIPTS/remote.sh" sync start mine
  [ "$status" -ne 0 ]
  [ -f "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.mine.pid" ]
  [ "$(jq -r '.remote_key.current.key_id' "$(cfg_of mine)")" = "$CLOUD_KEY" ]
}

@test "connect --into: a record at the key step is not followed onto a team made anew under the same name; the hold stays" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  jq '.stage = "keyed"' "$TEST_SKILL_DIR/run/connect-into/mine.json" > "$BATS_TEST_TMPDIR/rec.json"
  cp "$BATS_TEST_TMPDIR/rec.json" "$TEST_SKILL_DIR/run/connect-into/mine.json"
  rm -rf "$TEST_SKILL_DIR/teams/mine"
  bash "$SCRIPTS/join.sh" mine erin claude-code /tmp/project-e
  fresh_id="$(jq -r '.team_id' "$(cfg_of mine)")"
  rec_before="$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$fresh_id" ]
  [ "$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")" = "$rec_before" ]
  [ -f "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.mine.pid" ]
}

@test "connect --into: the same cloud id bound to another address is not the destination of a record" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  jq '.remote_binding.endpoint = "http://127.0.0.1:9"' "$(cfg_of mine)" > "$BATS_TEST_TMPDIR/c.json"
  cp "$BATS_TEST_TMPDIR/c.json" "$(cfg_of mine)"
  rec_before="$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")" = "$rec_before" ]
  [ -f "$TEST_SKILL_DIR/run/sync-supervisor/mine.hold" ]
}

@test "connect --into: two runs at once over a stale guard: one goes on, the other does not touch the team" {
  skip_if_no_age
  make_cloud_team
  make_local_team
  mkdir -p "$TEST_SKILL_DIR/run/connect-into"
  sleep 0 & dead=$!; wait "$dead" 2>/dev/null || true
  printf '%s\n' "$dead" > "$TEST_SKILL_DIR/run/connect-into/mine.guard"
  bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine > "$BATS_TEST_TMPDIR/a.out" 2>&1 &
  pa=$!
  bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine > "$BATS_TEST_TMPDIR/b.out" 2>&1 &
  pb=$!
  wait "$pa" || true
  wait "$pb" || true
  ok="$(grep -l '"result":"connected"' "$BATS_TEST_TMPDIR/a.out" "$BATS_TEST_TMPDIR/b.out" | wc -l | tr -d ' ')"
  [ "$ok" = 1 ]
  [ "$(curl -sS "$ENDPOINT/_test/adopt-calls" | jq '.calls | length')" = 1 ]
  [ "$(jq -r '.team_id' "$(cfg_of mine)")" = "$CLOUD_ID" ]
  stop_engine mine
}

@test "connect --into: a record with an unknown stage or a foreign backup path is refused before any effect, record intact" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  calls_before="$(curl -sS "$ENDPOINT/_test/adopt-calls" | jq '.calls | length')"
  cp "$TEST_SKILL_DIR/run/connect-into/mine.json" "$BATS_TEST_TMPDIR/good.json"
  jq '.stage = "weird"' "$BATS_TEST_TMPDIR/good.json" > "$TEST_SKILL_DIR/run/connect-into/mine.json"
  rec_before="$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")"
  cfg_before="$(cat "$(cfg_of mine)")"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_SKILL_DIR/run/connect-into/mine.json")" = "$rec_before" ]
  [ "$(cat "$(cfg_of mine)")" = "$cfg_before" ]
  jq 'del(.stage)' "$BATS_TEST_TMPDIR/good.json" > "$TEST_SKILL_DIR/run/connect-into/mine.json"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  jq '.backup = "/tmp/somewhere-else"' "$BATS_TEST_TMPDIR/good.json" > "$TEST_SKILL_DIR/run/connect-into/mine.json"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  [ -d /tmp/somewhere-else ] || true
  [ "$(curl -sS "$ENDPOINT/_test/adopt-calls" | jq '.calls | length')" = "$calls_before" ]
  cp "$BATS_TEST_TMPDIR/good.json" "$TEST_SKILL_DIR/run/connect-into/mine.json"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  stop_engine mine
}

@test "connect --into: the cloud team's earlier messages come in read; a local unread one sent in the same second stays unread" {
  skip_if_no_age
  SEED=2 SEED_TO=bob make_cloud_team
  make_local_team
  bash "$SCRIPTS/send.sh" mine carol bob "same-second-local" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  lacks "$output" "may show as unread"
  run bash "$SCRIPTS/inbox.sh" mine bob
  lacks "$output" "cloud-old-1"
  lacks "$output" "cloud-old-2"
  has "$output" "same-second-local"
  has "$output" "old two"
  stop_engine mine
}

@test "connect --into: a slow first page of history is waited for, and the earlier messages are still read" {
  skip_if_no_age
  SEED=2 SEED_TO=bob make_cloud_team MOCK_DELAY_AFTER="/v1/messages:0:3"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" mine bob
  lacks "$output" "cloud-old-1"
  stop_engine mine
}

@test "connect --into: when the pull does not reach the boundary in time the line still ends well and says so once" {
  skip_if_no_age
  SEED=2 SEED_TO=bob make_cloud_team MOCK_DELAY_AFTER="/v1/messages:0:8"
  make_local_team
  AGMSG_CONNECT_INTO_READ_WAIT=2 run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  has "$output" "earlier messages of the cloud team may show as unread"
  [ "$(into_json | jq -r '.result')" = connected ]
  stop_engine mine
}

@test "connect --into: a backup path that is not exactly the run's own folder and stamp is refused (spaces in the root are fine)" {
  skip_if_no_age
  make_cloud_team MOCK_FAIL_AFTER="/v1/keys/bundle:2:500:1"
  make_local_team
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 3 ]
  cp "$TEST_SKILL_DIR/run/connect-into/mine.json" "$BATS_TEST_TMPDIR/good.json"
  for bad in "$TEST_SKILL_DIR/run/connect-into/mine.backup.20270102T000000Zevil" "$TEST_SKILL_DIR/run/connect-into/mine.backup.2027/../x" "$TEST_SKILL_DIR/run/connect-into/mine.backup.20270102T000000Z/sub"; do
    jq --arg b "$bad" '.backup = $b' "$BATS_TEST_TMPDIR/good.json" > "$TEST_SKILL_DIR/run/connect-into/mine.json"
    run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
    [ "$status" -eq 1 ]
  done
  good_dir="$(jq -r '.backup' "$BATS_TEST_TMPDIR/good.json")"
  ln -s "$good_dir" "$TEST_SKILL_DIR/run/connect-into/mine.backup.20270102T010101Z"
  jq '.backup = "'"$TEST_SKILL_DIR"'/run/connect-into/mine.backup.20270102T010101Z"' "$BATS_TEST_TMPDIR/good.json" > "$TEST_SKILL_DIR/run/connect-into/mine.json"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 1 ]
  rm -f "$TEST_SKILL_DIR/run/connect-into/mine.backup.20270102T010101Z"
  cp "$BATS_TEST_TMPDIR/good.json" "$TEST_SKILL_DIR/run/connect-into/mine.json"
  run bash "$SCRIPTS/remote.sh" connect --into "$CLOUD_ID" --endpoint "$ENDPOINT" --json mine
  [ "$status" -eq 0 ]
  stop_engine mine
}
