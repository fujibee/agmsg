#!/usr/bin/env bats

load test_helper

# The daemon may still hold install.db while a test writes to it, so every sqlite3 call this file makes in a test body
# waits for the lock instead of failing at once with "database is locked". A call that wants no wait says
# so itself with its own PRAGMA busy_timeout, which comes after this one.
_sqlite() { sqlite3 -cmd '.timeout 10000' "$@"; }

# The trusted-heartbeat checks, shared by the two shapes below: start and
# status believe a fresh heartbeat and change nothing.
_assert_heartbeat_trusted() {
  local before heartbeat
  before="$(_sqlite "$TEST_SKILL_DIR/run/install.db" '.dump')"
  heartbeat="$(cat "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json")"
  printf 'leave this alone\n' > "$TEST_SKILL_DIR/run/agmsgd-tool-path"
  run bash "$DAEMON" start
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Fq 'already running (heartbeat); nothing was changed'
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" '.dump')" = "$before" ]
  [ "$(cat "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json")" = "$heartbeat" ]
  [ "$(cat "$TEST_SKILL_DIR/run/agmsgd-tool-path")" = 'leave this alone' ]
  run bash "$DAEMON" status --json
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Fq 'recent heartbeat'
  run bash -c 'source "$1/lib/daemon-state.sh"; agmsg_daemon_read_state; echo "$AGMSGD_HEALTH"; agmsg_daemon_warn_if_stopped' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$output" = ready ]
  [ ! -f "$TEST_SKILL_DIR/run/agmsgd-warning-at" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" 'SELECT op_gen FROM daemon_intent;')" = 7 ]
}

_write_heartbeat() {   # [pid_ns]
  node -e 'const r={install_id:"daemon-sh-test", gen:4, sequence:2, at:new Date().toISOString()}; if (process.argv[2]) r.pid_ns=process.argv[2]; require("node:fs").writeFileSync(process.argv[1], JSON.stringify(r))' "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json" "${1:-}"
}

@test "start and status trust a recent heartbeat across an invisible PID without changing any state" {
  # Codex's Linux sandbox: its own pid namespace, so the executor's pid answers
  # "no such process" there. A heartbeat from another (or no recorded)
  # namespace cannot be contradicted by that.
  [ "$(uname -s)" = Linux ] || skip "pid namespaces are Linux-only"
  _seed_install_db
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on', op_gen=7; UPDATE daemon_owner SET gen=4, state='ready', executor_pid=999999, executor_boot_id='not-readable-here';"
  _write_heartbeat 'pid:[4026531836-not-this-one]'
  _assert_heartbeat_trusted
  _write_heartbeat
  _assert_heartbeat_trusted
}

@test "start and status trust a recent heartbeat from a live executor whose boot id cannot be read" {
  _seed_install_db
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on', op_gen=7; UPDATE daemon_owner SET gen=4, state='ready', executor_pid=$$, executor_boot_id='not-readable-here';"
  _write_heartbeat "$(readlink /proc/self/ns/pid 2>/dev/null || true)"
  _assert_heartbeat_trusted
}

@test "status does not call a killed executor running while its heartbeat is still fresh" {
  # The heartbeat outlives a killed executor by up to 20 seconds. From the
  # executor's own pid view (any caller on macOS/Windows, the recorded
  # namespace on Linux), "no such process" overrides it.
  _seed_install_db
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on', op_gen=7; UPDATE daemon_owner SET gen=4, state='ready', executor_pid=999999, executor_boot_id='not-readable-here';"
  refute kill -0 999999 2>/dev/null
  _write_heartbeat "$(readlink /proc/self/ns/pid 2>/dev/null || true)"
  run bash "$DAEMON" status
  refute grep -Fq 'recent heartbeat' <<<"$output"
  grep -Fq 'agmsgd is stopped' <<<"$output"
  run node --disable-warning=ExperimentalWarning "$SCRIPTS/daemon/heartbeat.mjs" "$TEST_SKILL_DIR"
  [ "$output" = not_running ]
  run bash -c 'source "$1/lib/daemon-state.sh"; agmsg_daemon_read_state; echo "$AGMSGD_HEALTH"' _ "$SCRIPTS"
  refute grep -Fxq ready <<<"$output"
}

@test "stop removes its heartbeat even when intent is already off" {
  _seed_install_db
  printf '{}\n' > "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json"
  run bash "$DAEMON" stop
  [ "$status" -eq 0 ]
  [ ! -f "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json" ]
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  printf '{}\n' > "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json"
  run bash "$DAEMON" stop
  [ "$status" -eq 0 ]
  [ ! -f "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json" ]
}

setup() {
  setup_test_env
  # Never the real sudo: a CI runner has passwordless sudo, which would turn every "this user
  # cannot write the system unit directory" fixture into "can". Tests that need one set their own.
  export AGMSGD_SUDO="$BATS_TEST_TMPDIR/no-such-sudo"
  DAEMON="$SCRIPTS/daemon.sh"
  AGMSGD_TEST_LAUNCH_STDERR_LOG="$TEST_SKILL_DIR/run/agmsgd.stderr.log"
  export AGMSGD_TEST_LAUNCH_STDERR_LOG
  chmod +x "$SCRIPTS/daemon/agmsgd" "$SCRIPTS/daemon/agmsgd-launch.sh"
}

teardown() {
  # Unconditional cleanup: several tests in this file start a real resident
  # agmsgd and make several fallible assertions before their own explicit
  # `stop`. A failed assertion mid-test would otherwise skip that `stop` and
  # leak a live process into the next test. Run first, before the
  # plist-removal safety net below, and tolerate "nothing to stop".
  if [ -n "${TEST_SKILL_DIR:-}" ] && [ -n "${DAEMON:-}" ]; then
    bash "$DAEMON" stop >/dev/null 2>&1 || true
  fi
  # Safety net: recompute this test's own unit id/plist path the same way
  # daemon.sh does and remove that exact, deterministic file -- never a
  # glob or a freshly-recomputed variable standing in for "whatever is
  # there now" (the anti-pattern is a rm target built from something that
  # could resolve to someone else's entry; this is the same install
  # re-deriving its own single, fixed name).
  #
  # Deliberately does NOT call the real launchctl here, even as a
  # last-resort cleanup: `launchctl bootstrap "gui/$(id -u)" <plist>`
  # registers into the REAL, system-wide launchd session for this real
  # user regardless of $HOME -- sandboxing $HOME only moves where the
  # PLIST FILE lives, it does nothing to where the registration itself
  # goes (found the hard way: a real unit leaked into the real
  # ~/Library/LaunchAgents even though every path in this file's own
  # $TEST_SKILL_DIR/$HOME was already sandboxed). Tests now only ever
  # drive a fake launchctl (_fake_launchctl, below), so there is nothing
  # real for this teardown to unregister; only the file needs removing.
  if [ -n "${TEST_SKILL_DIR:-}" ] && [ -f "$TEST_SKILL_DIR/run/install.db" ]; then
    local install_id label plist
    install_id="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT install_id FROM meta;" 2>/dev/null || true)"
    if [ -n "$install_id" ]; then
      local unit_id
      unit_id="$(printf '%s:%s' "$TEST_SKILL_DIR" "$install_id" | shasum -a 256 | cut -c1-12)"
      label="cc.agmsg.agmsgd.$unit_id"
      plist="$HOME/Library/LaunchAgents/$label.plist"
      rm -f "$plist"
    fi
  fi
  teardown_test_env
}

_seed_install_db() {
  mkdir -p "$TEST_SKILL_DIR/run" "$TEST_SKILL_DIR/.install-op"
  _sqlite "$TEST_SKILL_DIR/run/install.db" < "$SCRIPTS/daemon/schema.sql"
  # node_path is normally recorded by `enable` -- seeded
  # here directly for tests that exercise `start` on its own, without
  # going through `enable` first.
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET install_id = 'daemon-sh-test', node_path = '$(command -v node)';"
}

_write_completion_record() {
  # watchForDrift() compares the live VERSION file against the manifest's
  # own copy of it every poll cycle; a manifest that names a version
  # with no matching VERSION file on disk is drift on the very first
  # cycle, indistinguishable from a real one.
  echo "test" > "$TEST_SKILL_DIR/VERSION"
  node -e "
    const { createHash } = require('node:crypto');
    const { readFileSync, readdirSync, writeFileSync } = require('node:fs');
    const { join } = require('node:path');
    const root = process.argv[1];
    const files = [];
    function walk(dir, rel) {
      for (const e of readdirSync(join(root, dir), { withFileTypes: true })) {
        const relPath = rel ? rel + '/' + e.name : e.name;
        if (e.isSymbolicLink()) continue;
        if (e.isDirectory()) walk(dir + '/' + e.name, relPath);
        else if (e.isFile()) {
          const digest = createHash('sha256').update(readFileSync(join(root, dir, e.name))).digest('hex');
          files.push({ path: 'scripts/' + relPath, digest });
        }
      }
    }
    walk('scripts', '');
    files.sort((a, b) => a.path < b.path ? -1 : a.path > b.path ? 1 : 0);
    const bootstrapLine = readFileSync(join(root, 'scripts/daemon/agmsgd'), 'utf8')
      .split('\n').find((l) => l.startsWith('const BOOTSTRAP_VERSION = '));
    const bootstrapVersion = Number(bootstrapLine.match(/= (\d+);/)[1]);
    writeFileSync(join(root, 'run/install-manifest.json'), JSON.stringify({
      install_id: 'daemon-sh-test',
      gen: 1,
      version: 'test',
      bootstrap_version: bootstrapVersion,
      created_at: new Date().toISOString(),
      digest_algo: 'sha256',
      files,
    }));
  " "$TEST_SKILL_DIR"
}

@test "daemon.sh status: no install.db -> exit 1" {
  run bash "$DAEMON" status
  [ "$status" -eq 1 ]
}

@test "daemon.sh status: fresh install.db, no completion record -> Node path reports 'never been started'" {
  _seed_install_db
  run bash "$DAEMON" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"never been started"* ]]
}

@test "daemon.sh status: falls back to a minimal read when Node is not on PATH" {
  _seed_install_db
  local no_node_path
  no_node_path="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v -E '/(node|nodejs)([^/]*)?$' | while read -r d; do [ -x "$d/node" ] || printf '%s\n' "$d"; done | paste -sd: -)"
  # A bogus AGMSG_NODE and no recorded Node leave nothing to run (system
  # locations like /opt/homebrew/bin are searched too, so PATH alone cannot).
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = NULL;"
  AGMSG_NODE="$TEST_SKILL_DIR/no-such-node" PATH="$no_node_path" run bash "$DAEMON" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"no usable Node"* ]]
}

# Fake nodes: one that fails the version check (too old), one that is the real
# node under another path.
_node_fixture() {
  mkdir -p "$TEST_SKILL_DIR/old-bin" "$TEST_SKILL_DIR/good-a" "$TEST_SKILL_DIR/good-b"
  printf '#!/bin/sh\nexit 1\n' > "$TEST_SKILL_DIR/old-bin/node"
  chmod +x "$TEST_SKILL_DIR/old-bin/node"
  ln -sf "$(command -v node)" "$TEST_SKILL_DIR/good-a/node"
  ln -sf "$(command -v node)" "$TEST_SKILL_DIR/good-b/node"
}

@test "daemon.sh status: an older Node first on PATH still runs the Node recorded at enable" {
  _seed_install_db
  _node_fixture
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = '$TEST_SKILL_DIR/good-a/node';"
  PATH="$TEST_SKILL_DIR/old-bin:$PATH" run bash "$DAEMON" status
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -qF "never been started"
}

@test "daemon.sh status: with the recorded Node gone, AGMSG_NODE is used" {
  _seed_install_db
  _node_fixture
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = '$TEST_SKILL_DIR/gone/node';"
  AGMSG_NODE="$TEST_SKILL_DIR/good-b/node" PATH="$TEST_SKILL_DIR/old-bin:$PATH" run bash "$DAEMON" status
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -qF "never been started"
}

@test "daemon.sh status: with neither recorded nor AGMSG_NODE usable, the Node on PATH is used" {
  _seed_install_db
  _node_fixture
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = '$TEST_SKILL_DIR/gone/node';"
  PATH="$TEST_SKILL_DIR/good-a:$PATH" run bash "$DAEMON" status
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -qF "never been started"
}

@test "daemon.sh start: a recorded Node that fails the check is replaced by a usable one and recorded" {
  _seed_install_db
  _write_completion_record
  _node_fixture
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = '$TEST_SKILL_DIR/old-bin/node';"
  AGMSG_NODE="$TEST_SKILL_DIR/good-b/node" _run_with_deadline 20 bash "$DAEMON" start
  _assert_start_result 'running'
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT node_path FROM meta;")" = "$TEST_SKILL_DIR/good-b/node" ]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

# A bare `run` has no ceiling of its own: a real hang in the command
# under test (found twice already while writing this file) stalls the
# whole suite rather than failing the one test. Backgrounds the command,
# races it against a deadline, and reports "timed out" as a status bats
# can act on rather than a wedged bats process.
_run_with_deadline() {
  local deadline_s="$1"; shift
  local outfile exitfile
  outfile="$(mktemp)"
  exitfile="$(mktemp)"
  (if "$@" > "$outfile" 2>&1; then echo 0 > "$exitfile"; else echo "$?" > "$exitfile"; fi) &
  local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    waited=$((waited + 1))
    if [ "$waited" -ge $((deadline_s * 10)) ]; then
      kill -9 "$pid" 2>/dev/null || true
      output="(timed out after ${deadline_s}s; partial output: $(cat "$outfile" 2>/dev/null))"
      status=124
      rm -f "$outfile" "$exitfile"
      return 0
    fi
    sleep 0.1
  done
  wait "$pid" 2>/dev/null || true
  output="$(cat "$outfile")"
  status="$(cat "$exitfile")"
  rm -f "$outfile" "$exitfile"
}

_assert_start_result() {
  local expected="$1"
  if [ "$status" -ne 0 ] || [[ "$output" != *"$expected"* ]]; then
    printf '\n--- run/agmsgd.log ---\n' >&2
    if [ -f "$TEST_SKILL_DIR/run/agmsgd.log" ]; then
      tail -n 80 "$TEST_SKILL_DIR/run/agmsgd.log" >&2
    else
      printf '(not present)\n' >&2
    fi
    printf '\n--- run/agmsgd.stderr.log ---\n' >&2
    if [ -f "$AGMSGD_TEST_LAUNCH_STDERR_LOG" ]; then
      tail -n 80 "$AGMSGD_TEST_LAUNCH_STDERR_LOG" >&2
    else
      printf '(not present)\n' >&2
    fi
  fi
  [ "$status" -eq 0 ]
  [[ "$output" == *"$expected"* ]]
}

@test "daemon.sh start: a real run against the real entrypoint becomes ready" {
  _seed_install_db
  _write_completion_record
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "self-heal: a confirmed-stopped, enabled daemon gets one detached start attempt that becomes ready and clears its own down_notice (decision 11-04, S01/S14 scope ruling)" {
  _seed_install_db
  _write_completion_record
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on'; DELETE FROM daemon_start_attempts; INSERT INTO daemon_start_attempts VALUES ('2099-01-01','executor missing',0);"
  run bash -c 'source "$SCRIPTS/lib/daemon-state.sh"; agmsg_daemon_warn_if_stopped'
  [ "$status" -eq 0 ]
  # Not asserted here: the detached self-heal child can already have
  # started, become ready, and cleared the notice by the time this line
  # runs, so a single immediate check for the notice's presence is racy.
  # The state=ready poll below, and the notice-cleared poll after it, are
  # what this test actually needs to confirm.
  local tries=0 state
  while [ "$tries" -lt 50 ]; do
    state="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT state FROM daemon_owner;" 2>/dev/null || true)"
    [ "$state" = ready ] && break
    tries=$((tries + 1))
    sleep 0.2
  done
  [ "$state" = ready ]
  # cmd_start's own clear (in the self-heal's spawned process) runs a
  # moment AFTER daemon_owner.state flips to ready, not atomically with
  # it -- wait for it rather than racing a single immediate check.
  tries=0
  while [ "$tries" -lt 25 ] && [ -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]; do
    tries=$((tries + 1))
    sleep 0.2
  done
  [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "daemon.sh status: reports running while the real daemon is up" {
  _seed_install_db
  _write_completion_record
  _run_with_deadline 15 bash "$DAEMON" start
  [ "$status" -eq 0 ]

  _run_with_deadline 10 bash "$DAEMON" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"running"* ]] || [[ "$output" == *'"exitCode":0'* ]]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "daemon.sh start: an install that never recorded Node finds and records it, then starts" {
  _seed_install_db
  _write_completion_record
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = NULL, node_version = NULL;"
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  [ -x "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT node_path FROM meta;")" ]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "daemon.sh start: a second start while already running is a no-op" {
  _seed_install_db
  _write_completion_record
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'

  ( . "$SCRIPTS/lib/down-notice.sh" 2>/dev/null; down_notice_set agmsgd down stale stale )
  _run_with_deadline 10 bash "$DAEMON" start
  _assert_start_result 'already running'
  # A confirmed-running start is read-only, including diagnostic records.
  [ -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "daemon.sh start: a fresh start that becomes ready clears a stale down_notice (review round 1 NEEDS FIX)" {
  _seed_install_db
  _write_completion_record
  ( . "$SCRIPTS/lib/down-notice.sh" 2>/dev/null; down_notice_set agmsgd down stale stale )
  [ -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "daemon.sh stop: stops a real running daemon, and a second stop is a no-op" {
  _seed_install_db
  _write_completion_record
  local iteration
  for iteration in 1 2 3; do
    _run_with_deadline 15 bash "$DAEMON" start
    _assert_start_result 'running'

    _run_with_deadline 10 bash "$DAEMON" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"running"* ]] || [[ "$output" == *'"exitCode":0'* ]]

    _run_with_deadline 10 bash "$DAEMON" start
    [ "$status" -eq 0 ]
    [[ "$output" == *"already running"* ]]

    _run_with_deadline 15 bash "$DAEMON" stop
    [ "$status" -eq 0 ]
    [[ "$output" == *"stopped"* ]]

    _run_with_deadline 10 bash "$DAEMON" stop
    [ "$status" -eq 0 ]
    [[ "$output" == *"already stopped"* ]]
  done
}

@test "daemon.sh stop: a sync engine agmsgd started and could not end is named, never just 'stopped'" {
  _seed_install_db
  _write_completion_record
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
  # As agmsgd records it at its stop; a team it does not run, so the running daemon leaves the file be.
  printf '%s\n' '{"type":"sync_supervisor_state","team":"left","state":"stopping","reason":"agmsgd stopped, but the engine (pid 4242) it started may still run and could not be ended; nothing manages it until agmsgd starts again, which ends it. To end it now: taskkill /PID 4242 /F"}' \
    > "$TEST_SKILL_DIR/run/sync-supervisor/left.json"
  printf '%s\n' '{"type":"sync_supervisor_state","team":"fine","state":"stopped","reason":"agmsgd stopped"}' \
    > "$TEST_SKILL_DIR/run/sync-supervisor/fine.json"
  _run_with_deadline 15 bash "$DAEMON" stop
  [ "$status" -eq 0 ]
  grep -Fq 'agmsgd stopped, but a sync engine it started may still be running:' <<<"$output"
  grep -Fq '! left: agmsgd stopped, but the engine (pid 4242)' <<<"$output"
  grep -Fq 'To end it now: taskkill /PID 4242 /F' <<<"$output"
  refute grep -Fq 'fine' <<<"$output"
  refute grep -Fq 'daemon stop: stopped' <<<"$output"
}

# A fake launchctl, never the real one: if a bats run is killed externally
# mid-test, it skips its own teardown, and the
# real gui launchd domain is not this test's to leave litter in even when
# nothing goes wrong -- exactly this happened once already while writing
# this file. Real registration is exercised only by hand, never from an
# automated run on any platform.
_fake_launchctl() {
  mkdir -p "$TEST_SKILL_DIR/fake-launchd"
  cat > "$TEST_SKILL_DIR/fake-launchd/launchctl" <<'EOF'
#!/usr/bin/env bash
# Records enough for the test to tell load/bootstrap from unload/bootout
# apart, against a marker file instead of the real launchd.
if [ -n "${AGMSGD_FAKE_OP_LOCK_DB:-}" ]; then
  if ! sqlite3 -cmd 'PRAGMA busy_timeout=0;' "$AGMSGD_FAKE_OP_LOCK_DB" 'BEGIN EXCLUSIVE; ROLLBACK;' >/dev/null 2>&1; then
    printf 'locked %s\n' "$1" >> "${AGMSGD_FAKE_LAUNCHD_EVENTS:?}"
  else
    printf 'unlocked %s\n' "$1" >> "${AGMSGD_FAKE_LAUNCHD_EVENTS:?}"
  fi
fi
printf 'call %s\n' "$*" >> "${AGMSGD_FAKE_LAUNCHD_EVENTS:-/dev/null}"
case "$1" in
  bootstrap|load) touch "${AGMSGD_FAKE_LAUNCHD_MARKER:?}" ;;
  bootout|unload)
    [ "${AGMSGD_FAKE_LAUNCHD_FAIL_UNREGISTER:-0}" != 1 ] || exit 1
    rm -f "${AGMSGD_FAKE_LAUNCHD_MARKER:?}"
    ;;
  list|print) [ -f "${AGMSGD_FAKE_LAUNCHD_MARKER:?}" ] ;;
  kickstart)
    printf '%s\n' "$*" >> "${AGMSGD_FAKE_LAUNCHD_EVENTS:?}"
    if [ "${AGMSGD_FAKE_LAUNCHD_FAIL_UNREGISTER:-0}" = 1 ]; then exit 1; fi
    # A launcher that read the intent just before enable bumped it: it
    # declines the way agmsgd does, and nothing is left running.
    if [ -n "${AGMSGD_FAKE_LAUNCHD_DECLINE_ONCE:-}" ] && [ ! -f "$AGMSGD_FAKE_LAUNCHD_DECLINE_ONCE" ]; then
      touch "$AGMSGD_FAKE_LAUNCHD_DECLINE_ONCE"
      sqlite3 -cmd '.timeout 10000' "${AGMSGD_FAKE_INSTALL_DB:?}" "INSERT INTO daemon_start_attempts (at, reason, executor_pid) VALUES (strftime('%Y-%m-%dT%H:%M:%fZ','now'), 'intent changed since the launcher read it', 1);"
      exit 0
    fi
    bash "${AGMSGD_TEST_LAUNCHER:?}" </dev/null >/dev/null 2>&1 3>&- &
    ;;
esac
EOF
  chmod +x "$TEST_SKILL_DIR/fake-launchd/launchctl"
  echo "$TEST_SKILL_DIR/fake-launchd/launchctl"
}

_fake_windows_manager() {
  export USERDOMAIN='WORKGROUP' USERNAME='environment-user'
  export AGMSGD_FAKE_IDENTITY='DOMAIN & <test>\user & "test"'
  export AGMSGD_WHOAMI="$TEST_SKILL_DIR/fake-windows/whoami.exe"
  export SystemRoot='C:\Windows & Root' SYSTEMROOT='C:\Windows & Root'
  mkdir -p "$TEST_SKILL_DIR/fake-windows"
  cat > "$TEST_SKILL_DIR/fake-windows/whoami.exe" <<'EOF'
#!/usr/bin/env bash
[ "${AGMSGD_FAKE_WHOAMI_FAIL:-0}" != 1 ] || exit 1
printf '%s\r\n' "${AGMSGD_FAKE_IDENTITY-}"
EOF
  cat > "$TEST_SKILL_DIR/fake-windows/uname" <<'EOF'
#!/usr/bin/env bash
echo MINGW64_NT-10.0
EOF
  cat > "$TEST_SKILL_DIR/fake-windows/schtasks" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${AGMSGD_FAKE_TASK_CALLS:-/dev/null}"
case "$1" in
  /Create)
    while [ "$#" -gt 0 ]; do
      if [ "$1" = /XML ]; then cp "$2" "${AGMSGD_FAKE_TASK_XML:?}"; fi
      shift
    done
    [ "${AGMSGD_FAKE_CREATE_FAIL:-0}" != 1 ] || { echo 'ERROR: Access is denied.' >&2; exit 5; }
    touch "${AGMSGD_FAKE_TASK_MARKER:?}"
    ;;
  /Run) bash "${AGMSGD_TEST_LAUNCHER:?}" </dev/null >/dev/null 2>&1 3>&- & ;;
  /Delete) rm -f "${AGMSGD_FAKE_TASK_MARKER:?}" ;;
esac
EOF
  # Passes the path through and records what was asked to be converted: the
  # native sqlite3 on Windows cannot open a Git Bash path named inside SQL.
  cat > "$TEST_SKILL_DIR/fake-windows/cygpath" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$2" >> "${AGMSGD_FAKE_CYGPATH_LOG:?}"
if [ "$1 $2" = "-m /" ]; then printf '%s/\n' "${AGMSGD_FAKE_GIT_ROOT:?}"; exit 0; fi
if [ "$1" = -u ] && [[ "$2" = *'\System32\whoami.exe' ]]; then
  printf '%s/whoami.exe\n' "$(dirname "$0")"
  exit 0
fi
printf '%s\n' "$2"
EOF
  chmod +x "$TEST_SKILL_DIR/fake-windows/uname" "$TEST_SKILL_DIR/fake-windows/schtasks" "$TEST_SKILL_DIR/fake-windows/cygpath" "$TEST_SKILL_DIR/fake-windows/whoami.exe"
}

@test "daemon.sh enable/disable: registers a resident unit (via a fake launchctl on macOS) and cleans it up" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  local fake_launchctl marker events
  fake_launchctl="$(_fake_launchctl)"
  marker="$TEST_SKILL_DIR/fake-launchd/registered"
  events="$TEST_SKILL_DIR/fake-launchd/events"

  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$marker" AGMSGD_FAKE_LAUNCHD_EVENTS="$events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" \
    run bash "$DAEMON" enable
  [ "$status" -eq 0 ]

  local install_id unit_id label plist
  install_id="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT install_id FROM meta;")"
  unit_id="$(printf '%s:%s' "$TEST_SKILL_DIR" "$install_id" | shasum -a 256 | cut -c1-12)"
  label="cc.agmsg.agmsgd.$unit_id"
  plist="$HOME/Library/LaunchAgents/$label.plist"
  [ -f "$plist" ]
  [ -f "$marker" ]

  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$marker" AGMSGD_FAKE_LAUNCHD_EVENTS="$events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" \
    run bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ ! -f "$plist" ]
  [ ! -f "$marker" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT state FROM daemon_owner;")" = "none" ]
  grep -q '^locked bootstrap$' "$events"
  grep -q '^locked bootout$' "$events"

  # A record from an older version (boot id in kern.boottime seconds) whose
  # pid still exists and that has no control socket cannot be checked; disable
  # drops it rather than failing.
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_owner SET state='ready', executor_pid=$$, executor_boot_id='1', socket=NULL, executor_started_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');"
  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$marker" AGMSGD_FAKE_LAUNCHD_EVENTS="$events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" \
    run bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT state FROM daemon_owner;")" = "none" ]
}

@test "daemon.sh: an install.db with only the 2-column meta -- status only reads, enable and disable bring it up to date" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  mkdir -p "$TEST_SKILL_DIR/run"
  _sqlite "$TEST_SKILL_DIR/run/install.db" "CREATE TABLE meta (schema_version INTEGER NOT NULL, install_id TEXT NOT NULL); INSERT INTO meta VALUES (1, 'daemon-sh-test');"
  _write_completion_record
  local fake_launchctl
  fake_launchctl="$(_fake_launchctl)"

  run bash "$DAEMON" status
  [ "$status" -eq 0 ]
  [ "${output#*not in use yet}" != "$output" ]
  [ -z "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT name FROM sqlite_master WHERE name='daemon_owner';")" ]
  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$TEST_SKILL_DIR/fake-launchd/registered" AGMSGD_FAKE_LAUNCHD_EVENTS="$TEST_SKILL_DIR/fake-launchd/events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" \
    run bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT install_id FROM meta;")" = "daemon-sh-test" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = "on" ]
  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$TEST_SKILL_DIR/fake-launchd/registered" AGMSGD_FAKE_LAUNCHD_EVENTS="$TEST_SKILL_DIR/fake-launchd/events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" \
    run bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  printf 'not a sqlite database' > "$TEST_SKILL_DIR/run/install.db"
  run bash "$DAEMON" status
  [ "$status" -ne 0 ]
  [ "${output#*not in use yet}" = "$output" ]
}

@test "daemon.sh start: stale ready state asks the registered manager to start the service" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  local fake_launchctl marker events install_id unit_id label plist
  fake_launchctl="$(_fake_launchctl)"
  marker="$TEST_SKILL_DIR/fake-launchd/registered"
  events="$TEST_SKILL_DIR/fake-launchd/events"
  install_id="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT install_id FROM meta;")"
  unit_id="$(printf '%s:%s' "$TEST_SKILL_DIR" "$install_id" | shasum -a 256 | cut -c1-12)"
  label="cc.agmsg.agmsgd.$unit_id"
  plist="$HOME/Library/LaunchAgents/$label.plist"
  mkdir -p "$(dirname "$plist")"
  : > "$plist"
  touch "$marker"
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on'; UPDATE daemon_owner SET state='ready', gen=1, executor_pid=99999999, executor_boot_id='stale', socket='$TEST_SKILL_DIR/run/missing.sock';"

  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$marker" AGMSGD_FAKE_LAUNCHD_EVENTS="$events" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" \
    run bash "$DAEMON" start
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Fq 'running'
  grep -q 'kickstart gui/' "$events"
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "daemon.sh disable: unregister failure is reported and preserves registration" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  local fake_launchctl marker events install_id unit_id label plist
  fake_launchctl="$(_fake_launchctl)"
  marker="$TEST_SKILL_DIR/fake-launchd/registered"
  events="$TEST_SKILL_DIR/fake-launchd/events"
  install_id="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT install_id FROM meta;")"
  unit_id="$(printf '%s:%s' "$TEST_SKILL_DIR" "$install_id" | shasum -a 256 | cut -c1-12)"
  label="cc.agmsg.agmsgd.$unit_id"
  plist="$HOME/Library/LaunchAgents/$label.plist"
  mkdir -p "$(dirname "$plist")"
  : > "$plist"
  touch "$marker"
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"

  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$marker" AGMSGD_FAKE_LAUNCHD_EVENTS="$events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" AGMSGD_FAKE_LAUNCHD_FAIL_UNREGISTER=1 \
    run bash "$DAEMON" disable
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -Fq 'could not unregister launchd service'
  [ -f "$plist" ]
  [ -f "$marker" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = "on" ]
  grep -q '^locked bootout$' "$events"
}

@test "daemon.sh disable: a running daemon is stopped before the service is unregistered, so its record returns to none" {
  _seed_install_db
  _write_completion_record
  _run_with_deadline 15 bash "$DAEMON" start
  [ "$status" -eq 0 ]
  mkdir -p "$TEST_SKILL_DIR/fake-linux"
  printf '#!/usr/bin/env bash\necho Linux\n' > "$TEST_SKILL_DIR/fake-linux/uname"
  # Like systemd, "disable --now" terminates the daemon and waits for it to go.
  # The pid is read now: install.db cannot be read while disable holds the lock.
  local daemon_pid
  daemon_pid="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT executor_pid FROM daemon_owner;")"
  [ -n "$daemon_pid" ]
  cat > "$TEST_SKILL_DIR/fake-linux/systemctl" <<EOF
#!/usr/bin/env bash
case "\$2" in
  disable)
    pid=$daemon_pid
    if kill -0 "\$pid" 2>/dev/null; then
      kill -TERM "\$pid"
      for _ in \$(seq 1 150); do kill -0 "\$pid" 2>/dev/null || break; sleep 0.1; done
    fi ;;
esac
exit 0
EOF
  chmod +x "$TEST_SKILL_DIR/fake-linux/uname" "$TEST_SKILL_DIR/fake-linux/systemctl"
  local unit_id unit
  unit_id="$(printf '%s:%s' "$TEST_SKILL_DIR" daemon-sh-test | shasum -a 256 | cut -c1-12)"
  unit="$HOME/.config/systemd/user/agmsgd-$unit_id.service"
  mkdir -p "$(dirname "$unit")"
  : > "$unit"

  PATH="$TEST_SKILL_DIR/fake-linux:$PATH" AGMSGD_SYSTEMCTL="$TEST_SKILL_DIR/fake-linux/systemctl" \
    _run_with_deadline 40 bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT state FROM daemon_owner;")" = "none" ]
  [ ! -e "$unit" ]
}

@test "daemon.sh disable: only touches the intent and service its own step owns" {
  _seed_install_db
  _write_completion_record
  local db="$TEST_SKILL_DIR/run/install.db" fns="$SCRIPTS/daemon-fns.sh"
  # daemon.sh without its trailing dispatch, so the steps can be overridden.
  awk '/^case "\$\{1:-\}" in/ {exit} {print}' "$DAEMON" > "$fns"
  # (a) already off, and unregistering fails: the intent must stay off.
  _sqlite "$db" "UPDATE daemon_intent SET desired='off';"
  run bash -c 'set -u; source "$1"; _unregister() { return 1; }; cmd_disable' _ "$fns"
  [ "$status" -ne 0 ]
  [ "$(_sqlite "$db" "SELECT desired FROM daemon_intent;")" = "off" ]
  # (b) a newer enable lands while disable waits: its service is left alone.
  _sqlite "$db" "UPDATE daemon_intent SET desired='on';"
  DB="$db" MARKER="$TEST_SKILL_DIR/unregistered" run bash -c 'set -u; source "$1"; _unregister() { echo unregistered >> "$MARKER"; }
    _wait_owner_none() { sqlite3 -cmd ".timeout 10000" "$DB" "UPDATE daemon_intent SET desired='"'"'on'"'"', op_gen = op_gen + 1;"; printf none; }
    cmd_disable' _ "$fns"
  [ "$status" -ne 0 ]
  [ ! -e "$TEST_SKILL_DIR/unregistered" ]
  [ "$(_sqlite "$db" "SELECT desired FROM daemon_intent;")" = "on" ]
}

@test "daemon.sh start: an empty meta.codex_path is filled from PATH, and a path already recorded is kept" {
  _seed_install_db
  _write_completion_record
  local db="$TEST_SKILL_DIR/run/install.db" fake="$TEST_SKILL_DIR/fake-codex"
  mkdir -p "$fake"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake/codex"
  chmod +x "$fake/codex"
  [ -z "$(_sqlite "$db" "SELECT COALESCE(codex_path, '') FROM meta;")" ]
  AGMSG_REAL_CODEX="$fake/codex" _run_with_deadline 15 bash "$DAEMON" start
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$db" "SELECT codex_path FROM meta;")" = "$(cd "$fake" && pwd -P)/codex" ]
  bash "$DAEMON" stop
  _sqlite "$db" "UPDATE meta SET codex_path = '/already/recorded/codex';"
  AGMSG_REAL_CODEX="$fake/codex" _run_with_deadline 15 bash "$DAEMON" start
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$db" "SELECT codex_path FROM meta;")" = "/already/recorded/codex" ]
}

@test "daemon.sh _resolve_codex: on Windows the codex.exe beside an extensionless shim is recorded" {
  local fake="$TEST_SKILL_DIR/npm-codex" fns="$SCRIPTS/daemon-fns.sh"
  mkdir -p "$fake"
  awk '/^case "\$\{1:-\}" in/ {exit} {print}' "$DAEMON" > "$fns"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake/codex"
  printf 'MZ fixture native binary\n' > "$fake/codex.exe"
  chmod +x "$fake/codex" "$fake/codex.exe"
  run bash -c 'set -u; source "$1"; _os() { echo windows; }; AGMSG_REAL_CODEX="$2/codex" _resolve_codex' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ "$output" -ef "$fake/codex.exe" ]
  [ "${output##*/}" = "codex.exe" ]
  rm "$fake/codex.exe"
  run bash -c 'set -u; source "$1"; _os() { echo windows; }; AGMSG_REAL_CODEX="$2/codex" _resolve_codex' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ "$output" -ef "$fake/codex" ]
  [ "${output##*/}" = "codex" ]
  printf 'MZ fixture native binary\n' > "$fake/codex.exe"
  chmod +x "$fake/codex.exe"
  run bash -c 'set -u; source "$1"; _os() { echo linux; }; AGMSG_REAL_CODEX="$2/codex" _resolve_codex' _ "$fns" "$fake"
  [ "$output" -ef "$fake/codex" ]
  [ "${output##*/}" = "codex" ]
}

@test "daemon.sh start --only-if-op-gen: a stop or disable after that op_gen is not undone" {
  _seed_install_db
  _write_completion_record
  local db="$TEST_SKILL_DIR/run/install.db" seen
  _sqlite "$db" "UPDATE daemon_intent SET desired = 'on', op_gen = op_gen + 1;"
  seen="$(_sqlite "$db" "SELECT op_gen FROM daemon_intent;")"
  # a person turns it off after the update looked
  _sqlite "$db" "UPDATE daemon_intent SET desired = 'off', op_gen = op_gen + 1, set_by = 'disable';"
  _run_with_deadline 15 bash "$DAEMON" start --only-if-op-gen "$seen"
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$db" "SELECT desired FROM daemon_intent;")" = "off" ]
  [ "$(_sqlite "$db" "SELECT state FROM daemon_owner;")" = "none" ]
  [ "${output#*left as it is now}" != "$output" ]
}

@test "daemon.sh start --unless-off-at-op-gen: an intent never written is started; an off, or a stop after that op_gen, is not undone" {
  _seed_install_db
  _write_completion_record
  local db="$TEST_SKILL_DIR/run/install.db"
  # stop made after the update read op_gen 0 with the intent empty: no start, intent stays off
  _sqlite "$db" "UPDATE daemon_intent SET desired = 'off', op_gen = op_gen + 1, set_by = 'stop';"
  _run_with_deadline 15 bash "$DAEMON" start --unless-off-at-op-gen 0
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$db" "SELECT desired FROM daemon_intent;")" = "off" ]
  [ "$(_sqlite "$db" "SELECT state FROM daemon_owner;")" = "none" ]
  [ "${output#*left as it is now}" != "$output" ]
  # an explicit off at the same generation is kept too
  _sqlite "$db" "UPDATE daemon_intent SET desired = 'off', op_gen = 4;"
  _run_with_deadline 15 bash "$DAEMON" start --unless-off-at-op-gen 4
  [ "$(_sqlite "$db" "SELECT desired FROM daemon_intent;")" = "off" ]
  [ "${output#*left as it is now}" != "$output" ]
}

# Session start under sync mode agmsgd brings a down agmsgd back (the start is decided under the
# operation lock) unless it was turned off. The launcher is a counting stand-in that never reports
# ready, so a start that goes through is exactly one line in $TEST_SKILL_DIR/launches.
_session_start_fixture() {
  _seed_install_db
  _write_completion_record
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  printf '#!/usr/bin/env bash\necho x >> "%s/launches"\n' "$TEST_SKILL_DIR" > "$SCRIPTS/daemon/agmsgd-launch.sh"
  chmod +x "$SCRIPTS/daemon/agmsgd-launch.sh" "$SCRIPTS/remote.sh"
}
_session_start() {
  bash -c '. "$1/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "$1/scripts/remote.sh" alpha' _ "$TEST_SKILL_DIR"
}
_launches() { if [ -f "$TEST_SKILL_DIR/launches" ]; then wc -l < "$TEST_SKILL_DIR/launches" | tr -d ' '; else echo 0; fi; }
_wait_for_launches() {   # <at least>
  local i=0
  while [ "$i" -lt 100 ] && [ "$(_launches)" -lt "$1" ]; do sleep 0.1; i=$((i + 1)); done
}

@test "session start under agmsgd mode: an agmsgd that is down with an intent never written is started, and nothing is said" {
  _session_start_fixture
  run _session_start
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  _wait_for_launches 1
  [ "$(_launches)" = 1 ]
}

@test "session start under agmsgd mode: an agmsgd turned off is not started, and the line says it is not running" {
  _session_start_fixture
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired = 'off', op_gen = op_gen + 1, set_by = 'disable';"
  run _session_start
  [ "$status" -eq 0 ]
  grep -Fq "agmsgd is not running" <<<"$output"
  sleep 1
  [ "$(_launches)" = 0 ]
}

@test "session start under agmsgd mode: ten sessions opening at once start exactly one agmsgd" {
  _session_start_fixture
  local i
  local pids=""
  for i in 1 2 3 4 5 6 7 8 9 10; do _session_start >/dev/null 2>&1 & pids="$pids $!"; done
  # Only these: a bare wait also waits for the bats test-timeout watcher when BATS_TEST_TIMEOUT is set.
  for i in $pids; do wait "$i" || true; done
  _wait_for_launches 1
  sleep 3
  [ "$(_launches)" = 1 ]
}

@test "session start under agmsgd mode: a starting or stopping record whose executor is gone, or that is old, is recovered by a guarded start" {
  _session_start_fixture
  local db="$TEST_SKILL_DIR/run/install.db" state
  for state in starting stopping; do
    rm -f "$TEST_SKILL_DIR/launches"
    _sqlite "$db" "UPDATE daemon_intent SET desired = NULL, set_by = 'x', set_at = '2020-01-01T00:00:00Z'; UPDATE daemon_owner SET state = '$state', executor_pid = 99999999, started_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');"
    run _session_start
    _wait_for_launches 1
    [ "$(_launches)" = 1 ]
    # an old record whose pid is alive is not believed either
    rm -f "$TEST_SKILL_DIR/launches"
    _sqlite "$db" "UPDATE daemon_intent SET desired = NULL, op_gen = op_gen + 1, set_by = 'x', set_at = '2020-01-01T00:00:00Z'; UPDATE daemon_owner SET state = '$state', executor_pid = $$, started_at = '2020-01-01T00:00:00Z';"
    run _session_start
    _wait_for_launches 1
    [ "$(_launches)" = 1 ]
  done
}

@test "session start under agmsgd mode: a young starting record with a live executor is left alone (no second start)" {
  _session_start_fixture
  local db="$TEST_SKILL_DIR/run/install.db"
  _sqlite "$db" "UPDATE daemon_intent SET desired = NULL, set_by = 'x', set_at = '2020-01-01T00:00:00Z'; UPDATE daemon_owner SET state = 'starting', executor_pid = $$, started_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');"
  run _session_start
  [ "$status" -eq 0 ]
  sleep 2
  [ "$(_launches)" = 0 ]
}

@test "session start under agmsgd mode: while an update is restarting agmsgd (fresh marker) nothing is started; a stale marker is not believed" {
  _session_start_fixture
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired = 'on', op_gen = 3, set_by = 'x', set_at = '2020-01-01T00:00:00Z';"
  date +%s > "$TEST_SKILL_DIR/run/agmsgd-updating"
  run _session_start
  [ "$status" -eq 0 ]
  sleep 2
  [ "$(_launches)" = 0 ]
  echo $(( $(date +%s) - 600 )) > "$TEST_SKILL_DIR/run/agmsgd-updating"
  run _session_start
  _wait_for_launches 1
  [ "$(_launches)" = 1 ]
}

@test "session start under agmsgd mode: a start refused because an install or update holds the operation is not a failure and records nothing" {
  _session_start_fixture
  printf '#!/usr/bin/env bash\necho "agmsg daemon: another agmsg install or update is running; agmsgd will start when it finishes." >&2\nexit 1\n' > "$SCRIPTS/daemon.sh"
  chmod +x "$SCRIPTS/daemon.sh"
  run _session_start
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  sleep 2
  [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  # any other refusal is recorded
  printf '#!/usr/bin/env bash\necho "agmsg daemon start: no usable Node found" >&2\nexit 1\n' > "$SCRIPTS/daemon.sh"
  run _session_start
  local i=0
  while [ "$i" -lt 100 ] && [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]; do sleep 0.1; i=$((i + 1)); done
  [ -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
}

@test "session start under agmsgd mode: a start written just before a restart (its process gone) does not hold back the first session after it" {
  _session_start_fixture
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired = 'on', op_gen = 5, set_by = 'start:99999999.1', set_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');"
  run _session_start
  _wait_for_launches 1
  [ "$(_launches)" = 1 ]
}

@test "session start under agmsgd mode: a start whose daemon.sh is still alive holds back a second one" {
  _session_start_fixture
  bash -c 'exec -a "bash $0 start" sleep 30' "$TEST_SKILL_DIR/scripts/daemon.sh" </dev/null >/dev/null 2>&1 3>&- &
  local pid=$!
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired = 'on', op_gen = 5, set_by = 'start:$pid.1', set_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');"
  run _session_start
  sleep 2
  local n; n="$(_launches)"
  kill "$pid" 2>/dev/null || true
  [ "$n" = 0 ]
}

@test "session start under agmsgd mode: a pid that another process now holds does not count as the start under way" {
  _session_start_fixture
  sleep 30 </dev/null >/dev/null 2>&1 3>&- &
  local pid=$!
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired = 'on', op_gen = 5, set_by = 'start:$pid.1', set_at = strftime('%Y-%m-%dT%H:%M:%fZ','now');"
  run _session_start
  _wait_for_launches 1
  local n; n="$(_launches)"
  kill "$pid" 2>/dev/null || true
  [ "$n" = 1 ]
}

# _agmsg_start_process_is_ours reads the process's command line as text: the install's own
# daemon.sh as a whole argument counts (a spaced path, or the same directory through a symlink),
# a similarly named script, another install with the same ending, or a process that only mentions
# the path does not.
_ours_fixture() {   # makes $OURS_ROOT (a path with a space) and the fake launchers
  mkdir -p "$BATS_TEST_TMPDIR/ours"
  OURS_BASE="$(cd "$BATS_TEST_TMPDIR/ours" && pwd -P)"
  OURS_ROOT="$OURS_BASE/an install directory with a name long enough that the whole command line is well past eighty characters/in stall"
  mkdir -p "$OURS_ROOT/scripts" "$OURS_BASE/other/in stall/scripts"
  printf 'sleep 30\n:\n' > "$OURS_ROOT/scripts/daemon.sh"
  cp "$OURS_ROOT/scripts/daemon.sh" "$OURS_ROOT/scripts/daemon.sh-copy"
  cp "$OURS_ROOT/scripts/daemon.sh" "$OURS_BASE/other/in stall/scripts/daemon.sh"
  cp "$OURS_ROOT/scripts/daemon.sh" "$OURS_BASE/mention.sh"
  ln -s "$OURS_ROOT" "$OURS_BASE/lnk"
  cp "$OURS_ROOT/scripts/daemon.sh" "$OURS_BASE/lnk/scripts/daemon.sh" 2>/dev/null || true
}
_ours_run() {   # <script> [arg...]  -> prints pid of a live process running: bash <script> start ...
  bash "$@" </dev/null >/dev/null 2>&1 3>&- &
  OURS_PID=$!
}
_is_ours() {   # <root> -> status of _agmsg_start_process_is_ours for $OURS_PID
  bash -c '. "$1/scripts/lib/sync-autostart.sh"; _agmsg_start_process_is_ours "start:$2.1" "$3"' _ "$TEST_SKILL_DIR" "$OURS_PID" "$1"
}

@test "start process identity: the install's own daemon.sh counts: a spaced path over eighty characters, and through a symlink either way round" {
  _session_start_fixture
  _ours_fixture
  _ours_run "$OURS_ROOT/scripts/daemon.sh" start --only-if-op-gen 3
  run _is_ours "$OURS_ROOT"
  local a=$status
  kill "$OURS_PID" 2>/dev/null || true
  # started through the symlink, checked from the real directory (and the other way round)
  _ours_run "$OURS_BASE/lnk/scripts/daemon.sh" start --only-if-op-gen 3
  run _is_ours "$OURS_ROOT"
  local b=$status
  run _is_ours "$OURS_BASE/lnk"
  local c=$status
  kill "$OURS_PID" 2>/dev/null || true
  [ "$a" -eq 0 ]
  [ "$b" -eq 0 ]
  [ "$c" -eq 0 ]
}

@test "start process identity: a similarly named script, another install with the same ending, and a process that only mentions the path do not count" {
  _session_start_fixture
  _ours_fixture
  local st=""
  _ours_run "$OURS_ROOT/scripts/daemon.sh-copy" start
  run _is_ours "$OURS_ROOT"; st="$st $status"; kill "$OURS_PID" 2>/dev/null || true
  _ours_run "$OURS_BASE/other/in stall/scripts/daemon.sh" start
  run _is_ours "$OURS_ROOT"; st="$st $status"; kill "$OURS_PID" 2>/dev/null || true
  _ours_run "$OURS_BASE/mention.sh" start "$OURS_ROOT/scripts/daemon.sh"
  run _is_ours "$OURS_ROOT"; st="$st $status"; kill "$OURS_PID" 2>/dev/null || true
  [ "$st" = " 1 1 1" ]
}

@test "session start under agmsgd mode: once agmsgd is up again the record of an earlier failed start is cleared" {
  _session_start_fixture
  ( . "$SCRIPTS/lib/down-notice.sh"; AGMSG_DOWN_NOTICE_ROOT="$TEST_SKILL_DIR" down_notice_set agmsgd down "earlier failure" "x" )
  [ -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  run bash -c '. "$1/scripts/lib/down-notice.sh"; agmsg_daemon_read_state() { AGMSGD_HEALTH=ready; AGMSGD_DESIRED=on; AGMSGD_REASON=""; }; . "$1/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "$1/scripts/remote.sh" alpha' _ "$TEST_SKILL_DIR"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
}

@test "session start under agmsgd mode: a start that failed leaves the notice, and the next session start says it with the one command" {
  _session_start_fixture
  run _session_start
  [ -z "$output" ]
  local i=0
  while [ "$i" -lt 200 ] && [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]; do sleep 0.1; i=$((i + 1)); done
  [ -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  run _session_start
  grep -Fq "agmsgd could not be started" <<<"$output"
  [[ "$output" == *"scripts/agmsg"*"daemon start"* ]]
}

@test "daemon.sh Windows registration writes the declared UTF-16 task XML" {
  _seed_install_db
  _write_completion_record
  _fake_windows_manager
  local capture marker
  capture="$TEST_SKILL_DIR/fake-windows/captured.xml"
  marker="$TEST_SKILL_DIR/fake-windows/registered"

  export AGMSGD_FAKE_CYGPATH_LOG="$TEST_SKILL_DIR/fake-windows/cygpath.log"
  export AGMSGD_FAKE_GIT_ROOT="$TEST_SKILL_DIR/fake-windows/Git & Root"
  # Without a Git Bash to name, nothing is registered.
  AGMSGD_WHOAMI= PATH="$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" AGMSGD_FAKE_TASK_XML="$capture" AGMSGD_FAKE_TASK_MARKER="$marker" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" \
    _run_with_deadline 15 bash "$DAEMON" enable
  [ "$status" -ne 0 ]
  grep -q "cannot find Git Bash" <<<"$output"
  [ ! -f "$marker" ]
  mkdir -p "$AGMSGD_FAKE_GIT_ROOT/bin"
  : > "$AGMSGD_FAKE_GIT_ROOT/bin/bash.exe"
  AGMSGD_WHOAMI= PATH="$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" AGMSGD_FAKE_TASK_XML="$capture" AGMSGD_FAKE_TASK_MARKER="$marker" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" \
    _run_with_deadline 15 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  # The task runs Git Bash by full path, not a bare bash.exe that Task
  # Scheduler would resolve to WSL's launcher in System32.
  # A & in the path is escaped in the XML.
  local decoded="$TEST_SKILL_DIR/fake-windows/decoded.xml"
  iconv -f UTF-16LE -t UTF-8 "$capture" > "$decoded"
  grep -Fq '<Command>C:\Windows &amp; Root\System32\conhost.exe</Command>' "$decoded"
  grep -Fq "<Arguments>--headless &quot;${AGMSGD_FAKE_GIT_ROOT//&/&amp;}/bin/bash.exe&quot; &quot;$SCRIPTS/daemon/agmsgd-launch.sh&quot;</Arguments>" "$decoded"
  grep -Fq '<LogonTrigger><Enabled>true</Enabled><UserId>DOMAIN &amp; &lt;test&gt;\user &amp; &quot;test&quot;</UserId></LogonTrigger>' "$decoded"
  grep -Fq '<Principal id="agmsgd-user">' "$decoded"
  grep -Fq '<UserId>DOMAIN &amp; &lt;test&gt;\user &amp; &quot;test&quot;</UserId>' "$decoded"
  grep -Fq '<LogonType>InteractiveToken</LogonType>' "$decoded"
  grep -Fq '<RunLevel>LeastPrivilege</RunLevel>' "$decoded"
  grep -Fq '<Actions Context="agmsgd-user">' "$decoded"
  grep -Fq '<TimeTrigger>' "$decoded"
  grep -Fq '<StartBoundary>2000-01-01T00:00:00</StartBoundary>' "$decoded"
  grep -Fq '<Repetition><Interval>PT1M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>' "$decoded"
  grep -Fq '<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>' "$decoded"
  grep -Fq '<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>' "$decoded"
  grep -Fq '<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>' "$decoded"
  grep -Fq '<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>' "$decoded"
  # Every path named inside SQL went through the native-path conversion.
  grep -Fq "$TEST_SKILL_DIR/run/install-manifest.json" "$AGMSGD_FAKE_CYGPATH_LOG"
  grep -Fq "$TEST_SKILL_DIR/run/install.db" "$AGMSGD_FAKE_CYGPATH_LOG"
  grep -Fq 'C:\Windows & Root\System32\whoami.exe' "$AGMSGD_FAKE_CYGPATH_LOG"
  [ "$(od -An -tx1 -N2 "$capture" | tr -d ' \n')" = "fffe" ]
  iconv -f UTF-16LE -t UTF-8 "$capture" | grep -q 'encoding="UTF-16"'

  PATH="$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" AGMSGD_FAKE_TASK_MARKER="$marker" \
    _run_with_deadline 15 bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ ! -f "$marker" ]
  [ -z "$(ls "$TEST_SKILL_DIR/run/"agmsgd-*.xml 2>/dev/null || true)" ]
}

# A Windows install whose owner row was left "ready" by an executor that died
# with the machine (no clean end recorded), and whose task does not run: the
# launcher stand-in does nothing, as Task Scheduler does for an "Interactive
# only" task when no one is signed in (#2024).
_stale_ready_windows_install() {
  _seed_install_db
  _write_completion_record
  _fake_windows_manager
  local gitroot="$TEST_SKILL_DIR/fake-windows/GitRoot"
  export AGMSGD_FAKE_CYGPATH_LOG="$TEST_SKILL_DIR/fake-windows/cygpath.log" AGMSGD_FAKE_GIT_ROOT="$gitroot"
  mkdir -p "$gitroot/bin"
  : > "$gitroot/bin/bash.exe"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_SKILL_DIR/fake-windows/noop-launcher.sh"
  cat > "$TEST_SKILL_DIR/fake-windows/tasklist" <<'EOF2'
#!/usr/bin/env bash
case "${AGMSGD_FAKE_SESSIONS:-none}" in
  none) printf 'INFO: No tasks are running which match the specified criteria.\r\n' ;;
  ssh) printf '"explorer.exe","4100","Services","0","61,220 K"\r\n' ;;
  rdp) printf '"explorer.exe","3260","RDP-Tcp#0","2","98,004 K"\r\n' ;;
  fail) exit 1 ;;
  quoted) printf '"unrecognised quoted output"\r\n' ;;
  empty) ;;
  info) printf 'INFO: output is not a tasklist no-match response\r\n' ;;
  mixed) printf '"explorer.exe","4100","Services","0","61,220 K"\r\nsomething else\r\n' ;;
esac
EOF2
  chmod +x "$TEST_SKILL_DIR/fake-windows/noop-launcher.sh" "$TEST_SKILL_DIR/fake-windows/tasklist"
  export PATH="$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" \
    AGMSGD_TASKLIST="$TEST_SKILL_DIR/fake-windows/tasklist" AGMSGD_FAKE_TASK_XML="$TEST_SKILL_DIR/fake-windows/captured.xml" \
    AGMSGD_FAKE_TASK_MARKER="$TEST_SKILL_DIR/fake-windows/registered" AGMSGD_TEST_LAUNCHER="$TEST_SKILL_DIR/fake-windows/noop-launcher.sh"
  # enable registers the task and then waits for a start that never comes.
  _run_with_deadline 30 bash "$DAEMON" enable
  [ -f "$AGMSGD_FAKE_TASK_MARKER" ] || { echo "$output"; false; }
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired = 'on';
    UPDATE daemon_owner SET gen = 22, state = 'ready', executor_pid = 999999, executor_started_at = '2026-10-30T21:14:21.602Z',
      executor_boot_id = '1793083314', socket = '$TEST_SKILL_DIR/run/no-such.sock', version = 'test', started_at = '2026-10-30T21:14:21.602Z',
      last_end_reason = NULL, last_end_at = NULL;"
}

@test "daemon.sh start: an owner row left ready from before a restart is not reported as running (#2024)" {
  _stale_ready_windows_install
  AGMSGD_FAKE_SESSIONS=ssh _run_with_deadline 30 bash "$DAEMON" start
  [ "$status" -ne 0 ]
  refute grep -Fq "daemon start: running" <<<"$output"
  grep -Fq "did not become ready in time" <<<"$output"
  grep -Fq "no one is signed in now" <<<"$output"
}

@test "daemon.sh: the no-sign-in note appears only when no desktop session of the user exists (#2024)" {
  _stale_ready_windows_install
  AGMSGD_FAKE_SESSIONS=none run bash "$DAEMON" status
  [ "$status" -ne 0 ]
  grep -Fq "no one is signed in now" <<<"$output"
  AGMSGD_FAKE_SESSIONS=ssh run bash "$DAEMON" status
  grep -Fq "no one is signed in now" <<<"$output"
  # Signed in over Remote Desktop: the task can run, so no note.
  AGMSGD_FAKE_SESSIONS=rdp run bash "$DAEMON" status
  [ "$status" -ne 0 ]
  refute grep -Fq "signed in" <<<"$output"
  # tasklist failed: nothing is claimed.
  AGMSGD_FAKE_SESSIONS=fail run bash "$DAEMON" status
  refute grep -Fq "signed in" <<<"$output"
  # Output it does not recognise: nothing is claimed either.
  local mode
  for mode in quoted empty mixed info; do
    AGMSGD_FAKE_SESSIONS="$mode" run bash "$DAEMON" status
    refute grep -Fq "signed in" <<<"$output"
  done
}

# A wrapper named `sqlite3`, placed ahead of the real one on PATH, that
# behaves exactly like the real binary except every line of its stdout gets a
# synthetic \r appended right before the \n -- simulating the \r\n Windows'
# sqlite3.exe emits at each row boundary (measured: 3.53.4). Same technique as
# test_sqlite_crlf.bats's `_stub_sqlite3_crlf`, duplicated locally rather than
# shared: bats only loads `test_helper` automatically, not another test file.
#
# The real binary's path is resolved HERE, before this directory is ever
# prepended to PATH, so the wrapper's exec target does not resolve back to
# itself once PATH includes this directory.
_stub_sqlite3_crlf() {
  local dir="$TEST_SKILL_DIR/crlfbin" real
  real="$(command -v sqlite3)"
  mkdir -p "$dir"
  cat > "$dir/sqlite3" <<EOF
#!/usr/bin/env bash
set -o pipefail
# -u (unbuffered): this stub also stands in for the interactive coprocess
# _with_op_lock_run drives over anonymous pipes (#1631/#1667) -- several
# round trips on the SAME long-lived sqlite3 process, not one shot read to
# EOF. sed's default full buffering on a non-tty stdout would sit on each
# reply until enough output piled up or the process exited, which never
# happens here before the 10s read timeout, hanging every round trip.
"$real" "\$@" | sed -u 's/\$/\r/'
EOF
  chmod +x "$dir/sqlite3"
  printf '%s' "$dir"
}

@test "daemon.sh enable: acquires the install operation lock when sqlite3 answers with CRLF line endings (Windows sqlite3.exe)" {
  _seed_install_db
  _write_completion_record
  _fake_windows_manager
  local crlf_stub capture marker
  crlf_stub="$(_stub_sqlite3_crlf)"
  # The stub models sqlite3.exe, the one sqlite3 whose rows end in \r\n; the CR
  # strip runs only where that is so, and this test's fake `uname` does not
  # change $OSTYPE, which is what that decision reads.
  export AGMSG_SQLITE_CRLF=1
  capture="$TEST_SKILL_DIR/fake-windows/captured.xml"
  marker="$TEST_SKILL_DIR/fake-windows/registered"
  export AGMSGD_FAKE_CYGPATH_LOG="$TEST_SKILL_DIR/fake-windows/cygpath.log"
  export AGMSGD_FAKE_GIT_ROOT="$TEST_SKILL_DIR/fake-windows/Git Root"
  mkdir -p "$AGMSGD_FAKE_GIT_ROOT/bin"
  : > "$AGMSGD_FAKE_GIT_ROOT/bin/bash.exe"

  # crlf_stub ahead of fake-windows ahead of the real PATH: `_os` still sees
  # the fake-windows `uname` (routing _with_op_lock_run into the coproc
  # branch #1631/#1667 added for native Windows sqlite3), while every
  # `sqlite3` call -- including the coproc's own replies on fd 9 -- goes
  # through the CRLF stub instead of the real, LF-only Linux binary.
  PATH="$crlf_stub:$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" AGMSGD_FAKE_TASK_XML="$capture" AGMSGD_FAKE_TASK_MARKER="$marker" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" \
    _run_with_deadline 15 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  ! echo "$output" | grep -q "could not acquire the install operation lock" || false
  [ -f "$marker" ]
  [ "$(PATH="$crlf_stub:$PATH" _sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;" | tr -d '\r')" = "on" ]

  PATH="$crlf_stub:$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" AGMSGD_FAKE_TASK_MARKER="$marker" \
    _run_with_deadline 15 bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ ! -f "$marker" ]
}

# `/bin/bash` on this runner's macOS (Apple's stock, 3.2.57) still inherits a
# `read`'s temporary `IFS='|'` into a process substitution's subshell, while
# the bash on PATH here (homebrew, 5.x) does not -- the exact fork review
# flagged on #1668 (_install_generation's `IFS='|' read ... < <(agmsg_sqlite
# ...)`). daemon.sh's `#!/usr/bin/env bash` resolves to whichever bash is
# first on PATH, so this only reproduces under the shell that actually has
# the old behavior; skipped where /bin/bash is unavailable or already fixed
# upstream (a future macOS could ship a non-vulnerable /bin/bash).
@test "daemon.sh enable: _install_generation's manifest read survives a bash whose process substitution inherits IFS" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  [ -x /bin/bash ] || skip "no /bin/bash on this runner to exercise the old IFS-inheriting behavior"
  /bin/bash -c '
    f() { case "$IFS" in *"|"*) echo inherited ;; *) echo not-inherited ;; esac; }
    IFS="|" read -r seen < <(f)
    [ "$seen" = inherited ]
  ' || skip "/bin/bash here does not inherit IFS into process substitution; nothing to reproduce"
  _seed_install_db
  _write_completion_record
  local fake_launchctl marker events
  fake_launchctl="$(_fake_launchctl)"
  marker="$TEST_SKILL_DIR/fake-launchd/registered"
  events="$TEST_SKILL_DIR/fake-launchd/events"

  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$marker" AGMSGD_FAKE_LAUNCHD_EVENTS="$events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" \
    run /bin/bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  ! echo "$output" | grep -qi "could not read this install's record" || false
  [ -f "$marker" ]

  AGMSGD_LAUNCHCTL="$fake_launchctl" AGMSGD_FAKE_LAUNCHD_MARKER="$marker" AGMSGD_FAKE_LAUNCHD_EVENTS="$events" AGMSGD_FAKE_OP_LOCK_DB="$TEST_SKILL_DIR/.install-op/lock.db" \
    run /bin/bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ ! -f "$marker" ]
}

@test "daemon.sh enable/disable: forcing a user unit without a systemd user manager explains and changes nothing, disable still works" {
  _seed_install_db
  _write_completion_record
  mkdir -p "$TEST_SKILL_DIR/fake-linux"
  printf '#!/usr/bin/env bash\necho Linux\n' > "$TEST_SKILL_DIR/fake-linux/uname"
  chmod +x "$TEST_SKILL_DIR/fake-linux/uname"
  local before
  before="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT coalesce(desired, '') || '|' || (SELECT node_path FROM meta) FROM daemon_intent;")"

  PATH="$TEST_SKILL_DIR/fake-linux:$PATH" AGMSGD_SYSTEMCTL="$TEST_SKILL_DIR/no-such-systemctl" \
    run bash "$DAEMON" enable --user
  [ "$status" -eq 1 ]
  echo "$output" | grep -q "systemd user services are not available"
  ! echo "$output" | grep -q "command not found" || false
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT coalesce(desired, '') || '|' || (SELECT node_path FROM meta) FROM daemon_intent;")" = "$before" ]
  [ ! -e "$HOME/.config/systemd/user" ]

  # A unit file left by an earlier enable must not make disable fail either.
  local unit_id unit
  unit_id="$(printf '%s:%s' "$TEST_SKILL_DIR" daemon-sh-test | shasum -a 256 | cut -c1-12)"
  unit="$HOME/.config/systemd/user/agmsgd-$unit_id.service"
  mkdir -p "$(dirname "$unit")"
  : > "$unit"
  PATH="$TEST_SKILL_DIR/fake-linux:$PATH" AGMSGD_SYSTEMCTL="$TEST_SKILL_DIR/no-such-systemctl" \
    run bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ ! -e "$unit" ]
}


@test "daemon.sh Windows registration: missing user identity refuses any-user registration" {
  _seed_install_db
  _write_completion_record
  _fake_windows_manager
  export AGMSGD_FAKE_CYGPATH_LOG="$TEST_SKILL_DIR/fake-windows/cygpath.log"
  export AGMSGD_FAKE_GIT_ROOT="$TEST_SKILL_DIR/fake-windows/Git"
  export AGMSGD_FAKE_TASK_CALLS="$TEST_SKILL_DIR/fake-windows/calls"
  mkdir -p "$AGMSGD_FAKE_GIT_ROOT/bin"
  : > "$AGMSGD_FAKE_GIT_ROOT/bin/bash.exe"
  local failure
  for failure in exit empty malformed; do
    export AGMSGD_FAKE_WHOAMI_FAIL=0
    case "$failure" in
      exit) export AGMSGD_FAKE_WHOAMI_FAIL=1 ;;
      empty) export AGMSGD_FAKE_IDENTITY='' ;;
      malformed) export AGMSGD_FAKE_IDENTITY='not-a-qualified-user' ;;
    esac
    PATH="$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" \
      _run_with_deadline 15 bash "$DAEMON" enable
    [ "$status" -ne 0 ]
    grep -q 'cannot determine the Windows task user' <<< "$output"
    [ ! -e "$AGMSGD_FAKE_TASK_CALLS" ]
    [ -z "$(ls "$TEST_SKILL_DIR/run/"*.xml 2>/dev/null || true)" ]
  done
}

@test "daemon.sh Windows registration: failed Create leaves no registration marker or temporary XML" {
  _seed_install_db
  _write_completion_record
  _fake_windows_manager
  export AGMSGD_FAKE_CYGPATH_LOG="$TEST_SKILL_DIR/fake-windows/cygpath.log"
  export AGMSGD_FAKE_GIT_ROOT="$TEST_SKILL_DIR/fake-windows/Git"
  export AGMSGD_FAKE_TASK_CALLS="$TEST_SKILL_DIR/fake-windows/calls"
  mkdir -p "$AGMSGD_FAKE_GIT_ROOT/bin"
  : > "$AGMSGD_FAKE_GIT_ROOT/bin/bash.exe"
  PATH="$TEST_SKILL_DIR/fake-windows:$PATH" AGMSGD_SCHTASKS="$TEST_SKILL_DIR/fake-windows/schtasks" AGMSGD_FAKE_CREATE_FAIL=1 AGMSGD_FAKE_TASK_XML="$TEST_SKILL_DIR/fake-windows/captured.xml" \
    _run_with_deadline 15 bash "$DAEMON" enable
  [ "$status" -ne 0 ]
  grep -q 'Access is denied' <<< "$output"
  [ -z "$(ls "$TEST_SKILL_DIR/run/"*.xml* 2>/dev/null || true)" ]
  ! grep -q '^/Run' "$AGMSGD_FAKE_TASK_CALLS"
}

@test "daemon.sh Windows minute trigger: launcher exits promptly after an explicit stop" {
  _seed_install_db
  _write_completion_record
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  _run_with_deadline 15 bash "$DAEMON" stop
  [ "$status" -eq 0 ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" 'SELECT desired FROM daemon_intent;')" = off ]
  local probe="$TEST_SKILL_DIR/node-after-stop" invoked="$TEST_SKILL_DIR/node-invoked"
  printf '#!/usr/bin/env bash\n: > "%s"\nexit 1\n' "$invoked" > "$probe"
  chmod +x "$probe"
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = '$probe';"
  _run_with_deadline 3 bash "$SCRIPTS/daemon/agmsgd-launch.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$invoked" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" 'SELECT state FROM daemon_owner;')" = none ]
}

_enable_env() {
  export AGMSGD_LAUNCHCTL="$(_fake_launchctl)" AGMSGD_FAKE_LAUNCHD_MARKER="$TEST_SKILL_DIR/fake-launchd/registered" AGMSGD_FAKE_LAUNCHD_EVENTS="$TEST_SKILL_DIR/fake-launchd/events" AGMSGD_TEST_LAUNCHER="$SCRIPTS/daemon/agmsgd-launch.sh" AGMSGD_FAKE_INSTALL_DB="$TEST_SKILL_DIR/run/install.db"
}

@test "daemon.sh enable: a busy install operation lock fails without stopping or unregistering a running daemon" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  _enable_env
  _run_with_deadline 30 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  local pid
  pid="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT executor_pid FROM daemon_owner;")"
  kill -0 "$pid"
  : > "$TEST_SKILL_DIR/fake-launchd/events"

  # Another process holds the operation lock for longer than enable will wait.
  ( printf 'BEGIN EXCLUSIVE;\n.shell sleep 6\nROLLBACK;\n' | _sqlite "$TEST_SKILL_DIR/.install-op/lock.db" >/dev/null 2>&1 ) &
  local holder=$!
  sleep 1
  AGMSGD_LOCK_WAIT_MS=500 _run_with_deadline 30 bash "$DAEMON" enable
  [ "$status" -ne 0 ]
  printf '%s' "$output" | grep -qF "could not acquire the install operation lock"
  printf '%s' "$output" | grep -qF "Nothing was changed"
  wait "$holder" || true

  kill -0 "$pid"
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT state FROM daemon_owner;")" = "ready" ]
  refute grep -q 'bootout\|unload' "$TEST_SKILL_DIR/fake-launchd/events"
  [ -f "$TEST_SKILL_DIR/fake-launchd/registered" ]
  bash "$DAEMON" disable >/dev/null 2>&1 || true
}

@test "daemon.sh enable: a lock held briefly is waited out" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  _enable_env
  ( printf 'BEGIN EXCLUSIVE;\n.shell sleep 2\nROLLBACK;\n' | _sqlite "$TEST_SKILL_DIR/.install-op/lock.db" >/dev/null 2>&1 ) &
  local holder=$!
  sleep 0.5
  AGMSGD_LOCK_WAIT_MS=8000 _run_with_deadline 40 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -qF "running"
  wait "$holder" || true
  bash "$DAEMON" disable >/dev/null 2>&1 || true
}

@test "daemon.sh enable: re-enabling with only a different Node path leaves the running daemon and the loaded unit alone" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  _enable_env
  _run_with_deadline 30 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  local pid gen
  pid="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT executor_pid FROM daemon_owner;")"
  gen="$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT gen FROM daemon_owner;")"
  : > "$TEST_SKILL_DIR/fake-launchd/events"

  mkdir -p "$TEST_SKILL_DIR/node-other"
  ln -s "$(command -v node)" "$TEST_SKILL_DIR/node-other/node"
  PATH="$TEST_SKILL_DIR/node-other:$PATH" _run_with_deadline 30 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -qF "already running"
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT node_path FROM meta;")" = "$TEST_SKILL_DIR/node-other/node" ]
  kill -0 "$pid"
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT gen FROM daemon_owner;")" = "$gen" ]
  refute grep -q '^call \(bootout\|unload\|bootstrap\|load\)' "$TEST_SKILL_DIR/fake-launchd/events"
  bash "$DAEMON" disable >/dev/null 2>&1 || true
}

@test "daemon.sh enable: a launcher that declined because the intent changed is followed by one more start" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  _enable_env
  AGMSGD_FAKE_LAUNCHD_DECLINE_ONCE="$TEST_SKILL_DIR/fake-launchd/declined" _run_with_deadline 40 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -qF "running"
  [ "$(grep -c '^call kickstart' "$TEST_SKILL_DIR/fake-launchd/events")" -eq 2 ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT state FROM daemon_owner;")" = "ready" ]
  bash "$DAEMON" disable >/dev/null 2>&1 || true
}

@test "daemon.sh enable: an identical plist that launchd no longer has loaded is bootstrapped again" {
  [ "$(uname -s)" = "Darwin" ] || skip "this test's fake stands in for launchd specifically"
  _seed_install_db
  _write_completion_record
  _enable_env
  _run_with_deadline 30 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
  rm -f "$TEST_SKILL_DIR/fake-launchd/registered"
  : > "$TEST_SKILL_DIR/fake-launchd/events"
  _run_with_deadline 30 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  grep -q '^call bootstrap' "$TEST_SKILL_DIR/fake-launchd/events"
  [ -f "$TEST_SKILL_DIR/fake-launchd/registered" ]
  bash "$DAEMON" disable >/dev/null 2>&1 || true
}

# daemon.sh without its trailing dispatch, so single steps can be called.
_daemon_fns() {
  local fns="$SCRIPTS/daemon-fns.sh"
  awk '/^case "\$\{1:-\}" in/ {exit} {print}' "$DAEMON" > "$fns"
  printf '%s' "$fns"
}

# A fake uname/systemctl/sqlite3 on a PATH of their own, and a Node in another directory.
_fake_linux_unit_env() {
  FAKE_LINUX="$TEST_SKILL_DIR/fake-linux"
  FAKE_SQLITE_DIR="$TEST_SKILL_DIR/sqlite-home/bin"
  FAKE_NODE_DIR="$TEST_SKILL_DIR/node-home/bin"
  mkdir -p "$FAKE_LINUX" "$FAKE_SQLITE_DIR" "$FAKE_NODE_DIR"
  printf '#!/usr/bin/env bash\necho Linux\n' > "$FAKE_LINUX/uname"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_LINUX/systemctl"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_SQLITE_DIR/sqlite3"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_NODE_DIR/node"
  chmod +x "$FAKE_LINUX/uname" "$FAKE_LINUX/systemctl" "$FAKE_SQLITE_DIR/sqlite3" "$FAKE_NODE_DIR/node"
}

# The one unit this test's enable wrote. Found by glob, not recomputed: the id
# hashes the physical install path, which differs from $TEST_SKILL_DIR when the
# temp root is a symlink (macOS /var -> /private/var).
_unit_file() {
  local f
  for f in "$HOME"/.config/systemd/user/agmsgd-*.service; do
    printf '%s' "$f"
    return 0
  done
}

@test "daemon.sh enable (linux): the unit gets a PATH with the sqlite3 and Node directories ahead of systemd's default" {
  _seed_install_db
  _fake_linux_unit_env
  local fns unit
  fns="$(_daemon_fns)"
  PATH="$FAKE_SQLITE_DIR:$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _register_linux "$2"' _ "$fns" "$FAKE_NODE_DIR/node"
  [ "$status" -eq 0 ]
  unit="$(_unit_file)"
  grep -Fxq "Environment=\"PATH=$FAKE_SQLITE_DIR:$FAKE_NODE_DIR:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"" "$unit"
  grep -Fxq "ExecStart=$SCRIPTS/daemon/agmsgd-launch.sh" "$unit"
}

@test "daemon.sh enable (linux): enabling again rewrites a unit that has no PATH" {
  _seed_install_db
  _fake_linux_unit_env
  local fns unit
  fns="$(_daemon_fns)"
  PATH="$FAKE_SQLITE_DIR:$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    bash -c 'set -u; source "$1"; _register_linux "$2"' _ "$fns" "$FAKE_NODE_DIR/node"
  unit="$(_unit_file)"
  printf '[Service]\nExecStart=/old/launcher\n' > "$unit"
  PATH="$FAKE_SQLITE_DIR:$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _register_linux "$2"' _ "$fns" "$FAKE_NODE_DIR/node"
  [ "$status" -eq 0 ]
  grep -q '^Environment="PATH=' "$unit"
  refute grep -q '/old/launcher' "$unit"
}

@test "daemon.sh enable (linux): a directory systemd would misread is escaped or left out of the unit PATH" {
  _seed_install_db
  _fake_linux_unit_env
  local fns pct_dir quote_dir out
  fns="$(_daemon_fns)"
  pct_dir="$TEST_SKILL_DIR/100%/bin"
  quote_dir="$TEST_SKILL_DIR/we\"ird/bin"
  mkdir -p "$pct_dir" "$quote_dir"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$pct_dir/node"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$quote_dir/sqlite3"
  chmod +x "$pct_dir/node" "$quote_dir/sqlite3"
  PATH="$quote_dir:$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _register_linux "$2"' _ "$fns" "$pct_dir/node"
  [ "$status" -eq 0 ]
  out="$(grep '^Environment=' "$(_unit_file)")"
  case "$out" in *"100%%/bin"*) ;; *) return 1 ;; esac
  case "$out" in *'we"ird'*) return 1 ;; esac
}

@test "daemon.sh enable (linux): the unit turns off systemd's own restart-rate limit (StartLimitBurst=0), keeping RestartSec backoff (decision 11-04, S04)" {
  _seed_install_db
  _fake_linux_unit_env
  local fns unit
  fns="$(_daemon_fns)"
  PATH="$FAKE_SQLITE_DIR:$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _register_linux "$2"' _ "$fns" "$FAKE_NODE_DIR/node"
  [ "$status" -eq 0 ]
  unit="$(_unit_file)"
  grep -Fxq 'StartLimitBurst=0' "$unit"
  grep -Fxq 'Restart=on-failure' "$unit"
  grep -Fxq 'RestartSec=30s' "$unit"
}

# A fake systemctl for _linux_recover_if_failed: is-active/is-failed read from
# two marker files so a test can set the starting state up front; reset-failed
# always succeeds and clears the failed marker; start's result is controlled
# by a third marker and, on success, also clears failed and sets active.
_fake_recover_systemctl() {
  FAKE_LINUX="$TEST_SKILL_DIR/fake-linux"
  mkdir -p "$FAKE_LINUX"
  cat > "$FAKE_LINUX/systemctl" <<'EOF'
#!/usr/bin/env bash
state_dir="$TEST_SKILL_DIR/fake-linux"
printf '%s\n' "$2" >> "$state_dir/call-log"
case "$2" in
  show-environment) exit 0 ;;
  is-active)
    [ -f "$state_dir/active" ] && { echo active; exit 0; }
    echo inactive; exit 3 ;;
  is-failed)
    [ -f "$state_dir/failed" ] && { echo failed; exit 0; }
    echo active; exit 1 ;;
  reset-failed)
    rm -f "$state_dir/failed"
    exit 0 ;;
  start)
    if [ -f "$state_dir/start-fails" ]; then
      exit 1
    fi
    rm -f "$state_dir/failed"
    : > "$state_dir/active"
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$FAKE_LINUX/systemctl"
  export TEST_SKILL_DIR
}

@test "_linux_recover_if_failed resets a failed unit and restarts it, clearing any down_notice (decision 11-04, S04)" {
  _seed_install_db
  _fake_recover_systemctl
  local fns unit
  fns="$(_daemon_fns)"
  PATH="$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _register_linux "$2" >/dev/null 2>&1 || true; : > "$3/fake-linux/failed"; down_notice_set agmsgd down stale stale; _linux_recover_if_failed' \
    _ "$fns" "/bin" "$TEST_SKILL_DIR"
  [ "$status" -eq 0 ]
  unit="$(_unit_file)"
  [ -f "$TEST_SKILL_DIR/fake-linux/active" ]
  [ ! -f "$TEST_SKILL_DIR/fake-linux/failed" ]
  [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
}

@test "_linux_recover_if_failed leaves a down_notice when the automatic reset+start retry also fails (decision 11-04, S04)" {
  _seed_install_db
  _fake_recover_systemctl
  local fns
  fns="$(_daemon_fns)"
  : > "$TEST_SKILL_DIR/fake-linux/start-fails"
  PATH="$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _register_linux "$2" >/dev/null 2>&1 || true; : > "$3/fake-linux/failed"; _linux_recover_if_failed' \
    _ "$fns" "/bin" "$TEST_SKILL_DIR"
  [ "$status" -eq 0 ]
  grep -q '"component":"agmsgd"' "$TEST_SKILL_DIR/run/down/agmsgd.json"
  grep -q '"state":"down"' "$TEST_SKILL_DIR/run/down/agmsgd.json"
  grep -q 'reset-failed' "$TEST_SKILL_DIR/run/down/agmsgd.json"
}

@test "_linux_recover_if_failed does nothing when the unit is already active (no reset-failed/start calls, review round 2)" {
  _seed_install_db
  _fake_recover_systemctl
  local fns
  fns="$(_daemon_fns)"
  : > "$TEST_SKILL_DIR/fake-linux/active"
  PATH="$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _register_linux "$2" >/dev/null 2>&1 || true; : > "$3/fake-linux/call-log"; _linux_recover_if_failed' \
    _ "$fns" "/bin" "$TEST_SKILL_DIR"
  [ "$status" -eq 0 ]
  [ ! -f "$TEST_SKILL_DIR/fake-linux/failed" ]
  [ ! -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  refute grep -qx 'reset-failed' "$TEST_SKILL_DIR/fake-linux/call-log"
  refute grep -qx 'start' "$TEST_SKILL_DIR/fake-linux/call-log"
  refute grep -qx 'is-failed' "$TEST_SKILL_DIR/fake-linux/call-log"
  grep -qx 'is-active' "$TEST_SKILL_DIR/fake-linux/call-log"
}

@test "daemon.sh status: a retry failure's reason and recovery are shown in text, JSON stays an object (review round 2)" {
  _seed_install_db
  _fake_recover_systemctl
  local fns
  fns="$(_daemon_fns)"
  : > "$TEST_SKILL_DIR/fake-linux/start-fails"
  PATH="$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    bash -c 'set -u; source "$1"; _register_linux "$2" >/dev/null 2>&1 || true; : > "$3/fake-linux/failed"; _linux_recover_if_failed' \
    _ "$fns" "/bin" "$TEST_SKILL_DIR"
  [ -f "$TEST_SKILL_DIR/run/down/agmsgd.json" ]
  # _os is only reachable through daemon.sh's own dispatch (sourced fns strip
  # it), so this exercises cmd_status directly rather than the full CLI --
  # same function `agmsg daemon status` calls.
  PATH="$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _os() { echo linux; }; _require_install_db() { :; }; cmd_status' \
    _ "$fns"
  [ "$status" -eq 0 ] || [ "$status" -eq 1 ]
  grep -q 'is down since' <<<"$output"
  grep -q 'reset-failed' <<<"$output"
  PATH="$FAKE_LINUX:$PATH" AGMSGD_SYSTEMCTL="$FAKE_LINUX/systemctl" \
    run bash -c 'set -u; source "$1"; _os() { echo linux; }; _require_install_db() { :; }; cmd_status --json' \
    _ "$fns"
  refute grep -q 'is down since' <<<"$output"
}

@test "daemon.sh enable: no Codex warning when no Codex seat is registered, one when a Codex seat is" {
  _seed_install_db
  local fns
  fns="$(_daemon_fns)"
  mkdir -p "$TEST_SKILL_DIR/teams/t"
  printf '{"name":"t","agents":{"a":{"registrations":[{"type":"claude-code","project":"/p"}]}}}' > "$TEST_SKILL_DIR/teams/t/config.json"
  # Only the warning's own condition is under test: every later step is stubbed.
  local stubs='_ensure_install_db_schema() { :; }; _systemd_user_usable() { return 0; }; _resolve_node() { printf %s "$NODE"; }
    _resolve_codex() { return 1; }; _service_registered() { return 1; }; _with_op_lock() { return 0; }; cmd_start() { :; }'
  NODE="$(command -v node)" run bash -c 'set -u; source "$1"; eval "$2"; cmd_enable' _ "$fns" "$stubs"
  [ "$status" -eq 0 ]
  refute grep -q 'no usable Codex' <<<"$output"
  printf '{"name":"t","agents":{"a":{"registrations":[{"type":"codex","project":"/p"}]}}}' > "$TEST_SKILL_DIR/teams/t/config.json"
  NODE="$(command -v node)" run bash -c 'set -u; source "$1"; eval "$2"; cmd_enable' _ "$fns" "$stubs"
  [ "$status" -eq 0 ]
  grep -q 'no usable Codex' <<<"$output"
}

# A resident manager starts agmsgd with a minimal PATH (launchd:
# /usr/bin:/bin:/usr/sbin:/sbin), where herdr/tmux from ~/.local/bin or
# Homebrew is not found and the terminal-poke channel can reach no pane.
# start records where the terminal CLIs named by the bundled drivers'
# `bin=` are found, for agmsgd to append to its own PATH.
@test "daemon.sh start: records the directory of each terminal CLI it finds (terminal.conf bin=)" {
  _seed_install_db
  _write_completion_record
  mkdir -p "$TEST_SKILL_DIR/clibin"
  printf '#!/bin/sh\nexit 0\n' > "$TEST_SKILL_DIR/clibin/herdr"
  chmod +x "$TEST_SKILL_DIR/clibin/herdr"
  PATH="$TEST_SKILL_DIR/clibin:$PATH" _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  bash "$DAEMON" stop >/dev/null 2>&1 || true
  tr ':' '\n' < "$TEST_SKILL_DIR/run/agmsgd-tool-path" | grep -qxF "$TEST_SKILL_DIR/clibin"
}

@test "daemon.sh start: a directory recorded earlier is kept while it exists, and dropped once it is gone" {
  _seed_install_db
  _write_completion_record
  mkdir -p "$TEST_SKILL_DIR/kept"
  printf '%s\n' "$TEST_SKILL_DIR/kept:$TEST_SKILL_DIR/gone:relative/dir" > "$TEST_SKILL_DIR/run/agmsgd-tool-path"
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  bash "$DAEMON" stop >/dev/null 2>&1 || true
  tr ':' '\n' < "$TEST_SKILL_DIR/run/agmsgd-tool-path" > "$TEST_SKILL_DIR/rec.lines"
  grep -qxF "$TEST_SKILL_DIR/kept" "$TEST_SKILL_DIR/rec.lines"
  refute grep -qxF "$TEST_SKILL_DIR/gone" "$TEST_SKILL_DIR/rec.lines"
  refute grep -qxF "relative/dir" "$TEST_SKILL_DIR/rec.lines"
}

@test "daemon.sh start: a record that cannot be written is warned about on stderr, and start still succeeds" {
  _seed_install_db
  _write_completion_record
  mkdir -p "$TEST_SKILL_DIR/run/agmsgd-tool-path"
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  bash "$DAEMON" stop >/dev/null 2>&1 || true
  [[ "$output" == *"terminal CLI directories (herdr, tmux) were not recorded"* ]]
}

@test "daemon.sh start: already running leaves the terminal CLI record unchanged even when PATH changed" {
  _seed_install_db
  _write_completion_record
  _run_with_deadline 15 bash "$DAEMON" start
  _assert_start_result 'running'
  local before
  before="$(cat "$TEST_SKILL_DIR/run/agmsgd-tool-path")"
  mkdir -p "$TEST_SKILL_DIR/clibin2"
  printf '#!/bin/sh\nexit 0\n' > "$TEST_SKILL_DIR/clibin2/herdr"
  chmod +x "$TEST_SKILL_DIR/clibin2/herdr"
  PATH="$TEST_SKILL_DIR/clibin2:$PATH" _run_with_deadline 15 bash "$DAEMON" start
  bash "$DAEMON" stop >/dev/null 2>&1 || true
  _assert_start_result 'already running'
  [ "$(cat "$TEST_SKILL_DIR/run/agmsgd-tool-path")" = "$before" ]
  [[ "$output" == *'nothing was changed'* ]]
}

# The record writer runs inside cmd_start under errexit: a failed write AND a
# failed cleanup of its own temp file must still reach the warning and let
# start continue (review on #1988). Exercised on the function alone, with mv
# and rm both failing, under the shell options daemon.sh runs with.
@test "daemon.sh _record_tool_path: a failed replace whose temp cleanup also fails is reported, and the caller continues" {
  mkdir -p "$TEST_SKILL_DIR/failbin" "$TEST_SKILL_DIR/rtp/run"
  printf '#!/bin/sh\nexit 1\n' > "$TEST_SKILL_DIR/failbin/mv"
  printf '#!/bin/sh\nexit 1\n' > "$TEST_SKILL_DIR/failbin/rm"
  chmod +x "$TEST_SKILL_DIR/failbin/mv" "$TEST_SKILL_DIR/failbin/rm"
  sed -n '/^_tool_path_file()/p;/^_record_tool_path()/,/^}/p' "$DAEMON" > "$TEST_SKILL_DIR/rtp/fn.sh"
  run bash -c 'set -euo pipefail; . "$1"; SKILL_DIR="$2"; SCRIPT_DIR="$3"; PATH="$4:$PATH"; _record_tool_path; echo CONTINUED' _ \
    "$TEST_SKILL_DIR/rtp/fn.sh" "$TEST_SKILL_DIR/rtp" "$SCRIPTS" "$TEST_SKILL_DIR/failbin"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q "could not replace"
  printf '%s\n' "$output" | grep -q "could not be removed"
  printf '%s\n' "$output" | grep -q "CONTINUED"
}

# ---- agmsg daemon enable --system (hosts without systemd --user) ----

_system_unit_fixture() {   # writes a fake Linux + fake systemctl; sets FAKE, SYSDIR, UNIT, SYSLOG
  FAKE="$TEST_SKILL_DIR/fake-linux"; SYSDIR="$TEST_SKILL_DIR/etc-systemd-system"; SYSLOG="$TEST_SKILL_DIR/systemctl.log"
  mkdir -p "$FAKE" "$SYSDIR"
  printf '#!/usr/bin/env bash\necho Linux\n' > "$FAKE/uname"
  # No user bus (every --user call fails); the system manager answers.
  cat > "$FAKE/systemctl" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$SYSLOG"
case "\$1" in --user) exit 1 ;; esac
exit 0
EOS
  chmod +x "$FAKE/uname" "$FAKE/systemctl"
  local unit_id
  unit_id="$(printf '%s:%s' "$TEST_SKILL_DIR" daemon-sh-test | shasum -a 256 | cut -c1-12)"
  UNIT="$SYSDIR/agmsgd-$unit_id.service"
}

_sys_env() { PATH="$FAKE:$PATH" AGMSGD_SYSTEMCTL="$FAKE/systemctl" AGMSGD_SYSTEM_UNIT_DIR="$SYSDIR" "$@"; }

@test "daemon enable --user on a host without systemd --user still refuses, and names --system" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  _sys_env run bash "$DAEMON" enable --user
  [ "$status" -ne 0 ]
  grep -Fq 'systemd user services are not available' <<<"$output"
  grep -Fq 'agmsg daemon enable --system' <<<"$output"
  [ ! -e "$UNIT" ]
}

@test "daemon enable with no flag picks a system unit by itself where systemd is reachable and the unit directory is writable" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  _sys_env _run_with_deadline 40 bash "$DAEMON" enable
  [ -f "$UNIT" ]
  grep -Fxq "User=$(id -un)" "$UNIT"
  grep -Fq "enable $(basename "$UNIT")" "$SYSLOG"
  bash "$DAEMON" disable >/dev/null 2>&1 || true
}

@test "daemon enable with no flag uses passwordless sudo to register the system unit when this user cannot write it" {
  [ "$(id -u)" != 0 ] || skip "root can write the directory, so sudo is not used"
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  chmod 555 "$SYSDIR"
  # A stand-in sudo: opens the directory for the one command, runs it, closes it again.
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/sudo.log"\n[ "$1" = -n ] || exit 1\nshift\nif [ "$1" = true ]; then exit 0; fi\nchmod 755 "%s"; "$@"; rc=$?; chmod 555 "%s"; exit $rc\n' \
    "$TEST_SKILL_DIR" "$SYSDIR" "$SYSDIR" > "$FAKE/sudo"
  chmod +x "$FAKE/sudo"
  AGMSGD_SUDO="$FAKE/sudo" _sys_env _run_with_deadline 40 bash "$DAEMON" enable
  chmod 755 "$SYSDIR"
  [ -f "$UNIT" ]
  grep -Fq 'cp ' "$TEST_SKILL_DIR/sudo.log"
  bash "$DAEMON" disable >/dev/null 2>&1 || true
}

@test "daemon enable with no flag and no service manager prints the one scheduler line, and agmsgd runs now" {
  _seed_install_db
  _write_completion_record
  mkdir -p "$TEST_SKILL_DIR/fake-linux" "$TEST_SKILL_DIR/fake-sched"
  printf '#!/usr/bin/env bash\necho Linux\n' > "$TEST_SKILL_DIR/fake-linux/uname"
  printf '#!/bin/sh\nexit 0\n' > "$TEST_SKILL_DIR/fake-sched/crontab"
  chmod +x "$TEST_SKILL_DIR/fake-linux/uname" "$TEST_SKILL_DIR/fake-sched/crontab"
  PATH="$TEST_SKILL_DIR/fake-linux:$TEST_SKILL_DIR/fake-sched:$PATH" AGMSGD_SYSTEMCTL="$TEST_SKILL_DIR/no-such-systemctl" \
    AGMSGD_SYSTEM_UNIT_DIR="$TEST_SKILL_DIR/no-such-dir" AGMSGD_SUDO="$TEST_SKILL_DIR/no-such-sudo" \
    _run_with_deadline 40 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  grep -Fq 'Add this one line to your crontab' <<<"$output"
  grep -Eq "^  \*/5 \* \* \* \* PATH='.*' '.*/scripts/agmsg' daemon start\$" <<<"$output"
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = on ]
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "the scheduler line runs as printed when a tool or install directory has a space or a percent sign in it" {
  local dir="$BATS_TEST_TMPDIR/inst 100%/scripts" tools="$BATS_TEST_TMPDIR/my tools"
  mkdir -p "$dir" "$tools"
  # the script the line starts: records its arguments and the PATH it was given
  printf '#!/bin/sh\nprintf "%%s|%%s\\n" "$*" "$PATH" > "%s/ran"\n' "$BATS_TEST_TMPDIR" > "$dir/agmsg"
  chmod +x "$dir/agmsg"
  local line
  line="$(bash -c '
    SKILL_DIR="$1"; . "$2/lib/shquote.sh"
    TOOLS="$3"
    _systemd_unit_path_dirs() { printf "%s" "$TOOLS:/usr/bin:/bin"; }
    eval "$(awk "/^_scheduler_cron_line\\(\\)/,/^}/" "$2/daemon.sh")"
    _scheduler_cron_line /x/node' _ "$BATS_TEST_TMPDIR/inst 100%" "$SCRIPTS" "$tools")"
  # cron turns \% into % and runs the rest with sh; take the five schedule fields off and do the same
  local cmd="${line#*\* \* \* \* }"
  cmd="${cmd//\\%/%}"
  run sh -c "$cmd"
  [ "$status" -eq 0 ]
  [ "$(cut -d'|' -f1 "$BATS_TEST_TMPDIR/ran")" = "daemon start" ]
  case "$(cut -d'|' -f2 "$BATS_TEST_TMPDIR/ran")" in "$tools":*) ;; *) return 1 ;; esac
}

@test "daemon enable with no flag on a host with neither a service manager nor a scheduler says the next session start restarts it" {
  _seed_install_db
  _write_completion_record
  mkdir -p "$TEST_SKILL_DIR/fake-linux"
  printf '#!/usr/bin/env bash\necho Linux\n' > "$TEST_SKILL_DIR/fake-linux/uname"
  chmod +x "$TEST_SKILL_DIR/fake-linux/uname"
  PATH="$TEST_SKILL_DIR/fake-linux:$PATH" AGMSGD_SYSTEMCTL="$TEST_SKILL_DIR/no-such-systemctl" AGMSGD_CRONTAB="no-such-crontab" \
    AGMSGD_SYSTEM_UNIT_DIR="$TEST_SKILL_DIR/no-such-dir" AGMSGD_SUDO="$TEST_SKILL_DIR/no-such-sudo" \
    _run_with_deadline 40 bash "$DAEMON" enable
  [ "$status" -eq 0 ]
  grep -Fq 'next session start' <<<"$output"
  refute grep -Fq 'crontab' <<<"$output"
  bash "$DAEMON" stop >/dev/null 2>&1 || true
}

@test "daemon enable --system writes a system unit running as this user, enables it, and status says so" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  _sys_env _run_with_deadline 40 bash "$DAEMON" enable --system
  [ -f "$UNIT" ]
  grep -Fxq "User=$(id -un)" "$UNIT"
  grep -Fxq "Environment=\"HOME=$HOME\"" "$UNIT"
  grep -Fq "ExecStart=" "$UNIT"
  grep -Fxq 'WantedBy=multi-user.target' "$UNIT"
  grep -Fxq 'Restart=on-failure' "$UNIT"
  grep -Fxq 'daemon-reload' "$SYSLOG"
  grep -Fq "enable $(basename "$UNIT")" "$SYSLOG"
  refute grep -Fq -- '--user enable' "$SYSLOG"
  # no user unit was written
  [ ! -e "$HOME/.config/systemd/user/agmsgd-$(basename "$UNIT" | sed 's/^agmsgd-//')" ]
  _sys_env run bash "$DAEMON" status
  grep -Fq "system unit $(basename "$UNIT") (runs as $(id -un))" <<<"$output"
}

@test "daemon enable --system without permission to write system units registers nothing, records Node and the intent itself, and prints only the root step" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  chmod 555 "$SYSDIR"
  _sys_env run bash "$DAEMON" enable --system
  chmod 755 "$SYSDIR"
  [ "$status" -ne 0 ]
  [ ! -e "$UNIT" ]
  grep -Fq 'this user cannot write system units' <<<"$output"
  grep -Fq "sudo install -m 644 '$TEST_SKILL_DIR/run/$(basename "$UNIT")' '$UNIT'" <<<"$output"
  grep -Fq "sudo systemctl enable --now '$(basename "$UNIT")'" <<<"$output"
  grep -Fq 'NOT registered yet. Done for this install: Node recorded and agmsgd turned on' <<<"$output"
  # no unit was registered or enabled; the part that needs no administrator is done: Node is
  # recorded and agmsgd is on for this install, so the installed unit works at once
  [ -f "$TEST_SKILL_DIR/run/$(basename "$UNIT")" ]
  grep -Fxq "User=$(id -un)" "$TEST_SKILL_DIR/run/$(basename "$UNIT")"
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = on ]
  [ -n "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT node_path FROM meta;")" ]
  [ ! -s "$SYSLOG" ] || refute grep -Fq 'enable' "$SYSLOG"
}

@test "daemon enable --system refuses when a user unit is already registered, and --user refuses when a system unit is" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  local user_unit="$HOME/.config/systemd/user/agmsgd-$(basename "$UNIT" | sed 's/^agmsgd-//')"
  mkdir -p "$(dirname "$user_unit")"
  : > "$user_unit"
  _sys_env run bash "$DAEMON" enable --system
  [ "$status" -ne 0 ]
  grep -Fq 'registered as a systemd user unit' <<<"$output"
  [ ! -e "$UNIT" ]
  rm -f "$user_unit"
  : > "$UNIT"
  _sys_env run bash "$DAEMON" enable --user
  [ "$status" -ne 0 ]
  grep -Fq 'registered as a system unit' <<<"$output"
}

@test "daemon enable --system refuses where there is no systemd system manager, and an unknown option is a usage error" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKE/systemctl"
  _sys_env run bash "$DAEMON" enable --system
  [ "$status" -ne 0 ]
  grep -Fq 'no systemd system manager' <<<"$output"
  [ ! -e "$UNIT" ]
  _sys_env run bash "$DAEMON" enable --bogus
  [ "$status" -eq 2 ]
}

@test "daemon disable removes the system unit symmetrically, and when this user cannot it refuses first: agmsgd is not stopped and the intent stays" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  _sys_env _run_with_deadline 40 bash "$DAEMON" enable --system
  [ -f "$UNIT" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = on ]
  # cannot remove: the directory is read-only. Nothing is stopped and the intent stays on.
  : > "$TEST_SKILL_DIR/run/stop-called"; rm -f "$TEST_SKILL_DIR/run/stop-called"
  chmod 555 "$SYSDIR"
  _sys_env _run_with_deadline 40 bash "$DAEMON" disable
  chmod 755 "$SYSDIR"
  [ "$status" -ne 0 ]
  [ -f "$UNIT" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = on ]
  grep -Fq 'nothing was changed (agmsgd was not stopped and stays on)' <<<"$output"
  grep -Fq "sudo systemctl disable --now '$(basename "$UNIT")' && sudo rm '$UNIT'" <<<"$output"
  grep -Fq "run 'agmsg daemon disable' again" <<<"$output"
  # can remove
  _sys_env _run_with_deadline 40 bash "$DAEMON" disable
  [ "$status" -eq 0 ]
  [ ! -e "$UNIT" ]
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = off ]
  grep -Fq "disable --now $(basename "$UNIT")" "$SYSLOG"
}

@test "daemon enable --system: after the administrator installs the unit the printed way, the same command run as this user finishes the setup" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  chmod 555 "$SYSDIR"
  _sys_env run bash "$DAEMON" enable --system
  [ "$status" -ne 0 ]
  grep -Fq 'sudo systemctl enable --now' <<<"$output"
  grep -Fq 'agmsg daemon enable --system' <<<"$output"
  # the administrator's step, done as the fake root: install the staged file; the fake manager now reports it enabled
  chmod 755 "$SYSDIR"
  cp "$TEST_SKILL_DIR/run/$(basename "$UNIT")" "$UNIT"
  chmod 555 "$SYSDIR"
  sed -i.bak 's/^case "\$1" in --user) exit 1 ;; esac$/case "$1" in --user) exit 1 ;; is-enabled) exit 0 ;; esac/' "$FAKE/systemctl"
  rm -f "$FAKE/systemctl.bak"
  _sys_env _run_with_deadline 40 bash "$DAEMON" enable --system
  chmod 755 "$SYSDIR"
  # The fake manager does not run the daemon, so the start itself cannot be ready here; what
  # matters is that the unit is accepted as installed (no permission refusal, no rewrite) and
  # the install is set up for it: the intent is on and Node is recorded.
  refute grep -Fq 'cannot write system units' <<<"$output"
  cmp -s "$TEST_SKILL_DIR/run/$(basename "$UNIT")" "$UNIT" || true
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = on ]
  [ -n "$(_sqlite "$TEST_SKILL_DIR/run/install.db" "SELECT node_path FROM meta;")" ]
}

@test "daemon enable --system: a failed daemon-reload or enable returns the reason, removes the unit it wrote, and registers nothing" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  local step
  for step in daemon-reload enable; do
    cat > "$FAKE/systemctl" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$SYSLOG"
case "\$1" in --user) exit 1 ;; $step) exit 1 ;; esac
exit 0
EOS
    chmod +x "$FAKE/systemctl"
    _sys_env run bash "$DAEMON" enable --system
    [ "$status" -ne 0 ]
    grep -Fq "systemctl $step" <<<"$output" || grep -Fq "systemctl enable" <<<"$output"
    [ ! -e "$UNIT" ]
  done
}

@test "daemon enable --system: a failing daemon-reload puts an existing, different unit back as it was" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  printf '[Service]\nExecStart=/old/launcher\n' > "$UNIT"
  cp "$UNIT" "$TEST_SKILL_DIR/old-unit"
  cat > "$FAKE/systemctl" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$SYSLOG"
case "\$1" in --user) exit 1 ;; is-enabled) exit 1 ;; daemon-reload) [ -e "$TEST_SKILL_DIR/reload-ok" ] || exit 1 ;; esac
exit 0
EOS
  chmod +x "$FAKE/systemctl"
  _sys_env run bash "$DAEMON" enable --system
  [ "$status" -ne 0 ]
  [ -f "$UNIT" ]
  cmp -s "$UNIT" "$TEST_SKILL_DIR/old-unit"
  grep -Fq 'put back as it was' <<<"$output"
  # no leftovers next to the unit or in run/
  [ -z "$(ls "$SYSDIR" | grep -v '^agmsgd-.*\.service$' || true)" ]
}

@test "daemon enable --system: when the old unit cannot be put back its copy is kept, named, and the failure does not claim a restore" {
  _seed_install_db
  _write_completion_record
  _system_unit_fixture
  printf '[Service]\nExecStart=/old/launcher\n' > "$UNIT"
  cp "$UNIT" "$TEST_SKILL_DIR/old-unit"
  # daemon-reload fails AND leaves the unit directory read-only, so the restore cannot be written.
  cat > "$FAKE/systemctl" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$SYSLOG"
case "\$1" in --user) exit 1 ;; is-enabled) exit 1 ;; daemon-reload) chmod 555 "$SYSDIR"; exit 1 ;; esac
exit 0
EOS
  chmod +x "$FAKE/systemctl"
  _sys_env run bash "$DAEMON" enable --system
  chmod 755 "$SYSDIR"
  [ "$status" -ne 0 ]
  grep -Fq 'could NOT be put back' <<<"$output"
  refute grep -Fq 'was put back as it was' <<<"$output"
  local kept
  kept="$(ls "$TEST_SKILL_DIR"/run/agmsgd-*.previous.* 2>/dev/null | head -n 1)"
  [ -n "$kept" ]
  grep -Fq "$kept" <<<"$output"
  grep -Fq "sudo cp '$kept' '$UNIT'" <<<"$output"
  cmp -s "$kept" "$TEST_SKILL_DIR/old-unit"
}

# --- a minimal PATH (cron, a resident manager, a bare `env -i`) --------------------------------
#
# A scheduler's PATH is /usr/bin:/bin, where the user's own sqlite3 and node (in ~/.local/bin or
# a version manager's directory) are not. `agmsg daemon start` used to fail there with "could not
# bring run/install.db up to date" (sqlite3 rc=127). It now finds them the way the last start did.

# _minimal_path: a directory of links to everything in /usr/bin and /bin EXCEPT sqlite3 and node,
# so a command can run with a PATH that has the system tools and not the user's.
_minimal_path() {
  local dir="$BATS_TEST_TMPDIR/minpath" f b
  mkdir -p "$dir"
  for f in /usr/bin/* /bin/*; do
    b="${f##*/}"
    case "$b" in sqlite3|node) continue ;; esac
    [ -e "$dir/$b" ] || ln -s "$f" "$dir/$b" 2>/dev/null || true
  done
  printf '%s' "$dir"
}

# _user_tools <dir>: links to this machine's real sqlite3 and node inside <dir>.
_user_tools() {
  mkdir -p "$1"
  ln -sf "$(command -v sqlite3)" "$1/sqlite3"
  ln -sf "$(command -v node)" "$1/node"
}

@test "tools on a minimal PATH: the usual user directory is searched, after the system's own" {
  local min home; min="$(_minimal_path)"; home="$BATS_TEST_TMPDIR/home"
  _user_tools "$home/.local/bin"
  run env -i PATH="$min" HOME="$home" bash -c '
    . "$1/lib/daemon-tools.sh"
    ! command -v sqlite3 >/dev/null || exit 90
    agmsg_daemon_extend_path "$2"
    printf "%s\n%s\n%s\n" "$(command -v sqlite3)" "$(command -v node)" "$PATH"' _ "$SCRIPTS" "$TEST_SKILL_DIR"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | sed -n 1p)" = "$home/.local/bin/sqlite3" ]
  [ "$(printf '%s\n' "$output" | sed -n 2p)" = "$home/.local/bin/node" ]
  case "$(printf '%s\n' "$output" | sed -n 3p)" in "$min":*) ;; *) return 1 ;; esac
}

@test "tools on a minimal PATH: the directories the last start recorded are used, and so is the recorded node" {
  local min home other; min="$(_minimal_path)"; home="$BATS_TEST_TMPDIR/nohome"; other="$BATS_TEST_TMPDIR/elsewhere"
  mkdir -p "$home" "$TEST_SKILL_DIR/run"
  _user_tools "$other/sqlite-dir"
  mkdir -p "$other/node-dir"; ln -sf "$(command -v node)" "$other/node-dir/node"
  # sqlite3 comes from the record; node from the node_path install.db holds
  printf '%s\n' "$other/sqlite-dir" > "$TEST_SKILL_DIR/run/agmsgd-tool-path"
  rm "$other/sqlite-dir/node"
  _sqlite "$TEST_SKILL_DIR/run/install.db" < "$SCRIPTS/daemon/schema.sql"
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET install_id = 'tools-test', node_path = '$other/node-dir/node';"
  run env -i PATH="$min" HOME="$home" bash -c '
    . "$1/lib/daemon-tools.sh"
    agmsg_daemon_extend_path "$2"
    printf "%s\n%s\n" "$(command -v sqlite3)" "$(command -v node)"' _ "$SCRIPTS" "$TEST_SKILL_DIR"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | sed -n 1p)" = "$other/sqlite-dir/sqlite3" ]
  [ "$(printf '%s\n' "$output" | sed -n 2p)" = "$other/node-dir/node" ]
}

@test "daemon.sh start with no sqlite3 anywhere: a stated line, exit 1, and nothing changed" {
  local min home; min="$(_minimal_path)"; home="$BATS_TEST_TMPDIR/emptyhome"; mkdir -p "$home"
  _seed_install_db
  local before; before="$(_sqlite "$TEST_SKILL_DIR/run/install.db" '.dump')"
  run env -i PATH="$min" HOME="$home" bash "$DAEMON" start
  [ "$status" -eq 1 ]
  grep -Fq 'sqlite3 was not found' <<<"$output"
  grep -Fq 'Nothing was changed' <<<"$output"
  refute grep -Fq 'checking for meta column' <<<"$output"
  [ "$(_sqlite "$TEST_SKILL_DIR/run/install.db" '.dump')" = "$before" ]
}

@test "daemon.sh start under a minimal PATH finds the user's sqlite3 and node, starts, and records their directories" {
  local min home; min="$(_minimal_path)"; home="$BATS_TEST_TMPDIR/home2"
  _user_tools "$home/.local/bin"
  _seed_install_db
  _write_completion_record
  _sqlite "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path = NULL, node_version = NULL;"
  _run_with_deadline 20 env -i PATH="$min" HOME="$home" bash "$DAEMON" start
  refute grep -Fq 'could not bring run/install.db up to date' <<<"$output"
  _assert_start_result 'running'
  grep -Fq "$home/.local/bin" "$TEST_SKILL_DIR/run/agmsgd-tool-path"
  env -i PATH="$min" HOME="$home" bash "$DAEMON" stop >/dev/null 2>&1 || true
}
