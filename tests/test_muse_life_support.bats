#!/usr/bin/env bats
# agmsgd on a Muse VM: it runs as the user from $HOME (never a system unit under /etc, which a
# recycle wipes), with the proxy and CA environment of the agent's shell, and the runtime hook
# starts it again whenever it is down.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_MUSE_HOOKS_DIR="$TEST_SKILL_DIR/hooks"
  DAEMON="$SCRIPTS/daemon.sh"
  mkdir -p "$TEST_SKILL_DIR/run" "$TEST_SKILL_DIR/.install-op"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" < "$SCRIPTS/daemon/schema.sql"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET install_id = 'muse-life-test', node_path = '$(command -v node)';"
  echo test > "$TEST_SKILL_DIR/VERSION"
  bash "$SCRIPTS/join.sh" testteam muse1 muse /tmp/project-m >/dev/null
}

teardown() { teardown_test_env; }

as_muse() { printf 'muse\n' > "$TEST_SKILL_DIR/run/install-terminal"; }

# A launcher that only records the environment it was given (agmsgd itself is not started).
stub_launcher() {
  printf '#!/usr/bin/env bash\nenv > "%s/launched.env"\nexit 0\n' "$BATS_TEST_TMPDIR" > "$SCRIPTS/daemon/agmsgd-launch.sh"
  chmod +x "$SCRIPTS/daemon/agmsgd-launch.sh"
  _write_completion_record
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
      install_id: 'muse-life-test',
      gen: 1,
      version: 'test',
      bootstrap_version: bootstrapVersion,
      created_at: new Date().toISOString(),
      digest_algo: 'sha256',
      files,
    }));
  " "$TEST_SKILL_DIR"
}

proxy_env=(HTTPS_PROXY=http://user:secret@proxy.invalid:3128 NO_PROXY=localhost SSL_CERT_FILE=/etc/ssl/ca.pem SECRET_TOKEN=do-not-record)
no_proxy_env=(-u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy -u NO_PROXY -u no_proxy -u SSL_CERT_FILE -u SSL_CERT_DIR -u NODE_EXTRA_CA_CERTS)

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# -- the recorded proxy environment ------------------------------------------------------------

@test "proxy env: the allowed variables the shell has are recorded 0600, nothing else, and no value is printed" {
  run env "${proxy_env[@]}" bash -c ". '$SCRIPTS/lib/daemon-env.sh'; agmsg_daemon_env_record '$TEST_SKILL_DIR'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  f="$TEST_SKILL_DIR/run/agmsgd-env"
  [ "$(mode_of "$f")" = 600 ]
  grep -Fxq 'HTTPS_PROXY=http://user:secret@proxy.invalid:3128' "$f"
  grep -Fxq 'NO_PROXY=localhost' "$f"
  grep -Fxq 'SSL_CERT_FILE=/etc/ssl/ca.pem' "$f"
  [ "$(grep -c . "$f")" = 3 ]
}

@test "proxy env: with no proxy in the shell nothing is recorded, and an earlier record is kept" {
  run env "${no_proxy_env[@]}" SSL_CERT_FILE=/etc/ssl/ca.pem bash -c ". '$SCRIPTS/lib/daemon-env.sh'; agmsg_daemon_env_record '$TEST_SKILL_DIR'"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/agmsgd-env" ]
  printf 'HTTPS_PROXY=http://old.invalid:1\n' > "$TEST_SKILL_DIR/run/agmsgd-env"
  run env "${no_proxy_env[@]}" bash -c ". '$SCRIPTS/lib/daemon-env.sh'; agmsg_daemon_env_record '$TEST_SKILL_DIR'"
  [ "$(cat "$TEST_SKILL_DIR/run/agmsgd-env")" = 'HTTPS_PROXY=http://old.invalid:1' ]
}

@test "proxy env: load hands on what the caller lacks, never overrides what it has, and ignores names outside the list" {
  printf '%s\n' 'HTTPS_PROXY=http://recorded.invalid:1' 'NO_PROXY=recorded' 'LD_PRELOAD=/evil.so' 'PATH=/evil' 'noequals' > "$TEST_SKILL_DIR/run/agmsgd-env"
  run env "${no_proxy_env[@]}" NO_PROXY=caller bash -c ". '$SCRIPTS/lib/daemon-env.sh'; agmsg_daemon_env_load '$TEST_SKILL_DIR'; printf '%s|%s|%s|%s\n' \"\$HTTPS_PROXY\" \"\$NO_PROXY\" \"\${LD_PRELOAD:-}\" \"\$PATH\""
  [ "$status" -eq 0 ]
  case "$output" in "http://recorded.invalid:1|caller||"*) ;; *) return 1 ;; esac
  case "$output" in *'/evil'*) return 1 ;; esac
}

@test "proxy env: a record that is a link is not followed" {
  printf 'HTTPS_PROXY=http://elsewhere.invalid:1\n' > "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$TEST_SKILL_DIR/run/agmsgd-env"
  run env "${no_proxy_env[@]}" bash -c ". '$SCRIPTS/lib/daemon-env.sh'; agmsg_daemon_env_load '$TEST_SKILL_DIR'; echo \"[\${HTTPS_PROXY:-}]\""
  [ "$output" = '[]' ]
}

@test "daemon start on Muse: the shell's proxy environment is recorded, and a later start without it (the runtime hook) still hands it to agmsgd" {
  as_muse
  stub_launcher
  run env "${proxy_env[@]}" bash "$DAEMON" start
  grep -Fxq 'HTTPS_PROXY=http://user:secret@proxy.invalid:3128' "$BATS_TEST_TMPDIR/launched.env"
  [ "$(mode_of "$TEST_SKILL_DIR/run/agmsgd-env")" = 600 ]
  rm -f "$BATS_TEST_TMPDIR/launched.env"
  run env "${no_proxy_env[@]}" bash "$DAEMON" start
  grep -Fxq 'HTTPS_PROXY=http://user:secret@proxy.invalid:3128' "$BATS_TEST_TMPDIR/launched.env"
  grep -Fxq 'SSL_CERT_FILE=/etc/ssl/ca.pem' "$BATS_TEST_TMPDIR/launched.env"
  # no value was printed by either start
  case "$output" in *secret*) return 1 ;; esac
}

@test "daemon start on a host that is not Muse records and hands on nothing" {
  stub_launcher
  run env "${proxy_env[@]}" bash "$DAEMON" start
  [ -f "$BATS_TEST_TMPDIR/launched.env" ]
  [ ! -e "$TEST_SKILL_DIR/run/agmsgd-env" ]
  rm -f "$BATS_TEST_TMPDIR/launched.env"
  run env "${no_proxy_env[@]}" bash "$DAEMON" start
  [ -f "$BATS_TEST_TMPDIR/launched.env" ]
  if grep -q '^HTTPS_PROXY=' "$BATS_TEST_TMPDIR/launched.env"; then return 1; fi
}

# -- no system unit ----------------------------------------------------------------------------

@test "daemon enable on Muse writes no system unit, turns agmsgd on, and says who restarts it" {
  as_muse
  stub_launcher
  mkdir -p "$TEST_SKILL_DIR/sysunits"
  run env AGMSGD_SYSTEM_UNIT_DIR="$TEST_SKILL_DIR/sysunits" bash "$DAEMON" enable
  case "$output" in *"Muse VM"*"no system unit is written"*"muse-hook.sh"*) ;; *) echo "$output" >&2; return 1 ;; esac
  [ -z "$(ls "$TEST_SKILL_DIR/sysunits")" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" = on ]
}

@test "daemon enable --system on Muse is refused with the reason and changes nothing" {
  as_muse
  mkdir -p "$TEST_SKILL_DIR/sysunits"
  run env AGMSGD_SYSTEM_UNIT_DIR="$TEST_SKILL_DIR/sysunits" bash "$DAEMON" enable --system
  [ "$status" -ne 0 ]
  case "$output" in *"Muse VM"*"/etc"*"Nothing was changed"*) ;; *) echo "$output" >&2; return 1 ;; esac
  [ -z "$(ls "$TEST_SKILL_DIR/sysunits")" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/run/install.db" "SELECT desired FROM daemon_intent;")" != on ]
}

@test "daemon status says plainly that agmsgd is down when it is turned on and not running (after a recycle)" {
  as_muse
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on'; UPDATE daemon_owner SET state='ready', executor_pid=999999, executor_boot_id='gone';"
  run bash "$DAEMON" status
  [ "$status" -ne 0 ]
  case "$output" in *stopped*|*"not running"*|*down*) ;; *) echo "$output" >&2; return 1 ;; esac
}

# -- the hook is the life support --------------------------------------------------------------

# A scripts/agmsg that records each start and fails when asked.
stub_agmsg() {
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/starts.log"\n[ ! -e "%s/start-fails" ]\n' "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" > "$SCRIPTS/agmsg"
  chmod +x "$SCRIPTS/agmsg"
  : > "$BATS_TEST_TMPDIR/starts.log"
}
starts() { grep -c '^daemon start$' "$BATS_TEST_TMPDIR/starts.log" || true; }
tick() { bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"; }

@test "life support: a tick starts agmsgd when it is turned on, at most once in 5 minutes, and still prints its result" {
  bash "$SCRIPTS/muse-hook.sh" install >/dev/null
  stub_agmsg
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  run tick
  [ "$status" -eq 0 ]
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"silent"}' ]
  [ "$(starts)" = 1 ]
  run tick
  run tick
  [ "$(starts)" = 1 ]
  # five minutes later
  printf '%s\n' "$(( $(date +%s) - 301 ))" > "$TEST_SKILL_DIR/run/muse-life-support"
  run tick
  [ "$(starts)" = 2 ]
}

@test "life support: after a recycle the first tick brings agmsgd back (the stamp was lost with the disk)" {
  bash "$SCRIPTS/muse-hook.sh" install >/dev/null
  stub_agmsg
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  rm -f "$TEST_SKILL_DIR/run/muse-life-support"
  run tick
  [ "$(starts)" = 1 ]
}

@test "life support: a deliberate stop is left alone, and so is an install that never turned agmsgd on" {
  bash "$SCRIPTS/muse-hook.sh" install >/dev/null
  stub_agmsg
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='off';"
  run tick
  [ "$(starts)" = 0 ]
  rm -f "$TEST_SKILL_DIR/run/muse-life-support" "$TEST_SKILL_DIR/run/install.db"
  run tick
  [ "$status" -eq 0 ]
  [ "$(starts)" = 0 ]
}

@test "life support: a start that fails is said on stderr and does not turn the tick into a failure or hide a wake" {
  bash "$SCRIPTS/muse-hook.sh" install >/dev/null
  stub_agmsg
  : > "$BATS_TEST_TMPDIR/start-fails"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/send.sh" testteam bob muse1 "hello"
  run bash -c "bash '$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh' 2>'$BATS_TEST_TMPDIR/err'"
  [ "$status" -eq 0 ]
  case "$output" in *'"decision":"wake"'*) ;; *) return 1 ;; esac
  grep -Fq 'agmsgd could not be started; run:' "$BATS_TEST_TMPDIR/err"
}
