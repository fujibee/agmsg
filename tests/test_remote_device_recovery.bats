#!/usr/bin/env bats
# Device approval cases 80-181; moved unchanged from test_remote_device.bats.
load helpers/remote-device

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
