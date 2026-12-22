#!/usr/bin/env bats

# Claude Code native-channel delivery (2026-10-05, arch-8 §12.1): once
# agmsgd's own executor is verifiably ready, a claude-code seat must stop
# arming the generic Monitor watcher — the daemon delivers to its messaging
# socket directly instead, and a second, redundant receive path serves no
# purpose. But "ready" alone is not enough to skip Monitor (#1577 review):
# the daemon only ever addresses a seat whose role-session record actually
# carries a readable messaging_socket/claude_config_dir, so skipping Monitor
# for a seat that never got that record (never actas-claimed) would leave it
# with no delivery path at all. This file pins both halves of that gate.

load test_helper

setup() {
  setup_test_env
  # Pin bare instance-id keying (#93): no test here is about agent-pid
  # resolution, and with no agent ancestor (CI) the ps walk to pid 1 finds
  # nothing anyway, at about 30 ps calls per join.sh. Deterministic under an
  # agent process too.
  export AGMSG_AGENT_PID=""
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export RUN_DIR="$SKILL_DIR/run"
  mkdir -p "$RUN_DIR"
  export PROJ="/tmp/agmsg-session-start-native-channel-proj"
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
}

teardown() { teardown_test_env; }

_run_session_start() {
  env AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/$1.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< "{\"session_id\":\"$1\"}"
}

_mark_daemon_ready() {
  sqlite3 "$RUN_DIR/install.db" < "$SCRIPTS/daemon/schema.sql"
  local boot
  case "$(uname -s)" in
    Darwin) boot="$(sysctl -n kern.bootsessionuuid)" ;;
    Linux) boot="$(tr -d "[:space:]" < /proc/sys/kernel/random/boot_id 2>/dev/null || sed -n "s/^btime //p" /proc/stat)" ;;
    *) skip 'POSIX beta executor evidence' ;;
  esac
  sqlite3 "$RUN_DIR/install.db" "UPDATE meta SET node_path='$(command -v node)'; UPDATE daemon_intent SET desired='on';
    UPDATE daemon_owner SET state='ready', executor_pid=$$, executor_boot_id='$boot', executor_started_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');"
}

# #1577 re-review repro: a conversation that actas'd alice, then
# LATER actas'd bob, leaves BOTH role-session records carrying the same
# session=shared (actas-claim.sh always writes the CURRENT session's bare
# sid into whichever record it claims). A later caller with that same bare
# sid is genuinely resuming only ONE of those roles -- claiming the other's
# lock too would silently seize an actas exclusivity lock nobody asked for,
# with no watcher ever subscribed to use it. Neither role is ever claimed
# here on purpose: the daemon isn't ready (the precondition-first ordering
# this test also pins -- #1577 re-review point 2), so the plug must return
# before ever touching a lock at all, for either pair.
@test "session-start: two roles sharing a stale bare sid are never both claimed (#1577 re-review repro)" {
  bash "$SCRIPTS/join.sh" team bob claude-code "$PROJ" >/dev/null
  source "$SCRIPTS/lib/role-session.sh"
  agmsg_role_session_record team alice shared "$PROJ" claude-code
  agmsg_role_session_record team bob shared "$PROJ" claude-code

  run _run_session_start "shared"
  [ "$status" -eq 0 ]
  grep -qF "AGMSG monitor mode" <<<"$output"

  if ! command -v actas_lock_path >/dev/null 2>&1; then source "$SCRIPTS/lib/actas-lock.sh"; fi
  bob_lock="$(actas_lock_path team bob)"
  [ ! -e "$bob_lock" ]
  alice_lock="$(actas_lock_path team alice)"
  [ ! -e "$alice_lock" ]
}

@test "session-start: agmsgd ready AND an actas-claimed role-session record -> no Monitor directive" {
  _mark_daemon_ready
  # The SAME live pid on both calls, explicit -- the plug's ownership check
  # (#1577 re-review) is an exact match on the full composite "<sid>.<pid>",
  # so this positive case must prove the lock and the record really are
  # composite-identified, not rely on whatever agmsg_agent_pid's real
  # ancestry walk happens to resolve (or degrade to bare) in this
  # environment, which left this case passing or failing by accident.
  env AGMSG_AGENT_PID=$$ bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-daemon-ready" >/dev/null
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-daemon-ready.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-daemon-ready"}'
  [ "$status" -eq 0 ]
  refute grep -q "AGMSG monitor mode" <<<"$output"
  refute grep -q "invoke the Monitor tool" <<<"$output"
  grep -qF "agmsgd is running and will deliver" <<<"$output"
}

# actas_lock_claim is the write gate (not a raw read+compare): its own
# liveness check is what lets a genuine --resume (new pid, the OLD pid now
# dead) correctly reclaim the lock and keep delivering natively, while still
# refusing a same-bare-sid collision from a pid that is still alive (the
# test above). Claim first under a pid nothing on this machine will ever be,
# simulating the pre-resume process having already exited; the resumed
# session's own live pid must still be able to take over.
@test "session-start: a genuine --resume (dead old pid, same bare sid) reclaims the lock and still skips Monitor" {
  _mark_daemon_ready
  env AGMSG_AGENT_PID=999999999 bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-resumed" >/dev/null
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-resumed.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-resumed"}'
  [ "$status" -eq 0 ]
  refute grep -q "AGMSG monitor mode" <<<"$output"
  grep -qF "agmsgd is running and will deliver" <<<"$output"
}

# rc.2: an old record of the same session under a team that is no longer
# registered used to make the seat lookup ambiguous, so the switch to direct
# delivery was dropped without a word. Only registered pairs count now.
@test "session-start: a stale record of an unregistered team does not block the switch to direct delivery" {
  _mark_daemon_ready
  env AGMSG_AGENT_PID=$$ bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-stale-twin" >/dev/null
  source "$SCRIPTS/lib/role-session.sh"
  agmsg_role_session_record gone-team alice "sid-stale-twin" "$PROJ" claude-code
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-stale-twin.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-stale-twin"}'
  [ "$status" -eq 0 ]
  refute grep -q "AGMSG monitor mode" <<<"$output"
  grep -qF "agmsgd is running and will deliver" <<<"$output"
}

@test "session-start: a resumed session whose own pid cannot be identified clears the stale destination and says why" {
  _mark_daemon_ready
  env AGMSG_AGENT_PID=$$ bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-nopid" >/dev/null
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/old.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-nopid"}'
  grep -qF "agmsgd is running and will deliver" <<<"$output"
  grep -qF "messaging_socket=/tmp/cc-socks/old.sock" "$RUN_DIR/role-session.team__alice"
  # The resume: same session id, the pid cannot be told.
  run env AGMSG_AGENT_PID= AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/new.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-nopid"}'
  [ "$status" -eq 0 ]
  grep -qF "seat_pid_unresolved" <<<"$output"
  refute grep -qF "will deliver to this session directly" <<<"$output"
  refute grep -q "^messaging_socket=" "$RUN_DIR/role-session.team__alice"
  grep -qF "messaging_blocked=seat_pid_unresolved" "$RUN_DIR/role-session.team__alice"
  # A later publish (the pid is known) takes the block away again.
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/new.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-nopid"}'
  grep -qF "messaging_socket=/tmp/cc-socks/new.sock" "$RUN_DIR/role-session.team__alice"
  refute grep -q "^messaging_blocked=" "$RUN_DIR/role-session.team__alice"
}

@test "session-start: an unidentified pid never clears a record that names another session" {
  _mark_daemon_ready
  env AGMSG_AGENT_PID=$$ bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-owner" >/dev/null
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/owner.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-owner"}'
  run env AGMSG_AGENT_PID= AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/other.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-other"}'
  grep -qF "messaging_socket=/tmp/cc-socks/owner.sock" "$RUN_DIR/role-session.team__alice"
  refute grep -q "^messaging_blocked=" "$RUN_DIR/role-session.team__alice"
}

@test "session-start: a project that chose monitor (legacy) keeps the Monitor directive even with agmsgd ready" {
  _mark_daemon_ready
  printf 'claude-code\t%s\tmonitor\n' "$(cd "$PROJ" 2>/dev/null && pwd -P || printf "%s" "$PROJ")" > "$RUN_DIR/delivery-choice"
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-legacy.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-legacy"}'
  [ "$status" -eq 0 ]
  grep -qF "AGMSG monitor mode" <<<"$output"
  refute grep -q "agmsgd is running and will deliver" <<<"$output"
  refute grep -q "^messaging_socket=" "$RUN_DIR/role-session.team__alice" 2>/dev/null
  # actas-claim keeps the same project on the Monitor path.
  run env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-legacy.sock" bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-legacy"
  refute grep -qx "delivery=native" <<<"$output"
  # Choosing agmsgd for the project brings the direct path back.
  printf 'claude-code\t%s\tagmsgd\n' "$(cd "$PROJ" 2>/dev/null && pwd -P || printf "%s" "$PROJ")" > "$RUN_DIR/delivery-choice"
  run env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-legacy.sock" bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-legacy"
  grep -qx "delivery=native" <<<"$output"
}

# #1810: a project on agmsgd receives through agmsgd only. agmsgd enabled but not
# running is reported with its reason and the way back; no Monitor is armed, and
# the session's destination is recorded so agmsgd delivers to it once it starts.
_mark_daemon_enabled_stopped() {
  sqlite3 "$RUN_DIR/install.db" < "$SCRIPTS/daemon/schema.sql"
  sqlite3 "$RUN_DIR/install.db" "UPDATE meta SET node_path='$(command -v node)'; UPDATE daemon_intent SET desired='on';"
}

_choose() {   # <value>
  mkdir -p "$PROJ"
  printf 'claude-code\t%s\t%s\n' "$(cd "$PROJ" && pwd -P)" "$1" > "$RUN_DIR/delivery-choice"
}

_session_start_with_pid() {   # <sid>
  env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/$1.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< "{\"session_id\":\"$1\"}"
}

@test "session-start: choice agmsgd and agmsgd stopped -> a stopped notice, no Monitor directive, destination recorded (#1810)" {
  _mark_daemon_enabled_stopped
  _choose agmsgd
  run _session_start_with_pid "sid-stopped"
  [ "$status" -eq 0 ]
  refute grep -qF "AGMSG monitor mode" <<<"$output"
  refute grep -q "invoke the Monitor tool" <<<"$output"
  grep -qF "agmsgd is not running" <<<"$output"
  grep -qF "agmsg daemon start" <<<"$output"
  source "$SCRIPTS/lib/role-session.sh"
  [ "$(agmsg_role_session_get team alice messaging_socket)" = "/tmp/cc-socks/sid-stopped.sock" ]
}

@test "session-start: no recorded choice, agmsgd enabled but stopped -> the same, agmsgd is the default (#1810)" {
  _mark_daemon_enabled_stopped
  run _session_start_with_pid "sid-default"
  [ "$status" -eq 0 ]
  refute grep -qF "AGMSG monitor mode" <<<"$output"
  grep -qF "agmsg daemon start" <<<"$output"
}

@test "session-start: choice agmsgd but no usable messaging destination -> reported, no Monitor, no lock (#1810)" {
  _mark_daemon_enabled_stopped
  _choose agmsgd
  local sock
  for sock in "" "not-a-socket" "uds:relative/path.sock"; do
    run env -u CLAUDE_CODE_MESSAGING_SOCKET ${sock:+CLAUDE_CODE_MESSAGING_SOCKET="$sock"} AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 \
      bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-nosock"}'
    [ "$status" -eq 0 ]
    refute grep -qF "AGMSG monitor mode" <<<"$output"
    grep -qF "no usable messaging destination" <<<"$output"
  done
  run env CLAUDE_CONFIG_DIR="relative/dir" AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-nosock.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-nosock"}'
  refute grep -qF "AGMSG monitor mode" <<<"$output"
  grep -qF "no usable messaging destination" <<<"$output"
  source "$SCRIPTS/lib/actas-lock.sh"
  [ ! -e "$(actas_lock_path team alice)" ]
}

@test "session-start: choice monitor and no usable messaging destination -> the Monitor directive as before (#1810)" {
  _mark_daemon_enabled_stopped
  _choose monitor
  run env -u CLAUDE_CODE_MESSAGING_SOCKET AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-nosock-monitor"}'
  [ "$status" -eq 0 ]
  grep -qF "AGMSG monitor mode" <<<"$output"
}

@test "session-start: choice monitor and agmsgd stopped -> the Monitor directive as before (#1810)" {
  _mark_daemon_enabled_stopped
  _choose monitor
  run _session_start_with_pid "sid-monitor-choice"
  [ "$status" -eq 0 ]
  grep -qF "AGMSG monitor mode" <<<"$output"
  refute grep -qF "agmsgd is not running" <<<"$output"
}

@test "session-start: choice agmsgd and agmsgd running -> native delivery as before (#1810)" {
  _mark_daemon_ready
  _choose agmsgd
  run _session_start_with_pid "sid-running"
  [ "$status" -eq 0 ]
  refute grep -qF "AGMSG monitor mode" <<<"$output"
  grep -qF "agmsgd is running and will deliver" <<<"$output"
}

@test "session-start: agmsgd not running -> the usual Monitor directive still fires" {
  run _run_session_start "sid-no-daemon"
  [ "$status" -eq 0 ]
  grep -qF "AGMSG monitor mode" <<<"$output"
}

# #1577 review required a seat with no record to keep Monitor, since the
# daemon cannot address it. rc.2 (the new path is the default)
# reverses that for the one case where the seat is not in doubt: the project
# has a single registered pair of this type, which is the seat the Monitor
# directive itself would watch. Nothing is recorded and no lock exists (the
# shape of a seat never recorded); the switch writes the record and takes the lock.
@test "session-start: agmsgd ready, NO record, NO lock, one registered seat -> switches to direct delivery" {
  _mark_daemon_ready
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-ready-no-record.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-ready-no-record"}'
  [ "$status" -eq 0 ]
  refute grep -q "AGMSG monitor mode" <<<"$output"
  grep -qF "agmsgd is running and will deliver" <<<"$output"
  source "$SCRIPTS/lib/role-session.sh"
  [ "$(agmsg_role_session_get team alice messaging_socket)" = /tmp/cc-socks/sid-ready-no-record.sock ]
}

# #1577 re-review: comparing only the BARE session id let one process
# overwrite another's record whenever the two happened to share the same
# underlying sid under different pids (two live --resume/--continue
# processes of the same conversation -- same hazard class as #1568). bob
# holds the actas lock as the composite "shared.<a live pid>"; the caller's
# own SESSION_ID is the SAME bare "shared" but a DIFFERENT live pid, so the
# caller's own composite id differs from bob's lock owner even though their
# bare sids are identical. Only an exact composite match may write.
# The seat's record belongs to whoever it names: another live session holding
# the lock must keep its record even when the record lacks a type line.
@test "session-start: a lone seat held by another live session keeps that session's record" {
  _mark_daemon_ready
  source "$SCRIPTS/lib/role-session.sh"
  source "$SCRIPTS/lib/actas-lock.sh"
  agmsg_role_session_record team alice peer "$PROJ" ""
  actas_lock_claim team alice "peer.$$" >/dev/null
  run env AGMSG_AGENT_PID=1 AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/new.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"new"}'
  [ "$status" -eq 0 ]
  [ "$(agmsg_role_session_uuid team alice)" = peer ]
}

# The daemon's Claude channel blocks any non-sqlite storage, so declaring the
# native channel there would leave the seat with no delivery at all.
@test "actas-claim: a non-sqlite storage config never declares delivery=native" {
  _mark_daemon_ready
  printf '{"storage":"jsonl"}\n' > "$BATS_TEST_TMPDIR/config.json"
  run env AGMSG_CONFIG="$BATS_TEST_TMPDIR/config.json" AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-jsonl.sock" \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-jsonl"
  [ "$status" -eq 0 ]
  refute grep -qx "delivery=native" <<<"$output"
  grep -qx "delivery=agmsgd state=blocked reason=native_storage_not_ready" <<<"$output"
  source "$SCRIPTS/lib/role-session.sh"
  [ "$(agmsg_role_session_get team alice messaging_blocked)" = native_storage_not_ready ]
  run env AGMSG_CONFIG="$BATS_TEST_TMPDIR/config.json" AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-jsonl.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-jsonl"}'
  # agmsgd is on and the project did not choose another mode: no Monitor either.
  refute grep -qF "AGMSG monitor mode" <<<"$output"
  grep -qF "no Monitor is armed" <<<"$output"
  refute grep -q "agmsgd is running and will deliver" <<<"$output"
}

# The gate asks the daemon's own config reader, so what the daemon refuses
# (here a symlinked config) is refused here too.
@test "native storage gate: a symlinked sqlite config is refused, as the daemon refuses it" {
  _mark_daemon_ready
  source "$SCRIPTS/lib/role-session.sh"
  mkdir -p "$BATS_TEST_TMPDIR/cfg"
  printf '{"storage":"sqlite"}\n' > "$BATS_TEST_TMPDIR/cfg/real.json"
  ln -s "$BATS_TEST_TMPDIR/cfg/real.json" "$BATS_TEST_TMPDIR/cfg/link.json"
  AGMSG_CONFIG="$BATS_TEST_TMPDIR/cfg/real.json" agmsg_claude_code_native_storage_ready
  run env AGMSG_CONFIG="$BATS_TEST_TMPDIR/cfg/link.json" SKILL_DIR="$SKILL_DIR" \
    bash -c '. "$1/scripts/lib/role-session.sh"; agmsg_claude_code_native_storage_ready' _ "$SCRIPTS/.."
  [ "$status" -ne 0 ]
}

# A seat chosen by actas moves to direct delivery on the spot, even when the
# project registers several seats (session-start alone cannot pick one then).
@test "actas-claim: daemon ready and a messaging socket -> records the socket and prints delivery=native" {
  _mark_daemon_ready
  bash "$SCRIPTS/join.sh" team bob claude-code "$PROJ" >/dev/null
  run env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-actas-native.sock" \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code bob "sid-actas-native"
  [ "$status" -eq 0 ]
  grep -qx "delivery=native" <<<"$output"
  source "$SCRIPTS/lib/role-session.sh"
  [ "$(agmsg_role_session_get team bob messaging_socket)" = /tmp/cc-socks/sid-actas-native.sock ]
}

@test "session-start: a different live pid with the SAME bare session id never overwrites that seat's record" {
  _mark_daemon_ready
  bash "$SCRIPTS/join.sh" team bob claude-code "$PROJ" >/dev/null
  env AGMSG_AGENT_PID=$$ bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code bob "shared" >/dev/null
  source "$SCRIPTS/lib/role-session.sh"
  agmsg_role_session_set_messaging team bob /tmp/cc-socks/bob-original.sock /home/bob/.claude shared

  # A second, DIFFERENT live pid (this bats test's own subshell, genuinely
  # alive and distinct from $$) claims the SAME bare sid for a different
  # agent -- the scenario this test exists to catch.
  ( env AGMSG_AGENT_PID=$BASHPID bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
    env AGMSG_AGENT_PID=$BASHPID bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "shared" >/dev/null
    env AGMSG_AGENT_PID=$BASHPID AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/shared.$BASHPID.sock" \
      bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"shared"}' ) >/dev/null

  [ "$(agmsg_role_session_get team bob messaging_socket)" = /tmp/cc-socks/bob-original.sock ]
  [ "$(agmsg_role_session_get team bob claude_config_dir)" = /home/bob/.claude ]
  [ "$(agmsg_role_session_uuid team bob)" = shared ]
}

# Native Windows: the inbox is a named pipe (\\.\pipe\LOCAL\cc-msg-<hex>) and
# Claude Code sets no CLAUDE_CONFIG_DIR, so the profile directory comes from
# USERPROFILE. A seat there is served by agmsgd like any other: the plug
# records the pipe and the token and skips the Monitor directive. Isolated from
# compat.sh's own platform branches: every collaborator is stubbed and
# _agmsg_platform is set directly, so the only logic under test is the plug's
# own.
@test "session-start plug: on Windows a named-pipe seat is declared native, with its token recorded" {
  run bash -c '
    set -uo pipefail
    SKILL_DIR="'"$TEST_SKILL_DIR"'"
    PROJECT="/tmp/p1"
    TYPE="claude-code"
    SESSION_ID="sid-1"
    PAIRS="T	alice"
    CLAUDE_CODE_MESSAGING_SOCKET='"'"'\\.\pipe\LOCAL\cc-msg-ab12'"'"'
    CLAUDE_CODE_MESSAGING_TOKEN="tok-1"
    unset CLAUDE_CONFIG_DIR
    HOME=""
    USERPROFILE="C:\\Users\\me"
    . "$SKILL_DIR/scripts/lib/role-session.sh"
    agmsg_role_session_publish_messaging() { printf "%s|%s|%s" "$3" "$4" "$6" > "'"$BATS_TEST_TMPDIR"'/published"; return 0; }
    agmsg_role_session_get() { echo present; }
    agmsg_role_session_uuid() { echo "sid-1"; }
    actas_lock_claim() { echo "ok"; }
    agmsg_instance_bare_sid() { printf "%s" "$1"; }
    agmsg_normalize_instance_id() { echo "sid-1.4242"; }
    agmsg_instance_is_composite() { case "$1" in *.*) return 0 ;; *) return 1 ;; esac; }
    agmsg_daemon_read_state() { AGMSGD_DESIRED=on; AGMSGD_HEALTH=ready; }
    agmsg_daemon_apply_project_choice() { :; }
    agmsg_claude_code_native_storage_ready() { return 0; }
        _agmsg_platform=msys
    _agmsg_detect_platform() { :; }

    SKILL_DIR="$SKILL_DIR" . "'"$TEST_SKILL_DIR"'/scripts/drivers/types/claude-code/_session-start.sh"
    agmsg_session_start
  '
  grep -qF "will deliver to this session directly" <<<"$output"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/published")" = '\\.\pipe\LOCAL\cc-msg-ab12|C:\Users\me/.claude|tok-1' ]
}

# #2095: the shared writer reads the daemon state again. When agmsgd stopped in
# between, the session is told what the writer found, not what the plug read at
# its top.
@test "session-start plug: agmsgd that stopped before the writer ran is reported as not running yet" {
  run bash -c '
    set -uo pipefail
    SKILL_DIR="'"$TEST_SKILL_DIR"'"
    PROJECT="/tmp/p1"
    TYPE="claude-code"
    SESSION_ID="sid-1"
    PAIRS="T	alice"
    CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-1.sock"
    CLAUDE_CONFIG_DIR="/tmp/claude-config"
    . "$SKILL_DIR/scripts/lib/role-session.sh"
    agmsg_role_session_publish_messaging() { return 0; }
    agmsg_role_session_get() { echo present; }
    agmsg_role_session_uuid() { echo "sid-1"; }
    actas_lock_claim() { echo "ok"; }
    agmsg_instance_bare_sid() { printf "%s" "$1"; }
    agmsg_normalize_instance_id() { echo "sid-1.4242"; }
    agmsg_instance_is_composite() { case "$1" in *.*) return 0 ;; *) return 1 ;; esac; }
    calls="'"$BATS_TEST_TMPDIR"'/reads"; : > "$calls"
    agmsg_daemon_read_state() {
      echo x >> "$calls"
      AGMSGD_DESIRED=on
      if [ "$(wc -l < "$calls")" -le 1 ]; then AGMSGD_HEALTH=ready; else AGMSGD_HEALTH=stopped; AGMSGD_REASON=owner_gone; fi
    }
    agmsg_daemon_apply_project_choice() { :; }
    agmsg_claude_code_native_storage_ready() { return 0; }
    _agmsg_detect_platform() { :; }
    SKILL_DIR="$SKILL_DIR" . "'"$TEST_SKILL_DIR"'/scripts/drivers/types/claude-code/_session-start.sh"
    agmsg_session_start
  '
  [ "$status" -eq 0 ]
  grep -qF "agmsgd will deliver to it directly once it is running" <<<"$output"
  refute grep -qF "agmsgd is running and will deliver" <<<"$output"
}

# 1.6.0 migration: an install that has not turned agmsgd on is told about it
# once, on a session's screen, and never again; one that has turned it on is
# never told.
@test "session-start: agmsgd off -> the introduction is printed once per install, then never again" {
  sqlite3 "$RUN_DIR/install.db" < "$SCRIPTS/daemon/schema.sql"
  run _run_session_start "sid-intro-1"
  [ "$status" -eq 0 ]
  grep -qF "A new delivery, agmsgd, is available" <<<"$output"
  grep -qF "Switch with /" <<<"$output"
  grep -qF "Nothing changes until you do." <<<"$output"
  [ -e "$RUN_DIR/agmsgd-intro-shown" ]
  run _run_session_start "sid-intro-2"
  [ "$status" -eq 0 ]
  refute grep -qF "A new delivery, agmsgd" <<<"$output"
}

@test "session-start: agmsgd on -> no introduction and no marker" {
  _mark_daemon_ready
  run _run_session_start "sid-intro-on"
  [ "$status" -eq 0 ]
  refute grep -qF "A new delivery, agmsgd" <<<"$output"
  [ ! -e "$RUN_DIR/agmsgd-intro-shown" ]
}

@test "actas-claim: readiness is rechecked once and a persistent failure is explained" {
  _mark_daemon_ready
  cat > "$SCRIPTS/lib/daemon-state.sh" <<'STUB'
agmsg_daemon_read_state() {
  echo probe >> "$AGMSG_TEST_PROBES"
  AGMSGD_DESIRED=on
  AGMSGD_HEALTH=stopped
}
agmsg_daemon_apply_project_choice() { :; }
STUB
  run env AGMSG_TEST_PROBES="$BATS_TEST_TMPDIR/probes" AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET=uds:/tmp/cc-socks/restart.sock \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-restart
  [ "$status" -eq 0 ]
  # agmsgd is on but stopped: no Monitor is suggested (#1810); the destination is
  # recorded so agmsgd delivers to it once it starts.
  grep -qx 'delivery=agmsgd state=stopped reason=agmsgd_not_ready_stopped' <<< "$output"
  refute grep -q 'delivery=monitor' <<< "$output"
  [ "$(wc -l < "$BATS_TEST_TMPDIR/probes" | tr -d ' ')" = 2 ]
  source "$SCRIPTS/lib/role-session.sh"
  [ -z "$(agmsg_role_session_get team alice messaging_blocked)" ]
  [ "$(agmsg_role_session_get team alice messaging_socket)" = /tmp/cc-socks/restart.sock ]
}

@test "actas-claim: agmsgd turned off (or another mode chosen) keeps delivery=monitor and blocks the destination (#1810)" {
  _mark_daemon_ready
  cat > "$SCRIPTS/lib/daemon-state.sh" <<'STUB'
agmsg_daemon_read_state() { AGMSGD_DESIRED=off; AGMSGD_HEALTH=stopped; }
agmsg_daemon_apply_project_choice() { :; }
STUB
  run env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET=uds:/tmp/cc-socks/off.sock \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-off
  [ "$status" -eq 0 ]
  grep -qx 'delivery=monitor reason=agmsgd_not_ready_stopped' <<< "$output"
  source "$SCRIPTS/lib/role-session.sh"
  [ "$(agmsg_role_session_get team alice messaging_blocked)" = agmsgd_not_ready_stopped ]
}

@test "actas-claim: agmsgd on but no usable messaging destination -> delivery=agmsgd state=blocked, no Monitor (#1810)" {
  _mark_daemon_ready
  run env -u CLAUDE_CODE_MESSAGING_SOCKET AGMSG_AGENT_PID=$$ \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-nosock
  [ "$status" -eq 0 ]
  grep -qx 'delivery=agmsgd state=blocked reason=messaging_destination_unusable' <<< "$output"
  refute grep -q 'delivery=monitor' <<< "$output"
  run env CLAUDE_CODE_MESSAGING_SOCKET="not-a-socket" AGMSG_AGENT_PID=$$ \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-nosock
  grep -qx 'delivery=agmsgd state=blocked reason=messaging_destination_unusable' <<< "$output"
}

@test "actas-claim: agmsgd turned off while its owner is still ready never declares native delivery (#1810)" {
  _mark_daemon_ready
  sqlite3 "$RUN_DIR/install.db" "UPDATE daemon_intent SET desired='off';"
  run env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET=uds:/tmp/cc-socks/disabling.sock \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-disabling
  [ "$status" -eq 0 ]
  refute grep -qx 'delivery=native' <<< "$output"
  grep -qx 'delivery=monitor reason=agmsgd_not_enabled' <<< "$output"
  source "$SCRIPTS/lib/role-session.sh"
  [ "$(agmsg_role_session_get team alice messaging_blocked)" = agmsgd_not_enabled ]
}

@test "actas-claim: a restart becoming ready on the bounded recheck uses native delivery" {
  _mark_daemon_ready
  cat > "$SCRIPTS/lib/daemon-state.sh" <<'STUB'
agmsg_daemon_read_state() {
  AGMSGD_DESIRED=on
  AGMSGD_HEALTH=stopped
  [ ! -f "$AGMSG_TEST_PROBES" ] || AGMSGD_HEALTH=ready
  echo probe >> "$AGMSG_TEST_PROBES"
}
agmsg_daemon_apply_project_choice() { :; }
STUB
  run env AGMSG_TEST_PROBES="$BATS_TEST_TMPDIR/probes" AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET=uds:/tmp/cc-socks/restart.sock \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-restart
  [ "$status" -eq 0 ]
  grep -qx 'delivery=native' <<< "$output"
  [ "$(wc -l < "$BATS_TEST_TMPDIR/probes" | tr -d ' ')" = 2 ]
  source "$SCRIPTS/lib/role-session.sh"
  [ -z "$(agmsg_role_session_get team alice messaging_blocked)" ]
}

@test "actas and session-start ignore historical peer_held cache rows" {
  _mark_daemon_ready
  sqlite3 "$RUN_DIR/install.db" <<'SQL'
CREATE TABLE beta_claude_seat (seat TEXT PRIMARY KEY, messaging_socket TEXT, state TEXT NOT NULL, reason TEXT NOT NULL, checked_at TEXT NOT NULL);
INSERT INTO beta_claude_seat VALUES ('["team","alice"]', '/tmp/cc-socks/legacy-held.sock', 'blocked', 'peer_held: holding messages', '2026-10-23');
SQL
  run env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/legacy-held.sock" \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice legacy-held
  [ "$status" -eq 0 ]
  grep -qx 'delivery=native' <<< "$output"
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/legacy-held.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"legacy-held"}'
  [ "$status" -eq 0 ]
  grep -Fq 'agmsgd is running and will deliver' <<< "$output"
  refute grep -Fq 'invoke the Monitor tool' <<< "$output"
}

# A seat went 17 days without delivery: the record named a subdirectory of the registered project,
# agmsgd refused the seat (role_session_project_mismatch), and session start
# kept every field of an existing record, so no restart corrected it. The seat's
# own start now writes back the project it is registered at, and the daemon's
# record of that mismatch goes with it.
@test "session-start: an existing record naming another project gets the registered project back, and its mismatch down record goes" {
  _mark_daemon_ready
  env AGMSG_AGENT_PID=$$ bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-proj" >/dev/null
  source "$SCRIPTS/lib/role-session.sh"
  source "$SCRIPTS/lib/resolve-project.sh"
  want="$(agmsg_canonical_path "$PROJ")"
  agmsg_role_session_set_project team alice "$want/.claude/skills"
  [ "$(agmsg_role_session_get team alice project)" = "$want/.claude/skills" ]
  source "$SCRIPTS/lib/down-notice.sh"
  key="$(down_notice_key agmsgd.seat "team/alice")"
  down_notice_set "$key" down "agmsgd cannot reach alice@team (role_session_project_mismatch); messages are stored but not delivered" "run /agmsg actas alice in that session"
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-proj.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-proj"}'
  [ "$status" -eq 0 ]
  [ "$(agmsg_role_session_get team alice project)" = "$want" ]
  [ ! -e "$SKILL_DIR/run/down/$key.json" ]
  refute grep -qF "not delivering to this seat" <<<"$output"
}

@test "session-start: a seat agmsgd refuses for another reason is told so at its own start, with the fix" {
  _mark_daemon_ready
  env AGMSG_AGENT_PID=$$ bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice "sid-store" >/dev/null
  source "$SCRIPTS/lib/down-notice.sh"
  key="$(down_notice_key agmsgd.seat "team/alice")"
  down_notice_set "$key" down "agmsgd cannot reach alice@team (message_store_unreadable:EACCES); messages are stored but not delivered" "run: bash \"$SKILL_DIR/scripts/doctor.sh\""
  # Another session already saw it once; the seat's own start still says it.
  down_notice_print_once >/dev/null
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-store.sock" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-store"}'
  [ "$status" -eq 0 ]
  grep -qF "AGMSG: agmsgd is not delivering to this seat (alice@team) since" <<<"$output"
  grep -qF "message_store_unreadable:EACCES" <<<"$output"
  grep -qF "recover with: run: bash \"$SKILL_DIR/scripts/doctor.sh\"" <<<"$output"
  [ -e "$SKILL_DIR/run/down/$key.json" ]
}
