#!/usr/bin/env bats
# Automatic backup and restore of an install on a Claude Duet container
# (terminal claude-code-remote): the generations, the trigger helper, the
# commands that call it, and what a restore refuses.

load test_helper
bats_require_minimum_version 1.5.0

setup() {
  setup_test_env
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export ROOT="$BATS_TEST_TMPDIR/mnt/.agmsg/agmsg"
  export AGMSG_DUET_BACKUP_ROOT="$ROOT"
  AB="$SCRIPTS/drivers/terminals/claude-code-remote/autobackup.sh"
}

teardown() { teardown_test_env; }

_on_duet() {
  mkdir -p "$SKILL_DIR/run/device"
  printf 'claude-code-remote\n' > "$SKILL_DIR/run/install-terminal"
  printf 'key-one\n' > "$SKILL_DIR/run/device/age.key"
  sqlite3 "$SKILL_DIR/db/messages.db" "create table t(x int); insert into t values (1);"
  echo 1.10.0-rc.2 > "$SKILL_DIR/VERSION"
}

_reset_gens() { command rm -f "$ROOT"/g*.manifest "$ROOT"/g*.tgz; }
_gens() { ls "$ROOT" | grep -c '^g[0-9]*\.manifest$' || true; }

@test "backup: each generation is an archive plus a manifest written last; the two newest are kept" {
  _on_duet
  run bash "$AB" backup
  [ "$status" -eq 0 ]
  [ -f "$ROOT/g1.tgz" ]
  [ -f "$ROOT/g1.manifest" ]
  grep -q '^format=1$' "$ROOT/g1.manifest"
  grep -q '^agmsg_version=1.10.0-rc.2$' "$ROOT/g1.manifest"
  grep -q '^generation=1$' "$ROOT/g1.manifest"
  grep -q '^requires=state.tgz:run/device/$' "$ROOT/g1.manifest"
  grep -q '^file=[0-9a-f]\{64\} state.tgz$' "$ROOT/g1.manifest"
  bash "$AB" backup
  bash "$AB" backup
  bash "$AB" backup
  [ ! -e "$ROOT/g1.tgz" ]
  [ ! -e "$ROOT/g2.manifest" ]
  [ -f "$ROOT/g3.manifest" ]
  [ -f "$ROOT/g4.manifest" ]
  [ "$(_gens)" -eq 2 ]
  [ ! -e "$ROOT/lock.d" ]
  [ -s "$SKILL_DIR/run/duet-backup-last" ]
}

@test "backup: a generation is built fresh, so a store or an archive that is gone does not come back from an earlier one" {
  _on_duet
  sqlite3 "$SKILL_DIR/db/other.db" "create table o(x int);"
  printf 'x\n' > "$SKILL_DIR/run/remote-trust.keep"
  mkdir -p "$HOME/.agmsg-cloud" && printf 'c\n' > "$HOME/.agmsg-cloud/f"
  bash "$AB" backup
  tar -tzf "$ROOT/g1.tgz" | grep -q 'db/other.db'
  tar -tzf "$ROOT/g1.tgz" | grep -q 'agmsg-cloud.tgz'
  command rm -f "$SKILL_DIR/db/other.db" "$HOME/.agmsg-cloud/f"
  rmdir "$HOME/.agmsg-cloud"
  local i
  for i in 1 2 3; do bash "$AB" backup; done
  tar -tzf "$ROOT/g4.tgz" > "$BATS_TEST_TMPDIR/g4.list"
  tar -tzf "$ROOT/g3.tgz" > "$BATS_TEST_TMPDIR/g3.list"
  refute grep -q 'db/other.db' "$BATS_TEST_TMPDIR/g4.list"
  refute grep -q 'agmsg-cloud.tgz' "$BATS_TEST_TMPDIR/g4.list"
  refute grep -q 'db/other.db' "$BATS_TEST_TMPDIR/g3.list"
}

@test "backup: two writers at once publish two whole generations, in order, and leave no lock" {
  _on_duet
  PS4='+${EPOCHREALTIME} ' bash -x "$AB" backup >"$BATS_TEST_TMPDIR/taker1.out" 2>&1 &
  local p1=$!
  PS4='+${EPOCHREALTIME} ' bash -x "$AB" backup >"$BATS_TEST_TMPDIR/taker2.out" 2>&1 &
  local p2=$!
  local r1=0 r2=0
  wait "$p1" || r1=$?
  wait "$p2" || r2=$?
  # Say what each taker did when either failed, so a failure here names itself.
  if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ]; then
    echo "taker1 exit $r1:"; cat "$BATS_TEST_TMPDIR/taker1.out"
    echo "taker2 exit $r2:"; cat "$BATS_TEST_TMPDIR/taker2.out"
    ls -la "$ROOT"
  fi
  [ "$r1" -eq 0 ]
  [ "$r2" -eq 0 ]
  [ -f "$ROOT/g1.manifest" ]
  [ -f "$ROOT/g2.manifest" ]
  [ ! -e "$ROOT/lock.d" ]
  run bash "$AB" restore
  [ "$status" -eq 0 ]
}

@test "backup: a lock left by a process that died is taken over, and partial files of an interrupted run are ignored" {
  _on_duet
  mkdir -p "$ROOT/lock.d"
  printf '%s 999999 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$ROOT/lock.d/owner"
  printf 'partial\n' > "$ROOT/g7.tgz.part"
  printf 'partial\n' > "$ROOT/g7.manifest.part"
  run bash "$AB" backup
  [ "$status" -eq 0 ]
  [ -f "$ROOT/g1.manifest" ]
  [ ! -e "$ROOT/lock.d" ]
  run bash "$AB" restore
  [ "$status" -eq 0 ]
}

_host_of() {
  local boot=""
  { IFS= read -r boot < /proc/sys/kernel/random/boot_id; } 2>/dev/null || true
  printf '%s/%s\n' "${HOSTNAME:-host}" "${boot:-noboot}"
}

@test "backup: two takers of one stale lock never both get it, so two generations come out" {
  _on_duet
  mkdir -p "$ROOT/lock.d"
  printf '%s 999999 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$ROOT/lock.d/owner"
  PS4='+${EPOCHREALTIME} ' bash -x "$AB" backup >"$BATS_TEST_TMPDIR/taker1.out" 2>&1 &
  local p1=$!
  PS4='+${EPOCHREALTIME} ' bash -x "$AB" backup >"$BATS_TEST_TMPDIR/taker2.out" 2>&1 &
  local p2=$!
  local r1=0 r2=0
  wait "$p1" || r1=$?
  wait "$p2" || r2=$?
  # Say what each taker did when either failed, so a failure here names itself.
  if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ]; then
    echo "taker1 exit $r1:"; cat "$BATS_TEST_TMPDIR/taker1.out"
    echo "taker2 exit $r2:"; cat "$BATS_TEST_TMPDIR/taker2.out"
    ls -la "$ROOT"
  fi
  [ "$r1" -eq 0 ]
  [ "$r2" -eq 0 ]
  [ -f "$ROOT/g1.manifest" ]
  [ -f "$ROOT/g2.manifest" ]
  [ ! -e "$ROOT/lock.d" ]
  [ ! -e "$ROOT/lock.d.takeover" ]
  run bash "$AB" restore
  [ "$status" -eq 0 ]
}

@test "backup: a lock from another host is live until it is older than the stated age, and is never removed by a pid check" {
  _on_duet
  mkdir -p "$ROOT/lock.d"
  printf 'otherhost/otherboot %s 1234 %s\n' "$$" "$(date +%s)" > "$ROOT/lock.d/owner"
  run env AGMSG_DUET_LOCK_WAIT=2 bash "$AB" backup
  [ "$status" -ne 0 ]
  grep -q 'held' <<<"$output"
  [ -f "$ROOT/lock.d/owner" ]
  [ "$(_gens)" -eq 0 ]
  # the same foreign lock, older than the age: taken over
  printf 'otherhost/otherboot 4242 1234 1000\n' > "$ROOT/lock.d/owner"
  run env AGMSG_DUET_LOCK_STALE=600 bash "$AB" backup
  [ "$status" -eq 0 ]
  [ "$(_gens)" -eq 1 ]
}

@test "backup: a lock held by a process this user may not signal is a live lock, not a dead one" {
  _on_duet
  mkdir -p "$ROOT/lock.d"
  # pid 1 exists on every host; a signal to it from another user is refused (EPERM), which says it
  # is there. A plain kill -0 read that as gone and took the lock from a live holder.
  printf '%s 1 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$ROOT/lock.d/owner"
  run env AGMSG_DUET_LOCK_WAIT=2 bash "$AB" backup
  [ "$status" -ne 0 ]
  grep -q 'held' <<<"$output"
  [ -f "$ROOT/lock.d/owner" ]
  [ "$(_gens)" -eq 0 ]
}

@test "backup: a lock whose holder died before writing its token is recovered once it is a minute old, and kept while it is new" {
  _on_duet
  mkdir -p "$ROOT/lock.d"
  run env AGMSG_DUET_LOCK_WAIT=2 bash "$AB" backup
  [ "$status" -ne 0 ]
  [ -d "$ROOT/lock.d" ]
  touch -t 200001010000 "$ROOT/lock.d"
  run bash "$AB" backup
  [ "$status" -eq 0 ]
  [ "$(_gens)" -eq 1 ]
  [ ! -e "$ROOT/lock.d" ]
}

@test "backup: a lock that was replaced while a taker was deciding is not removed" {
  _on_duet
  mkdir -p "$ROOT/lock.d"
  printf '%s %s 1234 %s\n' "$(_host_of)" "$$" "$(date +%s)" > "$ROOT/lock.d/owner"
  run env AGMSG_DUET_LOCK_WAIT=2 bash "$AB" backup
  [ "$status" -ne 0 ]
  [ -f "$ROOT/lock.d/owner" ]
}

@test "backup: a copy that failed half way publishes nothing and leaves the generations as they were" {
  _on_duet
  bash "$AB" backup
  local before; before="$(cat "$ROOT/g1.manifest")"
  # a directory where the manifest is to be written makes the publish fail after the copy was built
  mkdir "$ROOT/g2.manifest.part"
  run bash "$AB" backup
  [ "$status" -ne 0 ]
  [ "$(cat "$ROOT/g1.manifest")" = "$before" ]
  [ ! -e "$ROOT/g2.manifest" ]
  [ ! -e "$ROOT/g2.tgz" ]
  [ ! -e "$ROOT/lock.d" ]
}

@test "trigger helper: a command that succeeds is followed by one backup, only on claude-code-remote" {
  _on_duet
  source "$SCRIPTS/lib/duet-backup.sh"
  agmsg_duet_run_then_backup "$SKILL_DIR" true
  [ "$(_gens)" -ge 1 ]
  printf 'muse\n' > "$SKILL_DIR/run/install-terminal"
  _reset_gens
  agmsg_duet_run_then_backup "$SKILL_DIR" true
  [ "$(_gens)" -eq 0 ]
}

@test "trigger helper: a failing command keeps its status, an exit inside it stays inside, and nothing is backed up" {
  _on_duet
  source "$SCRIPTS/lib/duet-backup.sh"
  run agmsg_duet_run_then_backup "$SKILL_DIR" bash -c 'exit 7'
  [ "$status" -eq 7 ]
  [ "$(_gens)" -eq 0 ]
  _quits() { exit 5; }
  run agmsg_duet_run_then_backup "$SKILL_DIR" _quits
  [ "$status" -eq 5 ]
  [ "$(_gens)" -eq 0 ]
}

@test "trigger helper: a backup that fails is one stderr line and the command still succeeds" {
  _on_duet
  : > "$BATS_TEST_TMPDIR/afile"
  export AGMSG_DUET_BACKUP_ROOT="$BATS_TEST_TMPDIR/afile/under"
  source "$SCRIPTS/lib/duet-backup.sh"
  run --separate-stderr agmsg_duet_run_then_backup "$SKILL_DIR" true
  [ "$status" -eq 0 ]
  [ "$output" = "" ]
  [ "$(printf '%s\n' "$stderr" | wc -l | tr -d ' ')" -eq 1 ]
  grep -q 'could not back up this install to' <<<"$stderr"
}

@test "join, leave and rename on claude-code-remote each end with a backup; on another terminal none" {
  _on_duet
  run bash "$SCRIPTS/join.sh" duet alice claude-code "$BATS_TEST_TMPDIR/proj"
  [ "$status" -eq 0 ]
  [ "$(_gens)" -ge 1 ]
  _reset_gens
  run bash "$SCRIPTS/join.sh" duet bob claude-code "$BATS_TEST_TMPDIR/proj2"
  [ "$status" -eq 0 ]
  _reset_gens
  run bash "$SCRIPTS/rename.sh" duet bob robert
  [ "$status" -eq 0 ]
  [ "$(_gens)" -ge 1 ]
  _reset_gens
  run bash "$SCRIPTS/leave.sh" duet robert
  [ "$status" -eq 0 ]
  [ "$(_gens)" -ge 1 ]
  _reset_gens
  printf 'muse\n' > "$SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/join.sh" duet carol claude-code "$BATS_TEST_TMPDIR/proj3"
  [ "$status" -eq 0 ]
  [ "$(_gens)" -eq 0 ]
}

@test "restore: the newest verified generation comes back, device keys included; a damaged newest falls back to the one before" {
  _on_duet
  bash "$AB" backup
  printf 'key-two\n' > "$SKILL_DIR/run/device/age.key"
  bash "$AB" backup
  command rm -f "$SKILL_DIR/run/device/age.key" "$SKILL_DIR/db/messages.db"
  run bash "$AB" restore
  [ "$status" -eq 0 ]
  [ "$(cat "$SKILL_DIR/run/device/age.key")" = key-two ]
  [ "$(sqlite3 "$SKILL_DIR/db/messages.db" 'select x from t')" = 1 ]
  # the newest is cut short: the one before is used, and nothing else is said to be wrong
  head -c 100 "$ROOT/g2.tgz" > "$ROOT/g2.cut"
  mv "$ROOT/g2.cut" "$ROOT/g2.tgz"
  command rm -f "$SKILL_DIR/run/device/age.key"
  run bash "$AB" restore
  [ "$status" -eq 0 ]
  [ "$(cat "$SKILL_DIR/run/device/age.key")" = key-one ]
}

@test "restore: the fresh install keeps its own install record; only whether agmsgd was on comes back" {
  _on_duet
  sqlite3 "$SKILL_DIR/run/install.db" < "$SCRIPTS/daemon/schema.sql"
  sqlite3 "$SKILL_DIR/run/install.db" "UPDATE meta SET install_id='old-install'; UPDATE daemon_intent SET desired='on';"
  bash "$AB" backup
  # the rebuilt container: a fresh install wrote its own record
  command rm -f "$SKILL_DIR/run/install.db" "$SKILL_DIR/run/device/age.key"
  sqlite3 "$SKILL_DIR/run/install.db" < "$SCRIPTS/daemon/schema.sql"
  sqlite3 "$SKILL_DIR/run/install.db" "UPDATE meta SET install_id='fresh-install';"
  run bash "$AB" restore
  [ "$status" -eq 0 ]
  [ "$(cat "$SKILL_DIR/run/device/age.key")" = key-one ]
  [ "$(sqlite3 "$SKILL_DIR/run/install.db" 'SELECT install_id FROM meta;')" = fresh-install ]
  [ "$(sqlite3 "$SKILL_DIR/run/install.db" 'SELECT desired FROM daemon_intent;')" = on ]
}

@test "restore: a missing or truncated archive, a malformed manifest and a missing inventory entry are each refused, never half restored" {
  _on_duet
  bash "$AB" backup
  cp "$ROOT/g1.manifest" "$BATS_TEST_TMPDIR/good.manifest"
  cp "$ROOT/g1.tgz" "$BATS_TEST_TMPDIR/good.tgz"
  command rm -f "$SKILL_DIR/run/device/age.key"
  # missing archive
  command rm -f "$ROOT/g1.tgz"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'missing a file' <<<"$output"
  [ ! -e "$SKILL_DIR/run/device/age.key" ]
  # truncated archive
  head -c 50 "$BATS_TEST_TMPDIR/good.tgz" > "$ROOT/g1.tgz"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'damaged' <<<"$output"
  cp "$BATS_TEST_TMPDIR/good.tgz" "$ROOT/g1.tgz"
  # malformed manifests
  printf 'garbage\n' > "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'unreadable manifest' <<<"$output"
  sed 's/^generation=1$/generation=9/' "$BATS_TEST_TMPDIR/good.manifest" > "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'another generation' <<<"$output"
  grep -v '^file=' "$BATS_TEST_TMPDIR/good.manifest" > "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'lists no files' <<<"$output"
  # a recorded checksum that does not match the file
  sed 's/^\(file=\)[0-9a-f]\{64\}/\1aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$BATS_TEST_TMPDIR/good.manifest" > "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'damaged' <<<"$output"
  [ ! -e "$SKILL_DIR/run/device/age.key" ]
  cp "$BATS_TEST_TMPDIR/good.manifest" "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 0 ]
  [ -f "$SKILL_DIR/run/device/age.key" ]
}

@test "restore: a generation whose manifest names another locator is refused, and the other ones are tried" {
  _on_duet
  mkdir -p "$SKILL_DIR/run"
  printf '0123456789abcdef\n' > "$SKILL_DIR/run/duet-locator"
  bash "$AB" backup
  sed 's/^locator=.*/locator=ffffffffffffffff/' "$ROOT/g1.manifest" > "$ROOT/g1.new"
  mv "$ROOT/g1.new" "$ROOT/g1.manifest"
  command rm -f "$SKILL_DIR/run/device/age.key"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'belongs to another locator' <<<"$output"
  [ ! -e "$SKILL_DIR/run/device/age.key" ]
}

@test "restore: nothing to restore is its own answer, and a backup from a newer agmsg is refused" {
  _on_duet
  run bash "$AB" restore
  [ "$status" -eq 10 ]
  bash "$AB" backup
  sed 's/^agmsg_version=.*/agmsg_version=1.10.0/' "$ROOT/g1.manifest" > "$ROOT/g1.new"
  cp "$ROOT/g1.manifest" "$BATS_TEST_TMPDIR/orig.manifest"
  mv "$ROOT/g1.new" "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 11 ]
  grep -q 'written by agmsg 1.10.0; install that version or newer' <<<"$output"
  sed 's/^agmsg_version=.*/agmsg_version=1.9.9/' "$BATS_TEST_TMPDIR/orig.manifest" > "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 0 ]
}

@test "nested actions: escrow-install running unlock backs up once, at the top-level action" {
  _on_duet
  source "$SCRIPTS/lib/duet-backup.sh"
  _inner() { agmsg_duet_run_then_backup "$SKILL_DIR" true; agmsg_duet_backup_after "$SKILL_DIR"; }
  agmsg_duet_run_then_backup "$SKILL_DIR" _inner
  [ "$(_gens)" -eq 1 ]
  # a child process of the action inherits the marker too
  agmsg_duet_run_then_backup "$SKILL_DIR" bash -c "source '$SCRIPTS/lib/duet-backup.sh'; agmsg_duet_run_then_backup '$SKILL_DIR' true"
  [ "$(_gens)" -eq 2 ]
}

@test "backup root: keyed by a per-install locator, so two installs never share a root" {
  source "$SCRIPTS/lib/duet-backup.sh"
  unset AGMSG_DUET_BACKUP_ROOT
  local a="$BATS_TEST_TMPDIR/a/.agents/skills/agmsg" b="$BATS_TEST_TMPDIR/b/.agents/skills/agmsg"
  mkdir -p "$a/run" "$b/run"
  local ra rb
  ra="$(agmsg_duet_backup_root "$a" create 2>/dev/null)"
  rb="$(agmsg_duet_backup_root "$b" create 2>/dev/null)"
  [ "$ra" != "$rb" ]
  printf '%s\n' "$ra" | grep -Eq '^/mnt/project-files/\.agmsg/agmsg/[0-9a-f]{16}$'
  [ "$(agmsg_duet_backup_root "$a")" = "$ra" ]
  [ "$(agmsg_duet_locator "$a")" = "${ra##*/}" ]
  # before a first backup there is no root to restore from
  mkdir -p "$BATS_TEST_TMPDIR/c/.agents/skills/agmsg/run"
  grep -q 'no locator yet' <<<"$(agmsg_duet_backup_root "$BATS_TEST_TMPDIR/c/.agents/skills/agmsg")"
}

@test "remote.sh: a command that fails keeps its status and is not backed up; every identity-changing subcommand goes through the helper" {
  _on_duet
  run bash "$SCRIPTS/remote.sh" forget nosuchteam
  [ "$status" -eq 1 ]
  [ "$(_gens)" -eq 0 ]
  local c
  for c in connect pull unlock escrow-install disconnect set-endpoint reapprove grant-add forget; do
    grep -qE "^  $c\) .*agmsg_duet_run_then_backup \"\\\$SKILL_DIR\" cmd_" "$SCRIPTS/remote.sh"
  done
  for c in generate import rotate; do
    grep -qE "^  $c\) .*agmsg_duet_run_then_backup \"\\\$SKILL_DIR\" cmd_" "$SCRIPTS/key.sh"
  done
}

@test "remote.sh status on claude-code-remote says when the last good backup was; elsewhere it says nothing about backups" {
  _on_duet
  run bash "$SCRIPTS/remote.sh" status
  [ "$status" -eq 0 ]
  grep -q '^Backup: none yet' <<<"$output"
  bash "$AB" backup
  run bash "$SCRIPTS/remote.sh" status
  grep -q '^Backup: last good at 20' <<<"$output"
  printf 'muse\n' > "$SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/remote.sh" status
  refute grep -q '^Backup:' <<<"$output"
}

@test "locator discovery: a folder is listed whatever its manifest says, with an unknown time when it cannot be read" {
  source "$SCRIPTS/lib/duet-backup.sh"
  export AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/base"
  local sk="$BATS_TEST_TMPDIR/home/.agents/skills/agmsg"
  mkdir -p "$sk" "$AGMSG_DUET_BACKUP_BASE/agmsg"/{aaaaaaaaaaaaaaaa,bbbbbbbbbbbbbbbb,cccccccccccccccc,dddddddddddddddd,eeeeeeeeeeeeeeee,not-a-locator}
  local b="$AGMSG_DUET_BACKUP_BASE/agmsg"
  printf 'format=1\nwritten=1700000000\n' > "$b/aaaaaaaaaaaaaaaa/g1.manifest"            # readable
  printf 'format=1\nwritten=garbage\n' > "$b/bbbbbbbbbbbbbbbb/g1.manifest"                # bad time
  : > "$b/cccccccccccccccc/g1.manifest"                                                   # empty manifest
  printf 'x\n' > "$b/dddddddddddddddd/g1.tgz"                                              # archive only
  printf 'x\n' > "$b/not-a-locator/g1.tgz"                                                 # not a locator folder
  run agmsg_duet_locators "$sk"
  [ "$status" -eq 0 ]
  grep -q '^aaaaaaaaaaaaaaaa 1700000000$' <<<"$output"
  grep -q '^bbbbbbbbbbbbbbbb unknown$' <<<"$output"
  grep -q '^cccccccccccccccc unknown$' <<<"$output"
  grep -q '^dddddddddddddddd unknown$' <<<"$output"
  refute grep -q 'eeeeeeeeeeeeeeee' <<<"$output"
  refute grep -q 'not-a-locator' <<<"$output"
  [ "$(agmsg_duet_when unknown)" = "unknown time" ]
}

@test "restore: a folder with only an archive, or an empty manifest, is refused with what is wrong, not treated as no backup" {
  _on_duet
  mkdir -p "$ROOT"
  printf 'x\n' > "$ROOT/g1.tgz"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'missing a file' <<<"$output"
  : > "$ROOT/g1.manifest"
  run bash "$AB" restore
  [ "$status" -eq 12 ]
  grep -q 'unreadable manifest' <<<"$output"
}

@test "remote.sh connect --help on a Duet install prints the usage and runs no backup" {
  _on_duet
  run bash "$SCRIPTS/remote.sh" connect --help
  [ "$status" -eq 0 ]
  echo "$output" | grep -q -- "--encrypted-only"
  [ "$(_gens)" -eq 0 ]
}

@test "backup: probe, two takers of one stale lock, repeated (temporary)" {
  _on_duet
  local i r1 r2 p1 p2 bad=0
  for i in $(seq 1 40); do
    command rm -rf "$ROOT"; mkdir -p "$ROOT/lock.d"
    printf '%s 999999 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$ROOT/lock.d/owner"
    PS4='+${EPOCHREALTIME} ' bash -x "$AB" backup >"$BATS_TEST_TMPDIR/t1.out" 2>&1 &
    p1=$!
    PS4='+${EPOCHREALTIME} ' bash -x "$AB" backup >"$BATS_TEST_TMPDIR/t2.out" 2>&1 &
    p2=$!
    r1=0; r2=0; wait "$p1" || r1=$?; wait "$p2" || r2=$?
    if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ]; then
      bad=$((bad + 1))
      echo "iteration $i: taker1 exit $r1, taker2 exit $r2"
      grep -E 'lock|takeover|owner|n=|again|tok=|judged|mkdir|rmdir|rm -f|cannot' "$BATS_TEST_TMPDIR/t1.out" | head -60 | sed 's/^/t1 /'
      grep -E 'lock|takeover|owner|n=|again|tok=|judged|mkdir|rmdir|rm -f|cannot' "$BATS_TEST_TMPDIR/t2.out" | head -60 | sed 's/^/t2 /'
      break
    fi
  done
  [ "$bad" -eq 0 ]
}

@test "backup: probe, is mkdir exclusive here (temporary)" {
  type -a mkdir
  echo "fs: $(df -T "$BATS_TEST_TMPDIR" | tail -1)"
  local i dbl=0 a b
  for i in $(seq 1 300); do
    rm -rf "$BATS_TEST_TMPDIR/x$i"
    ( mkdir "$BATS_TEST_TMPDIR/x$i" 2>/dev/null && echo ok > "$BATS_TEST_TMPDIR/a$i" ) &
    ( mkdir "$BATS_TEST_TMPDIR/x$i" 2>/dev/null && echo ok > "$BATS_TEST_TMPDIR/b$i" ) &
    wait
    if [ -f "$BATS_TEST_TMPDIR/a$i" ] && [ -f "$BATS_TEST_TMPDIR/b$i" ]; then dbl=$((dbl + 1)); fi
  done
  echo "double successes: $dbl of 300"
  [ "$dbl" -eq 0 ]
}
