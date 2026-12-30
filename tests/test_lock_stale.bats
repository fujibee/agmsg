#!/usr/bin/env bats
# A team registry lock nobody holds any more is broken by the next command, with
# no person, no question and no stop (shell and Node alike); a lock somebody
# holds is never taken.

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  TEAM_DIR="$SKILL_DIR/teams/lockteam"
  mkdir -p "$TEAM_DIR"
  LOCK="$TEAM_DIR/.config.lock"
  export AGMSG_LOCK_SECONDS=6
}

teardown() {
  [ -z "${BG_PIDS:-}" ] || kill $BG_PIDS 2>/dev/null || true
  teardown_test_env
}

# A time <n> seconds ago, in touch -t form (BSD and GNU).
ago() { date -v-"$1"S +%Y%m%d%H%M.%S 2>/dev/null || date -d "-$1 sec" +%Y%m%d%H%M.%S; }

# A left lock directory, as a killed process leaves it (the marker, and a record when given).
left_lock() {   # <age seconds> [record: host pid]
  mkdir "$LOCK"; : > "$LOCK/.owner"
  if [ -n "${2:-}" ]; then
    printf 'token x\npid %s\ncommand test\nhost %s\n' "${3}" "${2}" > "$LOCK.holder"
    touch -t "$(ago "$1")" "$LOCK.holder"
  fi
  touch -t "$(ago "$1")" "$LOCK"
}

# One ordinary acquire from a fresh shell: it goes through, and prints what it said.
acquire_once() {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1" && echo GOT && agmsg_lock_release' _ "$TEAM_DIR"
}

@test "a: no record and older than 10 minutes: broken, the command goes through" {
  left_lock 700
  acquire_once
  [ "$status" -eq 0 ]
  grep -qF "broke a registry lock" <<<"$output"
  grep -qF "GOT" <<<"$output"
}

@test "a: no record, made before this machine started and over a minute old: gone (boot time stubbed to 30 s ago)" {
  left_lock 120
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_boot_epoch() { echo $(( $(date +%s) - 30 )); }; _agmsg_lock_judge_gone "$1" ""' _ "$LOCK"
  [ "$status" -eq 0 ]
  grep -qF "before this machine started" <<<"$output"
}

@test "a: no record, one minute old (a new owner could be between its mkdir and its record): not broken" {
  left_lock 30
  AGMSG_LOCK_SECONDS=3 acquire_once
  [ "$status" -ne 0 ]
  grep -qF "timed out acquiring registry lock" <<<"$output"
  [ -d "$LOCK" ]
}

@test "b: a record of a former hostname, older than the longest hold: broken" {
  left_lock 4000 formerhost 4242
  acquire_once
  [ "$status" -eq 0 ]
  grep -qF "GOT" <<<"$output"
}

@test "b: a live lock of another machine, 5 minutes old: not taken" {
  left_lock 300 otherhost 4242
  AGMSG_LOCK_SECONDS=3 acquire_once
  [ "$status" -ne 0 ]
  [ -f "$LOCK.holder" ]
}

@test "c: the pid was given out again (that process started after the record): broken" {
  sleep 300 & BG_PIDS="$!"
  sleep 1
  left_lock 120 "$(hostname)" "$!"
  acquire_once
  [ "$status" -eq 0 ]
  grep -qF "started after the lock was taken" <<<"$output"
  kill -0 "$BG_PIDS"
}

@test "a live holder with its record is never taken" {
  bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; sleep 30' _ "$TEAM_DIR" & BG_PIDS="$!"
  sleep 1
  [ -f "$LOCK.holder" ]
  AGMSG_LOCK_SECONDS=3 acquire_once
  [ "$status" -ne 0 ]
  [ -f "$LOCK.holder" ]
}

@test "a time in the future cannot be judged: waits" {
  left_lock 10
  touch -t "$(date -v+2H +%Y%m%d%H%M.%S 2>/dev/null || date -d '+2 hour' +%Y%m%d%H%M.%S)" "$LOCK"
  AGMSG_LOCK_SECONDS=3 acquire_once
  [ "$status" -ne 0 ]
  [ -d "$LOCK" ]
}

@test "d: the Node side breaks a left lock too, and one ordinary round goes through" {
  left_lock 700
  run env M="$SKILL_DIR/scripts/internal/remote-sync.mjs" node -e '
    import(process.env.M).then(async (m) => {
      await m.withTeamConfigLock("lockteam", async () => { console.log("INSIDE"); });
    }).catch((e) => { console.log("FAILED " + e.message); process.exit(1); });
  '
  [ "$status" -eq 0 ]
  grep -qF "INSIDE" <<<"$output"
  [ ! -d "$LOCK" ]
}

@test "two breakers at once never both own the lock" {
  # The critical section marks itself; a second owner inside it is the failure.
  cat > "$BATS_TEST_TMPDIR/crit.sh" <<'EOS'
source "$SKILL_DIR/scripts/lib/registry-lock.sh"
agmsg_lock_acquire "$1" || exit 0
if ! mkdir "$1/.inside" 2>/dev/null; then echo "TWO OWNERS" >> "$2"; fi
sleep 0.05
rmdir "$1/.inside" 2>/dev/null
agmsg_lock_release
EOS
  : > "$BATS_TEST_TMPDIR/violations"
  export AGMSG_LOCK_JUDGE_AFTER=0
  for round in $(seq 1 ${LOCK_ROUNDS:-60}); do
    left_lock 700
    bash "$BATS_TEST_TMPDIR/crit.sh" "$TEAM_DIR" "$BATS_TEST_TMPDIR/violations" &
    p1=$!
    bash "$BATS_TEST_TMPDIR/crit.sh" "$TEAM_DIR" "$BATS_TEST_TMPDIR/violations" &
    p2=$!
    wait "$p1" "$p2"
    rm -f "$LOCK.holder" "$LOCK/.owner" 2>/dev/null || true
    rmdir "$LOCK" 2>/dev/null || true
  done
  [ ! -s "$BATS_TEST_TMPDIR/violations" ]
}
