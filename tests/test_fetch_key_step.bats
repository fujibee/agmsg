#!/usr/bin/env bats

load test_helper

@test "key-wait status uses two tab bytes for every route and approval command" {
  local route kind cfg="$TEST_SKILL_DIR/teams/tabs/config.json"
  mkdir -p "$(dirname "$cfg")"
  for route in approval checking own; do
    for kind in own unrecorded; do
      jq -nc --arg kind "$kind" '{remote_binding:{endpoint:"https://self.example.test",team_mode:(if $kind=="own" then "own" else null end)}}' > "$cfg"
      run bash -c '. "$1/remote.sh"; _remote_key_wait_say_status tabs "$2" "$3" stopped' _ "$SCRIPTS" "$cfg" "$route"
      [ "$status" -eq 0 ] || return 1
      grep -Fq $'\t\tkey: ' <<< "$output" || return 1
      refute grep -Fq '\t\tkey:' <<< "$output"
      if [ "$route" = approval ]; then
        grep -Fq $'\t\trun: bash ' <<< "$output" || return 1
        refute grep -Fq '\t\trun:' <<< "$output"
      fi
    done
  done
}

@test "key-wait status uses tab bytes on the encryption line too" {
  local cfg="$TEST_SKILL_DIR/teams/tabs/config.json"
  mkdir -p "$(dirname "$cfg")" "$TEST_SKILL_DIR/run"
  jq -nc '{name:"tabs",team_id:"018f3f7e-2222-7000-8000-000000000002",remote_binding:{endpoint:"https://self.example.test",connected_at:"2026-12-29T00:00:00Z",disconnected_at:null,cipher_profile:"age-v1"}}' > "$cfg"
  printf '%s\n' '{"type":"sync_refusal","status":null,"code":"key-approval-required","key_route":"approval","at":"2026-12-29T09:00:00Z"}' > "$TEST_SKILL_DIR/run/remote-sync.tabs.refusal.json"
  run bash "$SCRIPTS/remote.sh" status tabs
  [ "$status" -eq 0 ]
  grep -Fq $'\t\tencryption: age-v1, but this computer may not hold the newest key' <<< "$output"
  refute grep -Fq '\t\tencryption:' <<< "$output"
}

@test "checking status on a server without a device credential names the conditional handoff only" {
  local cfg="$TEST_SKILL_DIR/teams/tabs/config.json" refusal="$TEST_SKILL_DIR/run/remote-sync.tabs.refusal.json"
  mkdir -p "$(dirname "$cfg")" "$TEST_SKILL_DIR/run"
  jq -nc '{name:"tabs",team_id:"018f3f7e-2222-7000-8000-000000000002",remote_binding:{endpoint:"https://self.example.test",connected_at:"2026-12-29T00:00:00Z",disconnected_at:null,cipher_profile:"age-v1"}}' > "$cfg"
  printf '%s\n' '{"type":"sync_refusal","status":null,"code":"key-import-required","key_route":"checking","at":"2026-12-29T09:00:00Z"}' > "$refusal"
  local before
  before="$(cat "$refusal")"
  run bash "$SCRIPTS/remote.sh" status tabs
  [ "$status" -eq 0 ]
  grep -Fq 'If this team keeps its own key (it was connected with --e2ee), the new one comes by hand.' <<< "$output"
  grep -Fq "handoff 'tabs' --out <file>" <<< "$output"
  grep -Fq "unlock 'tabs' --bundle <file> --confirm-digest <sha256>" <<< "$output"
  refute grep -Fq 'could not check with the server' <<< "$output"
  refute grep -Fq 'escrow-install' <<< "$output"
  [ "$(cat "$refusal")" = "$before" ]
  run bash "$SCRIPTS/remote.sh" status tabs --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.key_status.state' <<< "$output")" = checking ]
}

@test "checking status keeps the existing line with a credential or an agmsg cloud origin" {
  local cfg="$TEST_SKILL_DIR/teams/tabs/config.json" endpoint present
  mkdir -p "$(dirname "$cfg")" "$BATS_TEST_TMPDIR/cloud"
  export AGMSG_CLOUD_HOME="$BATS_TEST_TMPDIR/cloud"
  for endpoint in https://self.example.test https://api.agmsg.cloud https://custom-cloud.example.test; do
    present=1
    case "$endpoint" in
      https://self.example.test) present=0 ;;
      https://custom-cloud.example.test) printf '%s\n' '{"origin":"https://custom-cloud.example.test"}' > "$AGMSG_CLOUD_HOME/credentials.json" ;;
    esac
    jq -nc --arg endpoint "$endpoint" '{remote_binding:{endpoint:$endpoint}}' > "$cfg"
    run bash -c '. "$1/remote.sh"; DEVICE_PRESENT="$4"; _remote_has_device() { return "$DEVICE_PRESENT"; }; _remote_key_wait_say_status tabs "$2" checking stopped' _ "$SCRIPTS" "$cfg" ignored "$present"
    [ "$status" -eq 0 ] || return 1
    grep -Fq 'could not check with the server for a newer key; run the same command again later.' <<< "$output" || return 1
    refute grep -Fq 'handoff' <<< "$output"
  done
}

# agmsg_fetch_round with a fake remote.sh: what it asks of the commands, in what order, and what the
# person is told. The real engine status that starts the key step (18) is the engine's own, stated in
# remote-sync.mjs; here only the caller's side is exercised.

setup() {
  setup_test_env
  T="$BATS_TEST_TMPDIR/skill"
  mkdir -p "$T/scripts/lib" "$T/run"
  cp "$SCRIPTS/lib/fetch-team.sh" "$T/scripts/lib/fetch-team.sh"
  CALLS="$BATS_TEST_TMPDIR/calls.log"
  : > "$CALLS"
  # The fake: each call is logged. FETCH_RCS is a space list consumed one per fetch; KEY_RC and
  # KEY_LINE say what escrow-sync --fetch answers.
  cat > "$T/scripts/remote.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS"
case "$1" in
  fetch)
    n=$(grep -c '^fetch ' "$CALLS")
    rc=$(printf '%s\n' $FETCH_RCS | sed -n "${n}p")
    [ -n "$rc" ] || rc=0
    if [ "$rc" -eq 0 ]; then echo "Fetched team 't': sent 1, received 0 message(s), queued here: 0."; exit 0; fi
    echo "agmsg: fetch of team 't' failed: key rotation at server sequence 7 selected epoch 2; import its authority-confirmed epoch snapshot before sync can continue" >&2
    exit "$rc" ;;
  escrow-sync)
    if [ -n "${KEY_GUIDANCE_HELPER:-}" ]; then exec bash "$KEY_GUIDANCE_HELPER" "$2"; fi
    ps -o pgid= -p $$ | tr -d ' ' > "$T/pgid"
    if [ -n "$KEY_IGNORE_TERM" ]; then
      # Ignores TERM, has a child, and starts one more child when TERM arrives (born during the stop).
      trap 'sleep 27 & echo $! >> "$T/pids"' TERM
      sleep "$KEY_IGNORE_TERM" & echo $! >> "$T/pids"
      while :; do wait; done
    fi
    [ -z "$KEY_SLEEP" ] || sleep "$KEY_SLEEP"
    [ -z "$KEY_HANG" ] || exec sleep "$KEY_HANG"
    [ -z "$KEY_LINE" ] || echo "$KEY_LINE" >&2
    exit "${KEY_RC:-0}" ;;
esac
FAKE
  export CALLS T
}

teardown() { teardown_test_env; }

round() {  # <seconds>; sets $rc and AGMSG_FETCH_REASON in this shell
  # shellcheck disable=SC1091
  . "$T/scripts/lib/fetch-team.sh"
  # the limit is a plain variable of the file; a test shortens it after sourcing
  [ -z "${KEY_LIMIT:-}" ] || _agmsg_key_step_limit="$KEY_LIMIT"
  rc=0
  agmsg_fetch_round t "$1" || rc=$?
}

@test "fetch round: an ordinary round trip runs the one fetch and no key step" {
  FETCH_RCS="0" export FETCH_RCS
  round 10
  [ "$rc" -eq 0 ]
  [ "$(cat "$CALLS")" = "fetch t --bound 10 --no-keys" ]
}

@test "fetch round: a stated 'newer key needed' (18) runs the key step once and repeats the round trip once" {
  export FETCH_RCS="18 0" KEY_RC=10 KEY_LINE="agmsg: another machine rotated the team key; installing the new key."
  round 10
  [ "$rc" -eq 0 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 2 ]
  [ "$(grep -c '^escrow-sync t --fetch' "$CALLS")" -eq 1 ]
  [ "$(sed -n 2p "$CALLS")" = "escrow-sync t --fetch" ]
  [[ "$(sed -n 3p "$CALLS")" == "fetch t --bound "*" --no-keys" ]]
}

@test "fetch round: a refused key step ends the round with the key step's own reason, and nothing is repeated" {
  export FETCH_RCS="18 0" KEY_RC=16 KEY_LINE="agmsg: this computer's approval does not name team 't'; run: remote.sh escrow-install t"
  round 10
  [ "$rc" -eq 18 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 1 ]
  [[ "$AGMSG_FETCH_REASON" == "this computer's approval does not name team 't'"* ]] || return 1
}

guidance_team() { # <own|default|unknown> <endpoint>
  mkdir -p "$T/teams/t"
  jq -n --arg mode "$1" --arg endpoint "$2" '{name:"t",team_id:"018f3f7e-2222-7000-8000-000000000002",agents:{},remote_binding:{endpoint:$endpoint,team_mode:(if $mode=="unknown" then null else $mode end),connected_at:"2026-01-01T00:00:00Z",server_instance_id:"018f3f7e-3333-7000-8000-000000000001",remote_team_id:"018f3f7e-2222-7000-8000-000000000002",protocol_version:1,cipher_profile:"age-v1"}}' > "$T/teams/t/config.json"
  printf 'fetch\n' > "$T/run/remote-sync.t.mode"
  export AGMSG_SYNC_CONNECTION_DIR="$T" KEY_REMOTE_SOURCE="$SCRIPTS/remote.sh"
  export AGMSG_CLOUD_HOME="$BATS_TEST_TMPDIR/cloud"
  export KEY_GUIDANCE_HELPER="$BATS_TEST_DIRNAME/helpers/fetch-key-guidance.sh"
  export FETCH_RCS=18
}

@test "fetch round: an own cloud key wait names sync here and approval on the key holder" {
  guidance_team own https://sync.agmsg.cloud/t/agsy_secret
  export KEY_GUIDANCE_CASE=own
  round 10
  [ "$rc" -eq 18 ]
  [[ "$AGMSG_FETCH_REASON" == "This team's key was changed on another computer, and this team keeps its own key. To get the new one, run here: agmsg-cloud sync 't' (then, on a computer that has it: agmsg-cloud approve 't')." ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *"exit 11"* ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *"agsy_"* ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *$'\n'* ]] || return 1
  [ "$(cat "$T/key-step-exit")" -eq 11 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 1 ]
  [ "$(grep -c '^escrow-sync' "$CALLS")" -eq 1 ]
  [ ! -f "$T/run/remote-sync.t.refusal.json" ]
}

@test "fetch round: missing approval on another server keeps exit one and names handoff conditionally" {
  guidance_team unknown https://self.example.test
  export KEY_GUIDANCE_CASE=missing-device
  round 10
  [ "$rc" -eq 18 ]
  [ "$(cat "$T/key-step-exit")" -eq 1 ]
  [[ "$AGMSG_FETCH_REASON" == "This computer needs a newer key for this team. If the team keeps its own key, on a computer that has it, run:"* ]] || return 1
  [[ "$AGMSG_FETCH_REASON" == *"handoff 't' --out <file>"*"unlock 't' --bundle <file> --confirm-digest <sha256>" ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *"a newer team key is needed and could not be fetched"* ]] || return 1
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 1 ]
  [ "$(grep -c '^escrow-sync ' "$CALLS")" -eq 1 ]
}

@test "fetch round: a cloud origin without approval keeps the existing exit-one reason" {
  local endpoint
  for endpoint in https://sync.agmsg.cloud https://custom.example.test; do
    : > "$CALLS"
    guidance_team unknown "$endpoint"
    if [ "$endpoint" = https://custom.example.test ]; then
      mkdir -p "$AGMSG_CLOUD_HOME"
      printf '%s\n' '{"origin":"https://custom.example.test"}' > "$AGMSG_CLOUD_HOME/credentials.json"
    fi
    export KEY_GUIDANCE_CASE=missing-device
    round 10
    [ "$rc" -eq 18 ] || return 1
    [ "$(cat "$T/key-step-exit")" -eq 1 ] || return 1
    [ "$AGMSG_FETCH_REASON" = 'a newer team key is needed and could not be fetched: the key step failed (exit 1)' ] || return 1
  done
}

@test "fetch round: another exit-one cause on another server keeps its existing reason" {
  guidance_team unknown https://self.example.test
  export KEY_GUIDANCE_CASE=other-error
  round 10
  [ "$rc" -eq 18 ]
  [ "$(cat "$T/key-step-exit")" -eq 1 ]
  [[ "$AGMSG_FETCH_REASON" == 'a newer team key is needed and could not be fetched: could not ask the server about the team key;'* ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *handoff* ]] || return 1
}

@test "fetch round: an own key on another server names handoff there and unlock here" {
  guidance_team own https://keys.example/t/agsy_secret
  export KEY_GUIDANCE_CASE=own
  round 10
  [ "$rc" -eq 18 ]
  [[ "$AGMSG_FETCH_REASON" == *"handoff 't' --out <file>"*"run here: bash '"*"/remote.sh' unlock 't' --bundle <file> --confirm-digest <sha256>" ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *"agmsg-cloud"* ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *"agsy_"* ]] || return 1
}

@test "fetch round: a locally recorded cloud origin gets the cloud route too" {
  guidance_team own https://keys.example/t/agsy_secret
  mkdir -p "$AGMSG_CLOUD_HOME"
  printf '{"https://keys.example":{}}\n' > "$AGMSG_CLOUD_HOME/credentials.json"
  export KEY_GUIDANCE_CASE=own
  round 10
  [ "$rc" -eq 18 ]
  [[ "$AGMSG_FETCH_REASON" == *"agmsg-cloud sync 't'"*"agmsg-cloud approve 't'"* ]] || return 1
  [[ "$AGMSG_FETCH_REASON" != *"handoff"* ]] || return 1
}

@test "fetch round: an unrecorded team kind keeps its own-key guidance conditional" {
  guidance_team unknown https://sync.agmsg.cloud
  export KEY_GUIDANCE_CASE=unknown
  round 10
  [ "$rc" -eq 18 ]
  [[ "$AGMSG_FETCH_REASON" == "This computer needs a newer key for this team. If the team keeps its own key, run here: agmsg-cloud sync 't' (then, on a computer that has it: agmsg-cloud approve 't')." ]] || return 1
  [ "$(cat "$T/key-step-exit")" -eq 11 ]
  [ ! -f "$T/run/remote-sync.t.refusal.json" ]
}

@test "fetch round: either key authorization refusal names escrow-install without a durable wait record" {
  guidance_team default https://keys.example
  local kind
  for kind in approval bundle; do
    export KEY_GUIDANCE_CASE="$kind"
    : > "$CALLS"
    round 10
    [ "$rc" -eq 18 ]
    [[ "$AGMSG_FETCH_REASON" == *"has to be approved once more"*"/remote.sh' escrow-install 't'" ]] || return 1
    [[ "$AGMSG_FETCH_REASON" != *"exit 16"* ]] || return 1
    [ "$(cat "$T/key-step-exit")" -eq 16 ]
    [ "$(grep -c '^fetch ' "$CALLS")" -eq 1 ]
    [ ! -f "$T/run/remote-sync.t.refusal.json" ]
  done
}

@test "fetch round: ordinary own-key preflight stays silent and records no newer-key refusal" {
  guidance_team own https://sync.agmsg.cloud
  run bash "$SCRIPTS/remote.sh" escrow-sync t --fetch
  [ "$status" -eq 11 ]
  [ -z "$output" ]
  [ ! -f "$T/run/remote-sync.t.refusal.json" ]
}

@test "fetch round: key guidance does not overwrite an existing refusal record" {
  guidance_team own https://sync.agmsg.cloud
  printf 'existing refusal\n' > "$T/run/remote-sync.t.refusal.json"
  export KEY_GUIDANCE_CASE=own
  round 10
  [ "$rc" -eq 18 ]
  [ "$(cat "$T/run/remote-sync.t.refusal.json")" = 'existing refusal' ]
}

@test "fetch round: a key step that fails without a word is named by its exit status" {
  export FETCH_RCS="18" KEY_RC=1 KEY_LINE=""
  round 10
  [ "$rc" -eq 18 ]
  [[ "$AGMSG_FETCH_REASON" == *"the key step failed (exit 1)"* ]] || return 1
}

@test "fetch round: the server having no newer key yet is not a failure of the key step, and the round is not repeated" {
  export FETCH_RCS="18 0" KEY_RC=0 KEY_LINE=""
  round 10
  [ "$rc" -eq 18 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 1 ]
  [[ "$AGMSG_FETCH_REASON" == *"import its authority-confirmed epoch snapshot"* ]]
}

@test "fetch round: the key step does not count against the command's bound, and the repeat gets the command's own bound" {
  export FETCH_RCS="18 0" KEY_RC=10
  round 5
  [ "$rc" -eq 0 ]
  [ "$(grep -c '^escrow-sync' "$CALLS")" -eq 1 ]
  [ "$(sed -n 3p "$CALLS")" = "fetch t --bound 5 --no-keys" ]
}

@test "fetch round: a second 'newer key needed' after the key step is the end: no third round trip and no second key step" {
  export FETCH_RCS="18 18 0" KEY_RC=10
  round 10
  [ "$rc" -eq 18 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 2 ]
  [ "$(grep -c '^escrow-sync' "$CALLS")" -eq 1 ]
}

@test "fetch round: other failures (a timeout, an ordinary error) do not start the key step" {
  export FETCH_RCS="14" KEY_RC=10
  round 10
  [ "$rc" -eq 14 ]
  [ "$(grep -c '^escrow-sync' "$CALLS")" -eq 0 ]
  export FETCH_RCS="1"
  : > "$CALLS"
  round 10
  [ "$rc" -eq 1 ]
  [ "$(grep -c '^escrow-sync' "$CALLS")" -eq 0 ]
}

@test "fetch round: a key step that hangs is stopped at its own limit, the round ends with that said, and nothing is repeated" {
  export FETCH_RCS="18 0" KEY_HANG=29 KEY_LIMIT=3
  local t0=$SECONDS
  round 4
  [ "$rc" -eq 18 ]
  [ $((SECONDS - t0)) -le 7 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 1 ]
  # nothing of the fake is left running
  [ "$(ps -eo command | grep -c "[s]leep 29$")" -eq 0 ]
  [[ "$AGMSG_FETCH_REASON" == *"the key step did not finish within its limit"* ]]
}

@test "fetch round: a key step that ignores TERM, and the child it started, are KILLed at its limit and nothing is left" {
  export FETCH_RCS="18 0" KEY_IGNORE_TERM=28 KEY_LIMIT=2
  local t0=$SECONDS
  round 10
  [ "$rc" -eq 18 ]
  [ $((SECONDS - t0)) -le 5 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 1 ]
  # every process the fixture recorded (its child) is gone: by pid, not by name
  [ "$(wc -l < "$T/pids" | tr -d ' ')" -ge 1 ]
  local p
  for p in $(cat "$T/pids"); do
    if kill -0 "$p" 2>/dev/null; then echo "still running: $p"; return 1; fi
  done
  [[ "$AGMSG_FETCH_REASON" == *"the key step did not finish within its limit"* ]]
}

@test "fetch round: a key step slower than the command's bound still installs, and the message is shown after the repeat" {
  export FETCH_RCS="18 0" KEY_RC=10 KEY_SLEEP=3
  round 1
  [ "$rc" -eq 0 ]
  [ "$(grep -c '^fetch ' "$CALLS")" -eq 2 ]
  [ "$(sed -n 3p "$CALLS")" = "fetch t --bound 1 --no-keys" ]
}

@test "fetch round: when the caller is stopped, the limit still holds: nothing of the key step's group lives after it" {
  export FETCH_RCS="18 0" KEY_IGNORE_TERM=28 KEY_LIMIT=2
  ( round 10 ) &
  local caller=$!
  sleep 1
  kill -KILL "$caller"
  wait "$caller" 2>/dev/null || true
  # the caller is gone at about 1 s; the step is still there until its limit
  [ "$(wc -l < "$T/pids" | tr -d ' ')" -ge 1 ]
  local p alive=1 i=0
  while [ "$alive" -eq 1 ] && [ "$i" -lt 40 ]; do
    alive=0
    for p in $(cat "$T/pids"); do if kill -0 "$p" 2>/dev/null; then alive=1; fi; done
    [ "$alive" -eq 0 ] || sleep 0.25
    i=$((i + 1))
  done
  [ "$alive" -eq 0 ]
}

# Members still alive in the process group the key step ran in (the group id is the one the fake recorded).
group_left() { ps -A -o pgid= | tr -d ' ' | grep -c "^$(cat "$T/pgid")$" || true; }

@test "fetch round: a key step that ends early takes its limit sleeper down with it, success and failure alike" {
  export FETCH_RCS="18 0" KEY_RC=10 KEY_LIMIT=24
  round 10
  [ "$rc" -eq 0 ]
  local i=0
  while [ "$(group_left)" -ne 0 ] && [ "$i" -lt 8 ]; do sleep 0.25; i=$((i + 1)); done
  [ "$(group_left)" -eq 0 ]
  export FETCH_RCS="18" KEY_RC=16 KEY_LINE="refused"
  : > "$CALLS"
  rm -f "$T/pgid"
  round 10
  i=0
  while [ "$(group_left)" -ne 0 ] && [ "$i" -lt 8 ]; do sleep 0.25; i=$((i + 1)); done
  [ "$(group_left)" -eq 0 ]
}
