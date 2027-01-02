#!/usr/bin/env bats

# grok-session-start.sh / grok-stop.sh -- the agmsgd-mode hooks the
# grok-queue channel reads its own per-seat witness file from. Grok Build's
# SessionStart stdout is discarded (measured live, 2026-11-15), so these
# scripts emit nothing on that path; Stop still has to delegate to
# check-inbox.sh's own decision=block contract.
#
# Real-machine round (2026-11-15, NG1): the hook's own $$ is not the real
# session process; the pid, pid_start, and cwd come from
# GROK_HOME/active_sessions.json, keyed by session id -- confirmed live
# keys: cwd, opened_at, pid, pid_start, session_id. Every test that expects
# a witness to be written sets one up via write_active_sessions below.

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  TEST_PROJECT="$TEST_SKILL_DIR/proj"
  mkdir -p "$TEST_PROJECT"
  export GROK_HOME="$TEST_SKILL_DIR/grokhome"
  mkdir -p "$GROK_HOME"
}
teardown() { teardown_test_env; }

# write_active_sessions <session_id> <pid> [pid_start] [cwd]
write_active_sessions() {
  local sid="$1" pid="$2" pid_start="${3:-1794767213378370}" cwd="${4:-/somewhere/else}"
  cat > "$GROK_HOME/active_sessions.json" <<EOF
[
  {"session_id": "$sid", "pid": $pid, "pid_start": $pid_start, "cwd": "$cwd", "opened_at": "2026-11-15T00:00:00Z"}
]
EOF
}

@test "grok-session-start.sh: writes a witness file for the project's single registered grok-build seat" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031 1794767213378370
  run env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]   # SessionStart's own stdout must be empty (discarded by grok)
  local f
  f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  [ -f "$f" ]
  grep -q '"session_id": "sess1"' "$f"
  grep -q '"pid": "17031"' "$f"
  grep -q '"pid_start": "1794767213378370"' "$f"
  grep -q '"leader_socket": "/tmp/l.sock"' "$f"
  grep -q '"first_turn_done": false' "$f"
}

@test "grok-session-start.sh: leader_socket is EMPTY when GROK_LEADER_SOCKET is unset, never a guessed default (real-machine review, finding A)" {
  # A plain (non-leader) TUI never sets GROK_LEADER_SOCKET. Defaulting to
  # grok's documented leader.sock path here used to record a socket
  # nothing was listening on -- the channel then spawned the ACP client
  # against it anyway, and the client itself started a brand-new,
  # resident leader process against the user's real ~/.grok. An empty
  # leader_socket is what makes the channel's own connect probe refuse to
  # spawn anything for this seat at all.
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"leader_socket": ""' "$f"
  ! grep -q '\.sock"' "$f"
}

@test "grok-session-start.sh: leader_socket is recorded verbatim when GROK_LEADER_SOCKET IS set (a real leader TUI)" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET="$GROK_HOME/leader.sock" bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$f"
}

@test "grok-session-start.sh: no session id at all (neither env nor stdin) writes nothing" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  run bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  ! ls "$TEST_SKILL_DIR"/run/grok-seat.*.json >/dev/null 2>&1
}

@test "grok-session-start.sh: more than one grok-build seat for the project writes no witness, never guessed" {
  bash "$SCRIPTS/join.sh" t1 g1 grok-build "$TEST_PROJECT" >/dev/null
  bash "$SCRIPTS/join.sh" t1 g2 grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  ! ls "$TEST_SKILL_DIR"/run/grok-seat.*.json >/dev/null 2>&1
}

# review on #1979-followup: an ambiguous project (2+ grok-build
# registrations) used to leave BOTH hooks silently doing nothing -- no
# witness (correct, never guess) AND no pending reason either, so `agmsg
# daemon status` could not tell this apart from a project that never
# configured grok-build at all. Both seats' own pending reason now names
# the ambiguity so status can show it (review-criteria §10, class D: a
# silent fallback is a bug).

@test "grok-session-start.sh: an ambiguous project records WHY on every candidate's own pending reason" {
  bash "$SCRIPTS/join.sh" t1 g1 grok-build "$TEST_PROJECT" >/dev/null
  bash "$SCRIPTS/join.sh" t1 g2 grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  local pending_files=("$TEST_SKILL_DIR"/run/grok-seat-pending.*)
  [ "${#pending_files[@]}" -eq 2 ]
  grep -q "more than one grok-build registration" "${pending_files[0]}"
  grep -q "t1/g1" "${pending_files[0]}"
  grep -q "t1/g2" "${pending_files[0]}"
}

@test "grok-session-start.sh: an ambiguous project IS resolved when exactly one candidate's own witness already names this session" {
  bash "$SCRIPTS/join.sh" t1 g1 grok-build "$TEST_PROJECT" >/dev/null
  bash "$SCRIPTS/join.sh" t1 g2 grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  # g1 already has a witness for THIS exact session (e.g. Stop wrote it
  # first, or this is a hook re-fire) -- a confirmed fact, not a guess.
  local key; key="$(printf 't1\x1fg1' | bash -c '. "$1"/lib/hash.sh; agmsg_sha1' _ "$SCRIPTS")"
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '{"session_id": "sess1", "first_turn_done": false}' > "$TEST_SKILL_DIR/run/grok-seat.$key.json"
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"pid": "17031"' "$TEST_SKILL_DIR/run/grok-seat.$key.json"
  ! ls "$TEST_SKILL_DIR"/run/grok-seat-pending.* >/dev/null 2>&1
}

@test "grok-stop.sh: an ambiguous project also records why on every candidate's own pending reason" {
  bash "$SCRIPTS/join.sh" t1 g1 grok-build "$TEST_PROJECT" >/dev/null
  bash "$SCRIPTS/join.sh" t1 g2 grok-build "$TEST_PROJECT" >/dev/null
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  local pending_files=("$TEST_SKILL_DIR"/run/grok-seat-pending.*)
  [ "${#pending_files[@]}" -eq 2 ]
  grep -q "more than one grok-build registration" "${pending_files[0]}"
}

@test "grok-session-start.sh: no matching active_sessions.json entry writes nothing, warns on stderr, records the pending reason" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions some-other-session 17031
  run env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=1 AGMSG_GROK_LOOKUP_INTERVAL=0 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  echo "$output" | grep -q "could not find session sess1"
  [ ! -e "$TEST_SKILL_DIR"/run/grok-seat.*.json ]
  local pending; pending="$(ls "$TEST_SKILL_DIR"/run/grok-seat-pending.* 2>/dev/null)"
  [ -n "$pending" ]
  grep -q "could not find session sess1" "$pending"
}

@test "grok-session-start.sh: no active_sessions.json at all writes nothing, warns on stderr" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  run env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=1 AGMSG_GROK_LOOKUP_INTERVAL=0 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  echo "$output" | grep -q "could not find session sess1"
  ! ls "$TEST_SKILL_DIR"/run/grok-seat.*.json >/dev/null 2>&1
}

@test "grok-session-start.sh: a Linux real-machine round -- the session is not in active_sessions.json yet, but appears by the Nth retry" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  # Not written yet; a background writer adds it after a couple of
  # retries' worth of (near-zero) delay -- models grok itself writing the
  # session into active_sessions.json slightly after SessionStart fires.
  ( sleep 0.3; write_active_sessions sess1 17031 ) &
  local writer_pid=$!
  run env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=20 AGMSG_GROK_LOOKUP_INTERVAL=0.05 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  wait "$writer_pid"
  [ "$status" -eq 0 ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"pid": "17031"' "$f"
  ! ls "$TEST_SKILL_DIR"/run/grok-seat-pending.* >/dev/null 2>&1
}

@test "grok-session-start.sh: a successful witness clears any earlier pending-reason file for this seat" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions some-other-session 17031
  env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=1 AGMSG_GROK_LOOKUP_INTERVAL=0 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local pending; pending="$(ls "$TEST_SKILL_DIR"/run/grok-seat-pending.*)"
  [ -n "$pending" ]
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=1 AGMSG_GROK_LOOKUP_INTERVAL=0 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  [ ! -f "$pending" ]
}

@test "grok-session-start.sh: a second, unrelated session in active_sessions.json does not confuse the match" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  cat > "$GROK_HOME/active_sessions.json" <<'EOF'
[
  {"session_id": "other-session", "pid": 99999, "pid_start": 1, "cwd": "/x"},
  {"session_id": "sess1", "pid": 17031, "pid_start": 1794767213378370, "cwd": "/a/project"}
]
EOF
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"pid": "17031"' "$f"
}

@test "grok-session-start.sh: cwd comes from active_sessions.json's own entry, never the hook's \$PWD (2026-11-15 review: macOS /tmp symlink broke session/resume)" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031 1794767213378370 /the/real/canonical/path
  run env GROK_SESSION_ID=sess1 bash -c "cd '$TEST_PROJECT' && '$SCRIPTS/internal/grok-session-start.sh' '$TEST_PROJECT' <<<'{}'"
  [ "$status" -eq 0 ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"cwd": "/the/real/canonical/path"' "$f"
  ! grep -q "\"cwd\": \"$TEST_PROJECT\"" "$f"
}

@test "grok-stop.sh: marks first_turn_done true on the matching session's witness, and still runs the inbox check" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"first_turn_done": false' "$f"
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"first_turn_done": true' "$f"
}

@test "grok-stop.sh: a DIFFERENT session's Stop never touches a witness whose own pid is still ALIVE, even when the new session IS in active_sessions.json" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  # The witness's own pid is THIS TEST's pid -- guaranteed alive, so its
  # owning session must never be read as gone no matter what the new
  # session's own Stop sees in active_sessions.json.
  write_active_sessions sess1 "$$"
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  write_active_sessions sess-other 424242
  run env GROK_SESSION_ID=sess-other bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"first_turn_done": false' "$f"
  grep -q '"session_id": "sess1"' "$f"
}

@test "grok-stop.sh: a DIFFERENT session's Stop never touches a witness whose own pid cannot be confirmed dead (e.g. permission denied), stays conservative" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  # pid 1 (launchd/init) is never ours to signal -- kill -0 answers
  # "Operation not permitted", which must read as "cannot tell", not
  # "confirmed dead".
  write_active_sessions sess1 1
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  write_active_sessions sess-other 424242
  run env GROK_SESSION_ID=sess-other bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"session_id": "sess1"' "$f"
}

@test "grok-stop.sh: a DIFFERENT session's Stop recovers the witness when the OLD session's own pid is confirmed dead and the NEW session IS in active_sessions.json (review on #1979, finding 1)" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  # SessionStart's own bounded retry for sess-other ran out and left no
  # witness of its own (not simulated directly here; what matters is
  # that the OLD witness, for sess1, is confirmed abandoned).
  write_active_sessions sess1 999999999
  env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=1 AGMSG_GROK_LOOKUP_INTERVAL=0 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"session_id": "sess1"' "$f"
  write_active_sessions sess-other 424242
  run env GROK_SESSION_ID=sess-other bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"session_id": "sess-other"' "$f"
  grep -q '"pid": "424242"' "$f"
  grep -q '"first_turn_done": true' "$f"
}

@test "grok-stop.sh: recovers a stale witness from a confirmed-dead old session even under a non-English locale (review on #1979 follow-up)" {
  # On glibc (Linux), kill's own error text is translated by the active
  # locale -- without forcing LC_ALL=C for that one command, "No such
  # process" never matches under e.g. ja_JP.UTF-8, and recovery silently
  # never fires there. macOS's libc does not translate it, so this is the
  # one case that needs a non-default locale to actually exercise the bug
  # this guards against.
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 999999999
  env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=1 AGMSG_GROK_LOOKUP_INTERVAL=0 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  write_active_sessions sess-other 424242
  run env GROK_SESSION_ID=sess-other LC_ALL=ja_JP.UTF-8 LANG=ja_JP.UTF-8 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"session_id": "sess-other"' "$f"
  grep -q '"first_turn_done": true' "$f"
}

# agmsg_grok_pid_definitely_dead unit cases (review on #1979, round 2): a bare
# `! _agmsg_pid_alive` over-reads "cannot tell" (invalid pid shape, or MSYS
# where only tasklist could answer) as confirmed dead.

@test "agmsg_grok_pid_definitely_dead: pid 0 is not a liveness token, never confirmed dead" {
  run bash -c 'SCRIPT_DIR="$1"; . "$1"/lib/hash.sh; . "$1"/internal/grok-session-witness.sh; agmsg_grok_pid_definitely_dead 0' _ "$SCRIPTS"
  [ "$status" -ne 0 ]
}

@test "agmsg_grok_pid_definitely_dead: a leading-zero pid is invalid, never confirmed dead" {
  run bash -c 'SCRIPT_DIR="$1"; . "$1"/lib/hash.sh; . "$1"/internal/grok-session-witness.sh; agmsg_grok_pid_definitely_dead 0123' _ "$SCRIPTS"
  [ "$status" -ne 0 ]
}

@test "agmsg_grok_pid_definitely_dead: an out-of-range pid is invalid, never confirmed dead" {
  run bash -c 'SCRIPT_DIR="$1"; . "$1"/lib/hash.sh; . "$1"/internal/grok-session-witness.sh; agmsg_grok_pid_definitely_dead 99999999999' _ "$SCRIPTS"
  [ "$status" -ne 0 ]
}

@test "agmsg_grok_pid_definitely_dead: on MSYS a failed tasklist is unobservable, never confirmed dead" {
  run bash -c '
    SCRIPT_DIR="$1"; . "$1"/lib/hash.sh; . "$1"/internal/grok-session-witness.sh
    tasklist() { return 1; }
    MSYSTEM=MINGW64 agmsg_grok_pid_definitely_dead 12345
  ' _ "$SCRIPTS"
  [ "$status" -ne 0 ]
}

@test "agmsg_grok_pid_definitely_dead: a genuinely dead pid is still confirmed dead" {
  run bash -c 'SCRIPT_DIR="$1"; . "$1"/lib/hash.sh; . "$1"/internal/grok-session-witness.sh; agmsg_grok_pid_definitely_dead 999999999' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
}

@test "agmsg_grok_pid_definitely_dead: a live pid is never confirmed dead" {
  run bash -c 'SCRIPT_DIR="$1"; . "$1"/lib/hash.sh; . "$1"/internal/grok-session-witness.sh; agmsg_grok_pid_definitely_dead $$' _ "$SCRIPTS"
  [ "$status" -ne 0 ]
}

@test "grok-stop.sh: emits decision=block when the seat has unread messages (grok's own Stop contract)" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  bash "$SCRIPTS/join.sh" t1 sender claude-code "$TEST_PROJECT" >/dev/null
  bash "$SCRIPTS/send.sh" t1 sender gagent "hello" >/dev/null
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  echo "$output" | grep -q '"decision": "block"'
}

@test "grok-stop.sh: creates the witness itself when SessionStart never managed to (Linux real-machine round) -- first_turn_done true from the start" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  # SessionStart never ran (or ran before the session existed) -- no
  # witness at all. By Stop time, active_sessions.json is populated.
  [ ! -e "$TEST_SKILL_DIR"/run/grok-seat.*.json ]
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"pid": "17031"' "$f"
  grep -q '"session_id": "sess1"' "$f"
  grep -q '"first_turn_done": true' "$f"
}

@test "grok-stop.sh: clears an earlier pending-reason file once it successfully creates the witness itself" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions some-other-session 1
  env GROK_SESSION_ID=sess1 AGMSG_GROK_LOOKUP_RETRIES=1 AGMSG_GROK_LOOKUP_INTERVAL=0 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local pending; pending="$(ls "$TEST_SKILL_DIR"/run/grok-seat-pending.*)"
  [ -n "$pending" ]
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  [ ! -f "$pending" ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"first_turn_done": true' "$f"
}

@test "grok-stop.sh: still no witness and no active_sessions.json entry at Stop -- records its own pending reason, still runs the inbox check" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR"/run/grok-seat.*.json ]
  local pending; pending="$(ls "$TEST_SKILL_DIR"/run/grok-seat-pending.*)"
  [ -n "$pending" ]
  grep -q "Stop could not find session sess1" "$pending"
}

@test "grok-session-start.sh: a re-fire for the SAME session_id does not reset an already-advanced first_turn_done" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"first_turn_done": true' "$f"
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"first_turn_done": true' "$f"
}

@test "grok-session-start.sh: a NEW session_id (/clear or restart) resets first_turn_done" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"first_turn_done": true' "$f"
  write_active_sessions sess2 17032
  run env GROK_SESSION_ID=sess2 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q '"first_turn_done": false' "$f"
  grep -q '"session_id": "sess2"' "$f"
}

# use_leader = true (what `agmsg delivery agmsgd` writes) puts the TUI in
# leader mode without passing GROK_LEADER_SOCKET to its hooks (measured live,
# Grok Build 1.0.77). The leader the TUI starts is its own child, so the hooks
# find it from the process table. A stub ps stands in for that table:
#   ps -A -o pid= -o ppid= -o comm=   -> psbin/table  ("<pid> <ppid> <comm>")
#   ps -p <pid> -o args=              -> psbin/args.<pid>
# and a stub lsof prints psbin/lsof.<pid>. AGMSG_GROK_PROC_DIR points at a
# fake /proc (or at nothing, for the macOS-style ps args path).
_stub_ps() {   # <table lines...>
  local d="$TEST_SKILL_DIR/psbin"
  mkdir -p "$d"
  printf '%s\n' "$@" > "$d/table"
  cat > "$d/ps" <<'PS'
#!/bin/sh
d="$(dirname "$0")"
[ -f "$d/fail" ] && { echo "ps: Operation not permitted" >&2; exit 1; }
if [ "$1" = "-p" ]; then cat "$d/args.$2" 2>/dev/null; exit 0; fi
cat "$d/table"
PS
  cat > "$d/lsof" <<'LS'
#!/bin/sh
d="$(dirname "$0")"
for a in "$@"; do case "$prev" in -p) pid="$a" ;; esac; prev="$a"; done
[ -n "$pid" ] || pid=all
cat "$d/lsof.$pid" 2>/dev/null
LS
  chmod +x "$d/ps" "$d/lsof"
}
_stub_args() { printf '%s\n' "$2" > "$TEST_SKILL_DIR/psbin/args.$1"; }
_stub_lsof() { printf '%s\n' "p$1" "f9" "n$2" > "$TEST_SKILL_DIR/psbin/lsof.$1"; }
_stub_cmdline() {   # <pid> <argv...>  (a fake /proc/<pid>/cmdline, NUL-separated)
  local pid="$1"; shift
  mkdir -p "$TEST_SKILL_DIR/fakeproc/$pid"
  printf '%s\0' "$@" > "$TEST_SKILL_DIR/fakeproc/$pid/cmdline"
}
# Runs a hook with the stubs first on PATH and GROK_LEADER_SOCKET unset.
_run_hook() {   # <hook> <proc dir>
  run env -u GROK_LEADER_SOCKET PATH="$TEST_SKILL_DIR/psbin:$PATH" AGMSG_GROK_PROC_DIR="$2" GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/$1" "$TEST_PROJECT" <<<'{}'
}
_witness() { ls "$TEST_SKILL_DIR"/run/grok-seat.*.json; }

@test "grok leader lookup (ps args): the session's own child 'grok agent leader' -> grok's default socket under GROK_HOME" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "    1     0 /sbin/launchd" "17032 17031 /Users/x/.grok/bin/grok"
  _stub_args 17032 "/Users/x/.grok/bin/grok agent leader --no-exit-on-disconnect --relay-on-demand"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$(_witness)"
}

@test "grok leader lookup (ps args): an executable path with spaces is matched whole" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /Users/First Last/.grok/bin/grok"
  _stub_args 17032 "/Users/First Last/.grok/bin/grok agent leader --relay-on-demand"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  grep -qF "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$(_witness)"
}

@test "grok leader lookup (ps args): a --leader-socket with spaces is read whole from the leader's own bound socket" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent leader --leader-socket /tmp/my project/leader.sock"
  _stub_lsof 17032 "/tmp/my project/leader.sock"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  grep -qF '"leader_socket": "/tmp/my project/leader.sock"' "$(_witness)"
}

@test "grok leader lookup (ps args): --leader-socket=<path> form, same" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent leader --leader-socket=/tmp/my project/l.sock"
  _stub_lsof 17032 "/tmp/my project/l.sock"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  grep -qF '"leader_socket": "/tmp/my project/l.sock"' "$(_witness)"
}

@test "grok leader lookup (/proc cmdline): exact argv, socket with spaces in both flag forms" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 grok"
  _stub_cmdline 17032 "/home/a b/.grok/bin/grok" agent leader --leader-socket "/tmp/my project/leader.sock"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/fakeproc"
  grep -qF '"leader_socket": "/tmp/my project/leader.sock"' "$(_witness)"
  rm -f "$TEST_SKILL_DIR"/run/grok-seat.*.json
  _stub_cmdline 17032 "/home/a b/.grok/bin/grok" agent leader "--leader-socket=/tmp/x y/l.sock"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/fakeproc"
  grep -qF '"leader_socket": "/tmp/x y/l.sock"' "$(_witness)"
}

@test "grok leader lookup: not grok (notgrok), not a leader (agent stdio), and a leader that is not this session's child are none of them adopted" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/notgrok" "17033 17031 /usr/local/bin/grok" "17034     1 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/notgrok agent leader"
  _stub_args 17033 "/usr/local/bin/grok agent stdio --leader"
  _stub_args 17034 "/usr/local/bin/grok agent leader --no-exit-on-disconnect"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  # Confirmed no leader of its own: no pending reason, so status says "not in leader mode".
  [ -z "$(ls "$TEST_SKILL_DIR"/run/ | grep grok-seat-pending || true)" ]
}

# The second and later TUIs on one GROK_HOME attach to the first one's leader
# and have no leader child of their own.
_listen_unix() {   # <path>: a real unix socket node at <path> (no listener needed for -S)
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$1"
}

@test "grok leader lookup: use_leader on and a shared leader.sock with no leader child of its own -> that socket is recorded" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok" "17034     1 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  # lsof: this session's socket points at 0xAAA, the leader's accepted socket named leader.sock is 0xAAA.
  printf '%s\n' "f17" "n->0xAAA" > "$TEST_SKILL_DIR/psbin/lsof.17031"
  printf '%s\n' "f9" "d0xAAA" "n$GROK_HOME/leader.sock" "f10" "d0xBBB" "n->0xAAA" > "$TEST_SKILL_DIR/psbin/lsof.all"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$(_witness)"
  [ -z "$(ls "$TEST_SKILL_DIR"/run/ | grep grok-seat-pending || true)" ]
}

@test "grok leader lookup: a TUI started without a leader, config turned on after, another TUI's leader.sock exists -> none, never adopted" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  # This session's only unix socket points somewhere that is not the leader's.
  printf '%s\n' "f17" "n->0xCCC" > "$TEST_SKILL_DIR/psbin/lsof.17031"
  printf '%s\n' "f9" "d0xAAA" "n$GROK_HOME/leader.sock" "f10" "d0xBBB" "n->0xAAA" > "$TEST_SKILL_DIR/psbin/lsof.all"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  [ -z "$(ls "$TEST_SKILL_DIR"/run/ | grep grok-seat-pending || true)" ]
}

# #2074: lsof 4.95+ prints a unix socket's name as "n<path> type=STREAM", and
# with kernel.kptr_restrict=1 (the Ubuntu default) every socket address reads
# 0x0000000000000000, so addresses cannot say which session is connected. Then
# this session's own socket inodes (fake /proc/<pid>/fd) are matched against the
# peers of the leader's accepted connections in `ss -xn` (a stub on PATH).
_hidden_lsof() {   # this session's socket and the leader's, all addresses hidden
  printf '%s\n' "f17" "n->0x0000000000000000 type=STREAM" > "$TEST_SKILL_DIR/psbin/lsof.17031"
  printf '%s\n' "f9" "d0x0000000000000000" "n$GROK_HOME/leader.sock type=STREAM" "f10" "d0x0000000000000000" "n->0x0000000000000000 type=STREAM" > "$TEST_SKILL_DIR/psbin/lsof.all"
}
_fake_fd_socket() {   # <pid> <fd> <inode>
  mkdir -p "$TEST_SKILL_DIR/fakeproc/$1/fd"
  ln -s "socket:[$3]" "$TEST_SKILL_DIR/fakeproc/$1/fd/$2"
}
_stub_ss() {   # <lines...>
  printf '%s\n' "$@" > "$TEST_SKILL_DIR/psbin/ss.out"
  printf '#!/bin/sh\ncat "$(dirname "$0")/ss.out"\n' > "$TEST_SKILL_DIR/psbin/ss"
  chmod +x "$TEST_SKILL_DIR/psbin/ss"
}

@test "grok leader lookup (#2074): hidden socket addresses, this session holds the peer of the leader's connection by inode -> that socket is recorded" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _hidden_lsof
  _fake_fd_socket 17031 4 1656649991
  _stub_ss "u_str LISTEN 0 5 $GROK_HOME/leader.sock 1656640000 * 0" \
           "u_str ESTAB 0 0 $GROK_HOME/leader.sock 1656650813 * 1656649991" \
           "u_str ESTAB 0 0 * 1656649991 * 1656650813"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/fakeproc"
  [ "$status" -eq 0 ]
  grep -qF "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$(_witness)"
}

@test "grok leader lookup (#2074): hidden socket addresses, no inode of this session is a peer of the leader -> none, never adopted" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _hidden_lsof
  _fake_fd_socket 17031 4 1700000001
  _stub_ss "u_str ESTAB 0 0 $GROK_HOME/leader.sock 1656650813 * 1656649991"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/fakeproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
}

@test "grok leader lookup (#2074): hidden socket addresses and no /proc fds to match by inode -> unknown with the reason, never found" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _hidden_lsof
  _fake_fd_socket 17031 4 1656649991
  # No /proc fd directory for the session at all: nothing to match by inode.
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "socket addresses are hidden on this host (kernel.kptr_restrict)" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok leader lookup (#2074): ss names another socket whose path only contains the leader's -> none, never adopted" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _hidden_lsof
  _fake_fd_socket 17031 4 1656649991
  # The peer inode is this session's, but the local pathname is not the leader's
  # path: one has a prefix, the other a suffix.
  _stub_ss "u_str ESTAB 0 0 /other $GROK_HOME/leader.sock 1656650813 * 1656649991" \
           "u_str ESTAB 0 0 $GROK_HOME/leader.sock.old 1656650814 * 1656649991"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/fakeproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
}

@test "grok leader lookup (#2074): a leader path with spaces, padded as ss pads its columns, is matched whole" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  export GROK_HOME="$TEST_SKILL_DIR/grok home"; mkdir -p "$GROK_HOME"
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _hidden_lsof
  _fake_fd_socket 17031 4 1656649991
  _stub_ss "u_str ESTAB 0      0                $GROK_HOME/leader.sock 1656650813            * 1656649991   "
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/fakeproc"
  [ "$status" -eq 0 ]
  grep -qF "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$(_witness)"
}

@test "grok leader lookup (#2074): visible addresses with lsof's ' type=STREAM' suffix still match" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  printf '%s\n' "f17" "n->0xAAA type=STREAM" > "$TEST_SKILL_DIR/psbin/lsof.17031"
  printf '%s\n' "f9" "d0xAAA" "n$GROK_HOME/leader.sock type=STREAM" "f10" "d0xBBB" "n->0xAAA type=STREAM" > "$TEST_SKILL_DIR/psbin/lsof.all"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$(_witness)"
}

@test "grok leader lookup: use_leader on, a leader.sock, but lsof lists nothing -> unknown, never none" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "could not list unix sockets (lsof)" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok leader lookup: lsof fails for this session's own sockets but lists the leader's -> unknown with the reason, never none" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  printf '%s\n' "f9" "d0xAAA" "n$GROK_HOME/leader.sock" > "$TEST_SKILL_DIR/psbin/lsof.all"
  # The -p call is denied (exit 1 with output on stderr only); the global one works.
  cat > "$TEST_SKILL_DIR/psbin/lsof" <<'LS'
#!/bin/sh
d="$(dirname "$0")"
for a in "$@"; do [ "$a" = -p ] && { echo "lsof: permission denied" >&2; exit 1; }; done
cat "$d/lsof.all"
LS
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "could not read this grok session's own sockets (lsof exit 1)" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok leader lookup: use_leader on but no leader.sock yet -> unknown with that reason, not a guessed socket" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf '[cli]\nuse_leader = true\n' > "$GROK_HOME/config.toml"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "use_leader is on in .* but no grok leader is listening" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok leader lookup: no use_leader (absent or false) and a leader.sock someone else made -> none, never adopted" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  [ -z "$(ls "$TEST_SKILL_DIR"/run/ | grep grok-seat-pending || true)" ]
  rm -f "$(_witness)"
  printf '[cli]\nuse_leader = false\n' > "$GROK_HOME/config.toml"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  grep -qF '"leader_socket": ""' "$(_witness)"
  [ -z "$(ls "$TEST_SKILL_DIR"/run/ | grep grok-seat-pending || true)" ]
}

@test "grok leader lookup: a config use_leader cannot be read as plain true/false -> unknown with the reason" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  printf 'cli.use_leader = true\n' > "$GROK_HOME/config.toml"
  _listen_unix "$GROK_HOME/leader.sock"
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent stdio"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "use_leader in .* is not a plain true/false" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok leader lookup: ps failing is 'could not tell', recorded as the pending reason -- never folded into 'no leader'" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/grok"
  : > "$TEST_SKILL_DIR/psbin/fail"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "could not list processes to find grok's leader (ps exit 1: ps: Operation not permitted)" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok leader lookup: --leader-socket given but its path cannot be read is 'could not tell'" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/grok"
  _stub_args 17032 "/usr/local/bin/grok agent leader --leader-socket /tmp/s.sock"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "was started with --leader-socket, but its socket path could not be read" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok-stop.sh: fills an empty leader_socket in this session's witness once the session's own leader is found, and clears the pending reason" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/grok"
  : > "$TEST_SKILL_DIR/psbin/fail"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  local f; f="$(_witness)"
  grep -qF '"leader_socket": ""' "$f"
  ls "$TEST_SKILL_DIR"/run/grok-seat-pending.* >/dev/null
  rm -f "$TEST_SKILL_DIR/psbin/fail"
  _stub_args 17032 "/usr/local/bin/grok agent leader --relay-on-demand"
  _run_hook grok-stop.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF "\"leader_socket\": \"$GROK_HOME/leader.sock\"" "$f"
  grep -qF '"first_turn_done": true' "$f"
  [ -z "$(ls "$TEST_SKILL_DIR"/run/ | grep grok-seat-pending || true)" ]
}

@test "grok leader lookup: the table lists a grok child but its own argv cannot be read -> 'could not tell', never 'no leader'" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/grok"
  # no args.17032: `ps -p 17032 -o args=` prints nothing (the process vanished, or was not readable)
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$(_witness)"
  grep -q "could not read the arguments of grok process 17032" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

@test "grok-stop.sh: socket found but the witness update itself fails -> the reason is recorded, the old pending is not just cleared" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  _stub_ps "17032 17031 /usr/local/bin/grok"
  : > "$TEST_SKILL_DIR/psbin/fail"
  _run_hook grok-session-start.sh "$TEST_SKILL_DIR/noproc"
  local f; f="$(_witness)"
  grep -qF '"leader_socket": ""' "$f"
  rm -f "$TEST_SKILL_DIR/psbin/fail"
  _stub_args 17032 "/usr/local/bin/grok agent leader"
  # mv into the witness file fails; every other mv (the pending reason) still works.
  local realmv; realmv="$(command -v mv)"
  printf '#!/bin/sh\nfor last in "$@"; do :; done\ncase "$last" in *grok-seat.*.json) exit 1 ;; esac\nexec "%s" "$@"\n' "$realmv" > "$TEST_SKILL_DIR/psbin/mv"
  chmod +x "$TEST_SKILL_DIR/psbin/mv"
  _run_hook grok-stop.sh "$TEST_SKILL_DIR/noproc"
  [ "$status" -eq 0 ]
  grep -qF '"leader_socket": ""' "$f"
  grep -q "could not update the witness" "$TEST_SKILL_DIR"/run/grok-seat-pending.*
}

# A saved session reopened with --resume / --continue / the /resume picker starts on
# grok's chat screen (SessionStart source "load"), where a turn another client sends is
# displayed; a plain start (source "new") sits on the welcome screen, which runs such a
# turn without showing it. Measured live, grok 1.0.89, 2026-11-20.
@test "grok-session-start.sh: source \"load\" writes first_turn_done true at once" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{"hookEventName":"session_start","sessionId":"sess1","source":"load","hook_event_name":"SessionStart"}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"first_turn_done": true' "$f"
  grep -q '"session_id": "sess1"' "$f"
}

@test "grok-session-start.sh: source \"new\", no source, non-JSON text, a nested or malformed \"source\":\"load\" keep first_turn_done false" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  local f in
  for in in '{"hookEventName":"session_start","source":"new"}' '{"hookEventName":"session_start"}' 'not json' '{"source":"LOAD"}' '{"source":"loaded"}' \
    'not json "source":"load"' '{"source":"new","metadata":{"source":"load"}}' '{"nested":[{"source":"load"}]}' '[{"source":"load"}]' '{"source":"load"' '{"source":"load"} trailing' '{"source":1}' \
    '{"source":"load",}' '{"source":"load"]' '{"source":"load","x":wat}' '{"source":"load" "x":1}' '{garbage "source":"load"}' '{"source":"load","x":01}' "{'source':'load'}" \
    '{"source":"load\n"}' '{"source":" load"}' '{"source":"load "}' '{"source":"loa\u0064\n"}'; do
    rm -f "$TEST_SKILL_DIR"/run/grok-seat.*.json
    write_active_sessions sess1 17031
    run env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<"$in"
    [ "$status" -eq 0 ]
    f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
    grep -q '"first_turn_done": false' "$f" || { echo "input [$in] gave: $(cat "$f")"; return 1; }
  done
}

@test "grok-session-start.sh: a new-source re-fire for a load session does not reset first_turn_done, and a new session id after a load session starts false" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{"source":"load"}' >/dev/null
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"first_turn_done": true' "$f"
  env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{"source":"new"}' >/dev/null
  grep -q '"first_turn_done": true' "$f"
  write_active_sessions sess2 17032
  env GROK_SESSION_ID=sess2 bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{"source":"new"}' >/dev/null
  grep -q '"first_turn_done": false' "$f"
  grep -q '"session_id": "sess2"' "$f"
}

@test "grok-session-start.sh: a top-level source \"load\" is found among other keys, nested objects, escapes and whitespace" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  local f in
  for in in '{"a":{"source":"new"},"source":"load"}' '{ "hookEventName" : "session_start", "x": "q\"r\\\\", "list": [1, {"source":"new"}], "source" : "load" }' "$(printf '{"sessionId":"s",\n"source":"load"}\n')"; do
    rm -f "$TEST_SKILL_DIR"/run/grok-seat.*.json
    write_active_sessions sess1 17031
    run env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<"$in"
    [ "$status" -eq 0 ]
    f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
    grep -q '"first_turn_done": true' "$f" || { echo "input [$in] gave: $(cat "$f")"; return 1; }
  done
}

@test "grok-session-start.sh: without a usable node the source is not read (first_turn_done stays false)" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  run env GROK_SESSION_ID=sess1 AGMSG_NODE=/nonexistent/node bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{"source":"load"}'
  [ "$status" -eq 0 ]
  local f; f="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  grep -q '"first_turn_done": false' "$f"
}

@test "grok tool hold: Stop preserves output and exit status and releases its captured generation" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-notice-hold.sh" "$TEST_PROJECT" begin <<<'{}'
  local witness marker
  witness="$(ls "$TEST_SKILL_DIR"/run/grok-seat.*.json)"
  marker="${witness/grok-seat./grok-notice-hold.}"
  [ -f "$marker" ]
  printf '#!/bin/bash\nprintf "sample-output"\nexit 7\n' > "$SCRIPTS/check-inbox.sh"
  run env GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-stop.sh" "$TEST_PROJECT" <<<'{}'
  [ "$status" -eq 7 ]
  [ "$output" = sample-output ]
  test ! -e "$marker"
}

@test "grok tool hold: missing socket environment resolves the current session leader" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  _stub_ps "17032 17031 grok"
  _stub_cmdline 17032 grok agent leader --leader-socket /tmp/l.sock
  run env -u GROK_LEADER_SOCKET PATH="$TEST_SKILL_DIR/psbin:$PATH" AGMSG_GROK_PROC_DIR="$TEST_SKILL_DIR/fakeproc" GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-notice-hold.sh" "$TEST_PROJECT" begin <<<'{}'
  [ "$status" -eq 0 ]
  local witness marker
  witness="$(_witness)"
  marker="${witness/grok-seat./grok-notice-hold.}"
  [ -f "$marker" ]
  grep -qF '"event":"hold_started"' "$TEST_SKILL_DIR/run/agmsgd.log"
}

@test "grok tool hold: stale active generation fails open after leader resolution" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  write_active_sessions sess1 17031 1794767213378371
  _stub_ps "17032 17031 grok"
  _stub_cmdline 17032 grok agent leader --leader-socket /tmp/l.sock
  run env -u GROK_LEADER_SOCKET PATH="$TEST_SKILL_DIR/psbin:$PATH" AGMSG_GROK_PROC_DIR="$TEST_SKILL_DIR/fakeproc" GROK_SESSION_ID=sess1 bash "$SCRIPTS/internal/grok-notice-hold.sh" "$TEST_PROJECT" begin <<<'{}'
  [ "$status" -eq 0 ]
  local witness marker
  witness="$(_witness)"
  marker="${witness/grok-seat./grok-notice-hold.}"
  test ! -e "$marker"
  grep -qF '"reason":"active_session_mismatch"' "$TEST_SKILL_DIR/run/agmsgd.log"
}

@test "grok tool hold: invoking through a symlinked directory still runs the CLI entry" {
  bash "$SCRIPTS/join.sh" t1 gagent grok-build "$TEST_PROJECT" >/dev/null
  write_active_sessions sess1 17031
  env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$SCRIPTS/internal/grok-session-start.sh" "$TEST_PROJECT" <<<'{}'
  local link="$BATS_TEST_TMPDIR/skill-link"
  ln -s "$TEST_SKILL_DIR" "$link"
  run env GROK_SESSION_ID=sess1 GROK_LEADER_SOCKET=/tmp/l.sock bash "$link/scripts/internal/grok-notice-hold.sh" "$TEST_PROJECT" begin <<<'{}'
  [ "$status" -eq 0 ]
  local witness marker
  witness="$(_witness)"
  marker="${witness/grok-seat./grok-notice-hold.}"
  [ -f "$marker" ]
  grep -qF '"event":"hold_started"' "$TEST_SKILL_DIR/run/agmsgd.log"
}
