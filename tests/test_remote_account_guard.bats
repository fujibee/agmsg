#!/usr/bin/env bats
# A second account's approval must not replace a device serving connected teams.
load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  MOCK_PID=""
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a >/dev/null
  printf 'org-1\n' > "$TEST_SKILL_DIR/approval-org"
  env MOCK_FEATURES=device-approval,device-resume,machine-anchor MOCK_DEVICE_ID_PER_APPROVAL=1 \
    MOCK_UNPROVEN_DEVICE_IDS=mock-device-1 \
    MOCK_TEAM_CIPHER_PROFILE=none MOCK_APPROVAL_ORG_FILE="$TEST_SKILL_DIR/approval-org" \
    python3 "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 "$TEST_SKILL_DIR/server.port" \
    </dev/null > "$TEST_SKILL_DIR/server.port" 2> "$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  ENDPOINT="http://127.0.0.1:$(cat "$TEST_SKILL_DIR/server.port")"
}

teardown() {
  local file pid team cmdline result=0
  source "$SCRIPTS/lib/compat.sh"
  for file in "$TEST_SKILL_DIR"/run/remote-sync.*.pid; do
    [ -f "$file" ] || continue
    pid="$(cat "$file" 2>/dev/null || true)"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    team="${file##*/}"; team="${team#remote-sync.}"; team="${team%.pid}"
    cmdline="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
    if agmsg_cmdline_names_path "$cmdline" "$SCRIPTS/internal/remote-sync.mjs" &&
       case "$cmdline" in *" run --team $team") true ;; *) false ;; esac; then
      kill -TERM "$pid" 2>/dev/null || true
      if ! wait_for_pid_exit "$pid"; then
        cmdline="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
        if agmsg_cmdline_names_path "$cmdline" "$SCRIPTS/internal/remote-sync.mjs" &&
           case "$cmdline" in *" run --team $team") true ;; *) false ;; esac; then
          kill -KILL "$pid" 2>/dev/null || true
          wait_for_pid_exit "$pid" || result=1
        fi
      fi
      wait "$pid" 2>/dev/null || true
    fi
  done
  [ -z "$MOCK_PID" ] || agmsg_stop_pid "$MOCK_PID" || true
  [ "$result" -eq 0 ] || return 1
  teardown_test_env
}

device_id() {
  AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" node "$SCRIPTS/internal/device-token.mjs" info "$ENDPOINT" | jq -r .device_id
}

connect_first_account() {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --plain --sync "${1:-fetch}" testteam
  [ "$status" -eq 0 ]
  FIRST_DEVICE="$(device_id)"
  [ "$FIRST_DEVICE" = mock-device-1 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  printf 'org-2\n' > "$TEST_SKILL_DIR/approval-org"
}

wait_for_remote_body() {
  local body="$1" tick
  for ((tick=0; tick<60; tick++)); do
    if curl -fsS "$ENDPOINT/_test/pushed" |
      jq -e --arg body "$body" 'any(.messages[]; (.envelope.blob | @base64d | fromjson | .body) == $body)' >/dev/null; then
      return 0
    fi
    sleep 0.25
  done
  return 1
}

@test "account adoption: ordinary connect reuses the held device without a fresh approval" {
  connect_first_account
  bash "$SCRIPTS/join.sh" other bob codex /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --plain --sync fetch other
  [ "$status" -eq 0 ]
  [ "$(device_id)" = "$FIRST_DEVICE" ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
}

@test "account adoption: an inaccessible pull keeps the held device and the first team" {
  connect_first_account
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --sync fetch pulled-team
  [ "$status" -ne 0 ]
  [ "$(device_id)" = "$FIRST_DEVICE" ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
}

@test "account adoption: the server refuses a foreign-account approval naming the first team" {
  connect_first_account
  run bash "$SCRIPTS/remote.sh" reapprove testteam --machine-name another-machine
  [ "$status" -ne 0 ]
  [ "$(device_id)" = "$FIRST_DEVICE" ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
}

@test "account adoption: a CLI-style sign-in without a team leaves the connected first team unchanged" {
  connect_first_account
  run node "$BATS_TEST_DIRNAME/helpers/mock_account_signin.mjs" "$SCRIPTS" "$TEST_SKILL_DIR" "$ENDPOINT" \
    "$(jq -r '.remote_binding.remote_team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  [ "$status" -eq 0 ]
  [ "$output" = 'adopt=account_mismatch; original-server-device=live' ]
  [ "$(device_id)" = "$FIRST_DEVICE" ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
}

@test "account adoption: refusal leaves the same resident engine alive and delivering" {
  connect_first_account engine
  local pid
  pid="$(cat "$TEST_SKILL_DIR/run/remote-sync.testteam.pid")"
  kill -0 "$pid"
  bash "$SCRIPTS/send.sh" testteam alice alice before-guard >/dev/null
  wait_for_remote_body before-guard
  run node "$BATS_TEST_DIRNAME/helpers/mock_account_signin.mjs" "$SCRIPTS" "$TEST_SKILL_DIR" "$ENDPOINT" \
    "$(jq -r '.remote_binding.remote_team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" engine
  [ "$status" -eq 0 ]
  [ "$output" = 'adopt=account_mismatch; original-server-device=live' ]
  [ "$(cat "$TEST_SKILL_DIR/run/remote-sync.testteam.pid")" = "$pid" ]
  kill -0 "$pid"
  [ "$(device_id)" = "$FIRST_DEVICE" ]
  bash "$SCRIPTS/send.sh" testteam alice alice after-guard >/dev/null
  wait_for_remote_body after-guard
}

@test "account adoption: remote reapprove prints the structured unchanged refusal without dropping the old device" {
  connect_first_account
  printf 'org-1\n' > "$TEST_SKILL_DIR/approval-org"
  local proxy="$TEST_SKILL_DIR/refuse-adopt.mjs" before
  cat > "$proxy" <<'JS'
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
const real = `${process.env.SCRIPTS}/internal/device-token.mjs`;
if (process.argv[2] === 'adopt') {
  const { ACCOUNT_MISMATCH_MESSAGE } = await import(pathToFileURL(real).href);
  console.log(JSON.stringify({ status: 'account_mismatch', unchanged: true, message: ACCOUNT_MISMATCH_MESSAGE }));
  process.exit(1);
}

const child = spawnSync(process.execPath, [real, ...process.argv.slice(2)], { stdio: 'inherit' });
process.exit(child.status ?? 1);
JS
  before="$(shasum -a 256 "$TEST_SKILL_DIR"/run/device/*)"
  AGMSG_DEVICE_TOKEN_MODULE="$proxy" run bash "$SCRIPTS/remote.sh" reapprove testteam --machine-name another-machine
  [ "$status" -ne 0 ]
  [ "${output#*This computer is connected to another agmsg cloud account.}" != "$output" ]
  [ "${output#*Nothing was changed.}" != "$output" ]
  [ "$(shasum -a 256 "$TEST_SKILL_DIR"/run/device/*)" = "$before" ]
  [ "$(device_id)" = "$FIRST_DEVICE" ]
}

@test "account adoption: resume recovery preserves its structured refusal message and prevents approval fallback" {
  connect_first_account
  local proxy="$TEST_SKILL_DIR/refuse-resume.mjs" before
  cat > "$proxy" <<'JS'
import { ACCOUNT_MISMATCH_MESSAGE } from './scripts/internal/device-token.mjs';
console.log(JSON.stringify({ status: 'account_mismatch', unchanged: true, message: ACCOUNT_MISMATCH_MESSAGE }));
process.exit(1);
JS
  before="$(shasum -a 256 "$TEST_SKILL_DIR"/run/device/*)"
  AGMSG_DEVICE_TOKEN_MODULE="$proxy" run bash -c '
    . "$SCRIPTS/remote.sh" 2>/dev/null
    if _remote_device_recover_by_proof "$1"; then exit 0; fi
    [ "$REMOTE_DEVICE_RECOVER_FALLBACK" = 0 ] || exit 2
    exit 1
  ' _ "$ENDPOINT"
  [ "$status" -eq 1 ]
  [ "${output#*This computer is connected to another agmsg cloud account.}" != "$output" ]
  [ "${output#*To keep that account, approve again with the sign-in you used before.}" != "$output" ]
  [ "$(shasum -a 256 "$TEST_SKILL_DIR"/run/device/*)" = "$before" ]
}

@test "account adoption: data-origin refusal does not record a mapping or replace its stated message" {
  run bash -c '
    . "$SCRIPTS/remote.sh" 2>/dev/null
    _remote_device_module() {
      case "$1" in
        adopt) printf "%s\n" '\''{"status":"account_mismatch","unchanged":true,"message":"Keep the existing account."}'\''; return 1 ;;
        record-data-plane) : > "$TEST_SKILL_DIR/mapping-written" ;;
      esac
    }
    REMOTE_DEVICE_ID=candidate
    _remote_device_data_plane_adopt https://api.example.test https://sync.example.test testteam approved
  '
  [ "$status" -ne 0 ]
  [ "$output" = 'agmsg: Keep the existing account.' ]
  [ ! -e "$TEST_SKILL_DIR/mapping-written" ]
}
