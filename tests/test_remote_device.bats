#!/usr/bin/env bats
#
# Connecting by device approval: the server says it offers it in the
# `features` array of its unauthenticated GET /v1/health; the user approves
# at a URL with a short code; the server hands the machine a data address.
# The server here is the fixture in helpers/mock_remote_server.py, standing in
# for any server that speaks the protocol.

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

# start_two_origin_mock [VAR=value ...]: agmsg cloud's api/sync host split -- two
# independent mock processes standing in for one shared backend (MOCK_SHARED_DEVICE_FILE
# lets the sync side verify a device it never itself approved). Sets API_ENDPOINT and
# SYNC_ENDPOINT; ENDPOINT is left at API_ENDPOINT, the address a test passes to --endpoint.
start_two_origin_mock() {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  start_second_mock MOCK_ROLE=sync MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval MOCK_DATA_PLANE_URL="$SYNC_ENDPOINT" \
    MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  API_ENDPOINT="$ENDPOINT"
}

# start_two_origin_mock_with_escrow [VAR=value ...]: the same split, with both hosts
# listing key-escrow (connect's own escrow check reads the control origin's health).
start_two_origin_mock_with_escrow() {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  start_second_mock MOCK_ROLE=sync MOCK_FEATURES=key-escrow MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval,key-escrow MOCK_DATA_PLANE_URL="$SYNC_ENDPOINT" \
    MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  API_ENDPOINT="$ENDPOINT"
}

# saved_approvals: the saved approval files of the test's install.
saved_approvals() { ls "$TEST_SKILL_DIR"/run/remote-credentials/device-address.* 2>/dev/null || true; }

device_state() { curl -sS "$ENDPOINT/_test/device-state"; }
authz_state() { curl -sS "$ENDPOINT/_test/authz-state"; }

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

push_once() { bash "$SCRIPTS/remote-sync.sh" once --team testteam >/dev/null 2>&1 || true; }

# The message bodies the server holds, one per line. A cipher "none" envelope
# carries the message as the base64 of its JSON.
pushed_bodies() {
  curl -sS "$ENDPOINT/_test/pushed" |
    jq -r '.messages[].envelope.blob | @base64d | fromjson | .body'
}

# count_pushed <exact body> -> how many times the server holds it
count_pushed() {
  pushed_bodies | grep -cxF -- "$1" || true
}

recorded_endpoint() {
  jq -r '.remote_binding.endpoint // empty' "$TEST_SKILL_DIR/teams/testteam/config.json"
}

recorded_device_endpoint() {   # [team]
  jq -r '.remote_binding.device_endpoint // empty' "$TEST_SKILL_DIR/teams/${1:-testteam}/config.json"
}

@test "device connect: a server that lists no features gets the manual connect, and no device route is called" {
  start_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "Connected: team 'testteam'"
  [ "$(device_state | jq -r '.codes + .polls + .activations')" = 0 ]
  [ "$(recorded_endpoint)" = "$ENDPOINT" ]
}

@test "device connect: a features list without device-approval gets the manual connect" {
  start_mock MOCK_FEATURES=roster-snapshot
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ "$(recorded_endpoint)" = "$ENDPOINT" ]
}

@test "manual connect keeps uploading the existing history" {
  start_mock
  bash "$SCRIPTS/send.sh" testteam alice alice "before the connect" >/dev/null
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null
  stop_engine
  push_once
  [ "$(count_pushed "before the connect")" = 1 ]
}

@test "device connect: a server listing team-mode-header gets Agmsg-Team-Mode default on a plain connect's /v1/connect, and the binding stores it" {
  start_mock MOCK_FEATURES=team-mode-header
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.connect_team_headers[0][2]')" = "default" ]
  [ "$(jq -r '.remote_binding.team_mode' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "default" ]
  stop_engine
}

@test "device connect: --e2ee gets Agmsg-Team-Mode own on the same /v1/connect, from this connect's own choice, not a later read" {
  start_mock MOCK_FEATURES=team-mode-header
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.connect_team_headers[0][2]')" = "own" ]
  [ "$(jq -r '.remote_binding.team_mode' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "own" ]
  stop_engine
}

@test "device connect: a server not listing team-mode-header sends no Agmsg-Team-Mode at all, and the binding carries no field" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.connect_team_headers[0][2]')" = "" ]
  [ "$(jq -r '.remote_binding.team_mode' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "null" ]
  stop_engine
}

@test "device reapprove --all: two teams bound to different Agmsg-Team-Mode values each send their OWN mode on /v1/members, not the other's and not the connect-scoped one (which is empty by now)" {
  start_mock MOCK_FEATURES=device-approval,team-mode-header MOCK_DEVICE_ID_PER_APPROVAL=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-teammode-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee second
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.team_mode' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "default" ]
  [ "$(jq -r '.remote_binding.team_mode' "$TEST_SKILL_DIR/teams/second/config.json")" = "own" ]
  stop_engine
  stop_engine_of second
  local testteam_id second_id
  testteam_id="$(jq -r '.remote_binding.remote_team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  second_id="$(jq -r '.remote_binding.remote_team_id' "$TEST_SKILL_DIR/teams/second/config.json")"
  reset_org
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --all
  [ "$status" -eq 0 ]
  # One shared device credential covers this server for every team, so reapproving whichever
  # team the loop reaches first (alphabetically "second") repairs the credential and the other
  # team's own check then reads "ok" and needs no full reapproval of its own -- that is the
  # server's sharing, not a miss by this command. What this test is for is that EACH team's own
  # /v1/members GET (made either way: a full reapprove's final presence check, or the "do I need
  # this" check that comes back "ok") carried that team's OWN stored mode, not the other
  # team's and not a leftover connect-scoped value.
  has "$output" "approved again (1)."
  [ "$(device_state | jq -r --arg t "$testteam_id" '.members_team_mode_seen[$t]')" = "default" ]
  [ "$(device_state | jq -r --arg t "$second_id" '.members_team_mode_seen[$t]')" = "own" ]
}

@test "device connect: approves with the device keys, records the server's address only, and never prints a credential" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # The address and the code are shown; there is no link that carries the code.
  has "$output" "http://approve.example/device"
  has "$output" "code: ABCD-2345"
  lacks "$output" "user_code="
  has "$output" "Connected: team 'testteam'"
  # The binding holds the server's own address: no path, no secret.
  [ "$(recorded_endpoint)" = "$ENDPOINT" ]
  [ "$(device_state | jq -r '.codes')" = 1 ]
  # It sent the registered client, the machine name, both public keys and the team being
  # connected, and nothing else.
  [ "$(device_state | jq -r '.last_code_body.client_id')" = "agmsg-cli" ]
  [ "$(device_state | jq -c '.last_code_body | keys')" = '["client_id","device_recipient","device_sign_key","machine_name","team_ids"]' ]
  [ "$(device_state | jq -r '.last_code_body.team_ids[0]')" = "$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  [ "$(device_state | jq -r '.last_code_body.device_recipient | startswith("age1")')" = true ]
  # The start position has done its job once the binding holds.
  [ -z "$(saved_approvals)" ]
  stop_engine
}

@test "device connect: a same-origin verification_uri_complete is printed in place of the bare address, and the code line stays" {
  start_mock MOCK_FEATURES=device-approval MOCK_VERIFICATION_URI_COMPLETE="http://approve.example/device?c=ABCD-2345"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "http://approve.example/device?c=ABCD-2345"
  has "$output" "code: ABCD-2345"
  stop_engine
}

@test "device connect: a verification_uri_complete on another origin is ignored, and the bare address is printed" {
  start_mock MOCK_FEATURES=device-approval MOCK_VERIFICATION_URI_COMPLETE="http://evil.example/device?c=ABCD-2345"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "http://approve.example/device"
  lacks "$output" "evil.example"
  has "$output" "code: ABCD-2345"
  stop_engine
}

@test "device connect: a verification_uri_complete whose query hides a fake '@approve.example' authority is not mistaken for the real origin" {
  start_mock MOCK_FEATURES=device-approval MOCK_VERIFICATION_URI_COMPLETE="http://evil.example?x=@approve.example"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "http://approve.example/device"
  lacks "$output" "evil.example"
  has "$output" "code: ABCD-2345"
  stop_engine
}

@test "device connect: a verification_uri_complete whose fragment hides a fake '@approve.example' authority is not mistaken for the real origin" {
  start_mock MOCK_FEATURES=device-approval MOCK_VERIFICATION_URI_COMPLETE="http://evil.example#@approve.example"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "http://approve.example/device"
  lacks "$output" "evil.example"
  has "$output" "code: ABCD-2345"
  stop_engine
}

@test "device connect: with no verification_uri_complete, output is unchanged" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "http://approve.example/device"
  has "$output" "code: ABCD-2345"
  stop_engine
}

# What the client sends to POST /v1/device/code, in each situation, is pinned here: the
# body must be EXACTLY the expected shape (so a field that is dropped fails as much as one
# that is added). The two public keys are the install's own and are checked by their format.
_sent_shape() {   # <machine-name> <team-id>: the last body, values normalized
  device_state | jq -cS --arg m "$1" --arg t "$2" \
    '.last_code_body | .machine_name = (if .machine_name == $m then "$MACHINE" else .machine_name end)
     | .device_recipient = (if (.device_recipient | startswith("age1")) then "$AGE" else "bad" end)
     | .device_sign_key = (if (.device_sign_key | test("^[A-Za-z0-9_-]{43}$")) then "$KEY" else "bad" end)
     | if has("team_ids") then .team_ids = [.team_ids[] | if . == $t then "$TEAM" else . end] else . end'
}
_expect_shape() {   # <machine-name> <team-id> <expected normalized body>
  local sent
  sent="$(_sent_shape "$1" "$2")"
  [ "$sent" = "$(printf '%s' "$3" | jq -cS .)" ]
}

@test "device-code body: connect and pull send exactly the shapes the server contract sends" {
  local team_id
  # connect: its own team id.
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  team_id="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  _expect_shape contract-machine "$team_id" '{"client_id":"agmsg-cli","machine_name":"$MACHINE","device_recipient":"$AGE","device_sign_key":"$KEY","team_ids":["$TEAM"]}'
  # A device belongs to one server, so each of the next two approvals is asked of a new one.
  stop_engine
  ours_mock "$MOCK_PID"; MOCK_PID=""
  # pull with no team id: the name is looked up afterwards, so the approval names no team.
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --machine-name contract-machine pulled-team
  [ "$status" -eq 0 ]
  _expect_shape contract-machine "$PULL_TEAM_ID" '{"client_id":"agmsg-cli","machine_name":"$MACHINE","device_recipient":"$AGE","device_sign_key":"$KEY"}'
  stop_engine pulled-team
  ours_mock "$MOCK_PID"; MOCK_PID=""
  # pull --team-id.
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --machine-name contract-machine cloned2
  [ "$status" -eq 0 ]
  _expect_shape contract-machine "$PULL_TEAM_ID" '{"client_id":"agmsg-cli","machine_name":"$MACHINE","device_recipient":"$AGE","device_sign_key":"$KEY","team_ids":["$TEAM"]}'
  stop_engine cloned2
}

@test "device-code body: with a matched marker on a server that lists env-markers connect and pull send exactly the marker shapes" {
  local team_id
  marker_dir
  start_mock MOCK_FEATURES=device-approval,env-markers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  team_id="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  _expect_shape contract-machine "$team_id" '{"client_id":"agmsg-cli","machine_name":"$MACHINE","device_recipient":"$AGE","device_sign_key":"$KEY","team_ids":["$TEAM"],"env_markers":["hosted"]}'
  stop_engine
  ours_mock "$MOCK_PID"; MOCK_PID=""
  start_mock MOCK_FEATURES=device-approval,env-markers MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --machine-name contract-machine pulled-team
  [ "$status" -eq 0 ]
  _expect_shape contract-machine "$PULL_TEAM_ID" '{"client_id":"agmsg-cli","machine_name":"$MACHINE","device_recipient":"$AGE","device_sign_key":"$KEY","env_markers":["hosted"]}'
  stop_engine pulled-team
}

@test "device connect: --machine-name labels this machine, and a name already taken says how to choose another" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name second-install testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.last_code_body.machine_name')" = "second-install" ]
}

@test "device connect: an explicit --machine-name is sent exactly as given" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name "My laptop (työ) \"2\"" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.last_code_body.machine_name')" = 'My laptop (työ) "2"' ]
}

@test "device connect: a hosted agent's computer is named by its host, not by its generated host name" {
  start_mock MOCK_FEATURES=device-approval
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'grokbot\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local host6; host6="$(hostname -s 2>/dev/null || hostname)"; host6="$(printf '%s' "$host6" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-6)"
  # the readable word, then the first characters of the host name (and, for a side install, its name)
  local got; got="$(device_state | jq -r '.last_code_body.machine_name')"
  [[ "$got" == "Grok Bot computer $host6"* ]]
}

# A marker that matches on this machine: the shipped list names a path no test
# machine has, so the test installs its own list in its own copy of the scripts.
marker_dir() {
  mkdir -p "$BATS_TEST_TMPDIR/hosted/skills"
  printf '# test list\nhosted dir %s\nabsent dir %s\n' \
    "$BATS_TEST_TMPDIR/hosted/skills" "$BATS_TEST_TMPDIR/not-there" > "$SCRIPTS/drivers/env-markers.conf"
}

@test "device connect: sends the ids of the matched markers to a server that lists env-markers" {
  marker_dir
  start_mock MOCK_FEATURES=device-approval,env-markers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -c '.last_code_body.env_markers')" = '["hosted"]' ]
  # Ids only: the path that matched is nowhere in the request.
  [ "$(device_state | jq -c '.last_code_body' | grep -c "$BATS_TEST_TMPDIR" || true)" = "0" ]
}

@test "device connect: sends no env_markers to a server that does not list env-markers" {
  marker_dir
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.last_code_body | has("env_markers")')" = "false" ]
}

@test "device connect: sends env_markers as an empty array when none matches, to a server that lists env-markers" {
  printf 'hosted dir %s\n' "$BATS_TEST_TMPDIR/not-there" > "$SCRIPTS/drivers/env-markers.conf"
  start_mock MOCK_FEATURES=device-approval,env-markers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -c '.last_code_body.env_markers')" = '[]' ]
}

@test "env markers: a list line that does not parse is skipped, a repeat is sent once" {
  mkdir -p "$BATS_TEST_TMPDIR/d"
  {
    printf '# comment\n\n'
    printf 'Bad dir %s\n' "$BATS_TEST_TMPDIR/d"
    printf 'rel dir relative/path\n'
    printf 'two dir %s extra\n' "$BATS_TEST_TMPDIR/d"
    printf 'odd file %s\n' "$BATS_TEST_TMPDIR/d"
    printf 'ok-1 dir %s\n' "$BATS_TEST_TMPDIR/d"
    printf 'ok-1 dir %s\n' "$BATS_TEST_TMPDIR/d"
    printf 'last dir %s' "$BATS_TEST_TMPDIR/d"
  } > "$SCRIPTS/drivers/env-markers.conf"
  run bash -c ". '$SCRIPTS/lib/env-markers.sh'; agmsg_env_markers"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'ok-1\nlast')" ]
}

@test "env markers: the shipped list names muse and its check is the directory /opt/muse/skills" {
  run grep -E '^muse dir /opt/muse/skills$' "$BATS_TEST_DIRNAME/../scripts/drivers/env-markers.conf"
  [ "$status" -eq 0 ]
}

@test "device connect: a --machine-name the server would refuse stops before it is asked" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name " padded " testteam
  [ "$status" -eq 1 ]
  has "$output" "nothing was changed"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name "$(printf 'a%.0s' $(seq 1 129))" testteam
  [ "$status" -eq 1 ]
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ -z "$(recorded_endpoint)" ]
}

@test "device connect: a machine name the server already holds is reported with the way out" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ERROR=machine_exists
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  has "$output" "already connected on that server"
  has "$output" "--machine-name"
  has "$output" "nothing was changed"
  [ -z "$(recorded_endpoint)" ]
  [ -z "$(saved_approvals)" ]
}

@test "device connect: the history is not uploaded unless asked, and a message written while approving is" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  bash "$SCRIPTS/send.sh" testteam alice alice "written before the command" >/dev/null
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam \
    > "$TEST_SKILL_DIR/connect.out" 2>&1 &
  local connect_pid=$!
  local waited=0
  until [ "$(device_state | jq -r '.polls')" -ge 1 ]; do
    sleep 1; waited=$((waited + 1))
    [ "$waited" -lt 30 ]
  done
  bash "$SCRIPTS/send.sh" testteam alice alice "written while approving" >/dev/null
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  wait "$connect_pid"
  stop_engine
  push_once
  push_once
  # Sent, once: not lost and not duplicated.
  [ "$(count_pushed "written while approving")" = 1 ]
  # Left where it was.
  [ "$(count_pushed "written before the command")" = 0 ]
  run bash "$SCRIPTS/history.sh" testteam alice
  has "$output" "written before the command"
}

@test "device connect: --with-history uploads the history as the manual connect does" {
  start_mock MOCK_FEATURES=device-approval
  bash "$SCRIPTS/send.sh" testteam alice alice "written before the command" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --with-history testteam
  [ "$status" -eq 0 ]
  stop_engine
  push_once
  [ "$(count_pushed "written before the command")" = 1 ]
}

@test "device connect: a denied approval changes nothing and the local team still works" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ERROR=access_denied
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  has "$output" "denied"
  has "$output" "nothing was changed"
  [ -z "$(recorded_endpoint)" ]
  [ -z "$(saved_approvals)" ]
  run bash "$SCRIPTS/send.sh" testteam alice alice "still local"
  [ "$status" -eq 0 ]
}

@test "device connect: a failure after approval keeps the address, and the re-run does not ask again" {
  start_mock MOCK_FEATURES=device-approval MOCK_CONNECT_STATUS=500
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  [ -z "$(recorded_endpoint)" ]
  local saved
  saved="$(saved_approvals)"
  [ -s "$saved" ]
  # Readable by this user only.
  case "$(uname)" in
    Darwin) [ "$(stat -f %Lp "$saved")" = 600 ] ;;
    *)      [ "$(stat -c %a "$saved")" = 600 ] ;;
  esac
  # The local team is usable.
  bash "$SCRIPTS/send.sh" testteam alice alice "still local" >/dev/null
  curl -sS "$ENDPOINT/_test/connect-status?value=" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "Connected: team 'testteam'"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ -z "$(saved_approvals)" ]
}

@test "device connect: a message written after a failed first attempt is still sent by the re-run" {
  start_mock MOCK_FEATURES=device-approval MOCK_CONNECT_STATUS=500
  bash "$SCRIPTS/send.sh" testteam alice alice "written before the command" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  bash "$SCRIPTS/send.sh" testteam alice alice "written after the first attempt" >/dev/null
  curl -sS "$ENDPOINT/_test/connect-status?value=" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  push_once
  [ "$(count_pushed "written after the first attempt")" = 1 ]
  [ "$(count_pushed "written before the command")" = 0 ]
}

@test "device connect: an approval made at one server is never offered to another" {
  start_mock MOCK_FEATURES=device-approval MOCK_CONNECT_STATUS=500
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  local first="$ENDPOINT"
  start_second_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT2" testteam
  [ "$status" -eq 0 ]
  # The second server was asked for its own approval, and the team is bound to it.
  [ "$(curl -sS "$ENDPOINT2/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(recorded_endpoint)" = "$ENDPOINT2" ]
  # The first server's saved start position is still there, under its own name.
  [ "$(saved_approvals | wc -l | tr -d ' ')" = 1 ]
}

@test "device connect: a credential the data side refuses is dropped, and the next run asks again" {
  start_mock MOCK_FEATURES=device-approval MOCK_CONNECT_STATUS=500
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  # Approved and saved: the 500 came after the approval took.
  [ -s "$(saved_approvals)" ]
  # The credential is revoked behind our back; the re-run reuses the saved record
  # and is told so.
  curl -sS "$ENDPOINT/_test/connect-status?value=401" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  has "$output" "saved approval was dropped"
  [ -z "$(saved_approvals)" ]
  # And the way back is open: a new approval.
  curl -sS "$ENDPOINT/_test/connect-status?value=" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "device connect: a data-side server error keeps the saved approval (not every failure is terminal)" {
  start_mock MOCK_FEATURES=device-approval MOCK_CONNECT_STATUS=503
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  [ -s "$(saved_approvals)" ]
  lacks "$output" "dropped"
}

@test "device connect: the approved address is on no process command line" {
  start_mock MOCK_FEATURES=device-approval
  # Node is the one program the address is handed to; record every argv it gets.
  local real_node wrapper="$BATS_TEST_TMPDIR/node-argv"
  real_node="$(command -v node)"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %q\nexec %q "$@"\n' \
    "$BATS_TEST_TMPDIR/node-argv.log" "$real_node" > "$wrapper"
  chmod +x "$wrapper"
  : > "$BATS_TEST_TMPDIR/node-argv.log"
  AGMSG_NODE="$wrapper" run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # Non-vacuity: node was run, and with arguments.
  [ -s "$BATS_TEST_TMPDIR/node-argv.log" ]
  lacks "$(cat "$BATS_TEST_TMPDIR/node-argv.log")" "mocksecret"
  stop_engine
}

@test "device pull: the approved address is on no node command line" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  local real_node wrapper="$BATS_TEST_TMPDIR/node-argv"
  real_node="$(command -v node)"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %q\nexec %q "$@"\n' \
    "$BATS_TEST_TMPDIR/node-argv.log" "$real_node" > "$wrapper"
  chmod +x "$wrapper"
  : > "$BATS_TEST_TMPDIR/node-argv.log"
  AGMSG_NODE="$wrapper" run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/node-argv.log" ]
  lacks "$(cat "$BATS_TEST_TMPDIR/node-argv.log")" "mocksecret"
  stop_engine cloned
}

# Every external program the device flow starts, not only node: the approval's
# device code and the approved address are secrets, and an argument is readable
# by every process on the machine. The shell helpers that pick fields out of a
# server's answer used to put the whole answer in an sqlite3 argument.
spy_path() {
  local spy="$BATS_TEST_TMPDIR/spy" tool real
  mkdir -p "$spy"
  for tool in sqlite3 node curl python3 sed grep cat tr cut head tail mktemp rm chmod age age-keygen; do
    real="$(command -v "$tool")" || continue
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %s/argv.log\nexec %s "$@"\n' "$BATS_TEST_TMPDIR" "$real" > "$spy/$tool"
    chmod +x "$spy/$tool"
  done
  printf '%s' "$spy"
}

@test "device connect: neither the device code nor the approved address is in any program's arguments" {
  start_mock MOCK_FEATURES=device-approval
  run env PATH="$(spy_path):$PATH" bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/argv.log" ]
  if grep -q 'mocksecret' "$BATS_TEST_TMPDIR/argv.log"; then return 1; fi
  if grep -q 'mockdevicecode' "$BATS_TEST_TMPDIR/argv.log"; then return 1; fi
  stop_engine
}

@test "device pull: neither the device code nor the approved address is in any program's arguments" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run env PATH="$(spy_path):$PATH" bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/argv.log" ]
  if grep -q 'mocksecret' "$BATS_TEST_TMPDIR/argv.log"; then return 1; fi
  if grep -q 'mockdevicecode' "$BATS_TEST_TMPDIR/argv.log"; then return 1; fi
  stop_engine cloned
}

@test "remote.sh hands no endpoint to another program on its command line" {
  # The shell side of the same rule, which a node wrapper cannot see: a
  # remote-sync.sh call that names the endpoint in its arguments. The endpoint
  # may be an approved address, which is a credential.
  run grep -nE '(--endpoint|--server)[ =]"?\$\{?endpoint' "$SCRIPTS/remote.sh"
  [ "$status" -eq 1 ]
}

@test "device connect: a storage driver that cannot start from now stops before anything is asked" {
  start_mock MOCK_FEATURES=device-approval
  export AGMSG_STORAGE_DRIVER=jsonl
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/jsonl-store"
  bash "$SCRIPTS/join.sh" jteam alice claude-code /tmp/project-j >/dev/null 2>&1 || true
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" jteam
  [ "$status" -eq 1 ]
  has "$output" "cannot start from now"
  has "$output" "--with-history"
  [ "$(device_state | jq -r '.codes')" = 0 ]
}

@test "device connect: a team that is already connected stays as it is" {
  start_mock
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null
  stop_engine
  curl -sS "$ENDPOINT/_test/features?value=device-approval" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  has "$output" "already connected"
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ "$(recorded_endpoint)" = "$ENDPOINT" ]
}

@test "device pull: the machine is approved, takes the team it was asked for, and keeps no credential on screen" {
  # A plain team: the fixture's default declaration is sealed, and a sealed team
  # with no key here is locked, which is a different test.
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  lacks "$output" "mocktok"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ -f "$TEST_SKILL_DIR/teams/cloned/config.json" ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/cloned/config.json")" = "$ENDPOINT" ]
  [ -z "$(saved_approvals)" ]
  stop_engine_of cloned
}

@test "device pull: by name the team is looked up with the device's token, and the approval names no team" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  [ "$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/pulled-team/config.json")" = "$PULL_TEAM_ID" ]
  [ "$(device_state | jq -r '.last_code_body | has("team_ids")')" = false ]
  stop_engine_of pulled-team
}

@test "device connect: connect against an accounts server goes through the device approval whatever --e2ee says" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  lacks "$output" "HTTP 404"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(device_state | jq -r '.polls')" -ge 1 ]
}

@test "device pull: a bootstrap the data side refuses as invalid drops the approval, and the next run approves again" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_DATA_STATUS=401
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 1 ]
  has "$output" "saved approval was dropped"
  [ -z "$(saved_approvals)" ]
  curl -sS "$ENDPOINT/_test/data-status?value=" >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 2 ]
  stop_engine cloned
}

@test "device pull: the engine's progress reaches the terminal while the pull is still running" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  # Stand in for the engine's bootstrap: print a progress line, wait to be told
  # to go on, then fail. A pull that held the engine's output until it ended
  # would show nothing until then.
  local real="$SCRIPTS/remote-sync.sh" go="$BATS_TEST_TMPDIR/go"
  mv "$real" "$real.real"
  cat > "$real" <<STUB
#!/usr/bin/env bash
if [ "\$1" = pull-bootstrap ]; then
  echo "PROGRESS-MARKER-1" >&2
  while [ ! -e "$go" ]; do sleep 0.2; done
  exit 1
fi
exec bash "$real.real" "\$@"
STUB
  chmod +x "$real"
  bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned \
    > "$BATS_TEST_TMPDIR/pull.out" 2>&1 3>&- &
  local pull_pid=$! waited=0
  until grep -q PROGRESS-MARKER-1 "$BATS_TEST_TMPDIR/pull.out" 2>/dev/null; do
    sleep 0.5; waited=$((waited + 1))
    [ "$waited" -lt 40 ]
  done
  # Seen while the stand-in is still waiting: it is streamed, not held.
  [ ! -e "$go" ]
  kill -0 "$pull_pid"
  touch "$go"
  wait "$pull_pid" || true
}

@test "device pull: a name lookup the data side refuses as invalid drops the approval too" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_DATA_STATUS=401
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" cloned
  [ "$status" -eq 1 ]
  has "$output" "saved approval was dropped"
  [ -z "$(saved_approvals)" ]
}

@test "device pull: a refusal that is not JSON still drops the approval (401), and a non-JSON 503 keeps it" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_DATA_STATUS=401 MOCK_DATA_BODY=text
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 1 ]
  has "$output" "saved approval was dropped"
  [ -z "$(saved_approvals)" ]
  # The name lookup reads the answer through a different helper.
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" cloned
  [ "$status" -eq 1 ]
  has "$output" "saved approval was dropped"
  [ -z "$(saved_approvals)" ]
  # Weather is not a refusal, whatever the body.
  curl -sS "$ENDPOINT/_test/data-status?value=503&body=text" >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 1 ]
  lacks "$output" "dropped"
  [ -s "$(saved_approvals)" ]
}

@test "device pull: a team the approved machine is not allowed is asked for by the pull itself, once, then named if still refused" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_DATA_STATUS=404
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 1 ]
  has "$output" "not allowed to use that team yet; asking for it now"
  # the first approval and the grant request: two device codes, not a loop
  [ "$(device_state | jq -r '.codes')" = 2 ]
  has "$output" "grant-add --endpoint '$ENDPOINT' --team-id '$PULL_TEAM_ID' 'cloned'"
  has "$output" "pull failed"
  lacks "$output" "dropped"
  [ -s "$(saved_approvals)" ]
}

@test "device pull: a grant asked for by the pull lets the same pull finish" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_DATA_STATUS=404 MOCK_DATA_STATUS_UNTIL_GRANT=1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  has "$output" "asking for it now"
  has "$output" "Pulled "
  lacks "$output" "pull failed"
  [ -f "$TEST_SKILL_DIR/teams/cloned/config.json" ]
  stop_engine_of cloned
}

@test "device pull: an always-on host terminal makes the pull a fetch team without --sync" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'muse\n' > "$TEST_SKILL_DIR/run/install-terminal"
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  has "$output" "syncs on demand"
  [ "$(head -n1 "$TEST_SKILL_DIR/run/remote-sync.cloned.mode")" = fetch ]
}

@test "device pull: --sync engine overrides an always-on host terminal" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'muse\n' > "$TEST_SKILL_DIR/run/install-terminal"
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync engine cloned
  [ "$status" -eq 0 ]
  lacks "$output" "syncs on demand"
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.cloned.mode" ] || [ "$(head -n1 "$TEST_SKILL_DIR/run/remote-sync.cloned.mode")" != fetch ]
  stop_engine_of cloned
}

@test "device connect: a second team on an already-approved device registers directly when the server's grants are org-wide" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 1 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" second
  [ "$status" -eq 0 ]
  # org-wide grants (agmsg cloud): no second approval, no grant-add -- the owner is not asked twice.
  lacks "$output" "asking for team"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(authz_state | jq -r '.grant_adds // 0')" = 0 ]
  # the registration names its team in the scoping header, as the server requires of a widened device
  [ "$(device_state | jq -r '.connect_team_headers | map(select(.[0] != .[1])) | length')" = 0 ]
  [ "$(device_state | jq -r '.connect_team_headers | length')" = 2 ]
}

@test "device connect: a second team on an already-approved device asks for its grant only when the server refuses the registration, then retries once" {
  start_mock MOCK_FEATURES=device-approval MOCK_PER_TEAM_GRANTS=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # the home team is granted by the approval itself: no asking for it.
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(authz_state | jq -r '.grant_adds // 0')" = 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" second
  [ "$status" -eq 0 ]
  has "$output" "asking for team 'second' to be allowed for this machine"
  [ "$(device_state | jq -r '.codes')" = 2 ]
  [ "$(authz_state | jq -r '.grant_adds')" = 1 ]
  [ "$(device_state | jq -r '.connect_team_headers | map(select(.[0] != .[1])) | length')" = 0 ]
  # the first team's registration, plus the second team's refused attempt and its retry.
  [ "$(device_state | jq -r '.connect_team_headers | length')" = 3 ]
}

@test "device connect: a re-run after a failed registration does not ask for the grant again" {
  start_mock MOCK_FEATURES=device-approval MOCK_PER_TEAM_GRANTS=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  curl -sS "$ENDPOINT/_test/connect-status?value=500" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" second
  [ "$status" -ne 0 ]
  # a forced 500 is not the per-team refusal: no grant-add is asked for it.
  [ "$(authz_state | jq -r '.grant_adds // 0')" = 0 ]
  curl -sS "$ENDPOINT/_test/connect-status?value=" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" second
  [ "$status" -eq 0 ]
  has "$output" "asking for team 'second' to be allowed"
  [ "$(authz_state | jq -r '.grant_adds')" = 1 ]
  # the team is registered and granted now: a re-run takes the already-registered
  # fast path, with no new /v1/connect POST and so nothing left to ask for.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" second
  [ "$status" -eq 0 ]
  lacks "$output" "asking for team"
  [ "$(authz_state | jq -r '.grant_adds')" = 1 ]
}

# Agmsg cloud's api/sync host split: device code/token/approval, grant-add and
# reapprove go to the address given (the api host); data, registration and key
# calls move to the data_plane_url the device/token poll names (the sync host).
# A single-origin server (no data_plane_url) is every other test in this file --
# unchanged, since MOCK_ROLE/MOCK_DATA_PLANE_URL are both empty there.

@test "device connect: through the api/sync split, device code/token/registration land on the right host and the binding records both" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "Connected: team 'testteam'"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(recorded_endpoint)" = "$SYNC_ENDPOINT" ]
  [ "$(recorded_device_endpoint)" = "$API_ENDPOINT" ]
  stop_engine
}

@test "device connect: through the api/sync split, a data_plane_url with exactly one trailing slash still switches to it" {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  start_second_mock MOCK_ROLE=sync MOCK_SHARED_DEVICE_FILE="$shared"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval "MOCK_DATA_PLANE_URL=$SYNC_ENDPOINT/" \
    MOCK_SHARED_DEVICE_FILE="$shared"
  API_ENDPOINT="$ENDPOINT"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "Connected: team 'testteam'"
  [ "$(recorded_endpoint)" = "$SYNC_ENDPOINT" ]
  [ "$(recorded_device_endpoint)" = "$API_ENDPOINT" ]
  stop_engine
}

@test "device pull: through the api/sync split, device code/token land on the api host and the pulled team on the sync host" {
  start_two_origin_mock MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$API_ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/cloned/config.json")" = "$SYNC_ENDPOINT" ]
  [ "$(jq -r '.remote_binding.device_endpoint' "$TEST_SKILL_DIR/teams/cloned/config.json")" = "$API_ENDPOINT" ]
  stop_engine_of cloned
}

@test "device connect: through the api/sync split, a second team on the already-approved device registers on the sync host with no second approval" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" second
  [ "$status" -eq 0 ]
  lacks "$output" "asking for team"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/second/config.json")" = "$SYNC_ENDPOINT" ]
  [ "$(jq -r '.remote_binding.device_endpoint' "$TEST_SKILL_DIR/teams/second/config.json")" = "$API_ENDPOINT" ]
  stop_engine
  stop_engine_of second
}

@test "device connect: through the api/sync split, a per-team-grants #2214 retry asks the api host, not the sync host" {
  start_two_origin_mock MOCK_PER_TEAM_GRANTS=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" second
  [ "$status" -eq 0 ]
  has "$output" "asking for team 'second' to be allowed for this machine"
  [ "$(curl -sS "$API_ENDPOINT/_test/authz-state" | jq -r '.grant_adds')" = 1 ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/second/config.json")" = "$SYNC_ENDPOINT" ]
  stop_engine
  stop_engine_of second
}

@test "device reapprove: through the api/sync split, reapproves against the api host, not the data origin" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # the data host no longer takes this machine's token: the approval it holds cannot be reused.
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=403" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=" >/dev/null
  [ "$status" -eq 0 ]
  has "$output" "approved again on $API_ENDPOINT"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 2 ]
  [ "$(curl -sS "$SYNC_ENDPOINT/_test/device-state" | jq -r '.codes')" = 0 ]
  [ "$(recorded_endpoint)" = "$SYNC_ENDPOINT" ]
  [ "$(recorded_device_endpoint)" = "$API_ENDPOINT" ]
  stop_engine
}

@test "device reapprove: through the api/sync split, a token the data server will not sell names the reason, and the rerun uses the approval with no new code" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # As on the machine this was seen on: no data origin recorded for the approval, so a reuse probe
  # asks the api host for data and reads its 404 as "does not know team".
  jq 'del(.data_plane)' "$TEST_SKILL_DIR/run/device/device.json" > "$TEST_SKILL_DIR/run/device/device.json.new"
  mv "$TEST_SKILL_DIR/run/device/device.json.new" "$TEST_SKILL_DIR/run/device/device.json"
  # The data host takes neither the old token nor a new purchase: the approval succeeds at the api
  # host and the token purchase at the sync host fails every try.
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=403" >/dev/null
  curl -sS "$SYNC_ENDPOINT/_test/token-status?value=503" >/dev/null
  AGMSG_TEST_DP_RETRY_DELAYS="0 0" AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=" >/dev/null
  curl -sS "$SYNC_ENDPOINT/_test/token-status?value=" >/dev/null
  [ "$status" -ne 0 ]
  has "$output" "a token for the data server ($SYNC_ENDPOINT) could not be bought: $SYNC_ENDPOINT gave an answer this machine could not read"
  has "$output" "The approval is kept"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 2 ]
  # Recorded before the purchase, so it is there although the purchase failed.
  [ "$(jq -r --arg a "$API_ENDPOINT" '.data_plane[$a] // empty' "$TEST_SKILL_DIR/run/device/device.json")" = "$SYNC_ENDPOINT" ]
  # The data origin was recorded before the purchase, so the rerun asks the sync host with the
  # approval it holds: no "does not know team" from the api host, and no third code.
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  has "$output" "uses this machine's existing approval on $API_ENDPOINT; no new approval was needed"
  lacks "$output" "does not know team"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 2 ]
  [ "$(recorded_endpoint)" = "$SYNC_ENDPOINT" ]
  [ "$(recorded_device_endpoint)" = "$API_ENDPOINT" ]
  stop_engine
}

@test "device reapprove: through the api/sync split, an approval with no recorded data origin is still reused through the team's own address, and the origin is written down" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  jq 'del(.data_plane)' "$TEST_SKILL_DIR/run/device/device.json" > "$TEST_SKILL_DIR/run/device/device.json.new"
  mv "$TEST_SKILL_DIR/run/device/device.json.new" "$TEST_SKILL_DIR/run/device/device.json"
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  has "$output" "uses this machine's existing approval on $API_ENDPOINT; no new approval was needed"
  lacks "$output" "does not know team"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(jq -r --arg a "$API_ENDPOINT" '.data_plane[$a] // empty' "$TEST_SKILL_DIR/run/device/device.json")" = "$SYNC_ENDPOINT" ]
  stop_engine
}

@test "device connect: through the api/sync split, a passing failure of the first data token is tried again and connect completes" {
  start_two_origin_mock
  # One failed purchase, then the host answers again: the retry inside the bound buys it.
  curl -sS "$SYNC_ENDPOINT/_test/token-fail-next?count=1" >/dev/null
  AGMSG_TEST_DP_RETRY_DELAYS="0 0" run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "Connected: team 'testteam'"
  lacks "$output" "could not be bought"
  [ "$(recorded_endpoint)" = "$SYNC_ENDPOINT" ]
  stop_engine
}

@test "device reapprove: one machine, one approval -- a team the approved device already reaches is moved onto it with no new code" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  has "$output" "uses this machine's existing approval on $API_ENDPOINT; no new approval was needed"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(recorded_endpoint)" = "$SYNC_ENDPOINT" ]
  [ "$(recorded_device_endpoint)" = "$API_ENDPOINT" ]
  stop_engine
}

@test "device reapprove: --machine-name on a live approval runs the approval, so the new name is recorded, not dropped" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam --machine-name renamed
  [ "$status" -eq 0 ]
  lacks "$output" "existing approval"
  has "$output" "approved again on $API_ENDPOINT"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 2 ]
  [ "$(cat "$TEST_SKILL_DIR/run/device-machine-name")" = renamed ]
  stop_engine
}

@test "device reapprove --all: every team still on a 1.9 cloud address moves onto the one approved device, with no new code" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" second
  [ "$status" -eq 0 ]
  stop_engine
  stop_engine_of second
  local t f
  for t in testteam second; do
    f="$TEST_SKILL_DIR/teams/$t/config.json"
    jq --arg e "$SYNC_ENDPOINT/t/agsy_00000000_secretsecret$t" '.remote_binding.endpoint = $e | del(.remote_binding.device_endpoint)' "$f" > "$f.new"
    mv "$f.new" "$f"
  done
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --all
  [ "$status" -eq 0 ]
  has "$output" "== team 'testteam'"
  has "$output" "== team 'second'"
  has "$output" "approved again (2)"
  lacks "$output" "secretsecret"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "$SYNC_ENDPOINT" ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/second/config.json")" = "$SYNC_ENDPOINT" ]
  # nothing is left to move: a second run says so and asks nothing.
  run bash "$SCRIPTS/remote.sh" reapprove --all
  [ "$status" -eq 0 ]
  has "$output" "No team of this install needs approving again."
}

@test "device reapprove: under agmsgd mode with agmsgd running, the resume step adds no 'nothing was started here' line (set-endpoint's restart may say it once)" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  local f="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq --arg e "$SYNC_ENDPOINT/t/agsy_00000000_secretsecrettestteam" '.remote_binding.endpoint = $e | del(.remote_binding.device_endpoint)' "$f" > "$f.new"
  mv "$f.new" "$f"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  AGMSG_TEST_DAEMON_HEALTH=ready run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  has "$output" "uses this machine's existing approval"
  [ "$(grep -c "nothing was started here" <<<"$output" || true)" -eq 0 ]
}

@test "device reapprove: in standalone mode the team's engine is started again after the approval" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null 2>&1 || true
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "engine stopped"
  run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "engine running"
  stop_engine
}

@test "device reapprove: a team the server does not know for this machine's organization is said, then approved as before" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # The token this machine holds now belongs to another organization: the data host answers it 404.
  # The approval that follows gets a new token, which the host answers (the team is still there).
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=404&body=not_found&tokens=current" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=" >/dev/null
  [ "$status" -eq 0 ]
  has "$output" "does not know team 'testteam' for the organization this machine is approved in"
  has "$output" "approved again on $API_ENDPOINT"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 2 ]
  stop_engine
}

@test "device connect: through the api/sync split, an escrowed team's epoch publish goes to the sync host" {
  start_two_origin_mock_with_escrow MOCK_TEAM_CIPHER_PROFILE=age-v1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "wrapped copy of the team key"
  [ "$(curl -sS "$SYNC_ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
  [ "$(curl -sS "$API_ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  stop_engine
}

@test "device pull: through the api/sync split, an escrowed team's key bundle is read from the sync host" {
  start_two_origin_mock_with_escrow MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_PRELOAD_KEY_ID=preload-1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$API_ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  [ "$(curl -sS "$SYNC_ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" -ge 1 ]
  [ "$(curl -sS "$API_ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = 0 ]
  stop_engine_of cloned
}

@test "device connect: through the api/sync split, a CLI-shape run naming the already-adopted sync host directly needs no new approval even though sync's own health never lists device-approval" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  # MOCK_ROLE=sync's own MOCK_FEATURES default is empty (no "device-approval"),
  # matching a real sync host's health. The device is already adopted there
  # from testteam's connect, so this still finds the device path.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$SYNC_ENDPOINT" second
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/second/config.json")" = "$SYNC_ENDPOINT" ]
  stop_engine
  stop_engine_of second
}

@test "device connect: --device-endpoint records the control origin even when this run's own device flow found none" {
  start_two_origin_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  # As agmsg cloud's own CLI would at login: the device is already adopted at
  # sync, this run names sync directly and supplies the control origin itself.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$SYNC_ENDPOINT" --device-endpoint "$API_ENDPOINT" second
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.endpoint' "$TEST_SKILL_DIR/teams/second/config.json")" = "$SYNC_ENDPOINT" ]
  [ "$(jq -r '.remote_binding.device_endpoint' "$TEST_SKILL_DIR/teams/second/config.json")" = "$API_ENDPOINT" ]
  stop_engine
  stop_engine_of second
}

@test "device reapprove: a binding with no recorded device_endpoint says plainly where to approve, even though sync's own health still lists device-approval" {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  # Sync's own health lists device-approval, as agmsg cloud's does today for
  # older clients -- the stated line must not depend on that being honest.
  start_second_mock MOCK_ROLE=sync MOCK_FEATURES=device-approval MOCK_SHARED_DEVICE_FILE="$shared"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval "MOCK_DATA_PLANE_URL=$SYNC_ENDPOINT" \
    MOCK_SHARED_DEVICE_FILE="$shared"
  API_ENDPOINT="$ENDPOINT"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  # A CLI-shape connect with no --device-endpoint: the binding's device_endpoint
  # stays unrecorded, same as a team the cloud CLI itself connected.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$SYNC_ENDPOINT" second
  [ "$status" -eq 0 ]
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=403" >/dev/null
  run bash "$SCRIPTS/remote.sh" reapprove second
  curl -sS "$SYNC_ENDPOINT/_test/data-status?value=" >/dev/null
  [ "$status" -eq 1 ]
  has "$output" "cannot find where to approve"
  stop_engine
  stop_engine_of second
}

@test "device grant-add: a bound team with no recorded device_endpoint says plainly where to ask, even though sync's own health still lists device-approval" {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  start_second_mock MOCK_ROLE=sync MOCK_FEATURES=device-approval MOCK_SHARED_DEVICE_FILE="$shared"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval "MOCK_DATA_PLANE_URL=$SYNC_ENDPOINT" \
    MOCK_SHARED_DEVICE_FILE="$shared"
  API_ENDPOINT="$ENDPOINT"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/join.sh" second alice claude-code /tmp/project-b
  # Connecting 'second' directly at sync (CLI-shape, org-wide grants): no
  # device_endpoint is recorded for it.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$SYNC_ENDPOINT" second
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" grant-add second
  [ "$status" -eq 1 ]
  has "$output" "cannot find where to ask"
  stop_engine
  stop_engine_of second
}

@test "device connect: --device-endpoint approves at the control origin, not the data origin, when the device is not yet adopted there" {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  start_second_mock MOCK_ROLE=sync MOCK_FEATURES=device-approval MOCK_SHARED_DEVICE_FILE="$shared"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval "MOCK_DATA_PLANE_URL=$SYNC_ENDPOINT" \
    MOCK_SHARED_DEVICE_FILE="$shared"
  API_ENDPOINT="$ENDPOINT"
  # Nothing adopted anywhere yet: a fresh install's first connect, in the
  # CLI's own shape (--endpoint at sync, --device-endpoint at api). Approving
  # at sync (sync's health lies and lists device-approval) would 404.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$SYNC_ENDPOINT" --device-endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ "$(curl -sS "$SYNC_ENDPOINT/_test/device-state" | jq -r '.codes')" = 0 ]
  [ "$(recorded_endpoint)" = "$SYNC_ENDPOINT" ]
  [ "$(recorded_device_endpoint)" = "$API_ENDPOINT" ]
  stop_engine
}

# The seed is byte-for-byte what the 50de9a0c engine writes: same file, type, status, code null, ISO instant with
# milliseconds, endpoint_host.
@test "device reapprove: a refusal the engine recorded is gone from status right after, with no engine cycle" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null 2>&1 || true
  printf '%s\n' '{"type":"sync_refusal","status":404,"code":null,"at":"2026-08-14T00:00:00.000Z","endpoint_host":"sync.example.test"}' \
    > "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json"
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "refused: the server answered 404"
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  # the approval this machine holds still reaches the team: reused, no second code.
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json" ]
  run bash "$SCRIPTS/remote.sh" status testteam
  lacks "$output" "refused:"
}

@test "device reapprove: a refusal record that cannot be removed is said with its path, and the approval still stands" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null 2>&1 || true
  # a non-empty directory where the file belongs: rm -f cannot remove it
  mkdir -p "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json/keep"
  curl -sS "$ENDPOINT/_test/data-status?value=403" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  curl -sS "$ENDPOINT/_test/data-status?value=" >/dev/null
  [ "$status" -eq 0 ]
  has "$output" "the new credential is stored, but the old refusal record for team 'testteam' could not be removed"
  has "$output" "remote-sync.testteam.refusal.json"
  has "$output" "move it aside"
  lacks "$output" "rm -rf"
  has "$output" "is approved again"
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "device connect: a refusal recorded for the team is cleared once the machine is approved" {
  start_mock MOCK_FEATURES=device-approval
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '%s\n' '{"type":"sync_refusal","status":404,"code":null,"at":"2026-08-14T00:00:00.000Z","endpoint_host":"sync.example.test"}' \
    > "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json" ]
}

# A machine whose last token answer was a stop (removed, or idle past the expiry) with a dead pidfile.
stale_engine_with_refusal() {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null 2>&1 || true
  printf '999999\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.pid"
  jq --arg a "$ENDPOINT" --arg s "$1" '.last_refusal = {($a): {state: $s, expected: null}}' \
    "$TEST_SKILL_DIR/run/device/device.json" > "$BATS_TEST_TMPDIR/dev.json"
  cp "$BATS_TEST_TMPDIR/dev.json" "$TEST_SKILL_DIR/run/device/device.json"
}

@test "device status: a removed machine's stale engine says the stop line and offers no sync start" {
  start_mock MOCK_FEATURES=device-approval
  stale_engine_with_refusal device_revoked
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "stays stopped for good"
  has "$output" "engine stale"
  lacks "$output" "sync start"
}

@test "device status: an expired machine's stale engine points at reapprove, not sync start" {
  start_mock MOCK_FEATURES=device-approval
  stale_engine_with_refusal device_expired
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "engine stale"
  has "$output" "reapprove testteam"
  lacks "$output" "sync start"
}

@test "device status: a replaced machine's stale engine says the replaced line and points at reapprove, not sync start" {
  start_mock MOCK_FEATURES=device-approval
  stale_engine_with_refusal device_replaced
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "signed in again elsewhere or reinstalled"
  has "$output" "this copy no longer syncs"
  has "$output" "reapprove testteam"
  has "$output" "engine stale"
  lacks "$output" "sync start"
}

@test "device status: a stale engine on a healthy credential still offers sync start" {
  start_mock MOCK_FEATURES=device-approval
  stale_engine_with_refusal ok
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "sync start"
}

@test "device pull: an approval that names exactly one team makes a pull by name need no lookup" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_LOOKUP_BAD=not_found MOCK_DEVICE_TEAM_IDS="$PULL_TEAM_ID"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" cloned
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  lacks "$output" "cannot find teams by name"
  [ -f "$TEST_SKILL_DIR/teams/cloned/config.json" ]
  stop_engine_of cloned
}

@test "device pull: resume stops without dying on an unknown option, and --org on pull settles it" {
  # --org is parsed by every caller that can reach the resume recovery, not only connect: pull
  # must not die with "unknown option" on the very recovery line its own ambiguous stop names.
  start_mock MOCK_FEATURES=device-approval,device-resume MOCK_RESUME_DEVICES=dev-a:org-a,dev-b:org-b \
    MOCK_TEAM_CIPHER_PROFILE=none MOCK_LOOKUP_BAD=not_found MOCK_DEVICE_TEAM_IDS="$PULL_TEAM_ID"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" cloned
  [ "$status" -eq 1 ]
  lacks "$output" "unknown option"
  has "$output" "more than one organization"
  [ "$(device_state | jq -r '.codes')" = 0 ]
  # Resume names no team (unlike a code+poll answer, which can carry the team the owner just
  # granted): the name lookup the server does not offer here still needs --team-id, same as
  # any other pull against a server with no lookup.
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --org org-b --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  [ "$(device_state | jq -r '.codes')" = 0 ]
  stop_engine_of cloned
}

@test "device pull: an approval that names several teams keeps the lookup path" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_LOOKUP_BAD=not_found MOCK_DEVICE_TEAM_IDS="$PULL_TEAM_ID,018f3f7e-3333-7000-8000-000000000003"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" cloned
  [ "$status" -ne 0 ]
  has "$output" "cannot find teams by name"
  [ ! -d "$TEST_SKILL_DIR/teams/cloned" ]
}

@test "device connect: an install with its own name labels this machine with the host name and the install name" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local host install want got
  host="$(hostname -s 2>/dev/null || hostname)"; host="$(printf '%s' "$host" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-40)"
  install="$(basename "$TEST_SKILL_DIR" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-23)"
  want="$host-$install"
  got="$(device_state | jq -r '.last_code_body.machine_name')"
  [ "$got" = "$want" ]
}

@test "device connect: no missing-file message when the install has no recorded terminal" {
  start_mock MOCK_FEATURES=device-approval
  [ ! -e "$TEST_SKILL_DIR/run/install-terminal" ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "No such file"
  lacks "$output" "install-terminal"
}

@test "device connect: an always-on host terminal makes the connect a fetch team without --sync" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'muse\n' > "$TEST_SKILL_DIR/run/install-terminal"
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "syncs on demand"
  [ "$(head -n1 "$TEST_SKILL_DIR/run/remote-sync.testteam.mode")" = fetch ]
}

@test "device pull: a pane terminal keeps the engine default" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'tmux\n' > "$TEST_SKILL_DIR/run/install-terminal"
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  lacks "$output" "syncs on demand"
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.cloned.mode" ] || [ "$(head -n1 "$TEST_SKILL_DIR/run/remote-sync.cloned.mode")" != fetch ]
  stop_engine_of cloned
}

@test "device pull: a data-side server error keeps the saved approval" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_DATA_STATUS=503
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 1 ]
  lacks "$output" "dropped"
  [ -s "$(saved_approvals)" ]
}

@test "device pull: the team id is sent when it is known, and left out when it is not" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -c '.last_code_body.team_ids')" = "[\"$PULL_TEAM_ID\"]" ]
  stop_engine cloned
  # By name there is nothing to send before the approval: the server answers the name afterwards.
  ours_mock "$MOCK_PID"; MOCK_PID=""
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.last_code_body | has("team_ids")')" = false ]
  stop_engine pulled-team
}

@test "device pull: a server without the feature gets the manual pull" {
  start_mock MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 0 ]
  stop_engine_of cloned
}

# A limit the server states is shown as it came: the limit, the count and the step to take.
LIMIT_TEXT='This org is at its terminal limit: 0 of 0 terminals on the free plan. No terminal was added. Open Billing in your agmsg cloud console (localhost:15180) to move to a plan that allows more.'

@test "device connect: a limit refusal on every device route prints the server's message exactly, then the code line" {
  local route shape
  for shape in flat nested; do
    for route in device-code device-token; do
      [ -z "$MOCK_PID" ] || ours_mock "$MOCK_PID"
      MOCK_PID=""
      start_mock MOCK_FEATURES=device-approval MOCK_LIMIT_ROUTE="$route" MOCK_LIMIT_SHAPE="$shape" MOCK_LIMIT_MESSAGE="$LIMIT_TEXT"
      run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
      [ "$status" -ne 0 ]
      has "$output" "agmsg: $LIMIT_TEXT"
      has "$output" "HTTP 403"
      lacks "$output" "mocksecret"
    done
  done
}

@test "device connect: the server's message has a capability path redacted" {
  start_mock MOCK_FEATURES=device-approval MOCK_LIMIT_ROUTE=device-code MOCK_LIMIT_SHAPE=flat \
    MOCK_LIMIT_MESSAGE="over the cap at /t/mocksecret0123/v1/devices today"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "over the cap at /t/<redacted>/v1/devices today"
  lacks "$output" "mocksecret"
}

# -- the install anchor in the device-code body (one builder, device-token.mjs code-body) ------------

last_code_field() { device_state | jq -r ".last_code_body | $1"; }

# The body the CLI path builds for this install at the mock's origin, from the same module.
cli_body() {
  AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" \
    --machine contract-machine --features "device-approval machine-anchor env-markers"
}

@test "install anchor: connect, pull and reapprove send the anchor the CLI builder derives for the same install" {
  start_mock MOCK_FEATURES=device-approval,machine-anchor,env-markers MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  local from_connect from_cli from_pull from_reapprove
  from_connect="$(last_code_field .machine_anchor)"
  printf "%s" "$from_connect" | grep -Eq "^[0-9a-f]{64}$"
  from_cli="$(cli_body | jq -r .machine_anchor)"
  [ "$from_connect" = "$from_cli" ]
  [ "$(last_code_field .platform)" = "$(cli_body | jq -r .platform)" ]
  stop_engine
  run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  from_reapprove="$(last_code_field .machine_anchor)"
  [ "$from_reapprove" = "$from_cli" ]
  stop_engine
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --machine-name contract-machine pulled-team
  [ "$status" -eq 0 ]
  from_pull="$(last_code_field .machine_anchor)"
  [ "$from_pull" = "$from_cli" ]
  stop_engine pulled-team
}

@test "install anchor: no machine-anchor feature -> neither machine_anchor nor platform is sent" {
  start_mock MOCK_FEATURES=device-approval,env-markers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  [ "$(last_code_field 'has("machine_anchor")')" = "false" ]
  [ "$(last_code_field 'has("platform")')" = "false" ]
  stop_engine
}

@test "install anchor: no env-markers feature -> no env_markers, and the anchor is still sent" {
  start_mock MOCK_FEATURES=device-approval,machine-anchor
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  [ "$(last_code_field 'has("env_markers")')" = "false" ]
  [ "$(last_code_field 'has("machine_anchor")')" = "true" ]
  stop_engine
}

@test "install anchor: the raw host id and the seed are nowhere in the request" {
  start_mock MOCK_FEATURES=device-approval,machine-anchor
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  if [ -f "$TEST_SKILL_DIR/run/device/anchor-seed" ]; then
    seed="$(cat "$TEST_SKILL_DIR/run/device/anchor-seed")"
    refute grep -Fq "$seed" <<<"$(device_state)"
  fi
  stop_engine
}

@test "install anchor: a side install and an AGMSG_STORAGE_PATH override are other machines for the same server" {
  start_mock MOCK_FEATURES=device-approval,machine-anchor
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  local base other
  base="$(last_code_field .machine_anchor)"
  stop_engine
  other="$(AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/other-store" AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" \
    "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" --features "machine-anchor" | jq -r .machine_anchor)"
  printf "%s" "$other" | grep -Eq "^[0-9a-f]{64}$"
  [ "$other" != "$base" ]
}

@test "install anchor: an empty feature list on the command line (a server whose health could not be read) gives a body with neither field" {
  start_mock MOCK_FEATURES=device-approval
  run env AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" --features ""
  [ "$status" -eq 0 ]
  [ "$(jq -r 'has("machine_anchor") or has("env_markers") or has("platform")' <<<"$output")" = "false" ]
  [ "$(jq -r '.device_recipient | startswith("age1")' <<<"$output")" = "true" ]
}

# ---- the e2ee flag on the device-code body: sent only for a team connected with --e2ee ------------

@test "e2ee flag: connect --e2ee puts e2ee_team_ids, the same ids as team_ids, in the code request when the server lists e2ee-team-flag" {
  start_mock MOCK_FEATURES=device-approval,e2ee-team-flag
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine --e2ee testteam
  [ "$status" -eq 0 ]
  [ "$(last_code_field '.e2ee_team_ids | length')" = "1" ]
  [ "$(last_code_field '.e2ee_team_ids[0]')" = "$(last_code_field '.team_ids[0]')" ]
  [ "$(last_code_field .e2ee)" = "null" ]
}

@test "e2ee flag: a server that does not list e2ee-team-flag gets no e2ee field (the node test covers --e2ee too)" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  [ "$(last_code_field .e2ee_team_ids)" = "null" ]
}

@test "e2ee flag: a connect without --e2ee sends an empty e2ee_team_ids to a server that lists the feature" {
  start_mock MOCK_FEATURES=device-approval,e2ee-team-flag
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  [ "$(last_code_field '.e2ee_team_ids | length')" = "0" ]
  [ "$(last_code_field .e2ee_team_ids)" != "null" ]
  [ "$(last_code_field .machine_name)" = "contract-machine" ]
}

# ---- agent_name on the device-code body: display only, sent when the server lists agent-name ------

@test "agent name: --agent-name goes into the code request as agent_name when the server lists agent-name" {
  start_mock MOCK_FEATURES=device-approval,agent-name
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine --agent-name muse testteam
  [ "$status" -eq 0 ]
  [ "$(last_code_field .agent_name)" = "muse" ]
  [ "$(last_code_field .machine_name)" = "contract-machine" ]
}

@test "agent name: a server that does not list agent-name gets no agent_name" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine --agent-name muse testteam
  [ "$status" -eq 0 ]
  [ "$(last_code_field .agent_name)" = "null" ]
}

@test "agent name: a name the server would refuse stops before the code request, saying why" {
  start_mock MOCK_FEATURES=device-approval,agent-name
  local bad
  for bad in " muse" "muse " "" "$(printf 'a%.0s' $(seq 65))" "$(printf 'mu\tse')"; do
    run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" "--agent-name=$bad" testteam
    [ "$status" -ne 0 ]
    [[ "$output" == *"--agent-name must be 1 to 64 characters with no control characters and no space at either end"* ]]
    [[ "$output" != *"could not prepare the device keys"* ]]
  done
  [ "$(device_state | jq -r '.codes')" = 0 ]
}

# The server counts UTF-16 units after NFC (JS length). The check runs in the module with the
# same rule, so the shell's locale and its own character counting never decide.
@test "agent name: the length rule is the server's (UTF-16 units after NFC), whatever the shell locale" {
  start_mock MOCK_FEATURES=device-approval
  local body a22 emoji33 nfd33 nfc
  a22="$(printf '\xe3\x81\x82%.0s' $(seq 22))"          # 22 x U+3042: 22 units
  emoji33="$(printf '\xf0\x9f\x98\x80%.0s' $(seq 33))"  # 33 x U+1F600: 66 units
  nfd33="$(printf 'e\xcc\x81%.0s' $(seq 33))"            # 33 x e + U+0301: 33 units after NFC
  nfc="$(printf '\xc3\xa9')"
  body() { LC_ALL=C AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" "--agent=$1" --features "agent-name"; }
  run body "$a22"
  [ "$status" -eq 0 ]
  [ "$(jq -r .agent_name <<<"$output")" = "$a22" ]
  run body "$emoji33"
  [ "$status" -ne 0 ]
  grep -qF -- "--agent-name must be 1 to 64 characters" <<<"$output"
  run body "$nfd33"
  [ "$status" -eq 0 ]
  [ "$(jq -r .agent_name <<<"$output")" = "$(printf "$nfc%.0s" $(seq 33))" ]
  run body ""
  [ "$status" -ne 0 ]
}

@test "agent name: a refused name creates no device keys on a fresh install" {
  start_mock MOCK_FEATURES=device-approval,agent-name
  [ ! -e "$TEST_SKILL_DIR/run/device" ]
  run env AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" "--agent= muse" --features "agent-name"
  [ "$status" -eq 3 ]
  [ ! -e "$TEST_SKILL_DIR/run/device/sign.key" ]
  [ ! -e "$TEST_SKILL_DIR/run/device/age.key" ]
}

@test "agent name: the module NFC-normalises agent_name and leaves it out without the feature" {
  start_mock MOCK_FEATURES=device-approval
  local nfd
  nfd="$(printf 'e\xcc\x81')"
  run env AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" --agent "$nfd" --features "agent-name"
  [ "$status" -eq 0 ]
  [ "$(jq -r .agent_name <<<"$output")" = "$(printf '\xc3\xa9')" ]
  run env AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" --agent muse --features ""
  [ "$status" -eq 0 ]
  [ "$(jq -r 'has("agent_name")' <<<"$output")" = "false" ]
}

@test "agent name: reapprove with --agent-name runs the approval instead of reusing the live device" {
  start_mock MOCK_FEATURES=device-approval,agent-name
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 1 ]
  # Without a name the live device is reused: no second code.
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 1 ]
  # With a name the approval runs, so the name reaches the screen.
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam --agent-name muse
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 2 ]
  [ "$(last_code_field .agent_name)" = "muse" ]
  stop_engine
}

# --all approves only the teams that need it (as with --machine-name); each of those runs the
# per-team reapprove with the name passed on.
@test "agent name: reapprove --all passes --agent-name to each team it approves again" {
  start_mock MOCK_FEATURES=device-approval,agent-name MOCK_DEVICE_ID_PER_APPROVAL=1
  run bash "$SCRIPTS/remote.sh" connect --sync fetch --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  reset_org
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --all --agent-name duet
  [ "$status" -eq 0 ]
  has "$output" "Every team that needed it is approved again (1)."
  [ "$(device_state | jq -r '.codes')" = 2 ]
  [ "$(last_code_field .agent_name)" = "duet" ]
}

# ---- a 429 while connecting: asked again after the server's wait, stated when it stays ----------
#
# MOCK_RATE_LIMIT_PATHS names the routes that answer 429 (the server contract's shape: Retry-After, the
# agmsg JSON body with retry_after_s, the protocol header); MOCK_RATE_LIMIT_FIRST says how many answers
# each gives before it lets the request through (0 = never). retry_after_s is 1, which the client takes
# as the wait, so these run in seconds.

@test "device connect: a 429 on the feature probe is asked again, and the approval still carries its markers" {
  start_mock MOCK_FEATURES=device-approval,env-markers MOCK_RATE_LIMIT_PATHS=/v1/health MOCK_RATE_LIMIT_FIRST=2
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "asking again in 1 seconds"
  has "$output" "Connected: team 'testteam'"
  # Not read as "no features": the body carries the markers field a server that lists them expects.
  [ "$(device_state | jq -r '.last_code_body | has("env_markers")')" = true ]
  stop_engine
}

@test "device connect: a 429 on the feature probe that stays is a stated stop, and nothing was sent or changed" {
  start_mock MOCK_FEATURES=device-approval,env-markers MOCK_RATE_LIMIT_PATHS=/v1/health
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "rate limited by the server, retry after 1 seconds: its feature list could not be read, and nothing was changed"
  lacks "$output" "Connected"
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ "$(jq -r '.remote_binding // "none"' "$TEST_SKILL_DIR/teams/testteam/config.json")" = none ]
}

@test "device connect: a 429 on the code request is asked again instead of ending the approval" {
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/device/code MOCK_RATE_LIMIT_FIRST=2
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "asking again in 1 seconds"
  has "$output" "Connected: team 'testteam'"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  stop_engine
}

@test "device connect: a 429 on the code request that stays says so and changes nothing" {
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/device/code
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "rate limited by the server, retry after 1 seconds: no approval was opened, and nothing was changed"
  lacks "$output" "Connected"
  [ "$(device_state | jq -r '.codes')" = 0 ]
}

@test "device connect: a 429 while waiting for the approval does not abort the wait" {
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/device/token MOCK_RATE_LIMIT_FIRST=2
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "still waiting for the approval"
  lacks "$output" "refused the approval"
  has "$output" "Connected: team 'testteam'"
  stop_engine
}

@test "device connect: an edge's bare 429 (no JSON, no protocol header) while waiting is the same wait" {
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/device/token MOCK_RATE_LIMIT_FIRST=1 MOCK_RATE_LIMIT_BARE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "still waiting for the approval"
  has "$output" "Connected: team 'testteam'"
  stop_engine
}

@test "token exchange: a 429 reaches the shell callers as 429, not as 000 (unreachable)" {
  # A stand-in for the token module that answers the way it does when the server rate limits the
  # exchange. The helper must report what happened: a wait is not an unreachable server.
  mkdir -p "$TEST_SKILL_DIR/run/device"
  : > "$TEST_SKILL_DIR/run/device/device.json"
  cat > "$BATS_TEST_TMPDIR/fake-token-module.mjs" <<'JS'
process.stdout.write('{"status":"rate_limited","message":"the server asked us to slow down","retry_after_s":3}\n');
process.exit(1);
JS
  run env AGMSG_DEVICE_TOKEN_MODULE="$BATS_TEST_TMPDIR/fake-token-module.mjs" bash -c '
    . "'"$SCRIPTS"'/remote.sh" 2>/dev/null
    for helper in _remote_http_get_json; do
      code="$($helper "http://127.0.0.1:9/v1/teams/x" "team-abc" "'"$BATS_TEST_TMPDIR"'/body" 2>"'"$BATS_TEST_TMPDIR"'/err")"
      printf "%s=%s\n" "$helper" "$code"
    done
    printf "post=%s\n" "$(printf "{}" > "'"$BATS_TEST_TMPDIR"'/req"; _remote_http_json_call POST "http://127.0.0.1:9/v1/keys/epochs" "'"$BATS_TEST_TMPDIR"'/req" "'"$BATS_TEST_TMPDIR"'/body2" 2>>"'"$BATS_TEST_TMPDIR"'/err")"
  '
  [ "$status" -eq 0 ]
  has "$output" "_remote_http_get_json=429"
  has "$output" "post=429"
  grep -q "asked this machine to slow down" "$BATS_TEST_TMPDIR/err"
  # The control: another stop (a revoked device) is still reported as before.
  cat > "$BATS_TEST_TMPDIR/fake-token-module.mjs" <<'JS'
process.stdout.write('{"status":"device_revoked"}\n');
process.exit(1);
JS
  run env AGMSG_DEVICE_TOKEN_MODULE="$BATS_TEST_TMPDIR/fake-token-module.mjs" bash -c '
    . "'"$SCRIPTS"'/remote.sh" 2>/dev/null
    _remote_http_get_json "http://127.0.0.1:9/v1/teams/x" "team-abc" "'"$BATS_TEST_TMPDIR"'/body" 2>/dev/null
  '
  [ "$output" = "000" ]
}

# A `sleep` that records what it was asked for and returns at once, first on PATH: the waits the client
# requests are asserted, not only that the run ends well.
sleep_recorder() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s/sleeps"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/sleep"
  chmod +x "$BATS_TEST_TMPDIR/bin/sleep"
  : > "$BATS_TEST_TMPDIR/sleeps"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}
# The whole-second waits asked for (the engine's own sub-second polling is not a rate-limit wait).
waits() { grep -E '^[1-9][0-9]*$' "$BATS_TEST_TMPDIR/sleeps" || true; }

@test "device connect: the cloud's header-only slow_down on the code request waits the header's seconds, not the default" {
  sleep_recorder
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/device/code MOCK_RATE_LIMIT_FIRST=2 \
    MOCK_RATE_LIMIT_HEADER_ONLY=1 MOCK_RATE_LIMIT_RETRY_AFTER=7
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(waits | paste -sd, -)" = "7,7" ]
  stop_engine
}

@test "device connect: a wait longer than the command's own bound is a stated stop naming the wait, and nothing is half done" {
  sleep_recorder
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/device/code MOCK_RATE_LIMIT_HEADER_ONLY=1 MOCK_RATE_LIMIT_RETRY_AFTER=3600
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "rate limited by the server, retry after 3600 seconds"
  [ -z "$(waits)" ]
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ "$(jq -r '.remote_binding // "none"' "$TEST_SKILL_DIR/teams/testteam/config.json")" = none ]
}

@test "device connect: an edge's 429 with only a Retry-After header and a text body waits that long on the probe" {
  sleep_recorder
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/health MOCK_RATE_LIMIT_FIRST=1 \
    MOCK_RATE_LIMIT_BARE=1 MOCK_RATE_LIMIT_RETRY_AFTER=4
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(waits | paste -sd, -)" = 4 ]
  stop_engine
}

@test "device connect: an edge's 429 with no wait named at all gets the default 5 s then 10 s" {
  sleep_recorder
  start_mock MOCK_FEATURES=device-approval MOCK_RATE_LIMIT_PATHS=/v1/device/code MOCK_RATE_LIMIT_FIRST=2 \
    MOCK_RATE_LIMIT_BARE=1 MOCK_RATE_LIMIT_NO_WAIT=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(waits | paste -sd, -)" = "5,10" ]
  stop_engine
}

# Key proof on the code request (rc.11), re-signed on every attempt (rc.12): a 429 or a
# key_proof_reused is retried with a freshly-signed issued_at/key_proof, never the same body twice.

@test "device connect: a 429 on the code request signs a fresh key proof before asking again, strictly later even in the same second" {
  # No real sleep: both posts land in the same wall-clock second almost every run, which is
  # exactly the case that proves the re-sign is real -- a re-sign that only reused the clock's
  # own second would resend the first attempt's exact issued_at (and so its exact signature).
  sleep_recorder
  start_mock MOCK_FEATURES=device-approval,device-key-proof MOCK_RATE_LIMIT_PATHS=/v1/device/code MOCK_RATE_LIMIT_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "Connected: team 'testteam'"
  local bodies issued1 issued2 proof1 proof2
  bodies="$(device_state | jq -c '.all_code_post_bodies')"
  [ "$(printf '%s' "$bodies" | jq 'length')" = 2 ]
  issued1="$(printf '%s' "$bodies" | jq -r '.[0].issued_at')"
  issued2="$(printf '%s' "$bodies" | jq -r '.[1].issued_at')"
  proof1="$(printf '%s' "$bodies" | jq -r '.[0].key_proof')"
  proof2="$(printf '%s' "$bodies" | jq -r '.[1].key_proof')"
  [ -n "$issued1" ] && [ -n "$issued2" ]
  [ "$issued2" -gt "$issued1" ]
  [ "$proof1" != "$proof2" ]
  stop_engine
}

@test "device connect: a rebuild that fails after a 429 ends the attempt rather than resending the old body" {
  # A stand-in device-token module: the first code-body call succeeds (the body the retry loop
  # posts and gets a 429 on); every call after that -- the rebuild -- fails. The old body must
  # never be posted again after that failure: one post only, a stated reason, no fallback.
  : > "$BATS_TEST_TMPDIR/code-body-calls"
  cat > "$BATS_TEST_TMPDIR/fake-token-module.mjs" <<'JS'
import { appendFileSync, readFileSync } from "node:fs";
const COUNT_FILE = process.env.FAKE_CODE_BODY_COUNT_FILE;
const [cmd] = process.argv.slice(2);
if (cmd === "code-body") {
  appendFileSync(COUNT_FILE, "x");
  const calls = readFileSync(COUNT_FILE, "utf8").length;
  if (calls === 1) {
    process.stdout.write(JSON.stringify({
      client_id: "agmsg-cli", machine_name: "m1",
      device_recipient: "age1zy30adpcfphkr340fgf9y3yfzuaktmfec50vvekyhngz5mdv4prsnd084a",
      device_sign_key: "0tC8tbizxrWyr55NP6JdGmPPyMgsN11RKdzdIZWRiaE",
      issued_at: 1700000000, key_proof: "fakeproof",
    }) + "\n");
    process.exit(0);
  }
  process.stderr.write("agmsg: fake rebuild failure\n");
  process.exit(1);
}
process.stderr.write(`unexpected command ${cmd}\n`);
process.exit(2);
JS
  start_mock MOCK_FEATURES=device-approval,device-key-proof MOCK_RATE_LIMIT_PATHS=/v1/device/code
  run env AGMSG_DEVICE_TOKEN_MODULE="$BATS_TEST_TMPDIR/fake-token-module.mjs" \
    FAKE_CODE_BODY_COUNT_FILE="$BATS_TEST_TMPDIR/code-body-calls" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "could not sign a fresh request; nothing more was sent"
  lacks "$output" "Connected"
  # Rate limited before being routed to the handler that counts codes (the general limiter
  # answers first): the real assertion is that code-body was called exactly twice (the first
  # body, then the failed rebuild) and nothing was posted after the rebuild failed.
  [ "$(wc -c < "$BATS_TEST_TMPDIR/code-body-calls" | tr -d ' ')" = 2 ]
  [ "$(device_state | jq -r '.codes')" = 0 ]
}

@test "device connect: the mock's key-proof reuse check is real -- the same signed body posted twice is refused the second time" {
  # Not a test of the client: proves the fixture's own detection (ACCEPTED_KEY_PROOFS) would
  # catch an actual resend, so the client-side tests above are not passing against a mock that
  # waves every second post through.
  start_mock MOCK_FEATURES=device-approval,device-key-proof
  local body
  body="$(AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" --machine m1 --features device-key-proof)"
  local first second
  first="$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d "$body" "$ENDPOINT/v1/device/code")"
  second="$(curl -sS -X POST -H 'Content-Type: application/json' -d "$body" "$ENDPOINT/v1/device/code")"
  [ "$first" = 200 ]
  [ "$(printf '%s' "$second" | jq -r '.error')" = key_proof_reused ]
}

@test "device connect: a key_proof_reused answer is re-signed once and the second try succeeds" {
  start_mock MOCK_FEATURES=device-approval,device-key-proof MOCK_KEY_PROOF_REUSED_COUNT=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "Connected: team 'testteam'"
  [ "$(device_state | jq -r '.codes')" = 2 ]
  stop_engine
}

@test "device connect: a key_proof_reused answer twice is a stated error, with no third post" {
  start_mock MOCK_FEATURES=device-approval,device-key-proof MOCK_KEY_PROOF_REUSED_COUNT=2
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "the server saw this request twice; run the command again"
  lacks "$output" "Connected"
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "Retry-After header: delta-seconds, an HTTP date, the last response's value, and a ceiling" {
  run bash -c '
    . "'"$SCRIPTS"'/remote.sh" 2>/dev/null
    h="'"$BATS_TEST_TMPDIR"'/h"
    printf "HTTP/1.1 429 Too Many\r\nretry-after: 12\r\n\r\n" > "$h"; printf "a=%s\n" "$(_remote_retry_after_header "$h")"
    printf "HTTP/1.1 301 Moved\r\nRetry-After: 99\r\n\r\nHTTP/1.1 429 X\r\n\r\n" > "$h"; printf "b=%s\n" "$(_remote_retry_after_header "$h")"
    printf "HTTP/1.1 429 X\r\nRetry-After: 999999\r\n\r\n" > "$h"; printf "c=%s\n" "$(_remote_retry_after_header "$h")"
    printf "HTTP/1.1 429 X\r\nRetry-After: soon\r\n\r\n" > "$h"; printf "d=%s\n" "$(_remote_retry_after_header "$h")"
    d="$(LC_ALL=C date -u -d "+90 seconds" "+%a, %d %b %Y %H:%M:%S GMT" 2>/dev/null || LC_ALL=C date -u -v+90S "+%a, %d %b %Y %H:%M:%S GMT")"
    printf "HTTP/1.1 429 X\r\nRetry-After: %s\r\n\r\n" "$d" > "$h"; printf "e=%s\n" "$(_remote_retry_after_header "$h")"
  '
  [ "$status" -eq 0 ]
  has "$output" "a=12"
  has "$output" "b="$'\n'
  lacks "$output" "b=99"
  has "$output" "c=3600"
  has "$output" "d="$'\n'
  e="$(printf '%s\n' "$output" | sed -n 's/^e=//p')"
  [ "$e" -ge 85 ] && [ "$e" -le 91 ]
}

# A device approval another run left waiting is finished by the next run: the request (its device code
# is a polling secret) is kept in a private record, and a rerun polls that same grant first.
_grant_records() { ls "$TEST_SKILL_DIR"/run/remote-credentials/device-grant.* 2>/dev/null || true; }

_start_waiting_connect() {   # leaves CONNECT_PID, waiting at its first poll
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam > "$BATS_TEST_TMPDIR/first.out" 2>&1 &
  CONNECT_PID=$!
  local waited=0
  until [ "$(device_state | jq -r '.polls')" -ge 1 ]; do
    sleep 1; waited=$((waited + 1))
    [ "$waited" -lt 30 ]
  done
}

_stop_connect() {   # the run is cut off while it waits
  kill "$CONNECT_PID" 2>/dev/null || true
  wait "$CONNECT_PID" 2>/dev/null || true
}

@test "device connect: a rerun after a stopped wait polls the same request, and the approval given in between is used" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  local rec; rec="$(_grant_records)"
  [ -n "$rec" ]
  [ "$(printf '%s\n' "$rec" | wc -l | tr -d ' ')" = 1 ]
  # private, and the polling secret was never printed
  [ "$(ls -l "$rec" | cut -c1-10)" = "-rw-------" ]
  lacks "$(cat "$BATS_TEST_TMPDIR/first.out")" "mockdevicecode"
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "the request an earlier run opened"
  lacks "$output" "mockdevicecode"
  # one request in all, polled twice with the same code
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(device_state | jq -r '.last_polled_code')" = "mockdevicecode-1" ]
  [ -z "$(_grant_records)" ]
  [ -n "$(recorded_endpoint)" ]
}

@test "device connect: a request that expired, or was refused, is said and replaced by a new one, once" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  curl -sS "$ENDPOINT/_test/device-expire" >/dev/null
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "an earlier run opened expired; asking for a new one"
  # the expired link is never printed: one link in the output, the new one, after the expiry line
  [ "$(grep -c '^To ' <<<"$output")" = 1 ]
  lacks "$output" "(This is the request an earlier run opened"
  [ "$(grep -n 'expired; asking for a new one' <<<"$output" | cut -d: -f1)" -lt "$(grep -n '^To ' <<<"$output" | cut -d: -f1)" ]
  [ "$(device_state | jq -r '.codes')" = 2 ]
  [ "$(device_state | jq -r '.last_polled_code')" = "mockdevicecode-2" ]
  [ -z "$(_grant_records)" ]
}

@test "device connect: a saved request is polled even when the local clock says its window is over, and acted on by the server's answer" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  local rec; rec="$(_grant_records)"
  # the record's expiry (its second line) is long past, but less than a day
  { sed -n 1p "$rec"; echo "$(( $(date +%s) - 3600 ))"; sed -n '3,$p' "$rec"; } > "$rec.new"
  mv "$rec.new" "$rec"
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(device_state | jq -r '.last_polled_code')" = "mockdevicecode-1" ]
  [ -z "$(_grant_records)" ]
  # a record more than a day past its end is dropped without asking
  command rm -f "$TEST_SKILL_DIR"/run/remote-credentials/device-grant.*
}

@test "device connect: a record a day past its end is not used" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  local rec; rec="$(_grant_records)"
  { sed -n 1p "$rec"; echo 1; sed -n '3,$p' "$rec"; } > "$rec.new"
  mv "$rec.new" "$rec"
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "no longer usable; asking for a new one"
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "device connect: the saved code is removed when the approval is denied, expired, or done" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ERROR=expired_token
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  [ -z "$(_grant_records)" ]
}

@test "device connect: the record names what a check needs to finish a waiting approval" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  local rec; rec="$(_grant_records)"
  has "$(sed -n 9p "$rec")" "remote.sh"
  has "$(sed -n 9p "$rec")" "connect"
  has "$(sed -n 9p "$rec")" "--endpoint"
}

@test "device connect: a denied wait leaves no record to resume" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ERROR=access_denied
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  [ -z "$(_grant_records)" ]
}

@test "device connect on a Dot: a request left waiting is in the backup, and after a reset the restored install finishes it with no new code" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  local lib="$BATS_TEST_TMPDIR/library" tmp="$BATS_TEST_TMPDIR/tmp" line path id loc
  mkdir -p "$lib" "$tmp"
  export TMPDIR="$tmp"
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'dots\n' > "$TEST_SKILL_DIR/run/install-terminal"
  echo 1.10.0-rc.9 > "$TEST_SKILL_DIR/VERSION"
  wake() { env SKILL_DIR="$TEST_SKILL_DIR" bash "$TEST_SKILL_DIR/scripts/dots-wake.sh" "$@"; }
  up() { path="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$1")"; id="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$1")"; cp "$path" "$lib/"; }
  # the first start, through the first backup and the active locator
  line="$(wake)"
  loc="$(sed -n 's/.*agmsg locator: \([0-9a-f]\{16\}\).*/\1/p' <<<"$line")"
  line="$(wake --locator-saved)"; up "$line"
  wake --uploaded "$id" >/dev/null
  wake --locator-saved >/dev/null
  # an approval is asked for and the run is stopped while it waits (the second install below has another
  # directory name, so another default machine label: the request is still the same one)
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam > "$BATS_TEST_TMPDIR/first.out" 2>&1 &
  CONNECT_PID=$!
  local waited=0
  until [ "$(device_state | jq -r '.polls')" -ge 1 ]; do
    sleep 1; waited=$((waited + 1))
    [ "$waited" -lt 30 ]
  done
  _stop_connect
  [ -n "$(_grant_records)" ]
  # the next check backs up what changed, the request included
  line="$(wake --after-change)"
  has "$line" "backup: upload"
  up "$line"
  wake --uploaded "$id" >/dev/null
  # the owner approves, and the computer is reset: a fresh install restores the bundle
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  local second="$BATS_TEST_TMPDIR/second"
  mkdir -p "$second/scripts" "$second/db" "$second/teams" "$second/run"
  cp -R "$SCRIPTS/." "$second/scripts/"
  printf 'dots\n' > "$second/run/install-terminal"
  echo 1.10.0-rc.9 > "$second/VERSION"
  run env SKILL_DIR="$second" bash "$second/scripts/dots-wake.sh" --locator "$loc" --state ready --restore "$lib"/*"-g"[0-9]*"-"*.tgz --newest-confirmed
  [ -n "$(ls "$second"/run/remote-credentials/device-grant.* 2>/dev/null)" ]
  run env SKILL_DIR="$second" bash "$second/scripts/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "the request an earlier run opened"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(device_state | jq -r '.last_polled_code')" = "mockdevicecode-1" ]
}

@test "device connect: the open request is saved before the link is printed, so a backup taken as the link appears holds it" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam > "$BATS_TEST_TMPDIR/first.out" 2>&1 &
  CONNECT_PID=$!
  local waited=0
  until grep -q 'code: ' "$BATS_TEST_TMPDIR/first.out" 2>/dev/null; do
    sleep 0.2; waited=$((waited + 1))
    [ "$waited" -lt 150 ]
  done
  [ -n "$(_grant_records)" ]
  _stop_connect
}

_resumed_poll_fails_then_approved() {   # <status>
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  curl -sS "$ENDPOINT/_test/device-poll-fail?status=$1&count=2" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "asking for a new one"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(device_state | jq -r '.last_polled_code')" = "mockdevicecode-1" ]
  [ "$(device_state | jq -r '.polls')" -ge 4 ]
  [ -z "$(_grant_records)" ]
}

@test "device connect: a resumed poll answered with 503 keeps the saved request and waits; the approval is then used, one code in all" {
  _resumed_poll_fails_then_approved 503
}

@test "device connect: a resumed poll answered with 429 keeps the saved request and waits; the approval is then used, one code in all" {
  _resumed_poll_fails_then_approved 429
}

@test "device connect: keys-only g1 -> owner approves -> reset -> restore with no injected hint or record -> no second code" {
  # The real g1 case: a restored, keys-only install has no saved grant, no device id, and no
  # binding at all for this server -- nothing injected here beyond the sign and age keys
  # (made by the mock's own connect flow below) and the server's own approval. No other team,
  # no --org, no fabricated remote_binding: resume alone has to find the one true match.
  start_mock MOCK_FEATURES=device-approval,device-resume MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  local rec; rec="$(_grant_records)"
  [ -n "$rec" ]
  # Nothing restored this saved request's own successful adopt (none ever happened before the
  # reset), but the server's grant was approved, and this install still holds the same sign and
  # age keys g1 backed up -- so the device code g1 polls for is now un-collectible (the owner's
  # click only ever grants ONE live device per request), exactly as a reset-and-restore install
  # that never saw the adopt complete would find it.
  curl -sS "$ENDPOINT/_test/device-approve-elsewhere" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "asking for a new one"
  # one request in all: the recovery used the already-issued device code's proof, not a new code
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ -z "$(_grant_records)" ]
  [ -n "$(recorded_endpoint)" ]
  run bash "$SCRIPTS/remote.sh" status testteam
  lacks "$output" "reapprove"
}

@test "device connect: a truly fresh install (no grant, no device id, no binding) resumes on its very first call, asking the server for no code at all" {
  # This install has never requested a code here before -- device-resume runs before the
  # first /v1/device/code, not only after a saved request can no longer be collected.
  start_mock MOCK_FEATURES=device-approval,device-resume MOCK_RESUME_DEVICES=dev-only:org-a
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "asking for a new one"
  has "$output" "already approved in organization 'org-a'; using it"
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ -n "$(recorded_endpoint)" ]
}

@test "device connect: resume stops before any code is asked for, when this key is already approved in more than one organization" {
  # device-resume runs before the first /v1/device/code at all, so a key already live in
  # more than one organization never reaches a code request in the first place.
  start_mock MOCK_FEATURES=device-approval,device-resume MOCK_RESUME_DEVICES=dev-a:org-a,dev-b:org-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  lacks "$output" "asking for a new one"
  has "$output" "more than one organization"
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ ! -d "$TEST_SKILL_DIR/teams/testteam/config.json" ]
}

@test "device connect: --org settles an ambiguous resume, naming the right organization, before any code is asked for" {
  start_mock MOCK_FEATURES=device-approval,device-resume MOCK_RESUME_DEVICES=dev-a:org-a,dev-b:org-b
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --org org-b testteam
  [ "$status" -eq 0 ]
  lacks "$output" "asking for a new one"
  has "$output" "already approved in organization 'org-b'; using it"
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ -n "$(recorded_endpoint)" ]
}


# An organization reset, as the server does it: the device is revoked at once (a token still cached
# here stops working) and the reset's teams are gone. The teams below sync by fetch, so no engine
# runs in the background and records the refusal before the command under test asks.
# One origin (MOCK_DEVICE_ID_PER_APPROVAL, so a new approval is a new device row, as on the real
# server) or the api/sync split: every mock the test started is told.
reset_org() {
  local o
  for o in "$ENDPOINT" ${ENDPOINT2:+"$ENDPOINT2"}; do
    curl -sS "$o/_test/revoke-device" >/dev/null
  done
}

start_one_origin_device_mock() {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ID_PER_APPROVAL=1
  API_ENDPOINT="$ENDPOINT"
}

@test "device reapprove --all: a machine removed while its token is still cached is found by asking the server" {
  start_one_origin_device_mock
  run bash "$SCRIPTS/remote.sh" connect --sync fetch --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  reset_org
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --all
  [ "$status" -eq 0 ]
  has "$output" "== team 'testteam'"
  has "$output" "Every team that needed it is approved again (1)."
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 2 ]
  # and a machine that is fine is left alone: nothing is asked
  run bash "$SCRIPTS/remote.sh" reapprove --all
  [ "$status" -eq 0 ]
  has "$output" "No team of this install needs approving again."
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 2 ]
}

@test "device reapprove: a team the server no longer has is said plainly after the approval, not 'approved again'" {
  start_one_origin_device_mock
  run bash "$SCRIPTS/remote.sh" connect --sync fetch --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local before
  before="$(jq -c '.remote_binding' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  reset_org
  curl -sS "$ENDPOINT/_test/data-status?value=404&body=not_found" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 1 ]
  has "$output" "approved again on $API_ENDPOINT, but team 'testteam' no longer exists on the server (it may have been removed by an organization reset)"
  has "$output" "Connect a new team"
  lacks "$output" "Its messages, read state and keys are unchanged"
  [ "$(jq -c '.remote_binding' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "$before" ]
}

@test "device reapprove --all: a refusal recorded earlier does not start an approval when the server cannot be asked now" {
  start_one_origin_device_mock
  run bash "$SCRIPTS/remote.sh" connect --sync fetch --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # an old refusal on record, a token still cached, and the server answering 503 now
  local meta="$TEST_SKILL_DIR/run/device/device.json"
  jq --arg o "$API_ENDPOINT" '.last_refusal = {($o): {state: "device_revoked", expected: null}}' "$meta" > "$meta.new"
  mv "$meta.new" "$meta"
  curl -sS "$ENDPOINT/_test/data-status?value=503" >/dev/null
  run bash "$SCRIPTS/remote.sh" reapprove --all
  [ "$status" -eq 1 ]
  has "$output" "could not check whether team 'testteam' needs approving again"
  lacks "$output" "code:"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
}

@test "device reapprove --all: a refusal recorded earlier does not start an approval when the token exchange itself fails now" {
  start_one_origin_device_mock
  run bash "$SCRIPTS/remote.sh" connect --sync fetch --endpoint "$API_ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # an old refusal on record, no cached token, and the token exchange answering 503 now
  local meta="$TEST_SKILL_DIR/run/device/device.json"
  jq --arg o "$API_ENDPOINT" '.last_refusal = {($o): {state: "device_revoked", expected: null}}' "$meta" > "$meta.new"
  mv "$meta.new" "$meta"
  rm -f "$TEST_SKILL_DIR"/run/device/token.*.json
  curl -sS "$ENDPOINT/_test/token-status?value=503" >/dev/null
  run bash "$SCRIPTS/remote.sh" reapprove --all
  [ "$status" -eq 1 ]
  has "$output" "could not check whether team 'testteam' needs approving again"
  lacks "$output" "code:"
  [ "$(curl -sS "$API_ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
}

# --- reapprove --link-only: open the request, show the one link, keep it, return ---------------

_revoked_and_waiting() {   # a connected team whose approval was removed; every poll now says pending
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ID_PER_APPROVAL=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  curl -sS "$ENDPOINT/_test/revoke-device" >/dev/null
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
}

@test "device reapprove --link-only: shows the link, exits 0, keeps the request; the plain command then finishes that same grant" {
  _revoked_and_waiting
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  has "$output" "The approval link is above. When it is approved, run: remote.sh reapprove 'testteam'"
  has "$output" "approve.example/device"
  has "$output" "code: "
  lacks "$output" "Waiting for approval"
  lacks "$output" "mockdevicecode"
  [ "$(device_state | jq -r '.codes')" = 2 ]
  [ -n "$(_grant_records)" ]
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  has "$output" "approved again on"
  # the same request was polled and finished: no third code
  [ "$(device_state | jq -r '.codes')" = 2 ]
  [ -z "$(_grant_records)" ]
}

@test "device reapprove --link-only: run again before the approval, it shows the same link and opens no new request" {
  _revoked_and_waiting
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  has "$output" "The approval link is above."
  has "$output" "approve.example/device"
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "device reapprove --link-only: a request that was already approved is finished by the option itself" {
  _revoked_and_waiting
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  has "$output" "approved again on"
  lacks "$output" "The approval link is above."
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "device reapprove --link-only: no other command stops at a link (connect waits for the approval as before)" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1 MOCK_DEVICE_INTERVAL=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "The approval link is above."
  stop_engine
}

@test "device reapprove --link-only: not with --all" {
  run bash "$SCRIPTS/remote.sh" reapprove --all --link-only
  [ "$status" -ne 0 ]
  has "$output" "--link-only works on one team"
}

@test "device reapprove --link-only: a value of the variable in the caller's environment does not stop connect at a link" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1 MOCK_DEVICE_INTERVAL=1
  REMOTE_DEVICE_LINK_ONLY=1 run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "The approval link is above."
  stop_engine
}

# --- keys in a key file (AGMSG_KEY_FILE): written before the approval, resumed after a reset ----

_keyfile_path() { printf '%s' "$BATS_TEST_TMPDIR/keys/agmsg-keys.json"; }

@test "key file: connect makes the file before it asks for an approval and never keeps loose device keys" {
  export AGMSG_KEY_FILE="$(_keyfile_path)"
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ -f "$AGMSG_KEY_FILE" ]
  [ "$(jq -r '.format' "$AGMSG_KEY_FILE")" = "agmsg-key-file-v1" ]
  [ ! -e "$TEST_SKILL_DIR/run/device/sign.key" ]
  [ ! -e "$TEST_SKILL_DIR/run/device/age.key" ]
  lacks "$output" "$(jq -r '.device.age_secret' "$AGMSG_KEY_FILE")"
  stop_engine
}

@test "key file: a reset during the approval wait finds the same key; approved meanwhile gets in with no second request" {
  export AGMSG_KEY_FILE="$(_keyfile_path)"
  start_mock MOCK_FEATURES=device-approval,device-resume MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  ( bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null 2>&1 ) &
  waiter=$!
  for _ in $(seq 1 50); do [ "$(device_state | jq -r '.codes')" = 1 ] && break; sleep 0.2; done
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ -f "$AGMSG_KEY_FILE" ]
  kill "$waiter" 2>/dev/null || true
  pkill -f "remote.sh connect --endpoint $ENDPOINT" 2>/dev/null || true
  before="$(cat "$AGMSG_KEY_FILE")"
  # the reset: everything but the key file is gone
  find "$TEST_SKILL_DIR/run/device" "$TEST_SKILL_DIR/run/remote-credentials" -type f -delete 2>/dev/null || true
  curl -sS "$ENDPOINT/_test/device-approve-elsewhere" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(cat "$AGMSG_KEY_FILE")" = "$before" ]
  [ "$(device_state | jq -r '.codes')" = 1 ]
  stop_engine
}

@test "key file: a reset during the wait, not approved meanwhile, asks again for the same key" {
  export AGMSG_KEY_FILE="$(_keyfile_path)"
  start_mock MOCK_FEATURES=device-approval,device-resume MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  ( bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null 2>&1 ) &
  waiter=$!
  for _ in $(seq 1 50); do [ "$(device_state | jq -r '.codes')" = 1 ] && break; sleep 0.2; done
  kill "$waiter" 2>/dev/null || true
  pkill -f "remote.sh connect --endpoint $ENDPOINT" 2>/dev/null || true
  before="$(cat "$AGMSG_KEY_FILE")"
  find "$TEST_SKILL_DIR/run/device" "$TEST_SKILL_DIR/run/remote-credentials" -type f -delete 2>/dev/null || true
  ( bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam > "$BATS_TEST_TMPDIR/second.out" 2>&1 ) &
  waiter=$!
  for _ in $(seq 1 50); do grep -q "approve.example/device" "$BATS_TEST_TMPDIR/second.out" 2>/dev/null && break; sleep 0.2; done
  kill "$waiter" 2>/dev/null || true
  pkill -f "remote.sh connect --endpoint $ENDPOINT" 2>/dev/null || true
  has "$(cat "$BATS_TEST_TMPDIR/second.out")" "approve.example/device"
  [ "$(cat "$AGMSG_KEY_FILE")" = "$before" ]
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "key file: a send, a join and a read never write the file; the key text never reaches their output" {
  export AGMSG_KEY_FILE="$(_keyfile_path)"
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  before="$(cat "$AGMSG_KEY_FILE")"
  mtime_before="$(stat -c %Y "$AGMSG_KEY_FILE" 2>/dev/null || stat -f %m "$AGMSG_KEY_FILE")"
  sleep 1
  run bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b
  out="$output"
  run bash "$SCRIPTS/send.sh" testteam alice bob "hello"
  out="$out$output"
  run bash "$SCRIPTS/inbox.sh" testteam bob
  out="$out$output"
  [ "$(cat "$AGMSG_KEY_FILE")" = "$before" ]
  [ "$(stat -c %Y "$AGMSG_KEY_FILE" 2>/dev/null || stat -f %m "$AGMSG_KEY_FILE")" = "$mtime_before" ]
  lacks "$out" "$(jq -r '.device.age_secret' "$AGMSG_KEY_FILE")"
  lacks "$out" "PRIVATE KEY"
}

@test "key file: a damaged file stops the approval with the file's own sentence, before anything is asked of the server" {
  export AGMSG_KEY_FILE="$(_keyfile_path)"
  mkdir -p "$(dirname "$AGMSG_KEY_FILE")"
  printf '{not json' > "$AGMSG_KEY_FILE"
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "the key file is damaged or incomplete; the file was left untouched"
  has "$output" "nothing was asked of the server"
  [ "$(device_state | jq -r '.codes')" = 0 ]
  [ "$(cat "$AGMSG_KEY_FILE")" = '{not json' ]
}

# --- an approval asked for a bound team says what that team's binding says it is ----------------

_kind_team() {   # <own|default|unrecorded> [extra mock settings]: a connected team whose approval was removed
  local kind="$1"; shift
  start_mock MOCK_FEATURES=device-approval,e2ee-team-flag MOCK_DEVICE_ID_PER_APPROVAL=1 "$@"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  case "$kind" in
    own|default) jq --arg k "$kind" '.remote_binding.team_mode = $k' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg" ;;
    unrecorded) jq 'del(.remote_binding.team_mode)' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg" ;;
  esac
  curl -sS "$ENDPOINT/_test/revoke-device" >/dev/null
}

_sent_form() { device_state | jq -r '.last_code_body | if has("e2ee_team_ids") then (if (.e2ee_team_ids | length) > 0 and .e2ee_team_ids[0] == .team_ids[0] then "listed" else "empty" end) else "absent" end'; }

@test "device reapprove: a team recorded as own lists itself in e2ee_team_ids" {
  _kind_team own
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(_sent_form)" = listed ]
}

@test "device reapprove: a team recorded as default sends an empty e2ee_team_ids, as before" {
  _kind_team default
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(_sent_form)" = empty ]
}

@test "device reapprove: a team with no recorded kind sends no e2ee_team_ids field, and still gets approved" {
  _kind_team unrecorded
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  has "$output" "approved again on"
  [ "$(_sent_form)" = absent ]
  # the team is still named for the grant, so the approval reaches it as it did before
  [ "$(last_code_field '.team_ids | length')" = 1 ]
}

@test "device reapprove --all: each team sends the form its own binding says" {
  _kind_team own
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --all --machine-name kind-machine
  [ "$status" -eq 0 ]
  [ "$(_sent_form)" = listed ]
}

@test "device reapprove --link-only: the request that is opened carries the binding's kind, and the finishing run polls it" {
  _kind_team own
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  [ "$(_sent_form)" = listed ]
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

@test "device reapprove: a request an older version saved for a team recorded as own is not polled; a new one is asked for with the list" {
  _kind_team own
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  local rec
  rec="$(ls "$TEST_SKILL_DIR"/run/remote-credentials/device-grant.* | head -1)"
  head -8 "$rec" > "$rec.old" && mv "$rec.old" "$rec"
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 3 ]
  [ "$(_sent_form)" = listed ]
}

@test "device reapprove: the request rebuilt after a rate limit keeps the binding's kind" {
  _kind_team own MOCK_RATE_LIMIT_PATHS=/v1/device/code MOCK_RATE_LIMIT_FIRST=1
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(_sent_form)" = listed ]
}

# --- the same on a server that lists one-team-kind: the kind travels in own_key_team_ids ------------

ONE_KIND_NOW="device-approval,e2ee-team-flag,team-mode-header,one-team-kind"

_kind_team_one() {   # <own|default|unrecorded>: _kind_team, then the server starts listing one-team-kind
  _kind_team "$1"
  curl -sS "$ENDPOINT/_test/features?value=$ONE_KIND_NOW" >/dev/null
}

# what a request body says about the team's kind on such a server: listed, empty, or absent (both fields)
_sent_form_one() { device_state | jq -r '.last_code_body | if has("e2ee_team_ids") then "WRONG-e2ee_team_ids" elif has("own_key_team_ids") then (if (.own_key_team_ids | length) > 0 and .own_key_team_ids[0] == .team_ids[0] then "listed" else "empty" end) else "absent" end'; }

@test "device reapprove, one-team-kind server: a team recorded as own names itself in own_key_team_ids" {
  _kind_team_one own
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(_sent_form_one)" = listed ]
}

@test "device reapprove, one-team-kind server: a team recorded as default sends the empty list" {
  _kind_team_one default
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(_sent_form_one)" = empty ]
}

@test "device reapprove, one-team-kind server: an older own-key team with no recorded kind sends no kind field at all, and is still approved" {
  _kind_team_one unrecorded
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  has "$output" "approved again on"
  [ "$(_sent_form_one)" = absent ]
  [ "$(last_code_field '.team_ids | length')" = 1 ]
}

# The saved request keeps one word for the form it sent (its 10th line); the resume rule reads it.
_saved_form() { awk 'NR==10' "$(ls "$TEST_SKILL_DIR"/run/remote-credentials/device-grant.* | head -1)"; }

_saved_form_of() {   # <own|default|unrecorded> <word>: the request saved while it waits says that word
  _kind_team_one "$1"
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  [ "$(_saved_form)" = "$2" ]
}

@test "device reapprove, one-team-kind server: the saved request of an own team records listed (judged by own_key_team_ids)" {
  _saved_form_of own listed
}

@test "device reapprove, one-team-kind server: the saved request of a default team records empty" {
  _saved_form_of default empty
}

@test "device reapprove, one-team-kind server: the saved request of an unrecorded team records absent" {
  _saved_form_of unrecorded absent
}

@test "device reapprove, one-team-kind server: a saved request in the wrong form (an own team that sent the empty list) is not polled; a new one is asked for with the id" {
  _kind_team_one own
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  local rec
  rec="$(ls "$TEST_SKILL_DIR"/run/remote-credentials/device-grant.* | head -1)"
  [ "$(awk 'NR==10' "$rec")" = listed ]
  awk 'NR==10{print "empty"; next} {print}' "$rec" > "$rec.wrong" && mv "$rec.wrong" "$rec"
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 3 ]
  [ "$(_sent_form_one)" = listed ]
}

@test "device reapprove: on a server without the e2ee flag, a saved request for a team recorded as own is resumed, not asked for again" {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ID_PER_APPROVAL=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq '.remote_binding.team_mode = "own"' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
  curl -sS "$ENDPOINT/_test/revoke-device" >/dev/null
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove testteam
  [ "$status" -eq 0 ]
  [ "$(device_state | jq -r '.codes')" = 2 ]
}

# The by-id pull lines the core prints. Behind agmsg cloud's api/sync split a bare
# `--endpoint <sync address>` opens its approval at the sync host, which does not serve it, so
# every line that names the next pull carries the control address too, and each is run here
# exactly as printed (only the placeholder replaced).

printed_pull_line() { printf '%s\n' "$1" | grep -F -- "remote.sh' pull " | head -1; }

@test "device pull: a server with no name lookup behind the api/sync split prints a by-id line with both addresses, and it runs as printed" {
  start_two_origin_mock MOCK_TEAM_CIPHER_PROFILE=none MOCK_LOOKUP_BAD=not_found
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$API_ENDPOINT" cloned
  [ "$status" -ne 0 ]
  has "$output" "cannot find teams by name"
  local line
  line="$(printed_pull_line "$output")"
  [ -n "$line" ]
  has "$line" "$SYNC_ENDPOINT"
  has "$line" "--device-endpoint"
  has "$line" "$API_ENDPOINT"
  [ ! -d "$TEST_SKILL_DIR/teams/cloned" ]
  line="${line//<team-id>/$PULL_TEAM_ID}"
  run bash -c "$line"
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  [ "$(jq -r '.remote_binding.endpoint // empty' "$TEST_SKILL_DIR/teams/cloned/config.json")" = "$SYNC_ENDPOINT" ]
  [ "$(recorded_device_endpoint cloned)" = "$API_ENDPOINT" ]
  stop_engine_of cloned
}

@test "device pull: a server with no name lookup and one address keeps the by-id line as it was, with no second address" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_LOOKUP_BAD=not_found
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" cloned
  [ "$status" -ne 0 ]
  has "$output" "cannot find teams by name"
  local line
  line="$(printed_pull_line "$output")"
  [ -n "$line" ]
  lacks "$line" "--device-endpoint"
  line="${line//<team-id>/$PULL_TEAM_ID}"
  run bash -c "$line"
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  stop_engine_of cloned
}

@test "device pull: a local team of the same name behind the api/sync split prints the free-name route with both addresses, and it runs as printed" {
  start_two_origin_mock MOCK_TEAM_CIPHER_PROFILE=none
  bash "$SCRIPTS/join.sh" clash alice claude-code /tmp/project-clash >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$API_ENDPOINT" --team-id "$PULL_TEAM_ID" clash
  [ "$status" -ne 0 ]
  has "$output" "Two ways forward"
  local line
  line="$(printed_pull_line "$output")"
  [ -n "$line" ]
  has "$line" "$SYNC_ENDPOINT"
  has "$line" "--device-endpoint"
  has "$line" "$API_ENDPOINT"
  # The placeholder is for the reader; a shell would read it as a redirection.
  line="${line//<a-free-local-name>/clash-free}"
  run bash -c "$line"
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  [ -f "$TEST_SKILL_DIR/teams/clash-free/config.json" ]
  stop_engine_of clash-free
}

@test "device pull: a local team of the same name on a single-address server keeps the free-name route with the one address" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  bash "$SCRIPTS/join.sh" clash alice claude-code /tmp/project-clash >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" clash
  [ "$status" -ne 0 ]
  has "$output" "Two ways forward"
  local line
  line="$(printed_pull_line "$output")"
  [ -n "$line" ]
  lacks "$line" "--device-endpoint"
  line="${line//<a-free-local-name>/clash-free}"
  run bash -c "$line"
  [ "$status" -eq 0 ]
  stop_engine_of clash-free
}

@test "device grant-add: a team this machine does not hold, no approved device, a server that takes approvals: the fact, then a pull line that runs as printed" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none
  run bash "$SCRIPTS/remote.sh" grant-add --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" ghost
  [ "$status" -ne 0 ]
  has "$output" "this computer is not approved at that server yet, so nothing was changed."
  has "$output" "Pull the team on this computer first; the pull asks for the approval:"
  lacks "$output" "approval address"
  local line
  line="$(printed_pull_line "$output")"
  [ -n "$line" ]
  has "$line" "--endpoint"
  has "$line" "--team-id"
  run bash -c "$line"
  [ "$status" -eq 0 ]
  has "$output" "Pulled "
  [ -f "$TEST_SKILL_DIR/teams/ghost/config.json" ]
  stop_engine_of ghost
}

@test "device grant-add: a server that does not say it takes approvals gets the fact and the step, with no command and no address" {
  start_mock
  run bash "$SCRIPTS/remote.sh" grant-add --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" ghost
  [ "$status" -ne 0 ]
  has "$output" "this computer is not approved at that server yet, so nothing was changed."
  has "$output" "Pull the team on this computer first; the pull asks for the approval."
  lacks "$output" "approval address"
  lacks "$output" "pull --endpoint"
  lacks "$output" "approval:"
}

@test "device grant-add: an address whose health cannot be read counts as not saying it takes approvals" {
  run bash "$SCRIPTS/remote.sh" grant-add --endpoint "http://127.0.0.1:9" --team-id "$PULL_TEAM_ID" ghost
  [ "$status" -ne 0 ]
  has "$output" "this computer is not approved at that server yet, so nothing was changed."
  has "$output" "Pull the team on this computer first; the pull asks for the approval."
  lacks "$output" "pull --endpoint"
}
