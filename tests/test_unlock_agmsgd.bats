#!/usr/bin/env bats

load helpers/remote-device

# A real handoff from the first computer, pulled without its key on the second.
# The existing daemon test hooks keep every daemon start inside the fixture.
locked_team() {
  command -v age >/dev/null && command -v age-keygen >/dev/null || {
    [ "${AGMSG_REQUIRE_AGE:-}" != 1 ] || return 1
    skip "age/age-keygen not installed"
  }
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  export AGMSG_TEST_DAEMON_HEALTH=ready
  start_mock MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_PULL_TEAM_ID="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ] || return 1
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  local tid
  tid="$(jq -r '.team_id' "$cfg")"
  BUNDLE="$BATS_TEST_TMPDIR/handoff.json"
  SNAPSHOT="$BATS_TEST_TMPDIR/snapshot.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$SNAPSHOT" >/dev/null 2>&1 || return 1
  bash "$SCRIPTS/key.sh" handoff testteam --out "$BUNDLE" >/dev/null 2>&1 || return 1
  DIGEST="$(shasum -a 256 "$SNAPSHOT" | awk '{print $1}')"
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 0 ] || return 1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --sync "${1:-engine}" cloned
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; return 1; }
  lacks "$output" "ready for normal use" || return 1
}

key_is_installed() {
  local id
  id="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json")"
  [ -s "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$id.key" ] || return 1
}

@test "unlock under agmsgd starts a stopped daemon after installing the handed key" {
  locked_team
  export AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=ok
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "agmsgd was not running; it is started now and runs the engine for 'cloned'"
  has "$output" "ready for normal use"
  [ -s "$TEST_SKILL_DIR/run/sync-supervisor/cloned.restart" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock under agmsgd keeps the key but says not syncing when the daemon cannot start" {
  locked_team
  export AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=fail
  export AGMSG_TEST_DAEMON_START_ERROR="fixture daemon start refused"
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "agmsgd is not running and could not be started, so 'cloned' is not syncing"
  has "$output" "why: fixture daemon start refused"
  lacks "$output" "agmsgd runs the sync engine for this team"
  lacks "$output" "ready for normal use"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock under a running agmsgd only requests the engine retry without another daemon line" {
  locked_team
  export AGMSG_TEST_DAEMON_HEALTH=ready AGMSG_TEST_DAEMON_START=fail
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "agmsgd runs the sync engine for this team"
  lacks "$output" "nothing was started here"
  lacks "$output" "agmsgd was not running"
  [ -s "$TEST_SKILL_DIR/run/sync-supervisor/cloned.restart" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock on demand installs the key without trying to start agmsgd" {
  locked_team fetch
  export AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=fail
  export AGMSG_TEST_DAEMON_START_ERROR="fixture must not try starting"
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "this team syncs on demand, so no sync engine was started"
  lacks "$output" "fixture must not try starting"
  lacks "$output" "agmsgd was not running"
  lacks "$output" "could not be started"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock invokes daemon start once with the installed key and restart request already present" {
  locked_team
  unset AGMSG_TEST_DAEMON_HEALTH AGMSG_TEST_DAEMON_START
  # No install.db means the real health reader finds no daemon. Replace only
  # this fixture's command, so no resident process is started by the test.
  cat > "$SCRIPTS/agmsg" <<'STUB'
#!/usr/bin/env bash
[ "$*" = 'daemon start' ] || exit 9
root="${BASH_SOURCE[0]%/scripts/agmsg}"
key_id="$(jq -r '.remote_key.current.key_id' "$root/teams/cloned/config.json")"
[ -s "$root/run/remote-credentials/cloned/keys/$key_id.key" ] || exit 8
[ -s "$root/run/sync-supervisor/cloned.restart" ] || exit 7
printf 'daemon start\n' >> "$root/run/daemon-start-calls"
STUB
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  [ "$(cat "$TEST_SKILL_DIR/run/daemon-start-calls")" = 'daemon start' ]
  has "$output" "agmsgd was not running; it is started now"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}
