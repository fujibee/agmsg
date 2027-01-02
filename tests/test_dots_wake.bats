#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
# dots-wake.sh: what a Dot runs at every scheduled check. The tests play the
# agent: a directory stands for the Library, and the agent copies the bundle
# named by a backup line into it, or out of it for a restore.

load test_helper

setup() {
  setup_test_env
  DOTS_TAR_GATE=""
  DOTS_LOCK_TEST_PID=""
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

teardown() {
  if [ -n "${DOTS_TAR_GATE:-}" ]; then
    : > "$DOTS_TAR_GATE.go"
    [ -z "${DOTS_LOCK_TEST_PID:-}" ] || wait "$DOTS_LOCK_TEST_PID" 2>/dev/null || true
  fi
  teardown_test_env
}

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

@test "after-change on a Dot with no backup yet says it skipped and names the bare run" {
  run wake --after-change
  [ "$status" -eq 0 ]
  grep -q '^skipped: this Dot has no backup yet; run: bash .*/scripts/dots-wake.sh and do what it says$' <<<"$output"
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

@test "old generations: each older generation is named for deletion once, not again at the next upload" {
  _first_start
  local i out3 out4
  for i in 2 3 4; do
    printf 'h%s\n' "$i" > "$A/run/device-machine-name"
    run wake
    _upload "$output"
    run wake --uploaded "$ID"
    [ "$i" = 3 ] && out3="$output"
    [ "$i" = 4 ] && out4="$output"
  done
  grep -q '^delete from the Library (older generations): .*-g1-' <<<"$out3"
  grep -q '^delete from the Library (older generations): .*-g2-' <<<"$out4"
  refute grep -q -- '-g1-' <<<"$out4"
}

@test "the bundle is private to its user, like the files beside it" {
  run wake
  run wake --locator-saved
  local path; path="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$output")"
  [ "$(ls -l "$path" | cut -c1-10)" = "-rw-------" ]
  [ "$(ls -l "$A/run/dots/pending" | cut -c1-10)" = "-rw-------" ]
}

@test "a change that only sits in a WAL file is seen: an open writer with no checkpoint still makes the next check ask for a backup" {
  _mk_store "$A/db/teams/t/messages.db"
  _first_start
  cat > "$BATS_TEST_TMPDIR/writer.py" <<'PY'
import os, sqlite3, sys, time
c = sqlite3.connect(sys.argv[1])
c.execute("pragma journal_mode=wal")
c.execute("pragma wal_autocheckpoint=0")
c.execute("insert into events(type,id,team,from_agent,to_agent,body,at) values('message_sent','w1','t','a','b','wal only','2026-01-03T00:00:00Z')")
c.commit()
open(sys.argv[2], "w").write("ok")
while not os.path.exists(sys.argv[3]):
    time.sleep(0.05)
PY
  python3 -I "$BATS_TEST_TMPDIR/writer.py" "$A/db/teams/t/messages.db" "$BATS_TEST_TMPDIR/written" "$BATS_TEST_TMPDIR/done" &
  local w=$!
  local n=0
  while [ ! -e "$BATS_TEST_TMPDIR/written" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -e "$BATS_TEST_TMPDIR/written" ]
  run wake
  : > "$BATS_TEST_TMPDIR/done"
  wait "$w"
  grep -q '^backup: upload ' <<<"$output"
  _unpack_bundle "$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$output")" "$BATS_TEST_TMPDIR/u"
  [ "$(sqlite3 "$BATS_TEST_TMPDIR/u/p/db/teams/t/messages.db" "select count(*) from events where id='w1'")" = 1 ]
}

@test "a snapshot that fails leaves the change visible: the next check asks again with nothing written in between" {
  _first_start
  printf 'changed\n' > "$A/run/device-machine-name"
  local f
  for f in "$A"/run/device/*; do chmod 000 "$f"; done
  run --separate-stderr wake
  [ "$status" -ne 0 ]
  grep -q 'could not collect' <<<"$stderr"
  for f in "$A"/run/device/*; do chmod 600 "$f"; done
  run wake
  grep -q '^backup: upload ' <<<"$output"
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
  grep -q 'already holds this state (generation 2) or newer' <<<"$output"
  [ "$(cat "$A/run/device-machine-name")" = h ]
}

@test "forks: two bundles of one generation are both asked for, so the manifest decides, not the name" {
  _first_start
  local n; n="$(ls "$LIB")"
  local base="${n%-*}"
  _fresh_install
  run wake --locator "$LOC" --state ready --listing "$n" "$base-ffffffff.tgz" "$base-00000001.tgz"
  grep -q 'two or more computers made generation 1. Download every one of: ' <<<"$output"
}

@test "a second check while one runs does nothing, and says so; after-change stays silent" {
  _first_start
  mkdir -p "$A/run/dots-wake.lock"
  sleep 30 &
  local holder=$!
  printf '%s %s 1234 %s\n' "$(_host_of)" "$holder" "$(date +%s)" > "$A/run/dots-wake.lock/owner"
  run wake
  [ "$status" -eq 0 ]
  grep -q 'another check is running' <<<"$output"
  run wake --after-change
  [ "$output" = "" ]
  kill "$holder"
  wait "$holder" 2>/dev/null || true
  run wake
  [ "$output" = ready ]
  [ ! -e "$A/run/dots-wake.lock" ]
}

_host_of() {
  local boot=""
  { IFS= read -r boot < /proc/sys/kernel/random/boot_id; } 2>/dev/null || true
  printf '%s/%s\n' "${HOSTNAME:-host}" "${boot:-noboot}"
}

@test "the lock: a dead holder is taken over, an owner-less lock only once it is a minute old, a foreign host's lock is kept, and many simultaneous checks never run at once" {
  _first_start
  mkdir -p "$A/run/dots-wake.lock"
  printf '%s 999999 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$A/run/dots-wake.lock/owner"
  run wake
  [ "$output" = ready ]
  # an owner-less lock is kept while new, recovered once old
  mkdir -p "$A/run/dots-wake.lock"
  run wake
  grep -q 'another check is running' <<<"$output"
  touch -t 200001010000 "$A/run/dots-wake.lock"
  run wake
  [ "$output" = ready ]
  # a lock from another host is never judged by its pid
  mkdir -p "$A/run/dots-wake.lock"
  printf 'otherhost/otherboot %s 1234 %s\n' "$$" "$(date +%s)" > "$A/run/dots-wake.lock/owner"
  run wake
  grep -q 'another check is running' <<<"$output"
  [ -f "$A/run/dots-wake.lock/owner" ]
  command rm -f "$A/run/dots-wake.lock/owner"
  rmdir "$A/run/dots-wake.lock"
  # several checks at once over a stale lock: whoever runs, the lines name one snapshot
  printf 'm\n' > "$A/run/device-machine-name"
  mkdir -p "$A/run/dots-wake.lock"
  printf '%s 999999 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$A/run/dots-wake.lock/owner"
  # Wait for these six by pid: under a per-test timeout bats keeps its own background watcher, and a
  # bare wait would wait for that too, until the timeout fires.
  local i pids=()
  for i in 1 2 3 4 5 6; do ( env SKILL_DIR="$A" bash "$A/scripts/dots-wake.sh" > "$BATS_TEST_TMPDIR/out.$i" 2>&1 ) & pids+=($!); done
  for i in "${pids[@]}"; do wait "$i" || true; done
  local ids; ids="$(cat "$BATS_TEST_TMPDIR"/out.* | sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' | sort -u | wc -l | tr -d ' ')"
  [ "$ids" -eq 1 ]
  [ ! -e "$A/run/dots-wake.lock" ]
}

@test "the lock: a holder this user may not signal is alive, so its lock is kept" {
  _first_start
  mkdir -p "$A/run/dots-wake.lock"
  # pid 1 exists on every host; a signal to it from another user is refused (EPERM), which says it
  # is there. A plain kill -0 read that as gone and took the lock from a live holder.
  printf '%s 1 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$A/run/dots-wake.lock/owner"
  run wake
  [ "$status" -eq 0 ]
  grep -q 'another check is running' <<<"$output"
  [ -f "$A/run/dots-wake.lock/owner" ]
}

@test "an install not recorded as dots is refused" {
  printf 'muse\n' > "$A/run/install-terminal"
  run --separate-stderr wake
  [ "$status" -eq 1 ]
  grep -q 'not recorded as a Dots install' <<<"$stderr"
}

# --- the message store in a bundle, and the resend after a fork ---------------------

# A store with the tables the slim copy and the resend read, built from the product's own DDL
# for events, read_cursors, the legacy table and the sync tables.
_mk_store() {   # <path>
  mkdir -p "$(dirname "$1")"
  sqlite3 "$1" "
CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL, id TEXT NOT NULL, team TEXT, from_agent TEXT, to_agent TEXT, body TEXT, msg_id TEXT, agent TEXT, at TEXT NOT NULL, legacy_id INTEGER);
CREATE TABLE read_cursors (team TEXT NOT NULL, agent TEXT NOT NULL, local_position INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(team, agent));
CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, team TEXT NOT NULL, from_agent TEXT NOT NULL, to_agent TEXT NOT NULL, body TEXT NOT NULL, created_at TEXT NOT NULL DEFAULT 'x', read_at TEXT);
CREATE TABLE sync_bindings (local_team TEXT NOT NULL, server_instance_id TEXT NOT NULL, remote_team_id TEXT NOT NULL, protocol_version INTEGER NOT NULL, driver_generation TEXT NOT NULL, push_cursor INTEGER NOT NULL DEFAULT 0, transport_cursor TEXT NOT NULL DEFAULT '0', PRIMARY KEY(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation));
CREATE TABLE sync_messages (local_team TEXT NOT NULL, server_instance_id TEXT NOT NULL, remote_team_id TEXT NOT NULL, protocol_version INTEGER NOT NULL, driver_generation TEXT NOT NULL, local_position INTEGER NOT NULL, local_id TEXT NOT NULL, wire_id TEXT NOT NULL, envelope_v INTEGER NOT NULL, cipher TEXT NOT NULL, key_id TEXT, blob TEXT NOT NULL, server_seq TEXT, direction TEXT NOT NULL CHECK(direction IN ('push','pull')), PRIMARY KEY(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,local_position), UNIQUE(server_instance_id,remote_team_id,protocol_version,wire_id));
INSERT INTO sync_bindings VALUES ('t','s1','r1',1,'gen-x',0,'4');
-- 1: read and on the server; 2: unread and on the server; 3: sent by this machine and acknowledged
INSERT INTO events(type,id,team,from_agent,to_agent,body,at,legacy_id) VALUES ('message_sent','e1','t','bob','alice','read body','2026-01-01T00:00:01Z',1);
INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','e2','t','bob','alice','unread body','2026-01-01T00:00:02Z');
INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','e3','t','alice','bob','acked body','2026-01-01T00:00:03Z');
INSERT INTO messages(team,from_agent,to_agent,body,read_at) VALUES ('t','bob','alice','read body','x');
INSERT INTO read_cursors VALUES ('t','alice',1);
INSERT INTO sync_messages VALUES ('t','s1','r1',1,'gen-x',1,'e1','w1',1,'none',NULL,'blob-1','10','pull');
INSERT INTO sync_messages VALUES ('t','s1','r1',1,'gen-x',2,'e2','w2',1,'none',NULL,'blob-2','11','pull');
INSERT INTO sync_messages VALUES ('t','s1','r1',1,'gen-x',3,'e3','w3',1,'none',NULL,'blob-3','12','push');
UPDATE sync_bindings SET push_cursor=3;
"
}

_unpack_bundle() {   # <bundle> <dir>
  mkdir -p "$2"
  tar -xzf "$1" -C "$2"
  mkdir -p "$2/p"
  tar -xzf "$2/payload.tgz" -C "$2/p"
}

@test "the bundle holds a slim copy of a message store: read and synced bodies and their envelopes are blanked, unread, unsent, cursors, bindings and wire ids stay" {
  _mk_store "$A/db/teams/t/messages.db"
  sqlite3 "$A/db/teams/t/messages.db" "INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','e4','t','alice','bob','queued body','2026-01-01T00:00:04Z');"
  _first_start
  _unpack_bundle "$LIB"/*.tgz "$BATS_TEST_TMPDIR/u"
  local s="$BATS_TEST_TMPDIR/u/p/db/teams/t/messages.db"
  [ -f "$s" ]
  [ "$(sqlite3 "$s" "select body from events where id='e1'")" = "" ]
  [ "$(sqlite3 "$s" "select body from events where id='e2'")" = "unread body" ]
  [ "$(sqlite3 "$s" "select body from events where id='e3'")" = "acked body" ]
  [ "$(sqlite3 "$s" "select body from events where id='e4'")" = "queued body" ]
  [ "$(sqlite3 "$s" "select body from messages where id=1")" = "" ]
  [ "$(sqlite3 "$s" "select blob from sync_messages where wire_id='w1'")" = "" ]
  [ "$(sqlite3 "$s" "select blob from sync_messages where wire_id='w2'")" = "blob-2" ]
  [ "$(sqlite3 "$s" "select count(*) from sync_messages")" = 3 ]
  [ "$(sqlite3 "$s" "select push_cursor||'/'||transport_cursor from sync_bindings")" = "3/4" ]
  [ "$(sqlite3 "$s" "select local_position from read_cursors")" = 1 ]
}

@test "a store with no sync tables (nothing is on a server) keeps every body" {
  sqlite3 "$A/db/local.db" "CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL, id TEXT NOT NULL, team TEXT, from_agent TEXT, to_agent TEXT, body TEXT, msg_id TEXT, agent TEXT, at TEXT NOT NULL, legacy_id INTEGER); INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','e1','t','a','b','local only','2026-01-01T00:00:01Z');"
  _first_start
  _unpack_bundle "$LIB"/*.tgz "$BATS_TEST_TMPDIR/u"
  [ "$(sqlite3 "$BATS_TEST_TMPDIR/u/p/db/local.db" "select body from events")" = "local only" ]
}

@test "a restore brings the slim store back and the next wake has nothing to back up" {
  _mk_store "$A/db/teams/t/messages.db"
  _first_start
  _fresh_install
  run wake --locator "$LOC" --state ready --restore "$LIB"/*.tgz --newest-confirmed
  [ "$status" -eq 0 ]
  local s="$SK/db/teams/t/messages.db"
  [ "$(sqlite3 "$s" "select body from events where id='e2'")" = "unread body" ]
  run wake
  [ "$output" = ready ]
}

# A fork: two computers of one locator each made generation 2. The one with the larger snapshot
# id wins; the other held a message that was prepared (it has a wire id) but not acknowledged,
# one with no wire id yet, and one whose wire id the winner already knows.
_fork() {
  _mk_store "$A/db/teams/t/messages.db"
  _first_start
  cp "$LIB"/*.tgz "$BATS_TEST_TMPDIR/g1.tgz"
  BASE="$A"
  # computer X (this install): an unacknowledged message with its wire id, one never prepared, one the winner knows
  sqlite3 "$A/db/teams/t/messages.db" "
INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','x1','t','alice','bob','prepared body','2026-01-02T00:00:01Z');
INSERT INTO sync_messages VALUES ('t','s1','r1',1,'gen-x',4,'x1','wx1',1,'none',NULL,'blob-x1',NULL,'push');
INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','x2','t','alice','bob','never prepared','2026-01-02T00:00:02Z');
INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','x3','t','alice','bob','known elsewhere','2026-01-02T00:00:03Z');
INSERT INTO sync_messages VALUES ('t','s1','r1',1,'gen-x',6,'x3','wx3',1,'none',NULL,'blob-x3',NULL,'push');"
  run wake --after-change
  local nx; nx="$(sed -n 's/.*as \(agmsg-state-[^ ,]*\.tgz\),.*/\1/p' <<<"$output")"
  [ -n "$nx" ]
  NX="$nx"
  cp "$TMPDIR/$nx" "$BATS_TEST_TMPDIR/dropped.tgz"
  # computer Y (a restore of g1 elsewhere) made its own change a second later, and already has wire id wx3 acknowledged
  sleep 1
  SKY="$BATS_TEST_TMPDIR/y"
  SK="$SKY"
  mkdir -p "$SKY/scripts" "$SKY/db" "$SKY/teams" "$SKY/run"
  cp -R "$A/scripts/." "$SKY/scripts/"
  printf 'dots\n' > "$SKY/run/install-terminal"
  echo 1.10.0-rc.9 > "$SKY/VERSION"
  run wake --locator "$LOC" --state ready --restore "$BATS_TEST_TMPDIR/g1.tgz" --newest-confirmed
  [ "$status" -eq 0 ]
  sqlite3 "$SKY/db/teams/t/messages.db" "
INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','y1','t','alice','bob','y own','2026-01-02T00:00:09Z');
INSERT INTO sync_messages VALUES ('t','s1','r1',1,'gen-x',4,'y1','wx3',1,'none',NULL,'blob-y',NULL,'push');"
  run wake --after-change
  local ny; ny="$(sed -n 's/.*as \(agmsg-state-[^ ,]*\.tgz\),.*/\1/p' <<<"$output")"
  NY="$ny"
  cp "$TMPDIR/$ny" "$BATS_TEST_TMPDIR/winner.tgz"
  SK=""
}

@test "forks: the dropped bundle's unsent messages are copied with their own wire ids, one whose wire id is known is skipped, one never prepared is listed" {
  _fork
  local third="$BATS_TEST_TMPDIR/third"
  SK="$third"
  mkdir -p "$third/scripts" "$third/db" "$third/teams" "$third/run"
  cp -R "$A/scripts/." "$third/scripts/"
  printf 'dots\n' > "$third/run/install-terminal"
  echo 1.10.0-rc.9 > "$third/VERSION"
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/agmsg-state-$LOC-g2-ffffffff.tgz"
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/agmsg-state-$LOC-g2-00000001.tgz"
  run wake --locator "$LOC" --state ready --listing "agmsg-state-$LOC-g2-ffffffff.tgz" "agmsg-state-$LOC-g2-00000001.tgz"
  grep -q 'two or more computers made generation 2. Download every one of: ' <<<"$output"
  # the winner is the later one by its manifest, whatever the names say (here the larger id is on the loser)
  run wake --locator "$LOC" --state ready --restore "$LIB/agmsg-state-$LOC-g2-ffffffff.tgz" "$LIB/agmsg-state-$LOC-g2-00000001.tgz" --newest-confirmed
  grep -q 'a parallel change was merged: kept agmsg-state-' <<<"$output"
  grep -q '^restored generation 2' <<<"$output"
  grep -q "^resend: download agmsg-state-$LOC-g2-" <<<"$output"
  local s="$third/db/teams/t/messages.db"
  [ "$(sqlite3 "$s" "select count(*) from events where id='x1'")" = 0 ]
  run wake --locator "$LOC" --resend "$LIB/agmsg-state-$LOC-g2-ffffffff.tgz"
  [ "$status" -eq 0 ]
  grep -q 'resent 1 message(s) from the merged bundle with their own ids' <<<"$output"
  # x1 is here with its original wire id and no server sequence; x3 (wire id known) and x2 (no wire id) are not
  [ "$(sqlite3 "$s" "select body from events where id='x1'")" = "prepared body" ]
  [ "$(sqlite3 "$s" "select wire_id||'/'||ifnull(server_seq,'null')||'/'||direction from sync_messages where local_id='x1'")" = "wx1/null/push" ]
  [ "$(sqlite3 "$s" "select count(*) from events where id in ('x2','x3')")" = 0 ]
  [ "$(sqlite3 "$s" "select count(*) from sync_messages where wire_id='wx3'")" = 1 ]
  # the new row's position is the new event's seq
  [ "$(sqlite3 "$s" "select count(*) from sync_messages m join events e on e.seq=m.local_position where m.wire_id='wx1' and e.id='x1'")" = 1 ]
  run wake --status
  grep -q 'x2 to bob' <<<"$output"
  grep -q 'NOT resent' <<<"$output"
  # asking again changes nothing
  run wake --locator "$LOC" --resend "$LIB/agmsg-state-$LOC-g2-ffffffff.tgz"
  grep -q 'nothing is waiting to be resent' <<<"$output"
  [ "$(sqlite3 "$s" "select count(*) from events where id='x1'")" = 1 ]
}

@test "forks: after the resend the next backup records the resolved bundle, and only after it is confirmed is the dropped bundle named for deletion" {
  _fork
  local third="$BATS_TEST_TMPDIR/third"
  SK="$third"
  mkdir -p "$third/scripts" "$third/db" "$third/teams" "$third/run"
  cp -R "$A/scripts/." "$third/scripts/"
  printf 'dots\n' > "$third/run/install-terminal"
  echo 1.10.0-rc.9 > "$third/VERSION"
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/agmsg-state-$LOC-g2-ffffffff.tgz"
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/agmsg-state-$LOC-g2-00000001.tgz"
  run wake --locator "$LOC" --state ready --listing "agmsg-state-$LOC-g2-00000001.tgz" "agmsg-state-$LOC-g2-ffffffff.tgz"
  run wake --locator "$LOC" --state ready --restore "$LIB/agmsg-state-$LOC-g2-ffffffff.tgz" "$LIB/agmsg-state-$LOC-g2-00000001.tgz" --newest-confirmed
  run wake --locator "$LOC" --resend "$LIB/agmsg-state-$LOC-g2-ffffffff.tgz"
  grep -q '^backup: upload ' <<<"$output"
  local line; line="$(grep '^backup: upload ' <<<"$output")"
  local path; path="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$line")"
  local id; id="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$line")"
  _unpack_bundle "$path" "$BATS_TEST_TMPDIR/u"
  grep -q '^resolved=' "$BATS_TEST_TMPDIR/u/manifest"
  grep -q '^resolved=.*[0-9a-f]\{8\}' "$BATS_TEST_TMPDIR/u/manifest"
  run wake --uploaded "$id"
  grep -q "delete from the Library (older generations): .*agmsg-state-$LOC-g2-[0-9a-f]\{8\}.tgz" <<<"$output"
}

@test "a late arrival: a bundle off this computer's line, found later in the Library, is a fork too: resent, resolved, collected after the next confirmed upload, and not flagged again" {
  _fork
  local third="$BATS_TEST_TMPDIR/third"
  SK="$third"
  mkdir -p "$third/scripts" "$third/db" "$third/teams" "$third/run"
  cp -R "$A/scripts/." "$third/scripts/"
  printf 'dots\n' > "$third/run/install-terminal"
  echo 1.10.0-rc.9 > "$third/VERSION"
  # the computer restores the winner alone (the other had not reached the Library yet)
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/$NY"
  run wake --locator "$LOC" --state ready --restore "$LIB/$NY" --newest-confirmed
  grep -q '^restored generation 2' <<<"$output"
  refute grep -q '^resend:' <<<"$output"
  # later the other arrives
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/$NX"
  run wake --library "$NY" "$NX"
  grep -q 'a parallel change was merged: 1 bundle(s) in the Library are not on this computer' <<<"$output"
  grep -q "^resend: download $NX " <<<"$output"
  run wake --locator "$LOC" --resend "$LIB/$NX"
  grep -q 'resent 1 message(s)' <<<"$output"
  local line; line="$(grep '^backup: upload ' <<<"$output")"
  local id; id="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$line")"
  run wake --uploaded "$id"
  grep -q '^delete from the Library' <<<"$output"
  # a later look at the Library does not flag it again
  run wake --library "$NY" "$NX"
  refute grep -q 'parallel change' <<<"$output"
}

@test "library: a bundle resolved by a resend is named on every listing once its resolution is confirmed, even if the one delete line was missed; never while it is the head or the one before" {
  _fork
  local third="$BATS_TEST_TMPDIR/third" i
  SK="$third"
  mkdir -p "$third/scripts" "$third/db" "$third/teams" "$third/run"
  cp -R "$A/scripts/." "$third/scripts/"
  printf 'dots\n' > "$third/run/install-terminal"
  echo 1.10.0-rc.9 > "$third/VERSION"
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/$NY"
  run wake --locator "$LOC" --state ready --restore "$LIB/$NY" --newest-confirmed
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/$NX"
  run wake --library "$NY" "$NX"
  grep -q "^resend: download $NX " <<<"$output"
  run wake --locator "$LOC" --resend "$LIB/$NX"
  local line id; line="$(grep '^backup: upload ' <<<"$output")"
  id="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$line")"
  # nothing names it before the resolution is in a confirmed upload
  run wake --library "$NY" "$NX"
  refute grep -q '^delete from the Library' <<<"$output"
  run wake --uploaded "$id"
  # the delete line above is not acted on: the next listings still name it, once it is old enough
  run wake --library "$NY" "$NX"
  refute grep -q -- "$NX" <<<"$(grep '^delete from the Library' <<<"$output" || true)"
  run wake --locator-saved
  for i in 1 2; do
    printf 'h%s\n' "$i" > "$third/run/device-machine-name"
    run wake
    local p; p="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$output")"
    cp "$p" "$LIB/"
    run wake --uploaded "$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$output")"
  done
  run wake --library "$NY" "$NX"
  grep -q "^delete from the Library (older generations):.*$NX" <<<"$output"
  refute grep -q 'parallel change' <<<"$output"
  run wake --library "$NY" "$NX"
  grep -q "^delete from the Library (older generations):.*$NX" <<<"$output"
}

@test "library: only the resolutions inside the uploaded snapshot are confirmed; one merged after it was made is confirmed by a later upload that holds it" {
  _first_start
  _line_to 10
  printf 'h2\n' > "$A/run/device-machine-name"
  run wake
  local a; a="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$output")"
  [ -n "$a" ]
  # a bundle resolved after snapshot A was made (it is not in A)
  printf '%s\n' cafe0002 >> "$A/run/dots/resolved"
  local pa; pa="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$output")"
  cp "$pa" "$LIB/"
  run wake --uploaded "$a"
  refute grep -qs cafe0002 "$A/run/dots/resolved_confirmed"
  run wake --library "agmsg-state-$LOC-g1-cafe0002.tgz" $(_listed 9 10)
  line="$(grep '^delete from the Library' <<<"$output" || true)"
  refute grep -q cafe0002 <<<"$line"
  # the next snapshot holds it; once that upload is confirmed it is named
  printf 'h3\n' > "$A/run/device-machine-name"
  run wake
  _upload "$output"
  run wake --uploaded "$ID"
  grep -qs cafe0002 "$A/run/dots/resolved_confirmed"
  run wake --library "agmsg-state-$LOC-g1-cafe0002.tgz" $(_listed 9 10)
  grep -q '^delete from the Library (older generations):.*cafe0002' <<<"$output"
}

@test "a reset after a confirmed fork resolution does not flag the same bundles again: the lineage and the resolved list come back" {
  _fork
  local third="$BATS_TEST_TMPDIR/third"
  SK="$third"
  mkdir -p "$third/scripts" "$third/db" "$third/teams" "$third/run"
  cp -R "$A/scripts/." "$third/scripts/"
  printf 'dots\n' > "$third/run/install-terminal"
  echo 1.10.0-rc.9 > "$third/VERSION"
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/$NY"
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/$NX"
  run wake --locator "$LOC" --state ready --restore "$LIB/$NY" --newest-confirmed
  run wake --library "$NY" "$NX"
  run wake --locator "$LOC" --resend "$LIB/$NX"
  local line; line="$(grep '^backup: upload ' <<<"$output")"
  local path; path="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$line")"
  local name="${path##*/}"
  local id; id="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$line")"
  cp "$path" "$LIB/$name"
  run wake --uploaded "$id"
  # a reset: a fresh computer restores the newest bundle and is shown the same Library listing
  SK="$BATS_TEST_TMPDIR/fourth"
  mkdir -p "$SK/scripts" "$SK/db" "$SK/teams" "$SK/run"
  cp -R "$A/scripts/." "$SK/scripts/"
  printf 'dots\n' > "$SK/run/install-terminal"
  echo 1.10.0-rc.9 > "$SK/VERSION"
  run wake --locator "$LOC" --state ready --restore "$LIB/$name" --newest-confirmed
  grep -q '^restored generation 3' <<<"$output"
  run wake --library "$NY" "$NX" "$name"
  refute grep -q 'parallel change' <<<"$output"
  refute grep -q '^resend:' <<<"$output"
  [ "$output" = ready ]
}

@test "resend takes the bundle that was asked for, by its id, in any order, and refuses one that was not asked for" {
  _fork
  # a third computer (Z) made generation 2 as well, later than the others
  sleep 1
  local z="$BATS_TEST_TMPDIR/z"
  SK="$z"
  mkdir -p "$z/scripts" "$z/db" "$z/teams" "$z/run"
  cp -R "$A/scripts/." "$z/scripts/"
  printf 'dots\n' > "$z/run/install-terminal"
  echo 1.10.0-rc.9 > "$z/VERSION"
  run wake --locator "$LOC" --state ready --restore "$BATS_TEST_TMPDIR/g1.tgz" --newest-confirmed
  sqlite3 "$z/db/teams/t/messages.db" "
INSERT INTO events(type,id,team,from_agent,to_agent,body,at) VALUES ('message_sent','z1','t','alice','bob','z body','2026-01-02T00:00:20Z');
INSERT INTO sync_messages VALUES ('t','s1','r1',1,'gen-x',4,'z1','wz1',1,'none',NULL,'blob-z1',NULL,'push');"
  run wake --after-change
  local nz; nz="$(sed -n 's/.*as \(agmsg-state-[^ ,]*\.tgz\),.*/\1/p' <<<"$output")"
  cp "$TMPDIR/$nz" "$LIB/$nz"
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/$NX"
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/$NY"
  # a fourth computer sees all three of one generation: Z is the latest and wins
  local w="$BATS_TEST_TMPDIR/w"
  SK="$w"
  mkdir -p "$w/scripts" "$w/db" "$w/teams" "$w/run"
  cp -R "$A/scripts/." "$w/scripts/"
  printf 'dots\n' > "$w/run/install-terminal"
  echo 1.10.0-rc.9 > "$w/VERSION"
  run wake --locator "$LOC" --state ready --restore "$LIB/$NX" "$LIB/$NY" "$LIB/$nz" --newest-confirmed
  grep -q '^restored generation 2' <<<"$output"
  # two are waiting; the first line names one of them, but the other may be given first
  run --separate-stderr wake --locator "$LOC" --resend "$LIB/$nz"
  [ "$status" -ne 0 ]
  grep -q 'is not one that was asked for' <<<"$stderr"
  run wake --locator "$LOC" --resend "$LIB/$NY"
  grep -q 'resent' <<<"$output"
  run wake --locator "$LOC" --resend "$LIB/$NY"
  run --separate-stderr wake --locator "$LOC" --resend "$LIB/$NY"
  [ "$status" -ne 0 ]
  run wake --locator "$LOC" --resend "$LIB/$NX"
  grep -q 'resent' <<<"$output"
  run wake --locator "$LOC" --resend "$LIB/$NX"
  grep -q 'nothing is waiting to be resent' <<<"$output"
}

@test "the report of what was not resent is part of the bundle: after the dropped bundle is collected and the computer is reset, --status still lists it" {
  _fork
  local third="$BATS_TEST_TMPDIR/third"
  SK="$third"
  mkdir -p "$third/scripts" "$third/db" "$third/teams" "$third/run"
  cp -R "$A/scripts/." "$third/scripts/"
  printf 'dots\n' > "$third/run/install-terminal"
  echo 1.10.0-rc.9 > "$third/VERSION"
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/$NY"
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/$NX"
  run wake --locator "$LOC" --state ready --restore "$LIB/$NY" "$LIB/$NX" --newest-confirmed
  run wake --locator "$LOC" --resend "$LIB/$NX"
  local line; line="$(grep '^backup: upload ' <<<"$output")"
  local path; path="$(sed -n 's/^backup: upload \(.*\) to the Library as .*/\1/p' <<<"$line")"
  local id; id="$(sed -n 's/.*--uploaded \([0-9a-f]*\)$/\1/p' <<<"$line")"
  cp "$path" "$LIB/${path##*/}"
  run wake --uploaded "$id"
  grep -q '^delete from the Library' <<<"$output"
  command rm -f "$LIB/$NX"
  SK="$BATS_TEST_TMPDIR/fifth"
  mkdir -p "$SK/scripts" "$SK/db" "$SK/teams" "$SK/run"
  cp -R "$A/scripts/." "$SK/scripts/"
  printf 'dots\n' > "$SK/run/install-terminal"
  echo 1.10.0-rc.9 > "$SK/VERSION"
  run wake --locator "$LOC" --state ready --restore "$LIB/${path##*/}" --newest-confirmed
  run wake --status
  grep -q 'x2 to bob' <<<"$output"
  grep -q 'NOT resent' <<<"$output"
}

@test "a store that cannot be read is said, never taken for unchanged: not ready, the previous fingerprint is kept, and the next readable check goes on" {
  _mk_store "$A/db/teams/t/messages.db"
  _first_start
  cp "$A/db/teams/t/messages.db" "$BATS_TEST_TMPDIR/good.db"
  printf 'this is not a database\n' > "$A/db/teams/t/messages.db"
  run --separate-stderr wake
  [ "$status" -ne 0 ]
  grep -q 'could not check whether the message store teams/t/messages.db changed' <<<"$stderr"
  refute grep -q '^ready$' <<<"$output"
  run --separate-stderr wake
  [ "$status" -ne 0 ]
  # a query that fails inside a readable store (a column is gone)
  sqlite3 "$BATS_TEST_TMPDIR/good.db" "ALTER TABLE events RENAME COLUMN seq TO seq_gone;"
  cp "$BATS_TEST_TMPDIR/good.db" "$A/db/teams/t/messages.db"
  run --separate-stderr wake
  [ "$status" -ne 0 ]
  grep -q 'could not check whether the message store' <<<"$stderr"
  # readable again: the same store as when the last backup was confirmed is ready
  _mk_store "$BATS_TEST_TMPDIR/orig.db"
  cp "$BATS_TEST_TMPDIR/orig.db" "$A/db/teams/t/messages.db"
  run wake
  [ "$output" = ready ]
}

@test "a store that cannot be read is said on the pending path too" {
  _mk_store "$A/db/teams/t/messages.db"
  run wake
  run wake --locator-saved
  grep -q '^backup: upload ' <<<"$output"
  printf 'garbage\n' > "$A/db/teams/t/messages.db"
  run --separate-stderr wake
  [ "$status" -ne 0 ]
  grep -q 'could not check whether the message store' <<<"$stderr"
}

@test "a computer that has its own state never has it overwritten: a change not yet uploaded survives an offer of the same generation, and a backup is asked for" {
  _first_start
  cp "$LIB"/*.tgz "$BATS_TEST_TMPDIR/g1.tgz"
  _fresh_install
  run wake --locator "$LOC" --state ready --restore "$BATS_TEST_TMPDIR/g1.tgz" --newest-confirmed
  grep -q '^restored generation 1' <<<"$output"
  # a read / a queued send: local state moves, nothing uploaded yet
  printf 'queued-here\n' > "$SK/run/device-machine-name"
  run wake --locator "$LOC" --state ready --restore "$BATS_TEST_TMPDIR/g1.tgz" --newest-confirmed
  grep -q 'nothing was restored' <<<"$output"
  grep -q '^backup: upload ' <<<"$output"
  [ "$(cat "$SK/run/device-machine-name")" = queued-here ]
}

@test "same generation, a different head: the local state is kept as it is and the offered bundle is merged by resending its unsent messages" {
  _fork
  local third="$BATS_TEST_TMPDIR/third"
  SK="$third"
  mkdir -p "$third/scripts" "$third/db" "$third/teams" "$third/run"
  cp -R "$A/scripts/." "$third/scripts/"
  printf 'dots\n' > "$third/run/install-terminal"
  echo 1.10.0-rc.9 > "$third/VERSION"
  cp "$BATS_TEST_TMPDIR/winner.tgz" "$LIB/$NY"
  cp "$BATS_TEST_TMPDIR/dropped.tgz" "$LIB/$NX"
  run wake --locator "$LOC" --state ready --restore "$LIB/$NY" --newest-confirmed
  local s="$third/db/teams/t/messages.db"
  [ "$(sqlite3 "$s" "select count(*) from events where id='x1'")" = 0 ]
  # the same computer is now offered the other side of generation 2
  run wake --locator "$LOC" --state ready --restore "$LIB/$NX" --newest-confirmed
  grep -q 'already has its own state' <<<"$output"
  grep -q "^resend: download $NX " <<<"$output"
  [ "$(sqlite3 "$s" "select count(*) from events where id='y1'")" = 1 ]
  run wake --locator "$LOC" --resend "$LIB/$NX"
  grep -q 'resent 1 message(s)' <<<"$output"
  [ "$(sqlite3 "$s" "select body from events where id='x1'")" = "prepared body" ]
}

@test "an approval left waiting by an earlier run is named at the next check, one line; an expired one is not" {
  _first_start
  mkdir -p "$A/run/remote-credentials"
  local g="$A/run/remote-credentials/device-grant.test"
  printf 'device-grant-v1\n%s\n5\nsecretcode\nABCD-1234\nhttp://x/device\n\nconnect team t\nbash /x/remote.sh pull --endpoint http://x t\n' "$(( $(date +%s) + 600 ))" > "$g"
  # the record is part of the state a backup holds, so that comes first
  run wake
  _upload "$output"
  run wake --uploaded "$ID"
  [ "$output" = "an approval is pending: run bash /x/remote.sh pull --endpoint http://x t to finish" ]
  refute grep -q 'secretcode' <<<"$output"
  printf 'device-grant-v1\n1\n5\nsecretcode\nABCD-1234\nhttp://x/device\n\nconnect team t\nbash /x/remote.sh pull --endpoint http://x t\n' > "$g"
  run wake
  if grep -q "^backup: upload " <<<"$output"; then _upload "$output"; run wake --uploaded "$ID"; fi
  [ "${output##*$'\n'}" = ready ]
}

# The first round trip after a restore is slower than an inbox's own bound: a check fetches once per
# team that syncs on demand, with a longer bound, before it says ready.
_stub_remote() {   # the fixture install's remote.sh answers fetch from a flag
  cat > "$A/scripts/remote.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$BATS_TEST_TMPDIR/remote.calls"
if [ -f "$BATS_TEST_TMPDIR/remote.fail" ]; then echo "agmsg: fetch of team '\$2' failed: server did not answer within 5 s" >&2; exit 14; fi
echo "Fetched team '\$2': sent 0, received 0 message(s), queued here: 0."
STUB
}

@test "a check fetches once per team that syncs on demand, with a longer bound, before it says ready" {
  _first_start
  _stub_remote
  mkdir -p "$A/teams/t1" "$A/teams/t2" "$A/teams/t3"
  printf 'fetch\n' > "$A/run/remote-sync.t1.mode"
  printf 'fetch\n' > "$A/run/remote-sync.t2.mode"
  printf 'sync\n' > "$A/run/remote-sync.t3.mode"
  run wake
  _upload "$output"
  run wake --uploaded "$ID"
  [ "${output##*$'\n'}" = ready ]
  : > "$BATS_TEST_TMPDIR/remote.calls"
  run wake
  [ "$output" = ready ]
  [ "$(sort "$BATS_TEST_TMPDIR/remote.calls")" = "$(printf 'fetch t1 --bound 120\nfetch t2 --bound 120')" ]
  : > "$BATS_TEST_TMPDIR/remote.calls"
  run env AGMSG_DOTS_FETCH_SECONDS=7 SKILL_DIR="$A" bash "$A/scripts/dots-wake.sh"
  [ "$(sort "$BATS_TEST_TMPDIR/remote.calls" | head -n 1)" = "fetch t1 --bound 7" ]
  # a command's own backup request does not wait for a round trip
  : > "$BATS_TEST_TMPDIR/remote.calls"
  run wake --after-change
  [ ! -s "$BATS_TEST_TMPDIR/remote.calls" ]
}

@test "a fetch that did not finish is said, ready still follows, and the next check tries again" {
  _first_start
  _stub_remote
  mkdir -p "$A/teams/t1"
  printf 'fetch\n' > "$A/run/remote-sync.t1.mode"
  run wake
  _upload "$output"
  run wake --uploaded "$ID"
  : > "$BATS_TEST_TMPDIR/remote.fail"
  run wake
  grep -q '^not fetched yet: team t1: fetch of team .t1. failed: server did not answer within 5 s (this is tried again at the next check' <<<"$output"
  [ "${output##*$'\n'}" = ready ]
  command rm -f "$BATS_TEST_TMPDIR/remote.fail"
  run wake
  [ "$output" = ready ]
}

@test "exit 13 (a roster/read-position gap owed since unlock) is said as still catching up, never as not fetched yet" {
  _first_start
  mkdir -p "$A/teams/t1"
  printf 'fetch\n' > "$A/run/remote-sync.t1.mode"
  cat > "$A/scripts/remote.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$BATS_TEST_TMPDIR/remote.calls"
echo "agmsg: fetch of team '\$2' still owes bringing in the roster and this member's read position (owed since unlock): HTTP 503 server-error; retrying on the next fetch" >&2
echo "Fetched team '\$2': sent 0, received 1 message(s), queued here: 0 -- the roster/read-position gap from before unlock is still owed." >&2
exit 13
STUB
  run wake
  _upload "$output"
  run wake --uploaded "$ID"
  : > "$BATS_TEST_TMPDIR/remote.calls"
  run wake
  grep -q '^fetched, still catching up: team t1: Fetched team .t1.: sent 0, received 1 message(s), queued here: 0 -- the roster/read-position gap from before unlock is still owed\. (retried automatically' <<<"$output"
  refute grep -q '^not fetched yet' <<<"$output"
  [ "${output##*$'\n'}" = ready ]
}

# a computer whose line is g1..g<top>, with made-up ids, for the Library listing rules
_line_to() {
  local top="$1" g
  : > "$A/run/dots/chain"
  for g in $(seq 1 "$top"); do
    printf '%s %08x agmsg-state-%s-g%s-%08x.tgz\n' "$g" "$g" "$LOC" "$g" "$g" >> "$A/run/dots/chain"
  done
  printf '%s\n' "$top" > "$A/run/dots/gen"
  printf '%08x\n' "$top" > "$A/run/dots/head"
}
_listed() { local g; for g in "$@"; do printf 'agmsg-state-%s-g%s-%08x.tgz\n' "$LOC" "$g" "$g"; done; }

@test "library: with 59 generations listed, g1..g57 are named for deletion on every run until they leave the listing, never the head or the one before" {
  _first_start
  _line_to 59
  local names; names="$(_listed $(seq 1 59))"
  local run_i g
  for run_i in 1 2; do
    run wake --library $names
    line="$(grep '^delete from the Library (older generations):' <<<"$output")"
    [ -n "$line" ]
    for g in 1 2 30 57; do grep -q -- "-g$g-" <<<"$line"; done
    refute grep -q -- '-g58-' <<<"$line"
    refute grep -q -- '-g59-' <<<"$line"
    refute grep -q 'parallel change' <<<"$output"
  done
  # a listing without g1..g50: the rest are still named, the gone ones are not
  run wake --library $(_listed $(seq 51 59))
  line="$(grep '^delete from the Library (older generations):' <<<"$output")"
  refute grep -q -- '-g50-' <<<"$line"
  grep -q -- '-g51-' <<<"$line"
  # nothing older listed: no delete line
  run wake --library $(_listed 58 59)
  refute grep -q '^delete from the Library' <<<"$output"
}

@test "library: a bundle of another line is not named before the fork is resolved" {
  _first_start
  _line_to 10
  # generation 3 with an id that is not on this line, inside the line's range
  run wake --library $(_listed 9 10) "agmsg-state-$LOC-g3-deadbeef.tgz"
  line="$(grep '^delete from the Library' <<<"$output" || true)"
  refute grep -q deadbeef <<<"$line"
  grep -q 'parallel change' <<<"$output"
  grep -q 'agmsg-state-.*-g3-deadbeef.tgz' "$A/run/dots/resend_todo"
}

@test "library: after a reset and restore, older generations are named, not taken for late arrivals" {
  _first_start
  local i
  for i in 2 3 4; do
    printf 'h%s\n' "$i" > "$A/run/device-machine-name"
    run wake
    _upload "$output"
    run wake --uploaded "$ID"
  done
  local newest; newest="$(ls "$LIB" | grep -- '-g4-')"
  _fresh_install
  run wake --locator "$LOC" --state ready --restore "$LIB/$newest" --newest-confirmed
  grep -q '^restored generation 4' <<<"$output"
  run wake --library $(ls "$LIB")
  line="$(grep '^delete from the Library (older generations):' <<<"$output")"
  grep -q -- '-g1-' <<<"$line"
  grep -q -- '-g2-' <<<"$line"
  refute grep -q -- '-g3-' <<<"$line"
  refute grep -q 'parallel change' <<<"$output"
  [ ! -s "$SK/run/dots/resend_todo" ]
  # the bundle carried every ancestor, not only the last few
  [ "$(grep -c . "$SK/run/dots/chain")" -eq 4 ]
  # an id the chain never held is not named, whatever its number: it is a late arrival
  run wake --library "$newest" "agmsg-state-$LOC-g1-cafe0001.tgz"
  line="$(grep '^delete from the Library' <<<"$output" || true)"
  refute grep -q cafe0001 <<<"$line"
  grep -q 'parallel change' <<<"$output"
  grep -q 'g1-cafe0001' "$SK/run/dots/resend_todo"
}

@test "library: a chain that was cut short (an older bundle) proves nothing about the missing generations: they go to the resend, none is named" {
  _first_start
  _line_to 59
  tail -n 3 "$A/run/dots/chain" > "$A/run/dots/chain.cut" && mv "$A/run/dots/chain.cut" "$A/run/dots/chain"
  run wake --library $(_listed $(seq 1 59)) "agmsg-state-$LOC-g3-deadbeef.tgz"
  line="$(grep '^delete from the Library' <<<"$output" || true)"
  refute grep -q -- '-g3-' <<<"$line"
  refute grep -q deadbeef <<<"$line"
  grep -q 'agmsg-state-.*-g3-deadbeef.tgz' "$A/run/dots/resend_todo"
  grep -q 'parallel change' <<<"$output"
}

# mkdir(1) can report success for an existing directory when two callers race (uutils coreutils, the
# default on newer Ubuntu). A stand-in that always reports success models that on any host; a slow tar
# holds the first snapshot inside the lock until the test releases it.
_lying_mkdir_and_slow_tar() {
  LYING="$BATS_TEST_TMPDIR/lying-bin"
  mkdir -p "$LYING"
  local real_mkdir real_tar
  real_mkdir="$(command -v mkdir)"; real_tar="$(command -v tar)"
  printf '#!/bin/bash\nexec %q -p "$@"\n' "$real_mkdir" > "$LYING/mkdir"
  {
    printf '#!/bin/bash\n'
    cat <<'EOF'
if [ -n "${DOTS_TAR_GATE:-}" ] && [ ! -e "$DOTS_TAR_GATE.reached" ]; then
  : > "$DOTS_TAR_GATE.reached"
  while [ ! -e "$DOTS_TAR_GATE.go" ]; do sleep 0.01; done
fi
EOF
    printf 'exec %q "$@"\n' "$real_tar"
  } > "$LYING/tar"
  chmod +x "$LYING/mkdir" "$LYING/tar"
}

@test "the lock: a mkdir that reports success for an existing directory does not let a second check in" {
  # A fresh wake only prints the locator and returns before tar. Complete first
  # start, then change state so this wake must snapshot while holding the lock.
  _first_start
  printf 'changed\n' > "$A/run/device-machine-name"
  export DOTS_TAR_GATE="$BATS_TEST_TMPDIR/snapshot"
  _lying_mkdir_and_slow_tar
  PATH="$LYING:$PATH" wake > "$BATS_TEST_TMPDIR/first.out" 2>&1 &
  DOTS_LOCK_TEST_PID=$!
  local i
  for i in $(seq 1 200); do [ -e "$DOTS_TAR_GATE.reached" ] && break; sleep 0.05; done
  [ -e "$DOTS_TAR_GATE.reached" ]
  [ -e "$A/run/dots-wake.lock/owner" ]
  PATH="$LYING:$PATH" run wake
  : > "$DOTS_TAR_GATE.go"
  grep -q 'another check is running' <<<"$output"
  wait "$DOTS_LOCK_TEST_PID"
  grep -q '^backup: upload ' "$BATS_TEST_TMPDIR/first.out"
  [ ! -e "$A/run/dots-wake.lock" ]
}

@test "the lock: the take-over directory is held through the same marker, so a second stale-lock taker waits" {
  _lying_mkdir_and_slow_tar
  mkdir -p "$A/run/dots-wake.lock" "$A/run/dots-wake.lock.takeover"
  printf '%s 999999 1234 %s\n' "$(_host_of)" "$(date +%s)" > "$A/run/dots-wake.lock/owner"
  : > "$A/run/dots-wake.lock/.owner"
  : > "$A/run/dots-wake.lock.takeover/.owner"   # another taker is inside the take-over
  PATH="$LYING:$PATH" run wake
  grep -q 'another check is running' <<<"$output"
  [ -f "$A/run/dots-wake.lock/owner" ]
}

@test "the lock: a holder that died after the marker and before its token leaves a lock taken over once a minute old" {
  _first_start
  mkdir -p "$A/run/dots-wake.lock"
  : > "$A/run/dots-wake.lock/.owner"
  run wake
  grep -q 'another check is running' <<<"$output"
  touch -t 200001010000 "$A/run/dots-wake.lock"
  run wake
  [ "$output" = ready ]
  [ ! -e "$A/run/dots-wake.lock" ]
}
