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
