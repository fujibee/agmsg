#!/usr/bin/env bats
# claude-code-remote: a Claude Code session inside a Claude Duet (CCR)
# container -- an always-on host with no addressable pane, detected by
# CLAUDE_CODE_REMOTE alone (never CLAUDE_CODE_ENTRYPOINT, which
# claude-desktop is exclusive on, #1563).

load test_helper

setup() {
  setup_test_env
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export SID="01234567-89ab-4def-8123-456789abcdef"
}

teardown() { teardown_test_env; }

@test "where: a CCR session resolves to claude-code-remote by session id, never a pane, never on ENTRYPOINT alone" {
  export CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_CODE_SESSION_ID="$SID"
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  refute grep -q 'terminal=claude-code-remote' <<<"$output"

  export CLAUDE_CODE_REMOTE=1
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  grep -q '^resolved=true' <<<"$output"
  grep -q "placement=claude-code-remote:$SID" <<<"$output"
  grep -q 'terminal=claude-code-remote' <<<"$output"
  grep -q 'container=n/a:no_container_concept' <<<"$output"
  grep -q 'capabilities=where' <<<"$output"
}

@test "where: falls back to CLAUDE_CODE_HOST_SESSION_ID when CLAUDE_CODE_SESSION_ID is unset" {
  export CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_HOST_SESSION_ID="host-$SID"
  unset CLAUDE_CODE_SESSION_ID
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  grep -q "placement=claude-code-remote:host-$SID" <<<"$output"
}

@test "manifest: exclusive, record_without_name, host, and the agmsgd-only delivery set" {
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  [ "$(agmsg_terminal_get claude-code-remote exclusive)" = "1" ]
  [ "$(agmsg_terminal_get claude-code-remote record_without_name)" = "1" ]
  [ "$(agmsg_terminal_get claude-code-remote host)" = "1" ]
  [ "$(agmsg_terminal_get claude-code-remote delivery_modes)" = "agmsgd off" ]
}

@test "self-identity: records the placement without ever attempting a rename (#1563 shape)" {
  export CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_HOST_SESSION_ID=duet-sid-9
  unset CLAUDE_CODE_SESSION_ID TMUX TMUX_PANE AGMSG_TERMINAL_DRIVER AGMSG_SELF_NAME
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"

  local rec; rec="$(agmsg_spawn_path duetteam alice)"
  run agmsg_terminal_name_self "" duetteam alice /proj/DUET claude-code record
  [ "$status" -eq 0 ]
  [ -f "$rec" ]
  grep -q '^claude-code-remote:duet-sid-9	/proj/DUET	claude-code$' "$rec"
}

@test "self-identity: one session seated in two teams under different names records both, with no placement-guard line" {
  # A host terminal's placement names the host (here: this session id), not a
  # pane another seat could be sitting in. One CCR session that is a seat in two
  # teams under two names resolves the same placement for both; the second seat
  # must be recorded too, and must not print the #1114 line on every command.
  export CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=duet-sid-9
  unset CLAUDE_CODE_HOST_SESSION_ID TMUX TMUX_PANE AGMSG_TERMINAL_DRIVER AGMSG_SELF_NAME
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  mkdir -p "$SKILL_DIR/teams/teamone" "$SKILL_DIR/teams/teamtwo"

  local first second
  first="$(agmsg_spawn_path teamone duet)"
  second="$(agmsg_spawn_path teamtwo helper)"
  run agmsg_terminal_name_self "" teamone duet /proj/DUET claude-code record
  [ "$status" -eq 0 ]
  grep -q '^claude-code-remote:duet-sid-9	/proj/DUET	claude-code$' "$first"

  run agmsg_terminal_name_self "" teamtwo helper /proj/DUET claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'placement guard\|did not name or record\|dropped the older placement' <<<"$output"
  grep -q '^claude-code-remote:duet-sid-9	/proj/DUET	claude-code$' "$second"
  # The first seat's record is left as it was.
  grep -q '^claude-code-remote:duet-sid-9	/proj/DUET	claude-code$' "$first"

  # Acting again (every send/inbox does) stays quiet for both.
  run agmsg_terminal_name_self "" teamone duet /proj/DUET claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'placement guard' <<<"$output"
  run agmsg_terminal_name_self "" teamtwo helper /proj/DUET claude-code record
  [ "$status" -eq 0 ]
  refute grep -q 'placement guard' <<<"$output"
}

@test "send/inbox: a session seated in two teams prints no placement-guard line on either seat's commands" {
  export CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=duet-sid-9
  unset CLAUDE_CODE_HOST_SESSION_ID TMUX TMUX_PANE AGMSG_TERMINAL_DRIVER AGMSG_SELF_NAME
  local proj="$BATS_TEST_TMPDIR/duet"
  mkdir -p "$proj"
  run bash "$SCRIPTS/join.sh" teamone duet claude-code "$proj"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/join.sh" teamtwo helper claude-code "$proj"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/join.sh" teamtwo peer claude-code "$BATS_TEST_TMPDIR/peer"
  local pass
  for pass in 1 2; do
    run bash "$SCRIPTS/send.sh" teamtwo helper peer "hello $pass"
    [ "$status" -eq 0 ]
    refute grep -q 'placement guard' <<<"$output"
    run bash "$SCRIPTS/inbox.sh" teamtwo helper
    [ "$status" -eq 0 ]
    refute grep -q 'placement guard' <<<"$output"
    run bash "$SCRIPTS/inbox.sh" teamone duet
    [ "$status" -eq 0 ]
    refute grep -q 'placement guard' <<<"$output"
  done
}

@test "self-identity: the two-team exemption is keyed on host=1, which pane terminals do not carry" {
  # Pane terminals keep the #1114 guard for two different seats on one pane
  # (test_terminal_registry.bats pins that refusal on tmux).
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  [ "$(agmsg_terminal_get tmux host 0)" = "0" ]
  [ "$(agmsg_terminal_get claude-desktop host 0)" = "0" ]
}

@test "ops: spawn/despawn/peek/poke/arrange/name are all refused, unsupported (exit 13)" {
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  agmsg_terminal_load claude-code-remote
  run terminal_spawn name /proj target
  [ "$status" -eq 13 ]
  run terminal_despawn id
  [ "$status" -eq 13 ]
  run terminal_peek id
  [ "$status" -eq 13 ]
  run terminal_poke id text
  [ "$status" -eq 13 ]
  run terminal_arrange id
  [ "$status" -eq 13 ]
  run terminal_name id newname
  [ "$status" -eq 13 ]
  run terminal_pane_state id
  [ "$status" -eq 13 ]
}

_backup_fixture() {   # a real install's layout: db/teams/run are symlinks
  # into a separate state root, same as a real `agmsg install` (measured:
  # ~/.agents/skills/agmsg/db -> ~/.agmsg/<install>/db, etc.) -- backup.sh
  # must dereference these, not archive the three bare symlinks.
  rm -rf "$SKILL_DIR/db" "$SKILL_DIR/teams"
  mkdir -p "$SKILL_DIR/run" "$STATE/db/remote-sync" "$STATE/teams/duetteam" "$STATE/run/remote-credentials/duetteam" "$STATE/run/remote-trust/duetteam"
  ln -s "$STATE/db" "$SKILL_DIR/db"
  ln -s "$STATE/teams" "$SKILL_DIR/teams"
  rmdir "$SKILL_DIR/run/remote-credentials" "$SKILL_DIR/run/remote-trust" 2>/dev/null || true
  ln -s "$STATE/run/remote-credentials" "$SKILL_DIR/run/remote-credentials"
  ln -s "$STATE/run/remote-trust" "$SKILL_DIR/run/remote-trust"

  sqlite3 "$STATE/db/messages.db" "create table t(x int); insert into t values (1);"
  echo 'drivers: {}' > "$STATE/db/config.yaml"
  echo '{"endpoint":"https://duet.example/t/secret"}' > "$STATE/db/remote-sync/duetteam.json"
  chmod 600 "$STATE/db/remote-sync/duetteam.json"
  chmod 700 "$STATE/db/remote-sync"
  echo '{"name":"duetteam"}' > "$STATE/teams/duetteam/config.json"
  echo secret-cred > "$STATE/run/remote-credentials/duetteam/key"
  echo secret-trust > "$STATE/run/remote-trust/duetteam/trust"
  chmod -R go-rwx "$STATE/run"
}

_device_fixture() {   # the 1.10 device records a server's approval binds
  # Real keys, minted by the same module the approval path uses.
  AGMSG_INSTALL_DIR="$SKILL_DIR" node "$SCRIPTS/internal/device-token.mjs" keys > "$BATS_TEST_TMPDIR/keys-before.json"
  echo '{"devices":{"https://api.example":"dev-1"}}' > "$SKILL_DIR/run/device/device.json"
  echo '{"access_token":"t","expires_at":"2099-01-01T00:00:00Z"}' > "$SKILL_DIR/run/device/token.0123456789abcdef.json"
  echo duet-host > "$SKILL_DIR/run/device-machine-name"
  echo grant > "$SKILL_DIR/run/device-grants"
  echo fetch > "$SKILL_DIR/run/remote-sync.duetteam.mode"
  echo '{"ca":"pin"}' > "$SKILL_DIR/run/remote-sync.duetteam.ca.json"
  echo fetch > "$SKILL_DIR/run/sync-mode"
  # per-process records that must NOT travel to another container
  echo 1234 > "$SKILL_DIR/run/remote-sync.duetteam.pid"
  echo lock > "$SKILL_DIR/run/remote-fetch.duetteam.lock"
  echo session > "$SKILL_DIR/run/actas.a__b.session"
  # As if the keys had passed through a mode-644 place: restore must make
  # them private again, not rely on the archived modes.
  chmod -R a+rX "$SKILL_DIR/run/device"
  chmod 644 "$SKILL_DIR/run/device-grants" "$SKILL_DIR/run/remote-sync.duetteam.ca.json"
}

@test "backup+restore: the device keys and durable run/ records come back on a rebuilt container; per-process records do not" {
  command -v sqlite3 >/dev/null 2>&1 || skip "sqlite3 not installed"
  export STATE="$BATS_TEST_TMPDIR/state"
  _backup_fixture
  _device_fixture
  local dest="$BATS_TEST_TMPDIR/backup"
  run bash "$SCRIPTS/drivers/terminals/claude-code-remote/backup.sh" "$dest"
  [ "$status" -eq 0 ]

  # Rebuild: the whole run/ is gone; the fresh install has only its links.
  local fresh_state="$BATS_TEST_TMPDIR/fresh-state"
  mkdir -p "$fresh_state/db" "$fresh_state/teams" "$fresh_state/run/remote-credentials" "$fresh_state/run/remote-trust"
  rm -rf "$SKILL_DIR/run"
  rm "$SKILL_DIR/db" "$SKILL_DIR/teams"
  mkdir -p "$SKILL_DIR/run"
  ln -s "$fresh_state/db" "$SKILL_DIR/db"
  ln -s "$fresh_state/teams" "$SKILL_DIR/teams"
  ln -s "$fresh_state/run/remote-credentials" "$SKILL_DIR/run/remote-credentials"
  ln -s "$fresh_state/run/remote-trust" "$SKILL_DIR/run/remote-trust"

  run bash "$SCRIPTS/drivers/terminals/claude-code-remote/restore.sh" "$dest"
  [ "$status" -eq 0 ]

  # Same key set after the rebuild: the module reads back the same public keys.
  AGMSG_INSTALL_DIR="$SKILL_DIR" node "$SCRIPTS/internal/device-token.mjs" keys > "$BATS_TEST_TMPDIR/keys-after.json"
  [ -s "$BATS_TEST_TMPDIR/keys-before.json" ]
  cmp "$BATS_TEST_TMPDIR/keys-before.json" "$BATS_TEST_TMPDIR/keys-after.json"
  [ -f "$SKILL_DIR/run/device/sign.key" ] && [ -f "$SKILL_DIR/run/device/age.key" ]
  [ "$(cat "$SKILL_DIR/run/device/device.json")" = '{"devices":{"https://api.example":"dev-1"}}' ]
  [ -f "$SKILL_DIR/run/device/token.0123456789abcdef.json" ]
  [ "$(cat "$SKILL_DIR/run/device-machine-name")" = "duet-host" ]
  [ "$(cat "$SKILL_DIR/run/device-grants")" = "grant" ]
  [ "$(cat "$SKILL_DIR/run/remote-sync.duetteam.mode")" = "fetch" ]
  [ "$(cat "$SKILL_DIR/run/remote-sync.duetteam.ca.json")" = '{"ca":"pin"}' ]
  [ "$(cat "$SKILL_DIR/run/sync-mode")" = "fetch" ]
  [ ! -e "$SKILL_DIR/run/remote-sync.duetteam.pid" ]
  [ ! -e "$SKILL_DIR/run/remote-fetch.duetteam.lock" ]
  [ ! -e "$SKILL_DIR/run/actas.a__b.session" ]
  # Keys are private again after the trip through a mode-644 mount.
  for p in "$SKILL_DIR/run/device" "$SKILL_DIR/run/device/age.key" "$SKILL_DIR/run/device/sign.key" "$SKILL_DIR/run/device/token.0123456789abcdef.json" "$SKILL_DIR/run/device-grants" "$SKILL_DIR/run/remote-sync.duetteam.ca.json"; do
    m="$(stat -c '%a' "$p" 2>/dev/null || stat -f '%OLp' "$p" 2>/dev/null)"
    case "$m" in *00) ;; *) echo "$p mode $m"; false ;; esac
  done
}

@test "backup+restore: a round trip through a fresh install recovers the store, non-sqlite db config, teams and credentials, dereferencing the real install's db/teams/run symlinks on BOTH ends" {
  command -v sqlite3 >/dev/null 2>&1 || skip "sqlite3 not installed"
  export STATE="$BATS_TEST_TMPDIR/state"
  _backup_fixture
  local dest="$BATS_TEST_TMPDIR/backup"
  run bash "$SCRIPTS/drivers/terminals/claude-code-remote/backup.sh" "$dest"
  [ "$status" -eq 0 ]
  [ -f "$dest/db/messages.db" ]
  [ -f "$dest/db-config.tgz" ]
  [ -f "$dest/state.tgz" ]

  # Simulate a rebuild: a FRESH `agmsg install` is not a plain-directory
  # layout either -- its own db/teams/run are freshly created symlinks into
  # a DIFFERENT, empty state root (install.sh's own layout, same as the
  # backed-up install's). restore.sh must write through them, never
  # replace them with a plain directory.
  local fresh_state="$BATS_TEST_TMPDIR/fresh-state"
  mkdir -p "$fresh_state/db" "$fresh_state/teams" "$fresh_state/run/remote-credentials" "$fresh_state/run/remote-trust"
  rm "$SKILL_DIR/db" "$SKILL_DIR/teams" "$SKILL_DIR/run/remote-credentials" "$SKILL_DIR/run/remote-trust"
  ln -s "$fresh_state/db" "$SKILL_DIR/db"
  ln -s "$fresh_state/teams" "$SKILL_DIR/teams"
  ln -s "$fresh_state/run/remote-credentials" "$SKILL_DIR/run/remote-credentials"
  ln -s "$fresh_state/run/remote-trust" "$SKILL_DIR/run/remote-trust"

  run bash "$SCRIPTS/drivers/terminals/claude-code-remote/restore.sh" "$dest"
  [ "$status" -eq 0 ]

  # The fresh install's own symlinks must survive restore untouched --
  # content lands at the target, not a plain directory replacing the link.
  for l in db teams run/remote-credentials run/remote-trust; do
    [ -L "$SKILL_DIR/$l" ]
  done

  [ "$(sqlite3 "$SKILL_DIR/db/messages.db" "select x from t;")" = "1" ]
  [ "$(cat "$SKILL_DIR/db/config.yaml")" = 'drivers: {}' ]
  [ "$(cat "$SKILL_DIR/db/remote-sync/duetteam.json")" = '{"endpoint":"https://duet.example/t/secret"}' ]
  [ "$(cat "$SKILL_DIR/teams/duetteam/config.json")" = '{"name":"duetteam"}' ]
  [ "$(cat "$SKILL_DIR/run/remote-credentials/duetteam/key")" = "secret-cred" ]
  # The content actually landed in the fresh install's OWN state root, not
  # merely readable through the link by coincidence.
  [ -f "$fresh_state/run/remote-credentials/duetteam/key" ]
  # go-rwx kept on the restored credential/trust/remote-sync directories.
  for d in "$SKILL_DIR/run/remote-credentials/duetteam" "$SKILL_DIR/db/remote-sync"; do
    # GNU `stat -f` means "filesystem status", not BSD's "use this format":
    # it treats '%OLp' as a second FILE argument and fails, but only after
    # already printing filesystem info to stdout -- so GNU must be tried
    # FIRST, with its own stdout also silenced on failure, or a `||`
    # fallback's output gets the GNU attempt's garbage prepended to it.
    [ "$(stat -c '%a' "$d" 2>/dev/null || stat -f '%OLp' "$d" 2>/dev/null)" = "700" ]
  done
}

@test "backup: a relative dest-dir is still written where it was asked, not under a cd subshell's cwd" {
  command -v sqlite3 >/dev/null 2>&1 || skip "sqlite3 not installed"
  export STATE="$BATS_TEST_TMPDIR/state"
  _backup_fixture
  mkdir -p "$BATS_TEST_TMPDIR/cwd"
  cd "$BATS_TEST_TMPDIR/cwd"
  run bash "$SCRIPTS/drivers/terminals/claude-code-remote/backup.sh" "./relative-backup"
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/cwd/relative-backup/db/messages.db" ]
}
