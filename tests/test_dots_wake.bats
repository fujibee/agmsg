#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
# dots-wake.sh: what a Dot runs at every scheduled check. The tests play the
# agent: a directory stands for the Library, and the agent copies the bundle
# named by a backup line into it, or out of it for a restore.

load test_helper

setup() {
  setup_test_env
  export AGMSG_PLUGIN_DIRS=""
  LIB="$BATS_TEST_TMPDIR/library"
  mkdir -p "$LIB"
  A="$TEST_SKILL_DIR"
  mkdir -p "$A/run"
  printf 'dots\n' > "$A/run/install-terminal"
  echo 1.10.0-rc.9 > "$A/VERSION"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
}

teardown() { teardown_test_env; }

wake() { env SKILL_DIR="${SK:-$A}" bash "${SK:-$A}/scripts/dots-wake.sh" "$@"; }

# a second install: a fresh computer after a reset (scripts present, no state)
_fresh_install() {
  SK="$BATS_TEST_TMPDIR/second"
  mkdir -p "$SK/scripts" "$SK/db" "$SK/teams" "$SK/run"
  cp -R "$A/scripts/." "$SK/scripts/"
  printf 'dots\n' > "$SK/run/install-terminal"
  echo 1.10.0-rc.9 > "$SK/VERSION"
}

# do a first start through the first confirmed backup and the active locator line
_first_start() {
  run wake
  [ "$status" -eq 0 ]
  LOC="$(sed -n 's/.*agmsg locator: \([0-9a-f]\{16\}\) (initializing).*/\1/p' <<<"$output")"
  [ -n "$LOC" ]
  run wake --locator-saved
  [ "$status" -eq 0 ]
  _upload "$output"
  run wake --uploaded "$ID"
  grep -q "(active)" <<<"$output"
  run wake --locator-saved
  [ "$output" = ready ]
}

# play the agent on a backup line: copy the file into the Library, remember its id
_upload() {
  local line="$1" path
  grep -q '^backup: upload ' <<<"$line"
  path="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$line")"
  [ -f "$path" ]
  cp "$path" "$LIB/"
  ID="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$line")"
  [ -n "$ID" ]
}

@test "first start: locator line, then the first backup, then the active locator line, and only then ready; no approval before" {
  run wake
  [ "$status" -eq 0 ]
  grep -q '^locator: put "agmsg locator: [0-9a-f]\{16\} (initializing)"' <<<"$output"
  [ -d "$A/run/device" ]
  # not before the first upload is confirmed and the locator is saved as active
  run bash -c "source '$A/scripts/lib/duet-backup.sh'; agmsg_dots_gate '$A'"
  [ "$status" -eq 1 ]
  grep -q 'has not uploaded its first backup' <<<"$output"
  run wake --locator-saved
  [ "$status" -eq 0 ]
  grep -q '^backup: upload .*agmsg-state-[0-9a-f]\{16\}-g1-[0-9a-f]\{8\}\.tgz to the Library as agmsg-state-' <<<"$output"
  local again="$output"
  run wake
  [ "$output" = "$again" ]
  _upload "$again"
  run wake --uploaded deadbeef
  [ "$status" -ne 0 ]
  run wake --uploaded "$ID"
  grep -q '^locator: put "agmsg locator: [0-9a-f]\{16\} (active)"' <<<"$output"
  run bash -c "source '$A/scripts/lib/duet-backup.sh'; agmsg_dots_gate '$A'"
  [ "$status" -eq 1 ]
  run wake --locator-saved
  [ "$output" = ready ]
  run bash -c "source '$A/scripts/lib/duet-backup.sh'; agmsg_dots_gate '$A'"
  [ "$status" -eq 0 ]
}

@test "remote.sh connect and pull refuse before the first backup is uploaded" {
  run wake
  run env SKILL_DIR="$A" bash "$A/scripts/remote.sh" pull --endpoint https://example.invalid someteam
  [ "$status" -eq 1 ]
  grep -q 'has not uploaded its first backup' <<<"$output"
  run env SKILL_DIR="$A" bash "$A/scripts/remote.sh" connect --endpoint https://example.invalid someteam
  [ "$status" -eq 1 ]
  grep -q 'has not uploaded its first backup' <<<"$output"
}

@test "wake: nothing changed is ready; a change asks for a backup, again until it is confirmed; a join then the ready word" {
  _first_start
  run wake
  [ "$output" = ready ]
  run wake
  [ "$output" = ready ]
  printf 'host\n' > "$A/run/device-machine-name"
  run wake
  grep -q '^backup: upload .*-g2-' <<<"$output"
  local pending="$output"
  run wake
  [ "$output" = "$pending" ]
  _upload "$pending"
  run wake --uploaded "$ID"
  [ "$output" = ready ]
  # a join: the roster file appears, the next backup is taken, and the word moves to ready
  mkdir -p "$A/teams/t1"
  printf '{"name":"t1"}\n' > "$A/teams/t1/config.json"
  run wake --after-change
  grep -q '^backup: upload .*-g3-' <<<"$output"
  _upload "$output"
  run wake --uploaded "$ID"
  grep -q '(ready)' <<<"$output"
  run wake --locator-saved
  [ "$output" = ready ]
}

@test "after-change: silent when nothing changed, the backup line when something did; join ends with it on a Dot" {
  _first_start
  run wake --after-change
  [ "$status" -eq 0 ]
  [ "$output" = "" ]
  run bash "$A/scripts/join.sh" t2 alice claude-code "$BATS_TEST_TMPDIR/proj"
  [ "$status" -eq 0 ]
  grep -q '^backup: upload ' <<<"$output"
}

@test "old generations: the agent is told which to delete once a newer one is confirmed" {
  _first_start
  local i
  for i in 1 2 3; do
    printf 'h%s\n' "$i" > "$A/run/device-machine-name"
    run wake
    _upload "$output"
    run wake --uploaded "$ID"
  done
  grep -q '^delete from the Library (older generations): .*-g1-' <<<"$output"
}

@test "restore on a fresh computer: list, pick, confirm, restore; the same keys and the recorded terminal come back and the next wake is ready" {
  _first_start
  printf 'host\n' > "$A/run/device-machine-name"
  run wake
  _upload "$output"
  run wake --uploaded "$ID"
  local keys_before; keys_before="$(cat "$A/run/device/"* 2>/dev/null | cksum)"
  _fresh_install
  run wake --locator "$LOC" --state ready
  grep -q "^list: list the Library files named agmsg-state-$LOC-\*" <<<"$output"
  run wake --locator "$LOC" --state ready --listing $(ls "$LIB")
  grep -q '^restore: download agmsg-state-.*-g2-' <<<"$output"
  local pick; pick="$(sed -n 's/^restore: download \([^ ]*\) from.*/\1/p' <<<"$output")"
  # without the confirmation nothing moves
  run wake --locator "$LOC" --state ready --restore "$LIB/$pick"
  grep -q 'confirm that no file for locator' <<<"$output"
  [ ! -e "$SK/run/device" ]
  run wake --locator "$LOC" --state ready --restore "$LIB/$pick" --newest-confirmed
  [ "$status" -eq 0 ]
  grep -q '^restored generation 2' <<<"$output"
  [ "$(cat "$SK/run/device/"* 2>/dev/null | cksum)" = "$keys_before" ]
  [ "$(cat "$SK/run/device-machine-name")" = host ]
  [ "$(cat "$SK/run/install-terminal")" = dots ]
  run wake
  [ "$output" = ready ]
}

@test "the three cases: a failed listing is retried, an empty one while initializing restarts the first start with the same locator, an empty one once active is a stated key loss and a new machine" {
  _fresh_install
  run wake --listing-failed
  grep -q 'could not be listed or fetched from the Library; nothing was changed' <<<"$output"
  [ ! -e "$SK/run/device" ]
  local loc=0123456789abcdef
  run wake --locator "$loc" --state initializing --listing
  grep -q "^backup: upload .*agmsg-state-$loc-g1-" <<<"$output"
  [ -d "$SK/run/device" ]
  # a different install: empty listing, the instruction says active
  SK="$BATS_TEST_TMPDIR/third"
  mkdir -p "$SK/scripts" "$SK/db" "$SK/teams" "$SK/run"
  cp -R "$A/scripts/." "$SK/scripts/"
  printf 'dots\n' > "$SK/run/install-terminal"
  echo 1.10.0-rc.9 > "$SK/VERSION"
  run wake --locator "$loc" --state active --listing
  grep -q 'gone from the Library; this Dot comes back as a new machine' <<<"$output"
  refute grep -q "$loc" <<<"$output"
  grep -q '(initializing)' <<<"$output"
}

@test "restore refuses: a bundle from a newer agmsg, a damaged payload, another locator, each leaving the install untouched" {
  _first_start
  cp "$LIB"/*.tgz "$BATS_TEST_TMPDIR/good.tgz"
  _fresh_install
  # newer agmsg: repack with a newer version in the manifest
  mkdir -p "$BATS_TEST_TMPDIR/x"
  tar -xzf "$BATS_TEST_TMPDIR/good.tgz" -C "$BATS_TEST_TMPDIR/x"
  sed 's/^agmsg_version=.*/agmsg_version=9.0.0/' "$BATS_TEST_TMPDIR/x/manifest" > "$BATS_TEST_TMPDIR/x/manifest.new"
  mv "$BATS_TEST_TMPDIR/x/manifest.new" "$BATS_TEST_TMPDIR/x/manifest"
  tar -czf "$BATS_TEST_TMPDIR/newer.tgz" -C "$BATS_TEST_TMPDIR/x" manifest payload.tgz
  run --separate-stderr wake --locator "$LOC" --state ready --restore "$BATS_TEST_TMPDIR/newer.tgz" --newest-confirmed
  [ "$status" -eq 1 ]
  grep -q 'written by agmsg 9.0.0; install that version or newer, then run the check again' <<<"$stderr"
  [ ! -e "$SK/run/device" ]
  # damaged payload
  head -c 40 "$BATS_TEST_TMPDIR/x/payload.tgz" > "$BATS_TEST_TMPDIR/x/payload.cut"
  mv "$BATS_TEST_TMPDIR/x/payload.cut" "$BATS_TEST_TMPDIR/x/payload.tgz"
  sed 's/^agmsg_version=.*/agmsg_version=1.10.0-rc.9/' "$BATS_TEST_TMPDIR/x/manifest" > "$BATS_TEST_TMPDIR/x/manifest.new"
  mv "$BATS_TEST_TMPDIR/x/manifest.new" "$BATS_TEST_TMPDIR/x/manifest"
  tar -czf "$BATS_TEST_TMPDIR/cut.tgz" -C "$BATS_TEST_TMPDIR/x" manifest payload.tgz
  run --separate-stderr wake --locator "$LOC" --state ready --restore "$BATS_TEST_TMPDIR/cut.tgz" --newest-confirmed
  [ "$status" -eq 1 ]
  grep -q 'could not be restored: the bundle is damaged' <<<"$stderr"
  [ ! -e "$SK/run/device" ]
  # another locator
  run --separate-stderr wake --locator 0000000000000000 --state ready --restore "$BATS_TEST_TMPDIR/good.tgz" --newest-confirmed
  [ "$status" -eq 1 ]
  grep -q 'belongs to another locator' <<<"$stderr"
  [ ! -e "$SK/run/device" ]
}

@test "restore onto a computer that already holds newer state says so and keeps it" {
  _first_start
  cp "$LIB"/*.tgz "$BATS_TEST_TMPDIR/g1.tgz"
  printf 'h\n' > "$A/run/device-machine-name"
  run wake
  _upload "$output"
  run wake --uploaded "$ID"
  run wake --locator "$LOC" --state ready --restore "$BATS_TEST_TMPDIR/g1.tgz" --newest-confirmed
  grep -q 'already holds newer state (generation 2)' <<<"$output"
  [ "$(cat "$A/run/device-machine-name")" = h ]
}

@test "forks: of two bundles of one generation the larger snapshot id is kept and the other listed for deletion; one plain line says so" {
  _first_start
  local n; n="$(ls "$LIB")"
  local base="${n%-*}"
  _fresh_install
  run wake --locator "$LOC" --state ready --listing "$n" "$base-ffffffff.tgz" "$base-00000001.tgz"
  grep -q 'a parallel change was merged: kept .*-ffffffff.tgz' <<<"$output"
  grep -q '^restore: download .*-ffffffff.tgz' <<<"$output"
}

@test "a second check while one runs does nothing, and says so; after-change stays silent" {
  _first_start
  mkdir -p "$A/run/dots-wake.lock"
  sleep 30 &
  local holder=$!
  printf '%s\n' "$holder" > "$A/run/dots-wake.lock/pid"
  run wake
  [ "$status" -eq 0 ]
  grep -q 'another check is running' <<<"$output"
  run wake --after-change
  [ "$output" = "" ]
  kill "$holder"
  wait "$holder" 2>/dev/null || true
  run wake
  [ "$output" = ready ]
}

@test "an install not recorded as dots is refused" {
  printf 'muse\n' > "$A/run/install-terminal"
  run --separate-stderr wake
  [ "$status" -eq 1 ]
  grep -q 'not recorded as a Dots install' <<<"$stderr"
}
