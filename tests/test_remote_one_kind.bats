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
  ONE_KIND_B_ROOT=""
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
  if [ -n "${ONE_KIND_B_ROOT:-}" ]; then
    for pidfile in "$ONE_KIND_B_ROOT"/run/remote-sync.*.pid; do
      [ -f "$pidfile" ] || continue
      pid="$(cat "$pidfile" 2>/dev/null || true)"
      [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || continue
      kill_if_ours "$pid" "$ONE_KIND_B_ROOT/scripts/internal/remote-sync.mjs"
    done
  fi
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
  device_state | jq . >&3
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
  start_mock MOCK_FEATURES="$LISTING_ESCROW_FEATURES"
  set_account_key "${1:-}"
}

# set_account_key [read_mode]: the running server's account has a key (version 3) and one live device
set_account_key() {
  local ids read_mode="${1:-}"
  ids="$(node --input-type=module -e '
    import { jsGenerateIdentity } from "'"$SCRIPTS"'/internal/age-lib.mjs";
    const a = await jsGenerateIdentity(), d = await jsGenerateIdentity(), n = await jsGenerateIdentity();
    console.log([a.identity, a.recipient, d.identity, d.recipient, n.recipient].join(" "));')"
  set -- $ids
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "{\"account_pub\":\"$2\",\"version\":3,\"devices\":[{\"device_id\":\"dev_one\",\"recipient\":\"$4\",\"state\":\"ok\"}],\"change_after\":0,\"devices_next\":[],\"read\":\"$read_mode\"}" >/dev/null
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

@test "one kind: no body with a readable key is ever sent: the account key cannot be read, so the epoch is not sent" {
  skip_if_no_age
  three_epoch_team
  listing_server_with_account_key absent
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  stop_engine testteam
  [ "$(requests_made | grep -c '^POST /v1/keys/epochs')" -eq 0 ]
  [ "$(account_posts | jq '.posts | length')" -eq 0 ]
  lacks "$output" "AGE-SECRET-KEY"
}

@test "one kind: a team that is already connected and misses an old epoch key is not stopped: the epoch check is for a new connect only" {
  skip_if_no_age
  three_epoch_team
  start_mock MOCK_FEATURES="$NOT_LISTING_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  drop_epoch_key 2
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  lacks "$output" "does not hold every key"
  stop_engine testteam
  # and it is still connected: the binding is there
  [ -n "$(jq -r '.remote_binding.endpoint // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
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
  # and the team is connected as an ENCRYPTED team (its own key, age profile), not as a plain one
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  [ "$(jq -r '.remote_binding.remote_team_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "$rid" ]
}

@test "one kind: a request an older version saved with e2ee_team_ids is picked up by this version, and the mode question after the approval decides" {
  skip_if_no_age
  three_epoch_team
  # The older client's request: a server that does not list the name, the team named in e2ee_team_ids, cut off while it waits.
  start_mock MOCK_FEATURES="device-approval,key-escrow,e2ee-team-flag" MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam > "$BATS_TEST_TMPDIR/first.out" 2>&1 &
  local pid=$! waited=0
  until [ "$(device_state | jq -r '.polls')" -ge 1 ]; do
    sleep 1; waited=$((waited + 1))
    [ "$waited" -lt 30 ]
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$(device_state | jq -r '.last_code_body.e2ee_team_ids | length')" = 1 ]
  # The server now lists one-team-kind, the account has a key, the owner approved: this version finishes the SAME request.
  curl -sS "$ENDPOINT/_test/features?value=$LISTING_ESCROW_FEATURES" >/dev/null
  set_account_key
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  echo "$output" >&3
  [ "$status" -eq 0 ]
  stop_engine testteam
  has "$output" "the request an earlier run opened"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  # the mode question was asked after the approval, and it decided: the team went in the ordinary mode with every epoch sent
  [ "$(requests_made | grep -c '^GET /v1/teams/.*/mode$')" -eq 1 ]
  [ "$(account_posts | jq -c '[.posts[].epoch]')" = "[1,2,3]" ]
  lacks "$(account_posts)" "AGE-SECRET-KEY"
}

@test "one kind: a 429 rebuild keeps the same own-key team ids and signs a fresh approval request" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ONE_KIND_FEATURES,device-key-proof" \
    MOCK_RATE_LIMIT_PATHS=/v1/device/code MOCK_RATE_LIMIT_FIRST=1 MOCK_RATE_LIMIT_RETRY_AFTER=1
  own_key_team
  set_account_key
  local tid bodies
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  bodies="$(device_state | jq -c '.all_code_post_bodies')"
  [ "$(jq 'length' <<< "$bodies")" -eq 2 ]
  [ "$(jq --arg tid "$tid" 'all(.[]; .team_ids==[$tid] and .own_key_team_ids==[$tid] and (has("e2ee_team_ids")|not))' <<< "$bodies")" = true ]
  [ "$(jq '.[1].issued_at > .[0].issued_at' <<< "$bodies")" = true ]
  [ "$(jq '.[1].key_proof != .[0].key_proof' <<< "$bodies")" = true ]
  [ "$(jq '.[1].device_sign_key == .[0].device_sign_key and .[1].device_recipient == .[0].device_recipient' <<< "$bodies")" = true ]
}

# Copy a team's local state into a separate install, excluding the computer's
# device identity and token cache. The team id/history can match while the
# approval proves a genuinely different computer key. Never swap HOME.
one_kind_copy_computer_b() {
  ONE_KIND_B_ROOT="$TEST_SKILL_DIR/second-computer"
  [ ! -e "$ONE_KIND_B_ROOT" ]
  mkdir -p "$ONE_KIND_B_ROOT/scripts" "$ONE_KIND_B_ROOT/db" "$ONE_KIND_B_ROOT/teams" "$ONE_KIND_B_ROOT/run"
  cp -R "$SCRIPTS/." "$ONE_KIND_B_ROOT/scripts/"
  cp -R "$TEST_SKILL_DIR/db/." "$ONE_KIND_B_ROOT/db/"
  cp -R "$TEST_SKILL_DIR/teams/." "$ONE_KIND_B_ROOT/teams/"
  local name
  for name in remote-credentials remote-trust; do
    if [ -d "$TEST_SKILL_DIR/run/$name" ]; then
      cp -R "$TEST_SKILL_DIR/run/$name" "$ONE_KIND_B_ROOT/run/$name"
    fi
  done
  node - "$TEST_SKILL_DIR" "$ONE_KIND_B_ROOT" <<'RELOCATE'
const fs=require("node:fs"),path=require("node:path");
const [old,root]=process.argv.slice(2);
const prefixes=[[old,root],[fs.realpathSync(old),fs.realpathSync(root)]];
const relocate=value=>{
  if(typeof value==="string") {
    for(const [before,after] of prefixes)
      if(value===before||value.startsWith(before+"/")) return after+value.slice(before.length);
    return value;
  }
  if(Array.isArray(value)) return value.map(relocate);
  if(value&&typeof value==="object") return Object.fromEntries(Object.entries(value).map(([k,v])=>[k,relocate(v)]));
  return value;
};
const files=[];
const configs=path.join(root,"db/remote-sync");
if(fs.existsSync(configs)) for(const name of fs.readdirSync(configs))
  if(name.endsWith(".json")) files.push(path.join(configs,name));
for(const name of fs.readdirSync(path.join(root,"teams"))) {
  const file=path.join(root,"teams",name,"config.json");
  if(fs.existsSync(file)) files.push(file);
}
for(const file of files) fs.writeFileSync(file,JSON.stringify(relocate(JSON.parse(fs.readFileSync(file,"utf8")))));
RELOCATE
  [ ! -e "$ONE_KIND_B_ROOT/run/device" ]
}

one_kind_b() {
  local script="$1"; shift
  env -u AGMSG_SYNC_STORAGE_DIR -u AGMSG_SYNC_TRUST_DIR -u AGMSG_SYNC_LOG_FILE -u AGMSG_KEY_FILE \
    SKILL_DIR="$ONE_KIND_B_ROOT" AGMSG_INSTALL_DIR="$ONE_KIND_B_ROOT" \
    AGMSG_SYNC_CONNECTION_DIR="$ONE_KIND_B_ROOT" AGMSG_STORAGE_PATH="$ONE_KIND_B_ROOT/db" \
    AGMSG_CONFIG="$ONE_KIND_B_ROOT/config.json" AGMSG_DUET_IN_ACTION=1 \
    bash "$ONE_KIND_B_ROOT/scripts/$script" "$@"
}

one_kind_stop_b() {
  local file="$ONE_KIND_B_ROOT/run/remote-sync.testteam.pid" pid
  [ -f "$file" ] || return 0
  pid="$(cat "$file")"
  kill_if_ours "$pid" "$ONE_KIND_B_ROOT/scripts/internal/remote-sync.mjs"
}

one_kind_register_first_computer() {
  # three_epoch_team leaves its preparation server running. End it before
  # start_mock replaces the tracked PID with the listing server's PID.
  ours_mock "$MOCK_PID"
  MOCK_PID=""
  MOCK_ESCROW_DEVICE_REPLACE=1 listing_server_with_account_key
  # Both device copies are real ciphertext addressed to the independent
  # install keys. The account setup contains public keys only.
  local account
  account="$(node --input-type=module - "$SCRIPTS" "$TEST_SKILL_DIR" "$ONE_KIND_B_ROOT" <<'PUBLIC_KEYS'
import {pathToFileURL} from "node:url";
const [scripts,a,b]=process.argv.slice(2);
const {ensureDevice}=await import(pathToFileURL(`${scripts}/internal/device-token.mjs`));
const {jsGenerateIdentity}=await import(pathToFileURL(`${scripts}/internal/age-lib.mjs`));
const key=await jsGenerateIdentity();
console.log(JSON.stringify({account_pub:key.recipient,version:3,devices:[
  {device_id:"dev_one",recipient:ensureDevice(a).recipient,state:"ok"},
  {device_id:"dev_two",recipient:ensureDevice(b).recipient,state:"ok"}]}));
PUBLIC_KEYS
  )"
  curl -fsS -X POST "$ENDPOINT/_test/account-set" -d "$account" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  [ "$(account_posts | jq -c '[.posts[].epoch]')" = '[1,2,3]' ]
  local tid
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  curl -fsS "$ENDPOINT/_test/one-kind?team=$tid&mode=default&key_form=account" >/dev/null
}

@test "one kind: two computers with the same three-epoch history keep the server's keys and connect with distinct device identities" {
  skip_if_no_age
  three_epoch_team
  one_kind_copy_computer_b
  one_kind_register_first_computer
  local first posts bodies
  first="$(curl -fsS "$ENDPOINT/_test/escrow-state" | jq -c '.first_epoch')"
  run one_kind_b remote.sh connect --endpoint "$ENDPOINT" testteam
  echo "$output" >&3
  [ "$status" -eq 0 ]
  one_kind_stop_b
  posts="$(account_posts)"
  [ "$(jq -c '[.posts[].epoch]' <<< "$posts")" = '[1,2,3,1,2,3]' ]
  [ "$(jq 'all(.posts[]; .v==2 and (has("identity")|not))' <<< "$posts")" = true ]
  [ "$(jq '[range(0;3) as $i | .posts[$i].key_id == .posts[$i+3].key_id] | all' <<< "$posts")" = true ]
  [ "$(curl -fsS "$ENDPOINT/_test/escrow-state" | jq '.epoch_count')" -eq 3 ]
  [ "$(curl -fsS "$ENDPOINT/_test/escrow-state" | jq -c '.first_epoch')" = "$first" ]
  bodies="$(device_state | jq -c '.all_code_post_bodies')"
  [ "$(jq 'length' <<< "$bodies")" -eq 2 ]
  [ "$(jq '.[0].own_key_team_ids == .[1].own_key_team_ids and .[0].device_sign_key != .[1].device_sign_key and .[0].device_recipient != .[1].device_recipient' <<< "$bodies")" = true ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$ONE_KIND_B_ROOT/teams/testteam/config.json")" = age-v1 ]
}

@test "one kind: a second computer with different three-epoch history cannot overwrite the registered team's keys" {
  skip_if_no_age
  one_kind_copy_computer_b
  three_epoch_team
  start_second_mock MOCK_FEATURES="device-approval,key-escrow"
  run one_kind_b remote.sh connect --endpoint "$ENDPOINT2" testteam
  [ "$status" -eq 0 ]
  one_kind_stop_b
  local i
  for i in 1 2; do
    run one_kind_b key.sh rotate testteam
    [ "$status" -eq 0 ]
    run one_kind_b remote-sync.sh once --team testteam
    [ "$status" -eq 0 ]
  done
  run one_kind_b remote-sync.sh check-epoch-keys --team testteam
  [ "$status" -eq 0 ]
  [ "$(jq '.epochs' <<< "$output")" -eq 3 ]
  run one_kind_b remote.sh disconnect testteam
  [ "$status" -eq 0 ]
  one_kind_stop_b
  ours_mock "$MOCK_PID2"
  MOCK_PID2=""
  one_kind_register_first_computer
  local first local_key posts
  first="$(curl -fsS "$ENDPOINT/_test/escrow-state" | jq -c '.first_epoch')"
  local_key="$(jq -r '.remote_key.current.key_id' "$ONE_KIND_B_ROOT/teams/testteam/config.json")"
  run one_kind_b remote.sh connect --endpoint "$ENDPOINT" testteam
  echo "$output" >&3
  [ "$status" -ne 0 ]
  has "$output" "the server already holds a different key for this team's first epoch"
  has "$output" "nothing was changed there"
  posts="$(account_posts)"
  [ "$(jq -c '[.posts[].epoch]' <<< "$posts")" = '[1,2,3,1]' ]
  [ "$(jq 'all(.posts[]; .v==2 and (has("identity")|not))' <<< "$posts")" = true ]
  [ "$(jq '.posts[0].key_id != .posts[3].key_id' <<< "$posts")" = true ]
  [ "$(curl -fsS "$ENDPOINT/_test/escrow-state" | jq '.epoch_count')" -eq 3 ]
  [ "$(curl -fsS "$ENDPOINT/_test/escrow-state" | jq -c '.first_epoch')" = "$first" ]
  [ "$(jq -r '.remote_key.current.key_id' "$ONE_KIND_B_ROOT/teams/testteam/config.json")" = "$local_key" ]
}

# ---- the readable-key body: the engine asks the server itself, whoever calls --------------------------------

readable_posts() { curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.readable_posts // 0'; }

# connected_to_escrow_server: testteam (its own key, one epoch) connected to a plain escrow server (the v1 world).
connected_to_escrow_server() {
  start_mock MOCK_FEATURES="device-approval,key-escrow,e2ee-team-flag"
  bash "$SCRIPTS/key.sh" generate testteam >/dev/null 2>&1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  RID="$(jq -r '.remote_binding.remote_team_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  [ -n "$RID" ]
}

# an unfinished connect of testteam on record (what the engine needs before it publishes a key outside a connect run)
unfinished_connect_record() {
  ( umask 077; printf 'escrow-pending-v1\n%s\n%s\nall\n' "$ENDPOINT" "$ENDPOINT" > "$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam" )
}

@test "readable body: a server that does not list one-team-kind gets today's body, built by the engine" {
  skip_if_no_age
  connected_to_escrow_server
  unfinished_connect_record
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 1 --team-id "$RID"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r 'has("identity")')" = true ]
  # a health with NO features field is an older server: today's body as well
  curl -sS "$ENDPOINT/_test/health-shape?mode=absent" >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 1 --team-id "$RID"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r 'has("identity")')" = true ]
  # a health whose features is present and not a list cannot be read: no body, text 2
  curl -sS "$ENDPOINT/_test/health-shape?mode=string" >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 1 --team-id "$RID"
  [ "$status" -ne 0 ]
  has "$output" "Could not check with the server how team 'testteam' keeps its key, so none of its keys were sent. Run the same command again."
  lacks "$output" '"identity"'
}

@test "readable body: a new team with no key of its own on a listing server whose account has no key sends none" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$LISTING_ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  echo "$output" >&3
  stop_engine testteam
  [ "$(readable_posts)" = 0 ]
}

@test "readable body: a server that lists one-team-kind and an account with no key: the engine builds none, with text 3" {
  skip_if_no_age
  connected_to_escrow_server
  unfinished_connect_record
  curl -sS "$ENDPOINT/_test/features?value=$LISTING_ESCROW_FEATURES" >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 1 --team-id "$RID"
  [ "$status" -ne 0 ]
  has "$output" "Your account has no key yet, so no key of team 'testteam' was sent."
  lacks "$output" "AGE-SECRET-KEY"
  lacks "$output" '"identity"'
}

@test "readable body: a server that cannot be reached builds none, and the same command can be run again" {
  skip_if_no_age
  connected_to_escrow_server
  unfinished_connect_record
  ours_mock "$MOCK_PID"; MOCK_PID=""
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 1 --team-id "$RID"
  [ "$status" -ne 0 ]
  # The account read itself fails first when the server cannot be reached at all: a stop either way, nothing built.
  lacks "$output" '"identity"'
  lacks "$output" "AGE-SECRET-KEY"
}

@test "readable body: an account with no key and a health the engine cannot read builds none, with text 2, and the same command can be run again" {
  skip_if_no_age
  connected_to_escrow_server
  unfinished_connect_record
  # The account read answers (no key); only the engine's health read fails, once.
  curl -sS "$ENDPOINT/_test/sync-health-fail?count=1" >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 1 --team-id "$RID"
  [ "$status" -ne 0 ]
  has "$output" "Could not check with the server how team 'testteam' keeps its key, so none of its keys were sent. Run the same command again."
  lacks "$output" '"identity"'
  # the same command, run again, reads the health and (a server that does not list the name) builds today's body
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 1 --team-id "$RID"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r 'has("identity")')" = true ]
}

@test "readable body: after a key change a connect on record publishes the new epoch to a server that lists the name, and no readable body arrives" {
  skip_if_no_age
  connected_to_escrow_server
  unfinished_connect_record
  curl -sS "$ENDPOINT/_test/features?value=$LISTING_ESCROW_FEATURES" >/dev/null
  local before_posts before_readable
  before_posts="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')"
  before_readable="$(readable_posts)"
  bash "$SCRIPTS/key.sh" rotate testteam >/dev/null 2>&1
  bash "$SCRIPTS/remote-sync.sh" once --team testteam >/dev/null 2>&1 || true
  stop_engine testteam
  [ "$(bash "$SCRIPTS/remote-sync.sh" check-epoch-keys --team testteam | jq -r '.epochs')" = 2 ]
  run bash "$SCRIPTS/remote-sync.sh" escrow-epoch-body --team testteam --epoch 2 --team-id "$RID"
  [ "$status" -ne 0 ]
  has "$output" "Your account has no key yet, so no key of team 'testteam' was sent."
  [ "$(readable_posts)" = "$before_readable" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')" = "$before_posts" ]
}
