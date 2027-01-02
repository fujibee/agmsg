#!/usr/bin/env bats

load test_helper

missing_approval_key_step() {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'fetch\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq '.remote_binding={endpoint:"https://self.example.test",cipher_profile:"age-v1",team_mode:null}' "$cfg" > "$cfg.new"
  mv "$cfg.new" "$cfg"
  export KEY_GUIDANCE_CASE=missing-device KEY_REMOTE_SOURCE="$BATS_TEST_DIRNAME/../scripts/remote.sh"
  export KEY_GUIDANCE_HELPER="$BATS_TEST_DIRNAME/helpers/fetch-key-guidance.sh"
  export AGMSG_CLOUD_HOME="$BATS_TEST_TMPDIR/cloud" T="$TEST_SKILL_DIR" AGMSG_SYNC_CONNECTION_DIR="$TEST_SKILL_DIR"
  cat > "$SCRIPTS/remote.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  fetch) echo 'agmsg: a newer team key is needed' >&2; exit 18 ;;
  escrow-sync) exec bash "$KEY_GUIDANCE_HELPER" "$2" ;;
esac
EOF
}

@test "send on another server without approval names the conditional handoff and keeps the message queued" {
  missing_approval_key_step
  run bash "$SCRIPTS/send.sh" testteam alice bob 'hand me the key'
  [ "$status" -eq 0 ]
  [[ "$output" == *'If the team keeps its own key,'*"handoff 'testteam' --out <file>"*"unlock 'testteam' --bundle <file>"* ]] || return 1
  [[ "$output" != *'the key step failed (exit 1)'* ]] || return 1
  [[ "$output" != *'a newer team key is needed and could not be fetched:'* ]] || return 1
  [ "$(cat "$T/key-step-exit")" -eq 1 ]
  [ "$(unread_count bob)" -eq 1 ]
}

@test "inbox on another server without approval names handoff with cached mail and without" {
  bash "$SCRIPTS/send.sh" testteam alice bob 'cached while locked' >/dev/null
  missing_approval_key_step
  local pass
  for pass in first empty; do
    run bash "$SCRIPTS/inbox.sh" testteam bob
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *'If the team keeps its own key,'*"handoff 'testteam' --out <file>"*"unlock 'testteam' --bundle <file>"* ]] || return 1
    [[ "$output" != *'the key step failed (exit 1)'* ]] || return 1
    [[ "$output" != *'a newer team key is needed and could not be fetched:'* ]] || return 1
    [ "$(cat "$T/key-step-exit")" -eq 1 ] || return 1
    if [ "$pass" = first ]; then [[ "$output" == *'cached while locked'* ]] || return 1; fi
  done
}

@test "inbox and send: a reached server waiting for a key shows its route, with cached mail and without" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'fetch\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  cat > "$SCRIPTS/remote.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  fetch) echo 'agmsg: a newer team key is needed' >&2; exit 18 ;;
  escrow-sync)
    echo "agmsg: This computer has to be approved once more to get the newer key. Run: bash /safe/remote.sh escrow-install testteam" >&2
    exit 16 ;;
esac
EOF
  run bash "$SCRIPTS/send.sh" testteam alice bob 'waiting for a key'
  [ "$status" -eq 0 ]
  [[ "$output" == *"approved once more"*"escrow-install testteam"* ]] || return 1
  [[ "$output" != *"could not reach the server"* ]] || return 1
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"approved once more"*"escrow-install testteam"*"showing messages already on this computer"* ]] || return 1
  [[ "$output" == *"waiting for a key"* ]] || return 1
  [[ "$output" != *"could not reach the server"* ]] || return 1
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"approved once more"*"escrow-install testteam"* ]] || return 1
  [[ "$output" != *"could not reach the server"* ]] || return 1
}

setup() {
  setup_test_env
  # Pin bare instance-id keying (#93): no test here is about agent-pid
  # resolution, and with no agent ancestor (CI) the ps walk to pid 1 finds
  # nothing anyway, at about 30 ps calls per join.sh. Deterministic under an
  # agent process too.
  export AGMSG_AGENT_PID=""
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-a
  BARRIER="$TEST_SKILL_DIR/mark-barrier"
}

teardown() {
  teardown_test_env
}

# Counts unread via the storage facade (send.sh now writes the event log, not
# the legacy messages table's read_at column — a raw "read_at IS NULL" count
# would silently always read 0 post-flip and never catch a real regression).
unread_count() {
  bash -c '
    source "'"$SCRIPTS"'/lib/storage.sh"
    agmsg_storage_load
    storage_list_unread testteam "$1"
  ' _ "$1" | grep -c .
}

pair_unread_count() {
  bash -c '
    source "'"$SCRIPTS"'/lib/storage.sh"
    agmsg_storage_load
    storage_list_unread "$1" "$2"
  ' _ "$1" "$2" | grep -c .
}

# Wait until the script under test has displayed and is paused before its
# mark UPDATE (barrier .reached appears), with a bounded wait.
await_barrier_reached() {
  for _ in $(seq 1 100); do
    [ -e "$BARRIER.reached" ] && return 0
    sleep 0.05
  done
  return 1
}

# --- inbox.sh -----------------------------------------------------------

@test "inbox/history: unknown teams fail on stderr before self-name hooks (#1714)" {
  # Storage sourcing can print daemon notices too; reject before all of it.
  printf '%s\n' 'echo storage-source-ran >&2; exit 99' > "$SCRIPTS/lib/storage.sh"
  # A hook sentinel proves even a misplaced invocation cannot reach naming.
  printf '%s\n' 'echo naming-hook-ran >&2; exit 99' > "$SCRIPTS/lib/self-name.sh"
  printf '%s\n' 'echo rename-hook-ran >&2; exit 99' > "$SCRIPTS/lib/self-rename.sh"
  local script quiet
  for script in inbox history; do
    for quiet in '' --quiet; do
      run bash -c 'bash "$1" missing-team alice ${2:+"$2"} >"$3" 2>"$4"' _ \
        "$SCRIPTS/$script.sh" "$quiet" "$TEST_SKILL_DIR/stdout" "$TEST_SKILL_DIR/stderr"
      [ "$status" -eq 1 ]
      [ ! -s "$TEST_SKILL_DIR/stdout" ]
      [ "$(cat "$TEST_SKILL_DIR/stderr")" = 'agmsg: team not found: missing-team' ]
    done
  done
}

@test "inbox/history: joined teams without a store retain empty messages (#1714)" {
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/never-written"
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  [ "$output" = 'No new messages.' ]
  run bash "$SCRIPTS/inbox.sh" testteam alice --quiet
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run bash "$SCRIPTS/history.sh" testteam alice
  [ "$status" -eq 0 ]
  [ "$output" = 'No message history.' ]
  [ ! -e "$AGMSG_STORAGE_PATH" ]
}

@test "inbox/history: wrong argument order never reaches naming hooks (#1714)" {
  printf '%s\n' 'echo placement-guard-ran >&2; exit 99' > "$SCRIPTS/lib/self-name.sh"
  local script
  for script in inbox history; do
    run bash "$SCRIPTS/$script.sh" session-id /tmp/project
    [ "$status" -eq 1 ]
    [ "$output" = 'agmsg: team not found: session-id' ]
  done
}

@test "inbox: displays unread messages and marks exactly those as read" {
  bash "$SCRIPTS/send.sh" testteam bob alice "first"
  bash "$SCRIPTS/send.sh" testteam bob alice "second"
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 new message(s):"* ]]
  [[ "$output" == *"first"* ]]
  [[ "$output" == *"second"* ]]
  [ "$(unread_count alice)" -eq 0 ]
}

@test "inbox: --quiet is silent when there is nothing unread" {
  run bash "$SCRIPTS/inbox.sh" testteam alice --quiet
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "inbox: a message arriving between display and mark is NOT marked read unseen" {
  bash "$SCRIPTS/send.sh" testteam bob alice "early"
  # Pause the run between display and mark, land a message inside the window,
  # then release. With the old blanket "WHERE read_at IS NULL" mark, the late
  # message was silently marked read without ever having been displayed.
  AGMSG_TEST_MARK_BARRIER="$BARRIER" bash "$SCRIPTS/inbox.sh" testteam alice \
    </dev/null > "$TEST_SKILL_DIR/first-run.out" 3>&- &
  bg_pid=$!
  await_barrier_reached
  bash "$SCRIPTS/send.sh" testteam bob alice "late"
  : > "$BARRIER.release"
  wait "$bg_pid"
  run cat "$TEST_SKILL_DIR/first-run.out"
  [[ "$output" == *"early"* ]]
  [[ "$output" != *"late"* ]]
  # The late message must still be unread…
  [ "$(unread_count alice)" -eq 1 ]
  # …and surface on the next check
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"late"* ]]
  [ "$(unread_count alice)" -eq 0 ]
}

@test "inbox: a mark-read that loses to a concurrent writer is reported, and the message reappears (#1011)" {
  # Before #1011 the mark's failure was fully swallowed: the message printed,
  # the row stayed unread, the exit code was 0, and nothing said so. The
  # display SELECT reads beside a writer (WAL); only the mark write loses.
  bash "$SCRIPTS/send.sh" testteam bob alice "trapped"
  local db
  db="$(cd "$TEST_SKILL_DIR" && bash -c '. scripts/lib/storage.sh; agmsg_storage_load; agmsg_db_path testteam' 2>/dev/null)"
  [ -n "$db" ] && [ -f "$db" ]

  # Hold the write lock until told to let go (a fifo, not a sleep, so the hold
  # cannot expire mid-test however slowly the inbox runs).
  #
  # The holder's own BEGIN IMMEDIATE needs a busy timeout too, not just the
  # polling probe below: on a loaded runner the probe's first fresh sqlite3
  # process can win the fork/exec race and be mid BEGIN-IMMEDIATE;COMMIT
  # right when the holder (started first, but not yet scheduled) finally
  # gets to its own BEGIN IMMEDIATE. Without a timeout that single collision
  # fails the holder outright ("database is locked") instead of retrying,
  # and the rest of the test never gets a lock to observe. Seen on CI as
  # `wait "$holder"' failing with exactly that error, on both an integration
  # branch and main (#1011 test flake, same shape as #1518).
  mkfifo "$TEST_SKILL_DIR/hold.release"
  ( printf 'BEGIN IMMEDIATE;\nSELECT 1;\n'; cat "$TEST_SKILL_DIR/hold.release"; printf 'COMMIT;\n' ) \
    | sqlite3 -cmd '.timeout 5000' "$db" >/dev/null &
  holder=$!
  # Proceed only once a real write attempt has failed — the backgrounded holder
  # existing is not the lock being held. No assertion may run while the holder
  # is still parked on the fifo: a failed assert would abort the test body
  # before the release, leaving a lock-holding process behind instead of a
  # clean red. So this path, like the main one, releases before it judges.
  local held=0
  for _ in $(seq 1 100); do
    if ! sqlite3 -cmd '.timeout 20' "$db" 'BEGIN IMMEDIATE; COMMIT;' >/dev/null 2>&1; then held=1; break; fi
    sleep 0.05
  done
  if [ "$held" -ne 1 ]; then
    : > "$TEST_SKILL_DIR/hold.release"
    wait "$holder"
    false
  fi

  local st=0
  AGMSG_BUSY_TIMEOUT=200 bash "$SCRIPTS/inbox.sh" testteam alice \
    > "$TEST_SKILL_DIR/held.out" 2> "$TEST_SKILL_DIR/held.err" || st=$?
  # The run under contention is over; let the holder go BEFORE any assertion.
  : > "$TEST_SKILL_DIR/hold.release"
  wait "$holder"

  # Delivered, exit 0 — and the failed mark is now SAID, not swallowed.
  [ "$st" -eq 0 ]
  grep -q 'trapped' "$TEST_SKILL_DIR/held.out"
  grep -q 'failed to record read state for 1 displayed message(s)' "$TEST_SKILL_DIR/held.err"
  grep -q '#1011' "$TEST_SKILL_DIR/held.err"
  # All-unread is a fact about THIS driver (sqlite marks in one transaction);
  # the jsonl driver can legitimately leave a partial batch, which is why the
  # diagnostic says "some or all".
  [ "$(unread_count alice)" -eq 1 ]

  # The same inbox once the writer is gone: shown again, marked, and silent.
  st=0
  bash "$SCRIPTS/inbox.sh" testteam alice \
    > "$TEST_SKILL_DIR/free.out" 2> "$TEST_SKILL_DIR/free.err" || st=$?
  [ "$st" -eq 0 ]
  grep -q 'trapped' "$TEST_SKILL_DIR/free.out"
  # Not `! grep -q`: a negated non-last command cannot fail a bats test (#670).
  [ "$(grep -c '#1011' "$TEST_SKILL_DIR/free.err" || true)" -eq 0 ]
  [ "$(unread_count alice)" -eq 0 ]
}

@test "send.sh: a store another writer holds is said, not exit 1 in silence" {
  local db holder held=0
  db="$(cd "$TEST_SKILL_DIR" && bash -c '. scripts/lib/storage.sh; agmsg_storage_load; agmsg_db_path testteam' 2>/dev/null)"
  [ -n "$db" ] && [ -f "$db" ]
  mkfifo "$TEST_SKILL_DIR/hold.release"
  ( printf 'BEGIN IMMEDIATE;\nSELECT 1;\n'; cat "$TEST_SKILL_DIR/hold.release"; printf 'COMMIT;\n' ) \
    | sqlite3 -cmd '.timeout 5000' "$db" >/dev/null &
  holder=$!
  local _
  for _ in $(seq 1 100); do
    if ! sqlite3 -cmd '.timeout 20' "$db" 'BEGIN IMMEDIATE; COMMIT;' >/dev/null 2>&1; then held=1; break; fi
    sleep 0.05
  done
  if [ "$held" -ne 1 ]; then
    : > "$TEST_SKILL_DIR/hold.release"
    wait "$holder"
    false
  fi
  local st=0
  AGMSG_BUSY_TIMEOUT=200 bash "$SCRIPTS/send.sh" testteam alice bob "held message" --force \
    > "$TEST_SKILL_DIR/send.out" 2> "$TEST_SKILL_DIR/send.err" || st=$?
  : > "$TEST_SKILL_DIR/hold.release"
  wait "$holder"
  [ "$st" -ne 0 ]
  grep -q 'the message store is busy' "$TEST_SKILL_DIR/send.err"
  grep -q 'was not stored; nothing was sent' "$TEST_SKILL_DIR/send.err"
  [ ! -s "$TEST_SKILL_DIR/send.out" ]
  # Nothing was stored, and once the lock is gone the same send goes through.
  [ "$(sqlite3 "$db" "SELECT COUNT(*) FROM messages WHERE body='held message';")" -eq 0 ]
  run bash "$SCRIPTS/send.sh" testteam alice bob "held message" --force
  [ "$status" -eq 0 ]
  [ "$(sqlite3 "$db" "SELECT COUNT(*) FROM messages WHERE body='held message';")" -eq 1 ]
}


# Make ONE team's store unreadable without touching any other team's.
#
# Teams share a single store until they are partitioned, so corrupting the file
# a team resolves to by default breaks every team at once -- and then the FIRST
# team fails, which is the harmless case, not the one under test. Switching this
# team to its own partition first is what makes the failure land where the
# defect needs it: after an earlier team has already been marked read.
_break_only_this_teams_store() {
  local team="$1" cfg="$TEST_SKILL_DIR/teams/$1/config.json" updated db
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.drivers.partition', 'per-team');")"
  printf '%s' "$updated" > "$cfg"
  db="$(cd "$TEST_SKILL_DIR" && bash -c '. scripts/lib/storage.sh; agmsg_storage_load; agmsg_db_path '"$team" 2>/dev/null)"
  [ -n "$db" ] || return 1
  mkdir -p "$(dirname "$db")"
  printf 'not a database' > "$db"
}

# --- check-inbox.sh ------------------------------------------------------

@test "check-inbox.sh: an unregistered type is a usage error, not a silent empty inbox (#1829)" {
  # The bug this pins: identities.sh treats the type argument as an opaque SQL
  # filter value, so an unregistered one (most often an agent NAME passed
  # where a type belongs) just matches zero rows -- indistinguishable, before
  # this fix, from a real agent of a real type with nothing to deliver.
  run bash -c 'bash "$1/check-inbox.sh" alice "$2" </dev/null 2>&1 1>/dev/null' \
    _ "$SCRIPTS" /tmp/project-a
  [ "$status" -ne 0 ]
  echo "$output" | grep -qF "'alice' is not a registered agent type"
  [[ "$output" == *"inbox.sh <team> <agent>"* ]]
}

@test "check-inbox.sh: a registered type with nothing registered for this project stays silent (#1829)" {
  # The negative control: #1829's fix must not turn the ordinary, harmless
  # "no identity here" case into an error too.
  run bash "$SCRIPTS/check-inbox.sh" claude-code /tmp/nothing-registered-here </dev/null
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# What the hook runtimes actually do with a Stop-hook run, applied to a real
# invocation of check-inbox.sh.
#
# The contract is theirs, not ours: as DOCUMENTED, stdout is read as control
# JSON only when the process exits 0, and a non-zero exit is logged as a hook
# failure with the output discarded. Measured on Claude Code 2.1.226 it was
# processed on exit 0, 1, 2 and 3 alike (#658), so the two disagree — and this
# helper models the documented rule deliberately, because a helper that assumed
# the laxer observed behaviour would stop catching the defect on any runtime
# that follows the document. Asserting on the shell's stdout alone cannot see
# either: the first attempt at this fix emitted the messages and then exited
# non-zero, so it was inert on the only path that was broken while its tests
# passed.
#
# The parse is part of the contract too. Returning raw stdout would stay green
# for malformed JSON, for a payload under some other key, or for text outside
# `reason` — none of which an operator would ever see. So this parses, requires
# `decision` to be `block`, and returns ONLY `reason`: exactly the bytes the
# runtime puts in front of a person.
#
# Prints that text, or nothing at all.
delivered_to_operator() {
  local out status
  out="$(bash "$SCRIPTS/check-inbox.sh" claude-code /tmp/project-a </dev/null 2>/dev/null)" && status=0 || status=$?
  [ "$status" -eq 0 ] || return 0                 # the runtime's rule
  [ -n "$out" ] || return 0
  # Valid JSON, decision=block, and then the reason — each a separate gate so a
  # payload that fails any one of them delivers nothing.
  local esc parsed
  esc="$(printf '%s' "$out" | sed "s/'/''/g")"
  parsed="$(sqlite_mem "SELECT CASE
      WHEN json_valid('$esc') = 0 THEN ''
      WHEN json_extract('$esc', '\$.decision') IS NOT 'block' THEN ''
      ELSE COALESCE(json_extract('$esc', '\$.reason'), '') END;")"
  printf '%s' "$parsed"
}

@test "check-inbox: a broken team stops the poll without losing either side (#637)" {
  # Three teams, so the payload's own claim can be checked against reality:
  #   aateam  succeeds and is marked read   -> must be DELIVERED
  #   mmteam  store unreadable              -> stops the loop
  #   zzteam  holds an unread message       -> must stay unread, undelivered
  #
  # Two teams could not test this. The text says "teams after it were not
  # checked; their messages stay unread" — with nothing after the failure that
  # sentence was unverified, and a version that silently consumed the rest
  # would have passed.
  bash "$SCRIPTS/join.sh" aateam alice claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/join.sh" aateam bob claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/join.sh" mmteam alice claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/join.sh" zzteam alice claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/join.sh" zzteam bob claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/send.sh" aateam bob alice "before the break" >/dev/null
  bash "$SCRIPTS/send.sh" zzteam bob alice "after the break" >/dev/null
  _break_only_this_teams_store mmteam

  run delivered_to_operator

  # The earlier team's message reached a person.
  [[ "$output" == *"before the break"* ]]
  # The later team's did not.
  [[ "$output" != *"after the break"* ]]
  # And the payload says why, naming the team it stopped on.
  [[ "$output" == *"stopped early"* ]]
  [[ "$output" == *"mmteam"* ]]
  [[ "$output" == *"stay unread"* ]]

  # The claim matches the store: the later team's message is still unread, so
  # the next poll will offer it.
  local left
  left="$(bash -c '
    source "'"$SCRIPTS"'/lib/storage.sh"
    agmsg_storage_load
    storage_list_unread zzteam alice
  ' | grep -c .)"
  [ "$left" -eq 1 ]
}

@test "check-inbox: a failure with nothing accumulated does not report 'no new messages' (#637)" {
  # The other half. With nothing to deliver there is no payload to protect, so
  # the status is free to carry the failure — and it must, because claiming
  # "no new messages" states something this run never established.
  bash "$SCRIPTS/join.sh" zzlastteam alice claude-code /tmp/project-a >/dev/null
  _break_only_this_teams_store zzlastteam

  run bash "$SCRIPTS/check-inbox.sh" claude-code /tmp/project-a </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" != *"no new messages"* ]]
}

@test "bash: a condition context suppresses a nested set -e, even after a later sentinel (#637)" {
  # The property the boundary depends on, pinned on its own so nobody has to
  # rediscover it from a broken poll.
  #
  # A subshell that sets its own `set -e` still does not abort when the whole
  # substitution is the left side of `||` — and the trap is not that the status
  # is lost, it is that a LATER command supplies a different one. Checking only
  # "does a failure come out" misses it whenever a sentinel follows the failure,
  # which is exactly the shape that made a backend error read as "no unread".
  run bash -c '
    set -euo pipefail
    out=$( set -euo pipefail; false; [ -n "" ] || exit 98; echo unreachable ) || rc=$?
    printf "conditional=%s\n" "${rc:-0}"
  '
  [ "$status" -eq 0 ]
  # 98, not 1: the false did not stop it, the sentinel two commands later did.
  [[ "$output" == *"conditional=98"* ]]

  run bash -c '
    set -euo pipefail
    set +e
    out=$( set -euo pipefail; false; [ -n "" ] || exit 98; echo unreachable )
    rc=$?
    set -e
    printf "plain=%s\n" "$rc"
  '
  [ "$status" -eq 0 ]
  # 1: the failure is what came out, because nothing ran after it.
  [[ "$output" == *"plain=1"* ]]
}

@test "check-inbox: multiple identities poll only the first agent's exact team rows" {
  local project="/tmp/exact-pair-project"
  bash "$SCRIPTS/join.sh" alpha alice claude-code "$project"
  bash "$SCRIPTS/join.sh" beta bob claude-code "$project"

  bash "$SCRIPTS/send.sh" alpha system alice "alpha-alice-exact" --force >/dev/null
  bash "$SCRIPTS/send.sh" alpha system bob   "alpha-bob-cross" --force >/dev/null
  bash "$SCRIPTS/send.sh" beta  system alice "beta-alice-cross" --force >/dev/null
  bash "$SCRIPTS/send.sh" beta  system bob   "beta-bob-exact" --force >/dev/null

  run bash -c "echo '{}' | bash '$SCRIPTS/check-inbox.sh' claude-code '$project'"
  [ "$status" -eq 0 ]
  grep -q -F -- 'alpha-alice-exact' <<<"$output"
  refute grep -q -F -- 'alpha-bob-cross' <<<"$output"
  refute grep -q -F -- 'beta-alice-cross' <<<"$output"
  refute grep -q -F -- 'beta-bob-exact' <<<"$output"

  [ "$(pair_unread_count alpha alice)" -eq 0 ]
  [ "$(pair_unread_count alpha bob)" -eq 1 ]
  [ "$(pair_unread_count beta alice)" -eq 1 ]
  [ "$(pair_unread_count beta bob)" -eq 1 ]
}

@test "check-inbox: a subdirectory invocation resolves to the registered project root" {
  # Registration lives at the root; the Stop hook bakes in whatever path the
  # session was started from, so a nested invocation must still find it.
  bash "$SCRIPTS/join.sh" gamma carol claude-code /tmp/exact-pair-root

  bash "$SCRIPTS/send.sh" gamma system carol "root-resolved" --force >/dev/null

  run bash -c "echo '{}' | bash '$SCRIPTS/check-inbox.sh' claude-code /tmp/exact-pair-root/nested/subdir"
  [ "$status" -eq 0 ]
  grep -q -F -- 'root-resolved' <<<"$output"
  [ "$(pair_unread_count gamma carol)" -eq 0 ]
}

@test "check-inbox: a message arriving between display and mark is NOT marked read unseen" {
  bash "$SCRIPTS/send.sh" testteam bob alice "early"
  AGMSG_TEST_MARK_BARRIER="$BARRIER" bash "$SCRIPTS/check-inbox.sh" claude-code /tmp/project-a \
    </dev/null > "$TEST_SKILL_DIR/check-run.out" 2>/dev/null 3>&- &
  bg_pid=$!
  await_barrier_reached
  bash "$SCRIPTS/send.sh" testteam bob alice "late"
  : > "$BARRIER.release"
  wait "$bg_pid" || true
  run cat "$TEST_SKILL_DIR/check-run.out"
  [[ "$output" == *"early"* ]]
  [[ "$output" != *"late"* ]]
  # The late message was not silently marked read by the first run
  [ "$(unread_count alice)" -eq 1 ]
}

# --- #1003: codex mid-turn delivery via PostToolUse emits the shape 0.149.1 wants ---
#
# These guard the "broken but green" case: a test that only checks a
# PostToolUse hook entry EXISTS stays green even if check-inbox emits the wrong
# shape. So they assert the SHAPE check-inbox actually emits, per event. (Whether
# the model then receives it is unobserved — see the PR; measured here is only the
# wire shape codex-cli 0.149.1's parser accepts vs rejects.)

_codex_proj() {
  local p="$TEST_SKILL_DIR/codexproj"
  mkdir -p "$p"
  bash "$SCRIPTS/join.sh" ctm alice codex "$p" >/dev/null
  bash "$SCRIPTS/join.sh" ctm bob   codex "$p" >/dev/null
  printf '%s' "$p"
}

@test "check-inbox codex PostToolUse: a pending message emits a hookSpecificOutput object (#1003)" {
  local p; p=$(_codex_proj)
  bash "$SCRIPTS/send.sh" ctm bob alice "mid-turn ping"
  run bash -c 'printf "{}" | "$1" codex "$2" PostToolUse' _ "$SCRIPTS/check-inbox.sh" "$p"
  [ "$status" -eq 0 ]
  grep -q '"hookSpecificOutput"' <<<"$output"
  grep -q '"hookEventName":"PostToolUse"' <<<"$output"
  grep -q '"additionalContext"' <<<"$output"
  grep -q 'mid-turn ping' <<<"$output"
  # Must NOT emit the Stop-event shapes for a PostToolUse event.
  refute grep -q '"decision"' <<<"$output"
  refute grep -q '"systemMessage"' <<<"$output"
}

@test "check-inbox codex PostToolUse: nothing to deliver emits no bytes (#1003)" {
  local p; p=$(_codex_proj)
  # No message sent. A malformed/empty JSON body is a failure to codex 0.149.1,
  # so a no-op turn must emit nothing at all (not an empty additionalContext).
  run bash -c 'printf "{}" | "$1" codex "$2" PostToolUse' _ "$SCRIPTS/check-inbox.sh" "$p"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "check-inbox codex Stop (default event) shape is unchanged by #1003" {
  local p; p=$(_codex_proj)
  bash "$SCRIPTS/send.sh" ctm bob alice "at stop"
  run bash -c 'printf "{}" | "$1" codex "$2"' _ "$SCRIPTS/check-inbox.sh" "$p"
  [ "$status" -eq 0 ]
  grep -q '"decision": "block"' <<<"$output"
  grep -q 'at stop' <<<"$output"
  refute grep -q 'hookSpecificOutput' <<<"$output"
}

@test "check-inbox codex PostToolUse is additive: displays without consuming, and does not gate Stop (#1003)" {
  # The #677/#1004 intersection control. PostToolUse is the UNVERIFIED path
  # (model receipt unobserved); it must neither consume read state nor suppress
  # the verified Stop path via the shared cooldown marker.
  local p; p=$(_codex_proj)
  bash "$SCRIPTS/send.sh" ctm bob alice "additive"
  [ "$(pair_unread_count ctm alice)" -eq 1 ]

  # PostToolUse displays it ...
  run bash -c 'printf "{}" | "$1" codex "$2" PostToolUse' _ "$SCRIPTS/check-inbox.sh" "$p"
  [ "$status" -eq 0 ]
  grep -q 'additive' <<<"$output"
  # ... but does NOT consume it: an unverified path must not mark read.
  [ "$(pair_unread_count ctm alice)" -eq 1 ]

  # Stop, immediately and with no time advance, must STILL deliver and consume it.
  # If PostToolUse shared Stop's cooldown marker, this Stop would exit at the gate
  # and deliver nothing — the unverified path silencing the verified one.
  run bash -c 'printf "{}" | "$1" codex "$2"' _ "$SCRIPTS/check-inbox.sh" "$p"
  [ "$status" -eq 0 ]
  grep -q 'additive' <<<"$output"
  [ "$(pair_unread_count ctm alice)" -eq 0 ]
}

@test "inbox: an unread backlog past the argv ceiling still delivers (#1045/#777, stdin)" {
  # The old inline-SQL path handed the whole backlog to sqlite3 as ONE argv
  # element; once that exceeded the OS argument limit the call failed and the
  # backlog could never clear itself. Building the statement into a temp file and
  # passing it on stdin removes the ceiling.
  #
  # The backlog is built from many NORMAL-sized messages -- the real shape of the
  # bug -- so the fixture itself never puts an oversized argument on argv. Linux
  # caps a single argv element at 128 KB (MAX_ARG_STRLEN), which macOS does not;
  # the earlier 200 KB single body passed on macOS and failed on the ubuntu
  # runner with "Argument list too long". The COUNT is derived from the measured
  # ARG_MAX so the delivered batch is guaranteed to exceed it ON THIS host -- a
  # fixed size can sit under the limit where ARG_MAX is larger and pass green
  # without exercising the ceiling at all.
  local arg_max body count total i last filler
  arg_max="$(getconf ARG_MAX)"
  body=90000                                    # one message body, < 128 KB per-arg cap
  count=$(( arg_max / body + 3 ))               # total payload > ARG_MAX, with margin
  total=$(( count * body ))
  [ "$total" -gt "$arg_max" ]                   # guarantee the ceiling is actually exceeded
  filler="$(head -c "$body" /dev/zero | tr '\0' x)"
  for i in $(seq 1 "$count"); do
    bash "$SCRIPTS/send.sh" testteam bob alice "MSG${i}-${filler}-END${i}" >/dev/null
  done
  last="$count"
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  grep -q "${count} new message(s):" <<<"$output"
  # the first and last actually came through -- not a truncated or empty head
  grep -q "MSG1-" <<<"$output"
  grep -q "END${last}" <<<"$output"
}

# --- argv-length regression (#777) ---------------------------------------
#
# check-inbox.sh used to embed the whole unread backlog into ONE argv element
# for `sqlite3 ':memory:' "<embedded SQL>"`. 100 messages of ~2000 bytes each
# is about 200,000 bytes of body alone, well past Linux's MAX_ARG_STRLEN
# (131,072 bytes -- measured directly in this same suite's environment, and
# documented in scripts/history.sh; the ceiling is smaller still on Windows:
# 32,767 characters). Before the fix this failed every single run with
# "Argument list too long" -- the backlog that triggered it never shrinks on
# its own, so it never recovered.

@test "check-inbox: a backlog large enough to exceed the OS argv ceiling still delivers and marks read (#777)" {
  bulk_send_direct testteam bob alice 100 2000 CIBIG

  # Not delivered_to_operator() here: that helper embeds the WHOLE payload
  # into its own single-shot json_valid('$esc') probe (an sqlite3 argv
  # element again, just on the test side), so a body this size would trip
  # the identical #777 ceiling one layer up and fail for a reason that has
  # nothing to do with check-inbox.sh. Reading raw stdout directly, the way
  # "multiple identities poll only the first agent's exact team rows" above
  # already does, keeps this test pinned on the script under test.
  run bash -c "echo '{}' | bash '$SCRIPTS/check-inbox.sh' claude-code /tmp/project-a"
  [ "$status" -eq 0 ]
  grep -qF -- "CIBIG-0-" <<< "$output"
  grep -qF -- "CIBIG-99-" <<< "$output"
  [ "$(unread_count alice)" -eq 0 ]
}

@test "inbox: a body cut in the middle of a multibyte character does not stop the inbox, and every message is shown and marked read" {
  # A UTF-8 locale's sed rejected such a body ("illegal byte sequence") and the
  # whole read failed with exit 1.
  export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
  bash "$SCRIPTS/send.sh" testteam alice bob "first ok"
  bash "$SCRIPTS/send.sh" testteam alice bob "result=$(printf '\xe3\x81')"
  bash "$SCRIPTS/send.sh" testteam alice bob "result=$(printf '\x80\x82')"
  bash "$SCRIPTS/send.sh" testteam alice bob "last ok"

  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  LC_ALL=C grep -qF "4 new message(s)" <<<"$output"
  LC_ALL=C grep -qF "first ok" <<<"$output"
  # The bad bytes themselves arrive unchanged (E3 81 right after "result="),
  # not dropped or replaced.
  LC_ALL=C grep -qF "result=$(printf '\xe3\x81')" <<<"$output"
  LC_ALL=C grep -qF "result=$(printf '\x80\x82')" <<<"$output"
  LC_ALL=C grep -qF "last ok" <<<"$output"
  [ "$(unread_count bob)" -eq 0 ]
}

@test "history: a body cut in the middle of a multibyte character does not stop the history" {
  export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
  bash "$SCRIPTS/send.sh" testteam alice bob "first ok"
  bash "$SCRIPTS/send.sh" testteam alice bob "result=$(printf '\xe3\x81')"
  bash "$SCRIPTS/send.sh" testteam alice bob "result=$(printf '\x80\x82')"
  bash "$SCRIPTS/send.sh" testteam alice bob "last ok"

  run bash "$SCRIPTS/history.sh" testteam bob
  [ "$status" -eq 0 ]
  LC_ALL=C grep -qF "first ok" <<<"$output"
  # The bad bytes themselves arrive unchanged (E3 81 right after "result="),
  # not dropped or replaced.
  LC_ALL=C grep -qF "result=$(printf '\xe3\x81')" <<<"$output"
  LC_ALL=C grep -qF "result=$(printf '\x80\x82')" <<<"$output"
  LC_ALL=C grep -qF "last ok" <<<"$output"
}

setup_notice_probe() {
  export AGMSG_DAEMON_NOTICE_SKIP=1
  export TEST_NOTICE_ARGS="$TEST_SKILL_DIR/notice-args"
  local fake_node="$TEST_SKILL_DIR/notice-node"
  cat > "$fake_node" <<'SCRIPT'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$TEST_NOTICE_ARGS"
SCRIPT
  chmod +x "$fake_node"
  mkdir -p "$TEST_SKILL_DIR/run"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" 'CREATE TABLE meta (node_path TEXT);' >/dev/null
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "INSERT INTO meta VALUES ('$fake_node');" >/dev/null
}

@test "inbox: acknowledges a Codex notice after reading and also when already empty" {
  setup_notice_probe
  bash "$SCRIPTS/send.sh" testteam bob alice "first"

  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  grep -qF "first" <<<"$output"
  [ ! -e "$TEST_NOTICE_ARGS" ]

  run bash "$SCRIPTS/inbox.sh" testteam alice --quiet --notice-nonce empty-notice
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(tail -4 "$TEST_NOTICE_ARGS")" = "$(printf '%s\n' --codex-notice-ack testteam alice empty-notice)" ]

  bash "$SCRIPTS/send.sh" testteam bob alice "second"
  run bash "$SCRIPTS/inbox.sh" testteam alice --notice-nonce unread-notice
  [ "$status" -eq 0 ]
  grep -qF "second" <<<"$output"
  [ "$(tail -4 "$TEST_NOTICE_ARGS")" = "$(printf '%s\n' --codex-notice-ack testteam alice unread-notice)" ]

  run bash "$SCRIPTS/inbox.sh" testteam alice --notice-nonce
  [ "$status" -eq 1 ]
  [ "$(tail -1 "$TEST_NOTICE_ARGS")" = unread-notice ]
}

@test "inbox: a failed mark-read does not acknowledge a Codex notice" {
  setup_notice_probe
  bash "$SCRIPTS/send.sh" testteam bob alice "still unread"
  printf '\n%s\n' 'storage_mark_read_batch() { return 1; }' >> "$SCRIPTS/drivers/storage/sqlite.sh"

  run bash "$SCRIPTS/inbox.sh" testteam alice --notice-nonce unread-notice
  [ "$status" -eq 0 ]
  grep -qF 'still unread' <<<"$output"
  grep -qF 'failed to record read state' <<<"$output"
  [ ! -e "$TEST_NOTICE_ARGS" ]
  [ "$(unread_count alice)" -eq 1 ]
}

@test "inbox: rejects whitespace and punctuation in a Codex notice nonce" {
  setup_notice_probe
  bash "$SCRIPTS/send.sh" testteam bob alice "still unread"

  local invalid_nonce
  for invalid_nonce in 'two words' 'bad;nonce'; do
    run bash "$SCRIPTS/inbox.sh" testteam alice --notice-nonce "$invalid_nonce"
    [ "$status" -eq 1 ]
    [ "$output" = 'agmsg: --notice-nonce requires a notice nonce' ]
    [ ! -e "$TEST_NOTICE_ARGS" ]
    [ "$(unread_count alice)" -eq 1 ]
  done
}

@test "inbox: --notice-nonce with --wait acknowledges and still waits, in either order" {
  setup_notice_probe
  wait_stub '{"type":"nothing"}' ''

  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3 --notice-nonce first-nonce
  [ "$status" -eq 0 ]
  grep -qF 'No new messages.' <<<"$output"
  [ "$(tail -4 "$TEST_NOTICE_ARGS")" = "$(printf '%s\n' --codex-notice-ack testteam bob first-nonce)" ]
  grep -qF 'testteam bob 3' "$TEST_SKILL_DIR/stub-args"

  rm -f "$TEST_SKILL_DIR/stub-args"
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --notice-nonce second-nonce --wait 3
  [ "$status" -eq 0 ]
  [ "$(tail -4 "$TEST_NOTICE_ARGS")" = "$(printf '%s\n' --codex-notice-ack testteam bob second-nonce)" ]
  grep -qF 'testteam bob 3' "$TEST_SKILL_DIR/stub-args"
}

@test "inbox: an unknown option is ignored" {
  run bash "$SCRIPTS/inbox.sh" testteam bob --no-such-option
  [ "$status" -eq 0 ]
  grep -qF 'No new messages.' <<<"$output"
}

# --- --wait [SECONDS]: ask agmsgd to wait; anything but a message is the plain check ---

# A stand-in for node that answers the wait client with one chosen line.
wait_stub() {
  mkdir -p "$TEST_SKILL_DIR/stubbin"
  cat > "$TEST_SKILL_DIR/stubbin/node" <<STUB
#!/usr/bin/env bash
echo "\$@" >> "$TEST_SKILL_DIR/stub-args"
$2
echo '$1'
STUB
  chmod +x "$TEST_SKILL_DIR/stubbin/node"
}

@test "inbox --wait with no agmsgd is the plain check" {
  run env PATH="/nonexistent:/usr/bin:/bin" bash "$SCRIPTS/inbox.sh" testteam bob --wait 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"No new messages."* ]]
}

@test "inbox --wait does not wait when a message is already unread" {
  bash "$SCRIPTS/send.sh" testteam alice bob "already here"
  wait_stub '{"type":"nothing"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 5
  [ "$status" -eq 0 ]
  grep -q -F -- 'already here' <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/stub-args" ]
}

@test "inbox --wait: a message that arrives during the wait is shown and marked read" {
  wait_stub '{"type":"messages","messages":[]}' "bash '$SCRIPTS/send.sh' testteam alice bob 'late one' >/dev/null"
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 5
  [ "$status" -eq 0 ]
  grep -q -F -- 'late one' <<<"$output"
  [ "$(pair_unread_count testteam bob)" -eq 0 ]
  grep -q " 5 testteam bob\| testteam bob 5" "$TEST_SKILL_DIR/stub-args" || grep -q "testteam bob 5" "$TEST_SKILL_DIR/stub-args"
}

@test "inbox --wait: nothing at the end of the wait says No new messages." {
  wait_stub '{"type":"nothing","checked_at":"x"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"No new messages."* ]]
}

@test "inbox --wait: busy prints nothing and exits 0" {
  wait_stub '{"type":"busy"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "inbox --wait: could_not_check is said, never turned into nothing" {
  wait_stub '{"type":"could_not_check","reason":"team storage is jsonl"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  grep -q -F -- 'I could not check for new messages: team storage is jsonl' <<<"$output"
  [[ "$output" != *"No new messages."* ]]
}

@test "inbox --wait: ended is its own line" {
  wait_stub '{"type":"ended"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"the wait ended without an answer"* ]]
}

@test "inbox --wait: a wait replaced by a newer conversation ends silently" {
  wait_stub '{"type":"ended","reason":"superseded"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "inbox bare --wait reads delivery.agent.wait_seconds, default 600" {
  wait_stub '{"type":"nothing"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait
  [ "$status" -eq 0 ]
  grep -q "testteam bob 600" "$TEST_SKILL_DIR/stub-args"
  bash "$SCRIPTS/config.sh" set delivery.agent.wait_seconds 90 >/dev/null
  rm -f "$TEST_SKILL_DIR/stub-args"
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait
  grep -q "testteam bob 90" "$TEST_SKILL_DIR/stub-args"
}

@test "inbox --wait refuses a length that is not 1 to 3600 and does not wait" {
  wait_stub '{"type":"nothing"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 7200
  [ "$status" -eq 0 ]
  grep -q -F -- '1 to 3600' <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/stub-args" ]
}

@test "inbox --quiet never waits" {
  wait_stub '{"type":"messages"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --quiet --wait 5
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$TEST_SKILL_DIR/stub-args" ]
}

@test "inbox --wait: a wait that started and failed is said, not turned into nothing" {
  wait_stub '{"type":"failed","reason":"agmsgd did not answer the wait"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  grep -q -F -- 'the wait did not finish: agmsgd did not answer the wait' <<<"$output"
  [[ "$output" != *"No new messages."* ]]
}

@test "inbox --wait: storage agmsgd does not serve takes the plain nothing-new answer" {
  wait_stub '{"type":"could_not_check","reason":"testteam storage is jsonl, not yet supported by check"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  grep -q -F -- 'No new messages.' <<<"$output"
  [[ "$output" != *"could not check"* ]]
}

# --- plain inbox on an always-on host asks agmsgd's check first (rule 4) ---

make_host() {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'muse\n' > "$TEST_SKILL_DIR/run/install-terminal"
  # These tests are about the check/wait client-call contract (busy, failed,
  # unavailable, ...), not readiness itself -- that has its own coverage in
  # test_agent_ready.bats. Stand in for a confirmed-up agmsgd so the gate
  # added in agent-ready.sh does not also have to be modelled here.
  cat > "$TEST_SKILL_DIR/scripts/lib/agent-ready.sh" <<'EOF'
agmsg_agent_role_ready() { return 0; }
EOF
}

@test "plain inbox on a PC starts nothing for the wait rules" {
  bash "$SCRIPTS/send.sh" testteam alice bob "hello pc"
  wait_stub '{"type":"busy"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  grep -q -F -- 'hello pc' <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/stub-args" ]
}

@test "plain inbox on an always-on host: an open wait means busy, nothing shown, nothing marked" {
  make_host
  bash "$SCRIPTS/send.sh" testteam alice bob "for the waiting conversation"
  wait_stub '{"type":"busy"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(pair_unread_count testteam bob)" -eq 1 ]
  grep -q -- "--check" "$TEST_SKILL_DIR/stub-args"
}

@test "plain inbox on an always-on host with no open wait reads as usual, and --session is passed on" {
  make_host
  bash "$SCRIPTS/send.sh" testteam alice bob "ordinary"
  wait_stub '{"type":"nothing"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --session s2
  [ "$status" -eq 0 ]
  grep -q -F -- 'ordinary' <<<"$output"
  grep -q -- "--check .* testteam bob s2" "$TEST_SKILL_DIR/stub-args"
}

@test "inbox --wait on an always-on host sends the check first, then the wait" {
  make_host
  wait_stub '{"type":"nothing"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  [ "$(grep -c -- "--check" "$TEST_SKILL_DIR/stub-args")" -eq 1 ]
  [ "$(wc -l < "$TEST_SKILL_DIR/stub-args" | tr -d ' ')" -eq 2 ]
}

@test "inbox --wait: an older agmsgd (no wait on a team with a server binding) gives the ordinary check and says how to restart it" {
  wait_stub '{"type":"server_synced"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  local cmd; cmd="$(printf '%q' "$SCRIPTS/agmsg")"
  [[ "$output" == *"agmsg: agmsgd is still the version from before the update. Restart it: $cmd daemon stop && $cmd daemon start"* ]]
  refute grep -q -F -- 'ordinary check' <<<"$output"
  [[ "$output" == *"No new messages."* ]]
}

@test "inbox --wait on an always-on host asks check first too: busy means nothing read, nothing marked" {
  make_host
  bash "$SCRIPTS/send.sh" testteam alice bob "unread during an open wait"
  wait_stub '{"type":"busy"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(pair_unread_count testteam bob)" -eq 1 ]
}

@test "inbox --wait --session on an always-on host sends the session with the check" {
  make_host
  wait_stub '{"type":"nothing"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 3 --session s2
  [ "$status" -eq 0 ]
  grep -q -- "--check .* testteam bob s2" "$TEST_SKILL_DIR/stub-args"
}

@test "plain inbox on an always-on host: a check that started and failed says so and reads directly" {
  make_host
  bash "$SCRIPTS/send.sh" testteam alice bob "still delivered"
  wait_stub '{"type":"failed","reason":"agmsgd did not answer"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  grep -q -F -- 'agmsgd did not answer the check; reading directly' <<<"$output"
  grep -q -F -- 'still delivered' <<<"$output"
  [ "$(pair_unread_count testteam bob)" -eq 0 ]
}

@test "plain inbox on an always-on host: agmsgd absent (unavailable) reads as usual" {
  make_host
  bash "$SCRIPTS/send.sh" testteam alice bob "still delivered"
  wait_stub '{"type":"unavailable","reason":"agmsgd is not running"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"still delivered"* ]]
}

@test "plain inbox on an always-on host: agmsgd off on purpose reads directly, with no false fallback line" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'muse\n' > "$TEST_SKILL_DIR/run/install-terminal"
  cat > "$TEST_SKILL_DIR/scripts/lib/agent-ready.sh" <<'EOF'
agmsg_agent_role_ready() { return 2; }
EOF
  bash "$SCRIPTS/send.sh" testteam alice bob "still delivered, intent off"
  wait_stub '{"type":"nothing"}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  grep -q -F -- 'still delivered, intent off' <<<"$output"
  refute grep -q -F -- 'did not come up' <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/stub-args" ]
}

@test "inbox --wait: messages answered before the server was checked say so, with the last check time" {
  wait_stub '{"type":"messages","messages":[],"stale":true,"checked_at":"2026-12-24T10:00:00.000Z"}' "bash '$SCRIPTS/send.sh' testteam alice bob 'cached one' >/dev/null"
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 5
  [ "$status" -eq 0 ]
  grep -q -F -- 'agmsg: not checked with the server since 10:00:00 UTC; these are the messages already on this machine.' <<<"$output"
  [[ "$output" == *"cached one"* ]]
}

@test "inbox --wait: a nothing that a later round could not confirm says how old the server check is" {
  wait_stub '{"type":"nothing","checked_at":"2026-12-24T09:59:50.000Z","stale":true}' ''
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 5
  [ "$status" -eq 0 ]
  grep -q -F -- 'agmsg: not checked with the server since 09:59:50 UTC.' <<<"$output"
  [[ "$output" == *"No new messages."* ]]
}

@test "inbox --wait: cached messages with no server check on record say not checked yet, with no time" {
  wait_stub '{"type":"messages","messages":[],"stale":true}' "bash '$SCRIPTS/send.sh' testteam alice bob 'cached two' >/dev/null"
  run env PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 5
  [ "$status" -eq 0 ]
  grep -q -F -- 'agmsg: not checked with the server yet; these are the messages already on this machine.' <<<"$output"
  [[ "$output" != *" UTC"* ]]
}

@test "inbox --wait on a team that syncs on demand still asks agmsgd to wait, it does not fall back before asking" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'fetch\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  wait_stub '{"type":"nothing","checked_at":"2026-12-24T09:59:50.000Z"}' ''
  run env AGMSG_INBOX_SKIP_FETCH=1 PATH="$TEST_SKILL_DIR/stubbin:$PATH" bash "$SCRIPTS/inbox.sh" testteam bob --wait 5
  [ "$status" -eq 0 ]
  [ -e "$TEST_SKILL_DIR/stub-args" ]
  grep -q "testteam bob 5" "$TEST_SKILL_DIR/stub-args"
  [[ "$output" != *"not available for a team that syncs from a server"* ]]
}

# The fetch lock's holder is judged like every other live-process check: a signal this user
# may not send (pid 1 from another user) still says the process is there, a pid that is
# really gone is not live, and this shell is.
@test "fetch lock: a holder this user may not signal is live, a missing one is not" {
  local lock="$BATS_TEST_TMPDIR/remote-fetch.lock"
  run bash -c '
    . "'"$SCRIPTS"'/lib/fetch-team.sh"
    lock="'"$lock"'"
    printf "{\"pid\":1}\n" > "$lock"
    agmsg_fetch_lock_live "$lock" && echo "pid1:live" || echo "pid1:gone"
    printf "{\"pid\":999999}\n" > "$lock"
    agmsg_fetch_lock_live "$lock" && echo "missing:live" || echo "missing:gone"
    printf "{\"pid\":%s}\n" "$$" > "$lock"
    agmsg_fetch_lock_live "$lock" && echo "self:live" || echo "self:gone"
    rm -f "$lock"
    agmsg_fetch_lock_live "$lock" && echo "nolock:live" || echo "nolock:gone"
  '
  [ "$status" -eq 0 ]
  grep -qx "pid1:live" <<<"$output"
  grep -qx "missing:gone" <<<"$output"
  grep -qx "self:live" <<<"$output"
  [ "$(grep -x "nolock:gone" <<<"$output")" = "nolock:gone" ]
}
