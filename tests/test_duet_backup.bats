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

@test "backup: writes current with the manifest last, then rotates current to previous and reuses the old previous as next" {
  _on_duet
  run bash "$AB" backup
  [ "$status" -eq 0 ]
  [ -f "$ROOT/current/manifest" ]
  [ -f "$ROOT/current/state.tgz" ]
  [ -f "$ROOT/current/db/messages.db" ]
  [ ! -e "$ROOT/previous" ]
  grep -q '^agmsg_version=1.10.0-rc.2$' "$ROOT/current/manifest"
  run bash "$AB" backup
  [ "$status" -eq 0 ]
  [ -f "$ROOT/previous/manifest" ]
  [ -f "$ROOT/current/manifest" ]
  run bash "$AB" backup
  [ "$status" -eq 0 ]
  [ -f "$ROOT/previous/manifest" ]
  [ -f "$ROOT/current/manifest" ]
  [ -d "$ROOT/next" ]
  [ ! -e "$ROOT/spare" ]
  [ -s "$SKILL_DIR/run/duet-backup-last" ]
}

@test "backup: a copy that failed half way leaves current as it was" {
  _on_duet
  bash "$AB" backup
  local before; before="$(cat "$ROOT/current/manifest")"
  # a file where the copy needs a directory makes backup.sh stop before the swap
  mkdir -p "$ROOT/next"
  : > "$ROOT/next/db"
  run bash "$AB" backup
  [ "$status" -ne 0 ]
  [ "$(cat "$ROOT/current/manifest")" = "$before" ]
}

@test "trigger helper: a command that succeeds is followed by one backup, only on claude-code-remote" {
  _on_duet
  source "$SCRIPTS/lib/duet-backup.sh"
  agmsg_duet_run_then_backup "$SKILL_DIR" true
  [ -f "$ROOT/current/manifest" ]
  printf 'muse\n' > "$SKILL_DIR/run/install-terminal"
  command rm -f "$ROOT/current/manifest"
  agmsg_duet_run_then_backup "$SKILL_DIR" true
  [ ! -e "$ROOT/current/manifest" ]
}

@test "trigger helper: a failing command keeps its status, an exit inside it stays inside, and nothing is backed up" {
  _on_duet
  source "$SCRIPTS/lib/duet-backup.sh"
  run agmsg_duet_run_then_backup "$SKILL_DIR" bash -c 'exit 7'
  [ "$status" -eq 7 ]
  [ ! -e "$ROOT/current/manifest" ]
  _quits() { exit 5; }
  run agmsg_duet_run_then_backup "$SKILL_DIR" _quits
  [ "$status" -eq 5 ]
  [ ! -e "$ROOT/current/manifest" ]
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
  [ -f "$ROOT/current/manifest" ]
  command rm -f "$ROOT/current/manifest"
  run bash "$SCRIPTS/join.sh" duet bob claude-code "$BATS_TEST_TMPDIR/proj2"
  [ "$status" -eq 0 ]
  command rm -f "$ROOT/current/manifest"
  run bash "$SCRIPTS/rename.sh" duet bob robert
  [ "$status" -eq 0 ]
  [ -f "$ROOT/current/manifest" ]
  command rm -f "$ROOT/current/manifest"
  run bash "$SCRIPTS/leave.sh" duet robert
  [ "$status" -eq 0 ]
  [ -f "$ROOT/current/manifest" ]
  command rm -f "$ROOT/current/manifest"
  printf 'muse\n' > "$SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/join.sh" duet carol claude-code "$BATS_TEST_TMPDIR/proj3"
  [ "$status" -eq 0 ]
  [ ! -e "$ROOT/current/manifest" ]
}

@test "restore: the newest complete generation comes back, device keys included; a generation without a manifest is skipped" {
  _on_duet
  bash "$AB" backup
  printf 'key-two\n' > "$SKILL_DIR/run/device/age.key"
  bash "$AB" backup
  command rm -f "$ROOT/current/manifest"          # a torn swap: current is not whole
  command rm -f "$SKILL_DIR/run/device/age.key"
  command rm -f "$SKILL_DIR/db/messages.db"
  run bash "$AB" restore
  [ "$status" -eq 0 ]
  [ "$(cat "$SKILL_DIR/run/device/age.key")" = key-one ]
  [ "$(sqlite3 "$SKILL_DIR/db/messages.db" 'select x from t')" = 1 ]
}

@test "restore: nothing to restore is its own answer, and a backup from a newer agmsg is refused" {
  _on_duet
  run bash "$AB" restore
  [ "$status" -eq 10 ]
  bash "$AB" backup
  printf 'format=1\nagmsg_version=1.10.0\nwritten=1\n' > "$ROOT/current/manifest"
  run bash "$AB" restore
  [ "$status" -eq 11 ]
  grep -q 'written by agmsg 1.10.0; install that version or newer' <<<"$output"
  printf 'format=1\nagmsg_version=1.9.9\nwritten=1\n' > "$ROOT/current/manifest"
  run bash "$AB" restore
  [ "$status" -eq 0 ]
}

@test "backup root: one function names it, and the environment overrides it" {
  source "$SCRIPTS/lib/duet-backup.sh"
  unset AGMSG_DUET_BACKUP_ROOT
  [ "$(agmsg_duet_backup_root /x/.agents/skills/agmsg)" = /mnt/project-files/.agmsg/agmsg ]
  [ "$(agmsg_duet_backup_root /x/.agents/skills/side)" = /mnt/project-files/.agmsg/side ]
}

@test "remote.sh: a command that fails keeps its status and is not backed up; every identity-changing subcommand goes through the helper" {
  _on_duet
  run bash "$SCRIPTS/remote.sh" forget nosuchteam
  [ "$status" -eq 1 ]
  [ ! -e "$ROOT/current/manifest" ]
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
