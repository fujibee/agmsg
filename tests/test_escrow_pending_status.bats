#!/usr/bin/env bats
load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export SKILL_DIR="$TEST_SKILL_DIR"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  SERVER=018f0000-0000-7000-8000-000000000001
  REMOTE=018f0000-0000-7000-8000-000000000002
  CFG="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq --arg s "$SERVER" --arg r "$REMOTE" '.remote_binding={
    endpoint:"https://remote.example",server_instance_id:$s,remote_team_id:$r,
    protocol_version:1,cipher_profile:"age-v1",capabilities:{write_allowed_ciphers:["age-v1"]},
    connected_at:"2026-12-29T00:00:00Z",disconnected_at:null}' "$CFG" > "$CFG.new"
  mv "$CFG.new" "$CFG"
  mkdir -p "$TEST_SKILL_DIR/run"
  # A live lifecycle fixture; the progress reader must still match its PID.
  printf '%s\n' '#!/usr/bin/env bash' 'trap "exit 0" TERM INT' 'while :; do sleep 1; done' > "$SCRIPTS/internal/remote-sync.mjs"
  bash "$SCRIPTS/internal/remote-sync.mjs" run --team testteam 3>&- &
  ENGINE_PID=$!
  printf '%s\n' "$ENGINE_PID" > "$TEST_SKILL_DIR/run/remote-sync.testteam.pid"
  PENDING="$TEST_SKILL_DIR/run/remote-sync.testteam.escrow-pending.json"
  write_pending 0
}
teardown() {
  if [ -n "${ENGINE_PID:-}" ]; then
    case "$(ps -ww -o args= -p "$ENGINE_PID" 2>/dev/null || true)" in
      *"$TEST_SKILL_DIR/"*) kill "$ENGINE_PID" 2>/dev/null || true; wait "$ENGINE_PID" 2>/dev/null || true ;;
    esac
  fi
  teardown_test_env
}

write_pending() { # <seconds offset>
  node - "$PENDING" "$ENGINE_PID" "$1" <<'JS'
const [path,pid,offset]=process.argv.slice(2);
const at=Date.now()+Number(offset)*1000;
require("node:fs").writeFileSync(path,JSON.stringify({type:"escrow_publish_pending",
 pid:Number(pid),attempts:1,at:new Date(at).toISOString(),retry_at:new Date(at+60000).toISOString(),
 reason:"server_confirmation_failed",http_status:503,error_code:"escrow_not_configured",exit_status:1}));
JS
}
@test "a live current confirmation retry uses the approved uncertainty wording and exposes only safe reason fields in JSON" {
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  grep -qF "key: could not confirm that the server has this machine's newest team key; trying again at " <<< "$output"
  grep -qF "(queued messages are kept)" <<< "$output"
  refute grep -qF "has not reached the server" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(jq '.escrow_publish_pending.http_status' <<< "$output")" = 503 ]
  [ "$(jq -r '.escrow_publish_pending.error_code' <<< "$output")" = escrow_not_configured ]
}
@test "stopping the engine hides the retained entry in both status views" {
  kill "$ENGINE_PID"
  wait "$ENGINE_PID" 2>/dev/null || true
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "could not confirm" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("escrow_publish_pending")' <<< "$output")" = false ]
}
@test "an entry long past its retry time is hidden even while its engine lives" {
  write_pending -1000
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "could not confirm" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq 'has("escrow_publish_pending")' <<< "$output")" = false ]
}
@test "an entry from another process or without an owner cannot become this engine's failure" {
  jq '.pid=12345' "$PENDING" > "$PENDING.new"
  mv "$PENDING.new" "$PENDING"
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "could not confirm" <<< "$output"
  jq 'del(.pid)' "$PENDING" > "$PENDING.new"
  mv "$PENDING.new" "$PENDING"
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "could not confirm" <<< "$output"
}
@test "future timestamps and a retry beyond the scheduler's bound are not current facts" {
  write_pending 60
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "could not confirm" <<< "$output"
  write_pending 0
  node - "$PENDING" <<'JS'
const fs=require("node:fs"),path=process.argv[2],fact=JSON.parse(fs.readFileSync(path));
fact.retry_at=new Date(Date.parse(fact.at)+3600000).toISOString();
fs.writeFileSync(path,JSON.stringify(fact));
JS
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "could not confirm" <<< "$output"
}
@test "untrusted reason text and extra response data cannot be echoed in status JSON" {
  jq '.reason="secret response text" | .error_code="https://secret.example/key" | .response="hidden bytes"' "$PENDING" > "$PENDING.new"
  mv "$PENDING.new" "$PENDING"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(jq '.escrow_publish_pending|has("response") or has("reason") or has("error_code")' <<< "$output")" = false ]
  refute grep -qF "secret" <<< "$output"
  refute grep -qF "hidden bytes" <<< "$output"
}
@test "a supervised engine uses the same current pending fact and suppresses it when stopped" {
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
  local state="$TEST_SKILL_DIR/run/sync-supervisor/testteam.json"
  node - "$state" "$ENGINE_PID" "$$" <<'JS'
const [path,pid,parent]=process.argv.slice(2);
require("node:fs").writeFileSync(path,JSON.stringify({type:"sync_supervisor_state",
 team:"testteam",state:"running",pid:Number(pid),supervisor_pid:Number(parent),
 updated_at:new Date().toISOString()}));
JS
  run bash "$SCRIPTS/remote.sh" status testteam
  grep -qF "could not confirm" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$(jq '.escrow_publish_pending.http_status' <<< "$output")" = 503 ]
  jq '.state="stopped"' "$state" > "$state.new"
  mv "$state.new" "$state"
  run bash "$SCRIPTS/remote.sh" status testteam
  refute grep -qF "could not confirm" <<< "$output"
}

@test "key wait, read progress, older-key count and confirmation retry coexist in JSON" {
  printf '%s\n' '{"type":"sync_refusal","status":null,"code":"key-approval-required","key_route":"approval","held_epoch":1,"notice_said":true,"at":"2026-12-29T09:00:00Z"}' > "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json"
  jq -n --argjson pid "$ENGINE_PID" --arg server "$SERVER" --arg team "$REMOTE" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{read_before_send:{pid:$pid,server_instance_id:$server,remote_team_id:$team,at:$at,
      entries_read:"12000",entries_total:"30000",messages_waiting:2}}' \
    > "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  grep -qF "has to be approved once more" <<< "$output"
  grep -qF "could not confirm that the server has this machine's newest team key" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.key_status.state' <<< "$output")" = approval_required ]
  grep -qF "escrow-install testteam" <<< "$(jq -r '.key_status.command' <<< "$output")"
  [ "$(jq '.escrow_publish_pending.http_status' <<< "$output")" = 503 ]
  [ "$(jq -r '.read_before_send.entries_read' <<< "$output")" = 12000 ]
  [ "$(jq '.read_before_send.messages_waiting' <<< "$output")" = 2 ]
  [ "$(jq '.messages_sealed_with_older_key' <<< "$output")" = 0 ]
}

@test "a fresh supervisor and pending record cannot make a reused foreign PID this team's engine" {
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
  local state="$TEST_SKILL_DIR/run/sync-supervisor/testteam.json"
  jq -n --argjson pid "$$" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{type:"sync_supervisor_state",team:"testteam",state:"running",pid:$pid,
      supervisor_pid:$pid,updated_at:$at}' > "$state"
  jq --argjson pid "$$" '.pid=$pid' "$PENDING" > "$PENDING.new"
  mv "$PENDING.new" "$PENDING"
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  refute grep -qF "could not confirm" <<< "$output"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(jq 'has("escrow_publish_pending")' <<< "$output")" = false ]
}
