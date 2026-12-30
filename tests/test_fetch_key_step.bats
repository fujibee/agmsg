#!/usr/bin/env bats

load test_helper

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
  [[ "$AGMSG_FETCH_REASON" == "a newer team key is needed and could not be fetched: this computer's approval does not name team 't'"* ]]
}

@test "fetch round: a key step that fails without a word is named by its exit status" {
  export FETCH_RCS="18" KEY_RC=1 KEY_LINE=""
  round 10
  [ "$rc" -eq 18 ]
  [[ "$AGMSG_FETCH_REASON" == *"the key step failed (exit 1)"* ]]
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
