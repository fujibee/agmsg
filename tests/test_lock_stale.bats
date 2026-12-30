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

@test "a new owner recovers its marker after a live judge interrupts its read-back" {
  run env REGISTRY_LOCK_LIB="$SCRIPTS/lib/registry-lock.sh" PROBE_ROOT="$BATS_TEST_TMPDIR/readback" \
    bash "$BATS_TEST_DIRNAME/helpers/registry-lock-own-marker.sh"
  [ "$status" -eq 0 ]
  grep -qF 'acquire=0 readback=1' <<<"$output"
}

@test "live marker stays in place through repeated judges" {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    mkdir "$1"
    printf "token owner-A\npid %s\nhost %s\n" "$$" "$HOSTNAME" > "$1/.owner"
    ln "$1/.owner" "$1/../original-marker"
    moves=0
    mv() { moves=$((moves + 1)); return 99; }
    for i in 1 2 3 4 5 6 7 8; do
      ! _agmsg_lock_break_stale "$1" "token judge-J" judge-J || exit 1
    done
    [ "$moves" -eq 0 ] || exit 2
    [ "$1/.owner" -ef "$1/../original-marker" ] || exit 3
  ' _ "$LOCK"
  [ "$status" -eq 0 ]
}

@test "a false-success mkdir cannot acquire while a live marker is judged" {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    mkdir "$1"
    _agmsg_lock_claim_owner "$1" $'"'"'token owner-A\n'"'"' owner-A || exit 1
    lock="$1"
    mkdir() { return 0; }
    _agmsg_lock_judge_gone() {
      if _agmsg_dir_take "$lock" $'"'"'token owner-C\n'"'"' owner-C; then
        : > "$lock/../third-acquired"
      fi
      return 1
    }
    ! _agmsg_lock_break_stale "$1" "token judge-J" judge-J || exit 2
    [ ! -e "$1/../third-acquired" ] || exit 3
    [ "$(_agmsg_lock_file_token "$1/.owner")" = owner-A ] || exit 4
  ' _ "$LOCK"
  [ "$status" -eq 0 ]
}

@test "a changed live token is preserved when a third marker blocks restoration" {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    mkdir "$1"
    lock="$1"
    printf "token dead-D\n" > "$lock/.owner"
    _agmsg_lock_judge_gone() {
      if [ ! -f "$lock/first-look" ]; then
        : > "$lock/first-look"
        printf "token live-B\n" > "$lock/.owner"
        printf "dead first look"
        return 0
      fi
      printf "token third-C\n" > "$lock/.owner"
      return 1
    }
    ! _agmsg_lock_break_stale "$lock" "token judge-J" judge-J || exit 1
    [ "$(_agmsg_lock_file_token "$lock/.owner")" = third-C ] || exit 2
    set -- "$lock"/.judging.*
    [ "$#" -eq 1 ] || exit 3
    [ "$(_agmsg_lock_file_token "$1")" = live-B ] || exit 4
  ' _ "$LOCK"
  [ "$status" -eq 0 ]
}

@test "marker recovery adopts only this attempt's nonempty token" {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    mkdir "$1"
    printf "token other\n" > "$1/.owner"
    ! _agmsg_lock_marker_is_ours "$1" mine || exit 1
    ! _agmsg_lock_marker_is_ours "$1" "" || exit 2
    printf "token mine\n" > "$1/.owner"
    _agmsg_lock_marker_is_ours "$1" mine || exit 3
    ! _agmsg_lock_marker_is_ours "$1" "" || exit 4
  ' _ "$LOCK"
  [ "$status" -eq 0 ]
}

@test "a marker moved between the file check and open keeps stderr empty" {
  mkdir "$LOCK"
  printf 'token mine\n' > "$LOCK/.owner"
  run env MARKER="$LOCK/.owner" PROBE_STDERR="$BATS_TEST_TMPDIR/marker.stderr" bash -c '
    source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    function [ {
      builtin [ "$@"; local result=$?
      if [[ "${1:-}" = -f && "${2:-}" = "$MARKER" && "$result" = 0 ]]; then
        command mv "$MARKER" "$MARKER.aside"
      fi
      return "$result"
    }
    _agmsg_lock_read_token "$MARKER" 2> "$PROBE_STDERR"
    builtin [ -z "$_AGMSG_LOCK_TOK" ] || exit 1
    builtin [ ! -s "$PROBE_STDERR" ] || { cat "$PROBE_STDERR"; exit 2; }
  '
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the shell checks its restored marker once more before the budget expires" {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    _agmsg_dir_take() { mkdir -p "$1"; return 1; }
    _agmsg_lock_break_stale() { printf "%s" "$2" > "$1/.owner"; return 1; }
    AGMSG_LOCK_SECONDS=0 agmsg_lock_acquire "$1" || exit 1
    [ -s "$1/.config.lock.holder" ] || exit 2
    agmsg_lock_release
    [ ! -d "$1/.config.lock" ]
  ' _ "$TEAM_DIR"
  [ "$status" -eq 0 ]
}

@test "Node recovers its marker after the creation read-back was interrupted" {
  run env M="$SCRIPTS/internal/remote-sync.mjs" L="$LOCK" node "$BATS_TEST_DIRNAME/helpers/registry-lock-own-marker.mjs" readback
  [ "$status" -eq 0 ]
  grep -qF '"misses":1' <<<"$output"
}

@test "Node recovers its marker after a takeover helper reports a read-back failure" {
  run env M="$SCRIPTS/internal/remote-sync.mjs" L="$LOCK" node "$BATS_TEST_DIRNAME/helpers/registry-lock-own-marker.mjs" takeover
  [ "$status" -eq 0 ]
  grep -qF '"judgements":1' <<<"$output"
}

@test "Node never recovers another token's marker" {
  run env M="$SCRIPTS/internal/remote-sync.mjs" L="$LOCK" node "$BATS_TEST_DIRNAME/helpers/registry-lock-own-marker.mjs" foreign
  [ "$status" -eq 0 ]
  grep -qF '"entered":false' <<<"$output"
}

@test "takeover recovers its own marker when another judge made its read-back fail" {
  for state in owner missing; do
    local dir="$BATS_TEST_TMPDIR/takeover-$state"
    mkdir "$dir"
    run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
      lock="$1"
      [ "$2" != owner ] || printf "token dead\n" > "$lock/.owner"
      _agmsg_lock_judge_gone() { echo dead; }
      _agmsg_lock_claim_owner() {
        ( umask 077; set -C; printf "%s" "$2" > "$1/.owner" ) || return 1
        return 1 # created, moved aside during read-back, then restored
      }
      _agmsg_lock_break_stale "$lock" "token mine
pid $$
host $HOSTNAME
" mine || exit 1
      _agmsg_lock_marker_is_ours "$lock" mine
    ' _ "$dir" "$state"
    [ "$status" -eq 0 ]
  done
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
  touch -t "$(ago "$1")" "$LOCK/.owner"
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
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_boot_epoch() { echo $(( $(date +%s) - 30 )); }; _agmsg_lock_judge_gone "" "$1"' _ "$LOCK"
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

@test "a young lock whose marker is empty keeps its path and its marker while breakers look at it" {
  mkdir "$LOCK"; : > "$LOCK/.owner"
  : > "$BATS_TEST_TMPDIR/absent"
  # Only the jobs started here: a bare wait would also wait for the runner's own time-limit
  # job, which is a child of the same shell, and end at that limit.
  local -a jobs_here=()
  ( for _ in $(seq 1 400); do [ -d "$LOCK" ] || echo gone >> "$BATS_TEST_TMPDIR/absent"; done ) &
  jobs_here+=("$!")
  for _ in 1 2 3 4; do
    ( source "$SKILL_DIR/scripts/lib/registry-lock.sh"; for _ in $(seq 1 40); do _agmsg_lock_break_stale "$LOCK" "token t$$" "t$$" || true; done ) &
    jobs_here+=("$!")
  done
  wait "${jobs_here[@]}"
  [ ! -s "$BATS_TEST_TMPDIR/absent" ]
  [ -d "$LOCK" ]
  [ -f "$LOCK/.owner" ]
}

@test "frozen before the marker: a successor takes over, and the frozen process's later create fails" {
  mkdir "$LOCK"; touch -t "$(ago 700)" "$LOCK"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token B
pid 1
host h
" B' _ "$LOCK"
  [ "$status" -eq 0 ]
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_claim_owner "$1" "token A
" A' _ "$LOCK"
  [ "$status" -ne 0 ]
  grep -qF "token B" "$LOCK/.owner"
}

@test "frozen between creating the marker and writing it: its late write does not make it the owner" {
  mkdir "$LOCK"
  exec 9> "$LOCK/.owner"        # A created the marker, then froze
  touch -t "$(ago 700)" "$LOCK/.owner"; touch -t "$(ago 700)" "$LOCK"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token B
pid 1
host h
" B' _ "$LOCK"
  [ "$status" -eq 0 ]
  printf 'token A\n' >&9        # A wakes and writes into the file it created
  exec 9>&-
  grep -qF "token B" "$LOCK/.owner"
  refute grep -qF "token A" "$LOCK/.owner"
}

@test "a judge killed between moving the marker aside and taking over: free again after the age rule" {
  mkdir "$LOCK"; : > "$LOCK/.judging.4242.1"
  touch -t "$(ago 700)" "$LOCK/.judging.4242.1"; touch -t "$(ago 700)" "$LOCK"
  acquire_once
  [ "$status" -eq 0 ]
  grep -qF "GOT" <<<"$output"
  [ ! -d "$LOCK" ]
}

@test "a holder that takes the lock in its first second is never taken from" {
  bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; sleep 8' _ "$TEAM_DIR" & BG_PIDS="$!"
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$LOCK/.owner" ] && break; sleep 0.1; done
  AGMSG_LOCK_JUDGE_AFTER=0 AGMSG_LOCK_SECONDS=3 acquire_once
  [ "$status" -ne 0 ]
  grep -qF "timed out acquiring registry lock" <<<"$output"
}

@test "release while a judge has the marker aside writes its mark and leaves (the owner stays alive)" {
  bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; mv "$1/.config.lock/.owner" "$1/.config.lock/.judging.1.1"; agmsg_lock_release; sleep 20' _ "$TEAM_DIR" & BG_PIDS="$!"
  for _ in $(seq 1 50); do ls "$LOCK"/.released.* >/dev/null 2>&1 && break; sleep 0.1; done
  ls "$LOCK"/.released.* >/dev/null 2>&1
  [ -d "$LOCK" ]
}

@test "a judge that judged live and finds the owner's released mark when it puts the marker back frees the lock" {
  bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; sleep 20' _ "$TEAM_DIR" & BG_PIDS="$!"
  for _ in $(seq 1 50); do [ -s "$LOCK/.owner" ] && [ -s "$LOCK.holder" ] && break; sleep 0.1; done
  tok="$(sed -n 's/^token //p' "$LOCK/.owner")"
  # The first look saw a dead predecessor; a replacement now releases during
  # the second look. Only that second judgement moves a live marker aside.
  run env TOK="$tok" bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh";
    _agmsg_lock_judge_gone() {
      if [ ! -e "$LOCKDIR/../first-look" ]; then
        : > "$LOCKDIR/../first-look"; echo gone; return 0
      fi
      : > "$LOCKDIR/.released.$TOK"; return 1
    }
    LOCKDIR="$1" _agmsg_lock_break_stale "$1" "token J
" J; [ ! -d "$1" ] && echo FREED' _ "$LOCK"
  grep -qF "FREED" <<<"$output"
}

@test "a marker whose token has a released mark counts as gone, even for a living pid" {
  bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; sleep 20' _ "$TEAM_DIR" & BG_PIDS="$!"
  for _ in $(seq 1 50); do [ -s "$LOCK/.owner" ] && break; sleep 0.1; done
  tok="$(sed -n 's/^token //p' "$LOCK/.owner")"
  : > "$LOCK/.released.$tok"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
pid 1
host h
" J' _ "$LOCK"
  [ "$status" -eq 0 ]
  grep -qF "token J" "$LOCK/.owner"
}

@test "a takeover removes the dead .holder before the new marker exists (older versions never see a dead record beside a new marker)" {
  left_lock 4000 formerhost 4242
  # watch the order: the marker's creation is observed with the holder already gone
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh";
    _agmsg_lock_claim_owner() { [ ! -e "$1.holder" ] && echo ORDER_OK; ( umask 077; set -C; printf "%s" "$2" > "$1/.owner" ); }
    _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  grep -qF "ORDER_OK" <<<"$output"
}

@test "an old version's acquirer (rc.12) never breaks a lock held by this version, in either state" {
  old="$BATS_TEST_DIRNAME/fixtures/registry-lock-rc12.sh"
  # held, with .holder
  bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; sleep 8' _ "$TEAM_DIR" & BG_PIDS="$!"
  for _ in $(seq 1 50); do [ -s "$LOCK.holder" ] && break; sleep 0.1; done
  AGMSG_LOCK_SECONDS=3 run bash -c 'source "$1"; agmsg_lock_acquire "$2"' _ "$old" "$TEAM_DIR"
  [ "$status" -ne 0 ]
  [ -s "$LOCK/.owner" ]
  # a new owner stopped between its marker and its .holder: no .holder
  rm -f "$LOCK.holder"
  AGMSG_LOCK_SECONDS=3 run bash -c 'source "$1"; agmsg_lock_acquire "$2"' _ "$old" "$TEAM_DIR"
  [ "$status" -ne 0 ]
  [ -d "$LOCK" ]
}

@test "a judge that looked and was stopped cannot free a lock a second judge took over meanwhile" {
  # J1 saw the owner's released mark and will free by claim; J2 takes over; J1 goes on: the new lock stands.
  mkdir "$LOCK"
  printf 'token T1\npid 1\ncommand t\nhost h\n' > "$LOCK/.owner"
  printf 'token T1\npid 1\ncommand t\nhost h\n' > "$LOCK.holder"
  : > "$LOCK/.released.T1"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    _agmsg_lock_break_stale "$1" "token J2
pid 7
command t
host h
" J2 >/dev/null
    _agmsg_lock_free "$1" T1; echo "free-rc=$?"; [ -d "$1" ] && grep -qF "token J2" "$1/.owner" && echo STANDS' _ "$LOCK"
  grep -qF "STANDS" <<<"$output"
  grep -qF "free-rc=1" <<<"$output"
}

@test "Node: a release with the marker aside writes its mark and removes nothing; a marker that is not its own is left alone" {
  run env M="$SKILL_DIR/scripts/internal/remote-sync.mjs" L="$LOCK" node -e '
    import(process.env.M).then(async (m) => {
      const fs = await import("node:fs");
      await m.withTeamConfigLock("lockteam", async () => { fs.renameSync(process.env.L + "/.owner", process.env.L + "/.judging.9.9"); });
      console.log(fs.existsSync(process.env.L) ? "DIR_KEPT" : "DIR_GONE");
      console.log(fs.readdirSync(process.env.L).filter((n) => n.startsWith(".released.")).length ? "MARK" : "NOMARK");
    }).catch((e) => { console.log("FAILED " + e.message); process.exit(1); });
  '
  grep -qF "DIR_KEPT" <<<"$output"
  grep -qF "MARK" <<<"$output"
  rm -f "$LOCK"/.released.* "$LOCK"/.judging.* "$LOCK.holder"
  rmdir "$LOCK"
  run env M="$SKILL_DIR/scripts/internal/remote-sync.mjs" L="$LOCK" node -e '
    import(process.env.M).then(async (m) => {
      const fs = await import("node:fs");
      await m.withTeamConfigLock("lockteam", async () => { fs.writeFileSync(process.env.L + "/.owner", "token SOMEONE\n"); });
      console.log(fs.existsSync(process.env.L) ? "DIR_KEPT" : "DIR_GONE");
      console.log(fs.readFileSync(process.env.L + "/.owner", "utf8").trim());
    }).catch((e) => { console.log("FAILED " + e.message); process.exit(1); });
  '
  grep -qF "DIR_KEPT" <<<"$output"
  grep -qF "token SOMEONE" <<<"$output"
}

@test "many judges in turn do not renew the age of a dead lock: it is free at the limit" {
  mkdir "$LOCK"; : > "$LOCK/.owner"
  touch -t "$(ago 560)" "$LOCK/.owner"; touch -t "$(ago 560)" "$LOCK"
  before="$(bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_mtime "$1"' _ "$LOCK/.owner")"
  for _ in $(seq 1 30); do
    bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK" || true
  done
  after="$(bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_mtime "$1"' _ "$LOCK/.owner")"
  [ "$before" = "$after" ]
  # the lock passes the limit while the judges keep coming
  touch -t "$(ago 640)" "$LOCK/.owner"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -eq 0 ]
}

@test "a release whose marker is empty or unreadable removes nothing (shell)" {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; : > "$1/.config.lock/.owner"; agmsg_lock_release; [ -d "$1/.config.lock" ] && [ -f "$1/.config.lock.holder" ] && [ -f "$1/.config.lock/.owner" ] && echo KEPT' _ "$TEAM_DIR"
  grep -qF "KEPT" <<<"$output"
}

@test "a release whose marker is empty removes nothing (Node)" {
  run env M="$SKILL_DIR/scripts/internal/remote-sync.mjs" L="$LOCK" node -e '
    import(process.env.M).then(async (m) => {
      const fs = await import("node:fs");
      await m.withTeamConfigLock("lockteam", async () => { fs.writeFileSync(process.env.L + "/.owner", ""); });
      console.log(fs.existsSync(process.env.L) && fs.existsSync(process.env.L + ".holder") ? "KEPT" : "REMOVED");
    }).catch((e) => { console.log("FAILED " + e.message); process.exit(1); });
  '
  grep -qF "KEPT" <<<"$output"
}

@test "a directory with no marker, a dead record beside it and a claim at work is not taken" {
  mkdir "$LOCK"
  printf 'token T\npid 4242\ncommand t\nhost %s\n' "$(hostname)" > "$LOCK.holder"
  : > "$LOCK/.freeing.$(date +%s).1.1"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -ne 0 ]
  [ -d "$LOCK" ]
}

@test "a directory with no marker and a dead record is taken only when it is old enough" {
  mkdir "$LOCK"
  printf 'token T\npid 4242\ncommand t\nhost %s\n' "$(hostname)" > "$LOCK.holder"
  touch -t "$(ago 30)" "$LOCK.holder"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -ne 0 ]
  touch -t "$(ago 700)" "$LOCK"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -eq 0 ]
}

@test "a fresh claim of an old marker is not taken: the claim's time is in its name, not in the file" {
  mkdir "$LOCK"
  printf 'token T\npid %s\ncommand t\nhost %s\n' "$$" "$(hostname)" > "$LOCK/.owner"
  touch -t "$(ago 700)" "$LOCK/.owner"
  mv "$LOCK/.owner" "$LOCK/.freeing.$(date +%s).$$.1"     # a releaser claimed it just now and pauses
  touch -t "$(ago 700)" "$LOCK"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -ne 0 ]
  [ ! -e "$LOCK/.owner" ]
}

@test "a claim older than its 120 seconds is a stalled claimant: a second judge takes over, and the paused releaser then removes nothing of the new owner" {
  mkdir "$LOCK"
  printf 'token T\npid 1\ncommand t\nhost h\n' > "$LOCK/.owner"
  printf 'token T\npid 1\ncommand t\nhost h\n' > "$LOCK.holder"
  touch -t "$(ago 4000)" "$LOCK/.owner" "$LOCK.holder"
  mv "$LOCK/.owner" "$LOCK/.freeing.$(( $(date +%s) - 300 )).4242.1"
  touch -t "$(ago 700)" "$LOCK"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
pid 7
command t
host h
" J' _ "$LOCK"
  [ "$status" -eq 0 ]
  # the paused releaser (token T) goes on: it holds nothing now, so the free by claim finds the new marker and leaves it
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_free "$1" T; echo rc=$?; [ -d "$1" ] && grep -qF "token J" "$1/.owner" && echo STANDS' _ "$LOCK"
  grep -qF "STANDS" <<<"$output"
}

@test "release removes the plain holder copy only when it carries its own token (shell); the next acquire and release still work" {
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1"; printf "token NEXT\npid 1\ncommand t\nhost h\n" > "$1/.config.lock.holder"; agmsg_lock_release; [ -f "$1/.config.lock.holder" ] && grep -qF "token NEXT" "$1/.config.lock.holder" && echo HOLDER_KEPT; [ ! -d "$1/.config.lock" ] && echo DIR_GONE' _ "$TEAM_DIR"
  grep -qF "HOLDER_KEPT" <<<"$output"
  grep -qF "DIR_GONE" <<<"$output"
  rm -f "$LOCK.holder"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1" && agmsg_lock_release; [ ! -e "$1/.config.lock" ] && [ ! -e "$1/.config.lock.holder" ] && echo CLEAN' _ "$TEAM_DIR"
  grep -qF "CLEAN" <<<"$output"
}

@test "free removes the plain holder copy only when it carries the expected token" {
  mkdir "$LOCK"
  printf 'token T\npid 1\ncommand t\nhost h\n' > "$LOCK/.owner"
  printf 'token NEXT\npid 1\ncommand t\nhost h\n' > "$LOCK.holder"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_free "$1" T; echo rc=$?' _ "$LOCK"
  [ ! -d "$LOCK" ]
  grep -qF "token NEXT" "$LOCK.holder"
}

@test "Node: a release that finds another owner's marker and holder copy removes neither (fixed order: judge took over, new owner wrote its copy)" {
  run env M="$SKILL_DIR/scripts/internal/remote-sync.mjs" L="$LOCK" node -e '
    import(process.env.M).then(async (m) => {
      const fs = await import("node:fs");
      await m.withTeamConfigLock("lockteam", async () => {
        fs.renameSync(process.env.L + "/.owner", process.env.L + "/.judging." + Math.floor(Date.now()/1000) + ".9.ab");
        fs.writeFileSync(process.env.L + "/.owner", "token NEW\npid 1\ncommand t\nhost h\n");
        fs.writeFileSync(process.env.L + ".holder", "token NEW\npid 1\ncommand t\nhost h\n");
      });
      console.log(fs.existsSync(process.env.L) ? "DIR_KEPT" : "DIR_GONE");
      console.log(fs.readFileSync(process.env.L + "/.owner", "utf8").split("\n")[0]);
      console.log(fs.readFileSync(process.env.L + ".holder", "utf8").split("\n")[0]);
    }).catch((e) => { console.log("FAILED " + e.message); process.exit(1); });
  '
  grep -qF "DIR_KEPT" <<<"$output"
  [ "$(grep -cF "token NEW" <<<"$output")" -eq 2 ]
}

@test "Node: a release whose plain holder copy is another owner's removes the marker and directory but not that copy" {
  run env M="$SKILL_DIR/scripts/internal/remote-sync.mjs" L="$LOCK" node -e '
    import(process.env.M).then(async (m) => {
      const fs = await import("node:fs");
      await m.withTeamConfigLock("lockteam", async () => { fs.writeFileSync(process.env.L + ".holder", "token NEXT\n"); });
      console.log(fs.existsSync(process.env.L) ? "DIR_KEPT" : "DIR_GONE");
      console.log(fs.readFileSync(process.env.L + ".holder", "utf8").trim());
    }).catch((e) => { console.log("FAILED " + e.message); process.exit(1); });
  '
  grep -qF "DIR_GONE" <<<"$output"
  grep -qF "token NEXT" <<<"$output"
}

@test "a Node-named claim (epoch.pid.hex) under 120 seconds blocks a takeover of a marker-less lock; a marker 11 minutes old is not enough" {
  mkdir "$LOCK"
  printf 'token T\npid 4242\ncommand t\nhost %s\n' "$(hostname)" > "$LOCK.holder"
  touch -t "$(ago 700)" "$LOCK" "$LOCK.holder"
  : > "$LOCK/.freeing.$(date +%s).$$.ab12"
  touch -t "$(ago 700)" "$LOCK/.freeing.$(date +%s).$$.ab12" 2>/dev/null || true
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -ne 0 ]
  [ -d "$LOCK" ]
}

@test "a takeover whose marker cannot be written because the directory was just removed takes nothing, resurrects nothing, and the next acquire works (shell)" {
  mkdir "$LOCK"
  printf 'token T\npid 4242\ncommand t\nhost %s\n' "$(hostname)" > "$LOCK/.owner"
  touch -t "$(ago 4000)" "$LOCK/.owner" "$LOCK"
  run env LOCKDIR="$LOCK" bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    _agmsg_lock_judge_gone() { rm -f "$2"; rmdir "$1" 2>/dev/null || rmdir "$LOCKDIR"; echo "its holder is gone"; }
    _agmsg_lock_break_stale "$1" "token J
" J; echo rc=$?; [ ! -e "$1" ] && echo NOTHING_LEFT' _ "$LOCK"
  grep -qF "NOTHING_LEFT" <<<"$output"
  refute grep -qF "rc=0" <<<"$output"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; agmsg_lock_acquire "$1" && [ -f "$1/.config.lock/.owner" ] && agmsg_lock_release && echo WORKS' _ "$TEAM_DIR"
  grep -qF "WORKS" <<<"$output"
}

@test "Node: the takeover helper on a directory that is gone answers no, and an acquire then takes the lock in the ordinary way" {
  run bash "$SKILL_DIR/scripts/internal/lock-break-stale.sh" "$LOCK"
  [ "$status" -ne 0 ]
  run env M="$SKILL_DIR/scripts/internal/remote-sync.mjs" L="$LOCK" node -e '
    import(process.env.M).then(async (m) => {
      const fs = await import("node:fs");
      await m.withTeamConfigLock("lockteam", async () => { console.log(fs.existsSync(process.env.L + "/.owner") ? "OWNED" : "NOT_OWNED"); });
    }).catch((e) => { console.log("FAILED " + e.message); process.exit(1); });
  '
  grep -qF "OWNED" <<<"$output"
}

# A claim from the future (the clock moved) is taken only when the directory is
# over 10 minutes old AND the claimant, on this machine, is not running.
future_claim_case() {   # <dir age s> <claimant pid> <host tag or "mine"> -> status of one _agmsg_lock_break_stale
  local tag="$3"
  [ "$tag" = mine ] && tag="$(bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_set_htag; printf %s "$_AGMSG_LOCK_HTAG"')"
  rm -rf "$LOCK" "$LOCK.holder"
  mkdir "$LOCK"
  printf 'token T\npid 4242\ncommand t\nhost %s\n' "$(hostname)" > "$LOCK.holder"
  : > "$LOCK/.freeing.$(( $(date +%s) + 86400 )).$2.$tag.ab"
  touch -t "$(ago "$1")" "$LOCK" "$LOCK.holder"
  bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
}

@test "a claim from the future: taken only when the directory is over 10 minutes old AND the claimant here is not running; otherwise it waits" {
  run future_claim_case 700 999999 mine
  [ "$status" -eq 0 ]
  run future_claim_case 700 $$ mine
  [ "$status" -ne 0 ]
  run future_claim_case 100 999999 mine
  [ "$status" -ne 0 ]
  run future_claim_case 700 999999 anotherhost
  [ "$status" -ne 0 ]
}

@test "a claim without an epoch (an older agmsg's name) leaves the decision to the directory rule alone" {
  mkdir "$LOCK"
  printf 'token T\npid 4242\ncommand t\nhost %s\n' "$(hostname)" > "$LOCK.holder"
  : > "$LOCK/.freeing.7"
  touch -t "$(ago 700)" "$LOCK" "$LOCK.holder"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -eq 0 ]
}

# bash 3.2 (the Mac's own) has no EPOCHSECONDS: a claim still carries the REAL
# time in its name (one date call). Run with /bin/bash.
real_claim_case() {   # <in|out|judging> <age of the directory after the claim, seconds; 0 = leave it as the rename made it>
  mkdir "$LOCK"
  : > "$LOCK/.owner"
  touch -t "$(ago 4000)" "$LOCK/.owner" "$LOCK"
  /bin/bash -c '
    source "$SKILL_DIR/scripts/lib/registry-lock.sh"
    unset EPOCHSECONDS
    _agmsg_lock_set_htag; _agmsg_lock_stamp
    case "$_AGMSG_LOCK_NOW" in ""|*[!0-9]*) exit 8 ;; esac
    case "$1" in
      in) mv "$2/.owner" "$2/.freeing.$_AGMSG_LOCK_NOW.$$.$_AGMSG_LOCK_HTAG.1" || exit 9 ;;
      out) mv "$2/.owner" "$2.owner.releasing.$_AGMSG_LOCK_NOW.$$.$_AGMSG_LOCK_HTAG.1" || exit 9 ;;
      judging) mv "$2/.owner" "$2/.judging.$_AGMSG_LOCK_NOW.$$.$_AGMSG_LOCK_HTAG.1" || exit 9 ;;
    esac
    [ "$3" -eq 0 ] || touch -t "$4" "$2"
    _agmsg_lock_break_stale "$2" "token J
" J' _ "$1" "$LOCK" "$2" "$(ago "$2")"
}

@test "bash 3.2: a claim carries the real time; an old EMPTY marker claimed just now (freeing, releasing, judging) is not taken" {
  for kind in in out judging; do
    run real_claim_case "$kind" 0
    # exactly the judge's refusal (1): 8 = the stamp was not numeric, 9 = the claim could not be made
    [ "$status" -eq 1 ]
    [ -d "$LOCK" ]
    [ ! -e "$LOCK/.owner" ]
    case "$kind" in
      in) ls "$LOCK"/.freeing.[0-9]*.* >/dev/null ;;
      judging) ls "$LOCK"/.judging.[0-9]*.* >/dev/null ;;
      out) ls "$LOCK".owner.releasing.[0-9]*.* >/dev/null ;;
    esac
    rm -f "$LOCK"/.freeing.* "$LOCK"/.judging.* "$LOCK".owner.releasing.*
    : > "$LOCK/.owner"; touch -t "$(ago 4000)" "$LOCK/.owner" "$LOCK"
    rm -f "$LOCK/.owner"; rmdir "$LOCK"
  done
}

@test "bash 3.2: once the directory is over 10 minutes old and the claim older than 120 seconds, the lock is taken (freeing, judging)" {
  run real_claim_case in 700
  [ "$status" -eq 1 ]       # a claim under 120 s old is at work, whatever the directory says (not 8/9: preparation failed)
  rm -f "$LOCK"/.freeing.*; rmdir "$LOCK" 2>/dev/null || true
  mkdir "$LOCK"; : > "$LOCK/.judging.$(( $(date +%s) - 300 )).4242.h.1"
  touch -t "$(ago 700)" "$LOCK"
  run bash -c 'source "$SKILL_DIR/scripts/lib/registry-lock.sh"; _agmsg_lock_break_stale "$1" "token J
" J' _ "$LOCK"
  [ "$status" -eq 0 ]
}
