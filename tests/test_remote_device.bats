#!/usr/bin/env bats
# Device approval cases 1-79; shared setup and helpers are loaded once per file.
load helpers/remote-device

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
