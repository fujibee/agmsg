#!/usr/bin/env bats

load test_helper

# A bounded round trip on a host that is far behind reads a page at a time and stops between pages when the
# next would not fit. remote.sh fetch then ends with status 4 and says how many are still to read; the caller
# (agmsg_fetch_round) keeps that as AGMSG_FETCH_BEHIND and a reason in the person's words. Here the caller's side
# is exercised with a fake remote.sh; the engine's side is in tests/read_before_send.test.mjs.

setup() {
  setup_test_env
  T="$BATS_TEST_TMPDIR/skill"
  mkdir -p "$T/scripts/lib" "$T/run"
  cp "$SCRIPTS/lib/fetch-team.sh" "$T/scripts/lib/fetch-team.sh"
  cat > "$T/scripts/remote.sh" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  fetch)
    echo "agmsg: team 't' is still reading older messages: about 700 to go (fetched 100 this time)" >&2
    exit 4 ;;
esac
FAKE
  export T
}

teardown() { teardown_test_env; }

round() {  # <seconds>
  # shellcheck disable=SC1091
  . "$T/scripts/lib/fetch-team.sh"
  rc=0
  agmsg_fetch_round t "$1" || rc=$?
}

@test "fetch round: status 4 is kept as such, with the number still to read and a reason in plain words" {
  round 5
  [ "$rc" -eq 4 ]
  [ "$AGMSG_FETCH_BEHIND" = "700" ]
  [ "$AGMSG_FETCH_REASON" = "this computer first reads what it missed (about 700 messages to go)" ]
}

# The read marks that a round put off (the bound ran out in the read-state round after the mail was read) are
# said by remote.sh into the file the caller names; the caller sets AGMSG_FETCH_MARKS_OWED for the two successful
# endings (0, and 3 with outgoing mail still queued) and nothing else, and a hand-run command names no file.
fake_remote() {  # <exit status> <stdout> <flag: yes|no>
  cat > "$T/scripts/remote.sh" <<FAKE
#!/usr/bin/env bash
[ "$3" = yes ] && [ -n "\${AGMSG_FETCH_FLAGS_FILE:-}" ] && printf 'read_state_owed\\n' > "\$AGMSG_FETCH_FLAGS_FILE"
[ -z "$2" ] || echo "$2"
echo "agmsg: team 't' fetched 3 message(s); sent 0, 1 still queued for the next round trip" >&2
exit $1
FAKE
}

@test "fetch round: read marks put off by the bound are noticed on a clean ending and on one with mail still queued" {
  fake_remote 0 "Fetched team 't': sent 0, received 3 message(s), queued here: 0." yes
  round 5
  [ "$rc" -eq 0 ]
  [ "$AGMSG_FETCH_MARKS_OWED" = 1 ]
  [ "$AGMSG_FETCH_REASON" = "timed out after 5 s (bound 5 s)" ]
  fake_remote 3 "" yes
  round 5
  [ "$rc" -eq 3 ]
  [ "$AGMSG_FETCH_MARKS_OWED" = 1 ]
  [ "$AGMSG_FETCH_REASON" = "timed out after 5 s (bound 5 s)" ]
}

@test "fetch round: without the flag, or on any other ending, the marks are not reported as owed" {
  fake_remote 0 "Fetched team 't': sent 0, received 3 message(s), queued here: 0." no
  round 5
  [ "$rc" -eq 0 ]
  [ "$AGMSG_FETCH_MARKS_OWED" = 0 ]
  fake_remote 3 "" no
  round 5
  [ "$AGMSG_FETCH_MARKS_OWED" = 0 ]
  fake_remote 14 "" yes
  round 5
  [ "$rc" -eq 14 ]
  [ "$AGMSG_FETCH_MARKS_OWED" = 0 ]
}
