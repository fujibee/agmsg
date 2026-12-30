#!/usr/bin/env bats
#
# One kind of cloud team, core part: a server that lists `one-team-kind` in its
# GET /v1/health takes one kind of team only (own key per computer, sealed under
# the account key). A server that does not list it is treated exactly as before,
# and every older test for that case lives in the other remote test files.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  MOCK_PYTHON3="$(command -v python3)"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  MOCK_PID=""
  MOCK_PID2=""
}

teardown() {
  # Let a stand-in that waits on this file finish, whatever the test did.
  : > "$BATS_TEST_TMPDIR/go" 2>/dev/null || true
  # Only a process whose command line still names what this test started is
  # signalled: a pid read from a file, or kept from a launch, may have been
  # reused by something else since.
  local pidfile pid
  for pidfile in "$TEST_SKILL_DIR"/run/remote-sync.*.pid; do
    [ -f "$pidfile" ] || continue
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || continue
    ours_engine "$pid"
  done
  [ -z "$MOCK_PID" ] || ours_mock "$MOCK_PID"
  [ -z "$MOCK_PID2" ] || ours_mock "$MOCK_PID2"
  teardown_test_env
}

# pid_is_ours <pid> <fragment>...: true only when the pid's CURRENT command line
# contains every fragment. The fragments name what only this test started: its
# own install's absolute script path, or its own port file. A bare program name
# would also match another seat's or install's process after a pid is reused.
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

# kill_if_ours <pid> <fragment>...: TERM, wait, and KILL only if it is STILL ours
# when the wait ends (the pid may have been recycled while we waited).
kill_if_ours() {
  local pid="$1"
  pid_is_ours "$@" || return 0
  kill "$pid" 2>/dev/null || true
  if ! wait_for_pid_exit "$pid"; then
    if pid_is_ours "$@"; then kill -KILL "$pid" 2>/dev/null || true; fi
  fi
}

# the engine this install started, and the mock this test started
ours_engine() { kill_if_ours "$1" "$SCRIPTS/internal/remote-sync.mjs"; }
ours_mock() { kill_if_ours "$1" "mock_remote_server.py" "$TEST_SKILL_DIR/"; }

# start_mock [VAR=value ...]: the fixture on an OS-assigned port, with the
# given knobs. Sets ENDPOINT.
# The team the fixture's pull side holds.
PULL_TEAM_ID=018f3f7e-2222-7000-8000-000000000002

start_mock() {
  : > "$TEST_SKILL_DIR/server.port"
  env "$@" "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 "$TEST_SKILL_DIR/server.port" \
    </dev/null > "$TEST_SKILL_DIR/server.port" 2>"$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  ENDPOINT="http://127.0.0.1:$(cat "$TEST_SKILL_DIR/server.port")"
}

# has <text> <needle> / lacks <text> <needle>: plain commands, so a failure
# ends the test on every bash (a non-last [[ ]] does not on 3.2).
has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
lacks() { case "$1" in *"$2"*) return 1 ;; esac; return 0; }

# start_second_mock [VAR=value ...]: another server; sets ENDPOINT2.
start_second_mock() {
  local port_file="$TEST_SKILL_DIR/server2.port"
  : > "$port_file"
  env "$@" "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 "$port_file" \
    </dev/null > "$port_file" 2>"$TEST_SKILL_DIR/server2.log" 3>&- &
  MOCK_PID2=$!
  wait_for_file_contains "$port_file" '^[0-9][0-9]*$'
  ENDPOINT2="http://127.0.0.1:$(cat "$port_file")"
}

# saved_approvals: the saved approval files of the test's install.
saved_approvals() { ls "$TEST_SKILL_DIR"/run/remote-credentials/device-address.* 2>/dev/null || true; }

device_state() { curl -sS "$ENDPOINT/_test/device-state"; }

# stop_engine [team]: the connect started a background engine; take it down so
# the test, not the clock, decides when a push happens. Verified before
# signalling, like the teardown.
stop_engine() {
  local team="${1:-testteam}" pidfile pid
  pidfile="$TEST_SKILL_DIR/run/remote-sync.$team.pid"
  [ -f "$pidfile" ] || return 0
  pid="$(cat "$pidfile")"
  ours_engine "$pid"
  rm -f "$pidfile"
}
stop_engine_of() { stop_engine "$1"; }

ONE_KIND_FEATURES="device-approval,e2ee-team-flag,team-mode-header,one-team-kind"
NOT_LISTING_FEATURES="device-approval,e2ee-team-flag,team-mode-header"

# requests_made: the method and path of every request the server saw, one per line
requests_made() { curl -sS "$ENDPOINT/_test/requests" | jq -r '.requests[]'; }
# nothing_changed: no request that registers, approves, or sends a key or a message
nothing_changed() {
  local line
  while IFS= read -r line; do
    case "$line" in
      "POST /v1/connect"*|"POST /v1/device/code"*|"POST /v1/device/token"*|"POST /v1/keys/"*|"POST /v1/messages"*)
        echo "unexpected request: $line" >&2; return 1 ;;
    esac
  done < <(requests_made)
}

@test "one kind: --e2ee against a server that lists it stops before anything is sent, with the stated words" {
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -ne 0 ]
  has "$output" "This server does not use --e2ee. Without it, this team's messages are encrypted on your computers, and its key is stored on the server only under the lock of your account. Run the same command without --e2ee. Nothing was changed."
  nothing_changed
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.issued')" = 0 ]
  [ "$(jq -r '.remote_binding // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
  [ "$(jq -r '.remote_key // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
}

@test "one kind: --plain against a server that lists it stops before anything is sent, with the stated words" {
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --plain testteam
  [ "$status" -ne 0 ]
  has "$output" "This server only takes encrypted messages, so --plain cannot be used here. Run the same command without --plain. Nothing was changed."
  nothing_changed
  [ "$(jq -r '.remote_binding // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
}

@test "one kind: --e2ee and --plain are each stopped in turn, nothing sent by either" {
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --plain testteam
  [ "$status" -ne 0 ]
  nothing_changed
}

@test "one kind: a server that does not list it still takes --e2ee and --plain as before" {
  start_mock MOCK_FEATURES="$NOT_LISTING_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  lacks "$output" "This server does not use --e2ee"
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  stop_engine testteam
}

@test "one kind: health that cannot be read leaves --e2ee going on as before, the server decides" {
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES" MOCK_HEALTH_CURL_STATUS=503
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  lacks "$output" "This server does not use --e2ee"
}

@test "connect: --machine-name does not make a computer that is already approved go through the approval again" {
  start_mock MOCK_FEATURES="$NOT_LISTING_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  [ "$(device_state | jq -r '.codes')" = 1 ]
  bash "$SCRIPTS/join.sh" secondteam alice claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name other-name secondteam
  [ "$status" -eq 0 ]
  stop_engine secondteam
  # still one code request: the approval already held was used, the name changed nothing
  [ "$(device_state | jq -r '.codes')" = 1 ]
  has "$output" "this machine is already approved at that server"
}

own_key_team() {
  # a real key, so this computer holds the private key of its one epoch (the connect checks that first)
  bash "$SCRIPTS/key.sh" generate testteam >/dev/null 2>&1
}

@test "one kind: a team with its own key is named in own_key_team_ids, and e2ee_team_ids is not sent at all" {
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES"
  own_key_team
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >&3 2>&3 || true
  device_state >&3
  [ "$(device_state | jq -r '.last_code_body.own_key_team_ids | length')" = 1 ]
  [ "$(device_state | jq -r '.last_code_body.own_key_team_ids[0] == .last_code_body.team_ids[0]')" = true ]
  [ "$(device_state | jq -r '.last_code_body | has("e2ee_team_ids")')" = false ]
}

@test "one kind: a team without a key of its own sends an empty own_key_team_ids, still no e2ee_team_ids" {
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null 2>&1 || true
  [ "$(device_state | jq -r '.last_code_body.own_key_team_ids | length')" = 0 ]
  [ "$(device_state | jq -r '.last_code_body | has("e2ee_team_ids")')" = false ]
}

@test "one kind: a server that does not list it keeps e2ee_team_ids and sends no own_key_team_ids" {
  start_mock MOCK_FEATURES="$NOT_LISTING_FEATURES"
  own_key_team
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null 2>&1 || true
  [ "$(device_state | jq -r '.last_code_body.e2ee_team_ids | length')" = 1 ]
  [ "$(device_state | jq -r '.last_code_body | has("own_key_team_ids")')" = false ]
}

skip_if_no_age() {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 ||
    skip "age/age-keygen not installed"
}

# three_epoch_team: connects testteam to a plain escrow server, rotates its key twice and has each rotation
# confirmed, so the team holds epochs 1..3 and its keys; the connect is then undone with disconnect, so a
# later connect is a NEW connect of a team that keeps its own key history. The server is stopped here.
three_epoch_team() {
  start_mock MOCK_FEATURES="device-approval,key-escrow"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  local i
  for i in 1 2; do
    bash "$SCRIPTS/key.sh" rotate testteam >/dev/null 2>&1
    bash "$SCRIPTS/remote-sync.sh" once --team testteam >/dev/null 2>&1 || true
  done
  run bash "$SCRIPTS/remote-sync.sh" check-epoch-keys --team testteam
  [ "$(printf '%s' "$output" | jq -r '.epochs')" = 3 ]
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  stop_engine testteam
}

LISTING_ESCROW_FEATURES="device-approval,key-escrow,e2ee-team-flag,team-mode-header,one-team-kind"

# listing_server_with_account_key: a one-kind server whose account has a key (version 3) and one live device.
listing_server_with_account_key() {
  local ids
  start_mock MOCK_FEATURES="$LISTING_ESCROW_FEATURES"
  ids="$(node --input-type=module -e '
    import { jsGenerateIdentity } from "'"$SCRIPTS"'/internal/age-lib.mjs";
    const a = await jsGenerateIdentity(), d = await jsGenerateIdentity(), n = await jsGenerateIdentity();
    console.log([a.identity, a.recipient, d.identity, d.recipient, n.recipient].join(" "));')"
  set -- $ids
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "{\"account_pub\":\"$2\",\"version\":3,\"devices\":[{\"device_id\":\"dev_one\",\"recipient\":\"$4\",\"state\":\"ok\"}],\"change_after\":0,\"devices_next\":[]}" >/dev/null
}

account_posts() { curl -sS "$ENDPOINT/_test/account-posts"; }

@test "one kind: a team with its own key and three epochs is registered in the ordinary mode and sends epochs 1, 2 and 3, each, in order, under the account key" {
  skip_if_no_age
  three_epoch_team
  listing_server_with_account_key
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  echo "$output" >&3
  [ "$status" -eq 0 ]
  stop_engine testteam
  local posts
  posts="$(account_posts)"
  [ "$(printf '%s' "$posts" | jq '.posts | length')" -eq 3 ]
  [ "$(printf '%s' "$posts" | jq -c '[.posts[].epoch]')" = "[1,2,3]" ]
  [ "$(printf '%s' "$posts" | jq -c '[.posts[].v]')" = "[2,2,2]" ]
  lacks "$posts" "AGE-SECRET-KEY"
  # the mode question was asked once, before registering; the team registered in the ordinary mode
  [ "$(requests_made | grep -c '^GET /v1/teams/.*/mode$')" -eq 1 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
}

# drop_epoch_key <n>: this computer no longer holds the private key of epoch n
drop_epoch_key() {
  local n="$1" dir id
  dir="$BATS_TEST_TMPDIR/chain-for-key"; mkdir -p "$dir"
  bash "$SCRIPTS/remote-sync.sh" export-age-chain --team testteam --out-dir "$dir/o$n" >/dev/null 2>&1 || true
  id="$(jq -r '.history[-1].key_id' "$dir/o$n/$(printf '%06d' $((n - 1))).json" 2>/dev/null)"
  [ -n "$id" ] && [ "$id" != null ]
  rm -f "$TEST_SKILL_DIR/run/remote-credentials/testteam/keys/$id.key"
}

@test "one kind: a missing key in the middle stops before approval with one line naming it, and nothing local changes" {
  skip_if_no_age
  three_epoch_team
  local before_msgs before_cfg
  bash "$SCRIPTS/send.sh" testteam alice alice "kept" >/dev/null 2>&1 || true
  before_msgs="$(bash "$SCRIPTS/history.sh" testteam alice 2>&1 | wc -l | tr -d ' ')"
  drop_epoch_key 2
  before_cfg="$(cat "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "agmsg: This computer does not hold every key of team 'testteam': the key for epoch 2 is missing. Run the same command on a computer that holds them all. The team was not connected, and none of its keys were sent. If no computer holds them, this team cannot be connected; make a new team instead. The messages of this team stay on this computer."
  [ "$(printf '%s\n' "$output" | grep -c "does not hold every key")" = 1 ]
  nothing_changed
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ "$(cat "$TEST_SKILL_DIR/teams/testteam/config.json")" = "$before_cfg" ]
  [ "$(bash "$SCRIPTS/history.sh" testteam alice 2>&1 | wc -l | tr -d ' ')" = "$before_msgs" ]
}

# mode_question_fails <fail>: the server's answer to the mode question is `fail` (garbage, 403, 404...)
mode_question_fails() {
  three_epoch_team
  listing_server_with_account_key
  curl -sS "$ENDPOINT/_test/one-kind?fail=$1" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "agmsg: Could not check with the server how team 'testteam' keeps its key, so it was not connected. Run the same command again. None of its keys were sent."
  [ "$(account_posts | jq '.posts | length')" -eq 0 ]
  [ "$(requests_made | grep -c '^POST /v1/connect')" -eq 0 ]
}

@test "one kind: a mode answer that is not own, default or new stops, nothing registered, no key sent" {
  skip_if_no_age
  mode_question_fails garbage
}

@test "one kind: a refused mode question (403) stops, nothing registered, no key sent" {
  skip_if_no_age
  mode_question_fails 403
}

@test "one kind: a missing mode question route (404) stops, nothing registered, no key sent" {
  skip_if_no_age
  mode_question_fails 404
}

@test "one kind: a health that does not list the name is an older server: today's route, the mode question is not asked" {
  skip_if_no_age
  three_epoch_team
  start_mock MOCK_FEATURES="$NOT_LISTING_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  [ "$(requests_made | grep -c '/mode$')" -eq 0 ]
}

@test "one kind: a health that cannot be read stops a new connect with the check text, never as an older server" {
  skip_if_no_age
  three_epoch_team
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES" MOCK_HEALTH_CURL_STATUS=500
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "agmsg: Could not check with the server how team 'testteam' keeps its key, so it was not connected. Run the same command again. None of its keys were sent."
  [ "$(requests_made | grep -c '^POST /v1/keys')" -eq 0 ]
  [ "$(requests_made | grep -c '/mode$')" -eq 0 ]
}

@test "one kind: the ordinary approval of a team with its own key makes the account key, so no second approval is asked and the epochs are sent" {
  skip_if_no_age
  three_epoch_team
  listing_server_with_account_key
  curl -sS "$ENDPOINT/_test/one-kind?account_key=false&approval_makes_key=1" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  # the ordinary approval, plus the one this run made for the key: two, never more
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(account_posts | jq -c '[.posts[].epoch]')" = "[1,2,3]" ]
}

@test "one kind: an account that still has no key after that approval stops with the stated text, once, and no key is sent" {
  skip_if_no_age
  three_epoch_team
  listing_server_with_account_key
  curl -sS "$ENDPOINT/_test/one-kind?account_key=false" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "agmsg: Your account has no key yet, so team 'testteam' was not connected. Open the approval page again and finish setting up the key there, then run the same command again. None of its keys were sent."
  [ "$(device_state | jq -r '.codes')" = 2 ]
  [ "$(account_posts | jq '.posts | length')" -eq 0 ]
  [ "$(requests_made | grep -c '^POST /v1/connect')" -eq 0 ]
}

@test "one kind: a team the server keeps under its own key goes today's route and no epoch is sent" {
  skip_if_no_age
  three_epoch_team
  listing_server_with_account_key
  local rid
  rid="$(jq -r '.remote_binding.remote_team_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  curl -sS "$ENDPOINT/_test/one-kind?team=$rid&mode=own" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  echo "$output" >&3
  [ "$status" -eq 0 ]
  stop_engine testteam
  [ "$(account_posts | jq '.posts | length')" -eq 0 ]
}
