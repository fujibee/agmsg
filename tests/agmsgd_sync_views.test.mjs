import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, cpSync, statSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { EventEmitter } from 'node:events';
import { createSyncSupervisor } from '../scripts/daemon/sync-supervisor.mjs';
import { standDownRestartArgs } from '../scripts/internal/remote-sync.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const ENDPOINT = 'https://cloud.example/t/agsy_deadbeef_SECRETSECRETSECRETSECRETSECRETSECRETSEC';

// A throwaway install: the scripts are copied so the files they derive their install
// root from point at the copy, never at a real one.
function install(t, mode) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-sync-views-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  cpSync(path.join(REPO, 'scripts'), path.join(root, 'scripts'), { recursive: true });
  chmodSync(path.join(root, 'scripts', 'remote.sh'), 0o755);
  mkdirSync(path.join(root, 'run'), { recursive: true });
  mkdirSync(path.join(root, 'teams', 'alpha'), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'alpha', 'config.json'), JSON.stringify({
    name: 'alpha', remote_binding: { endpoint: ENDPOINT, connected_at: '2026-11-30T00:00:00Z', disconnected_at: null },
  }));
  if (mode) writeFileSync(path.join(root, 'run', 'sync-mode'), `${mode}\n`);
  return root;
}
function cleanEnv(extra = {}) {
  const env = { ...process.env, ...extra };
  for (const key of ['AGMSG_HOME', 'AGMSG_INSTALL_HOME', 'AGMSG_SYNC_CONNECTION_DIR', 'AGMSG_SYNC_SUPERVISED', 'INVOCATION_ID', 'CURL_CA_BUNDLE', 'NODE_EXTRA_CA_CERTS']) {
    if (!(key in extra)) delete env[key];
  }
  return env;
}
function engine(root, env) {
  return spawnSync(process.execPath, [path.join(root, 'scripts', 'internal', 'remote-sync.mjs'), 'run', '--team', 'alpha'], { env: cleanEnv(env), encoding: 'utf8' });
}
function view(root, action, env = {}) {
  return spawnSync(process.execPath, [path.join(root, 'scripts', 'internal', 'sync-view.mjs'), action, 'alpha'], { env: cleanEnv(env), encoding: 'utf8' });
}
function writeState(root, patch = {}) {
  mkdirSync(path.join(root, 'run', 'sync-supervisor'), { recursive: true });
  writeFileSync(path.join(root, 'run', 'sync-supervisor', 'alpha.json'), `${JSON.stringify({
    type: 'sync_supervisor_state', team: 'alpha', state: 'running', reason: '', pid: 4242, started_at: new Date().toISOString(),
    restarts: 1, failures: 0, next_retry_at: null, last_progress_at: null, updated_at: new Date().toISOString(), supervisor_pid: process.pid, ...patch,
  })}\n`);
}

test('an engine started outside agmsgd under agmsgd mode ends with a line naming agmsgd and the unit to disable', (t) => {
  const root = install(t, 'agmsgd');
  const plain = engine(root, {});
  assert.equal(plain.status, 13);
  assert.match(plain.stderr, /run by agmsgd/);
  assert.match(plain.stderr, /sync mode standalone/);
  assert.doesNotMatch(plain.stderr, /systemctl/);
  const unit = engine(root, { INVOCATION_ID: 'abc' });
  assert.equal(unit.status, 13);
  assert.match(unit.stderr, /systemctl --user disable --now agmsg-remote-sync-alpha\.service/);
});

test('the engine agmsgd starts is allowed, and standalone mode (or no mode file) is untouched', (t) => {
  const root = install(t, 'agmsgd');
  assert.notEqual(engine(root, { AGMSG_SYNC_SUPERVISED: 'agmsgd' }).status, 13);
  const standalone = install(t, 'standalone');
  assert.notEqual(engine(standalone, {}).status, 13);
  const unset = install(t, null);
  assert.notEqual(engine(unset, {}).status, 13);
});

test('the supervised engine gets the CA file paths recorded for its team, and nothing else from the recording', async (t) => {
  const root = install(t, 'agmsgd');
  const logs = [];
  const run = (extraEnv = {}) => {
    const spawned = [];
    const supervisor = createSyncSupervisor({
      installRoot: root, env: extraEnv, log: (m) => logs.push(m), isAlive: () => false, cmdlineOf: () => '',
      spawnProcess: (cmd, args, opts) => { const child = new EventEmitter(); child.pid = 777; child.kill = () => true; spawned.push(opts.env); return child; },
    });
    return supervisor.pollOnce().then(() => spawned[0]);
  };
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.ca.json'), JSON.stringify({ curl_ca_bundle: '/etc/ca/a.pem', node_extra_ca_certs: '/etc/ca/b.pem' }));
  let env = await run();
  assert.equal(env.CURL_CA_BUNDLE, '/etc/ca/a.pem');
  assert.equal(env.NODE_EXTRA_CA_CERTS, '/etc/ca/b.pem');
  env = await run({ NODE_EXTRA_CA_CERTS: '/own/ca.pem' });
  assert.equal(env.NODE_EXTRA_CA_CERTS, '/own/ca.pem', 'an explicit value is kept');
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.ca.json'), JSON.stringify({ curl_ca_bundle: 'relative.pem', node_extra_ca_certs: '/x"y' }));
  env = await run();
  assert.equal(env.CURL_CA_BUNDLE, undefined);
  assert.equal(env.NODE_EXTRA_CA_CERTS, undefined);
  assert.equal(logs.filter((m) => /recorded CA file paths are not usable/.test(m)).length, 1, 'said once');
});

test('sync status and start under agmsgd read its state; stop and start leave and clear the hold file; a stale supervisor is reported as not running', (t) => {
  const root = install(t, 'agmsgd');
  const down = view(root, 'status');
  assert.equal(down.status, 1);
  assert.match(down.stdout, /agmsgd is not running/);
  assert.match(down.stdout, /agmsg daemon start/);
  writeState(root, { supervisor_pid: 2 ** 22 + 12345 });
  assert.equal(view(root, 'status').status, 1, 'a state file from a dead supervisor is not agmsgd running');
  writeState(root, { updated_at: '2020-01-01T00:00:00.000Z' });
  assert.equal(view(root, 'status').status, 1, 'a state file nobody has refreshed is not agmsgd running');
  writeState(root);
  const up = view(root, 'status');
  assert.equal(up.status, 0);
  assert.match(up.stdout, /run by agmsgd: state running; pid 4242/);
  const started = view(root, 'start');
  assert.equal(started.status, 0);
  assert.match(started.stdout, /running under agmsgd \(pid 4242\)/);
  // The stand-down restart helper an engine of an older agmsg leaves behind for an update ends only
  // on "started", or on "already running" naming a pid other than its own engine's. This line is
  // what it reads under agmsgd: it must end there, not retry and record a false "engine down".
  const helperCase = spawnSync('bash', ['-c',
    'out="$1"; old="999"; case "$out" in *started*) echo done ;; *already*running*) case "$out" in *"pid $old)"*) echo retry ;; *) echo done ;; esac ;; *) echo retry ;; esac',
    'helper', started.stdout.trim()], { encoding: 'utf8' });
  assert.equal(helperCase.stdout.trim(), 'done', `an older stand-down helper would keep retrying on: ${started.stdout}`);
  const hold = path.join(root, 'run', 'sync-supervisor', 'alpha.hold');
  writeState(root, { state: 'held', pid: null });
  const stopped = view(root, 'stop');
  assert.equal(stopped.status, 0);
  assert.ok(existsSync(hold), 'the stop request is the hold file');
  writeState(root);
  assert.equal(view(root, 'start').status, 0);
  assert.equal(existsSync(hold), false, 'start clears it');
  for (const out of [up, started, stopped]) assert.ok(!`${out.stdout}${out.stderr}`.includes('agsy_'));
});

test('sync start with agmsgd down says so, never starts an engine itself and exits non-zero', (t) => {
  const root = install(t, 'agmsgd');
  const result = view(root, 'start');
  assert.equal(result.status, 1);
  assert.match(result.stderr, /agmsgd is not running/);
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false);
});

test('remote.sh sync mode reads and writes the mode file, and an unknown value is refused', (t) => {
  const root = install(t, null);
  const sh = (...args) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', ...args], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: 'ready' }), encoding: 'utf8' });
  assert.match(sh('mode').stdout, /Sync mode: standalone/);
  assert.match(sh('mode', 'agmsgd').stdout, /Sync mode: agmsgd/);
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'agmsgd\n');
  assert.match(sh('mode').stdout, /Sync mode: agmsgd/);
  assert.equal(sh('mode', 'both').status, 1);
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'agmsgd\n');
  assert.match(sh('mode', 'standalone').stdout, /standalone/);
});

test('remote.sh sync start|stop|status under agmsgd mode are the views, and never start an engine', (t) => {
  const root = install(t, 'agmsgd');
  writeState(root);
  const sh = (...args) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', ...args], { env: cleanEnv(), encoding: 'utf8' });
  const status = sh('status', 'alpha');
  assert.equal(status.status, 0, status.stderr);
  assert.match(status.stdout, /run by agmsgd/);
  assert.match(sh('start', 'alpha').stdout, /running under agmsgd/);
  writeState(root, { state: 'held', pid: null });
  assert.equal(sh('stop', 'alpha').status, 0);
  assert.ok(existsSync(path.join(root, 'run', 'sync-supervisor', 'alpha.hold')));
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false);
});

test('recording the CA paths writes paths only, skips a relative or odd path, and writes nothing when none is set', (t) => {
  const root = install(t, null);
  const source = readFileSync(path.join(REPO, 'scripts', 'remote.sh'), 'utf8');
  const start = source.indexOf('_remote_record_ca_paths() {');
  const body = source.slice(start, source.indexOf('\n}\n', start) + 3);
  const record = (env) => spawnSync('bash', ['-c', `CONNECTION_ROOT="$1"; ${body}\n_remote_record_ca_paths alpha`, 'bash', root], { env: cleanEnv(env), encoding: 'utf8' });
  const file = path.join(root, 'run', 'remote-sync.alpha.ca.json');
  assert.equal(record({}).status, 0);
  assert.equal(existsSync(file), false);
  assert.equal(record({ CURL_CA_BUNDLE: '/etc/ca/a.pem' }).status, 0);
  assert.deepEqual(JSON.parse(readFileSync(file, 'utf8')), { curl_ca_bundle: '/etc/ca/a.pem', node_extra_ca_certs: '/etc/ca/a.pem' });
  assert.equal(statSync(file).mode & 0o777, 0o600);
  assert.equal(record({ CURL_CA_BUNDLE: '/etc/ca/a.pem', NODE_EXTRA_CA_CERTS: '/etc/ca/b.pem' }).status, 0);
  assert.equal(JSON.parse(readFileSync(file, 'utf8')).node_extra_ca_certs, '/etc/ca/b.pem');
  rmSync(file);
  record({ CURL_CA_BUNDLE: 'relative.pem' });
  assert.equal(existsSync(file), false, 'a relative path is not recorded');
  record({ CURL_CA_BUNDLE: '/etc/ca/"x.pem' });
  assert.equal(existsSync(file), false, 'a quote is not recorded');
});

test('a single backslash in a CA path is not recorded, so the record is never invalid JSON', (t) => {
  const root = install(t, null);
  const source = readFileSync(path.join(REPO, 'scripts', 'remote.sh'), 'utf8');
  const start = source.indexOf('_remote_record_ca_paths() {');
  const body = source.slice(start, source.indexOf('\n}\n', start) + 3);
  spawnSync('bash', ['-c', `CONNECTION_ROOT="$1"; ${body}\n_remote_record_ca_paths alpha`, 'bash', root], { env: cleanEnv({ CURL_CA_BUNDLE: '/etc/ca/a\\z.pem' }), encoding: 'utf8' });
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.ca.json')), false);
});

test('a restart is reported done only for an engine started for that request, never for the old one still running', (t) => {
  const root = install(t, 'agmsgd');
  writeState(root);
  const result = view(root, 'restart');
  assert.equal(result.status, 1, 'no supervisor consumed the request');
  assert.match(result.stderr, /has not started sync/);
});

test('a stop while an engine started outside agmsgd still runs is answered with that fact, not as stopped', (t) => {
  const root = install(t, 'agmsgd');
  writeState(root, { state: 'held_elsewhere', pid: null, reason: 'stop requested, but an engine for this team (pid 777) was started outside agmsgd and is still running; agmsgd does not stop it' });
  const result = view(root, 'stop');
  assert.equal(result.status, 1);
  assert.match(result.stderr, /not stopped:.*pid 777/);
});

test('status shows the engine\'s own latest completed cycle, not the older copy in the supervisor state', (t) => {
  const root = install(t, 'agmsgd');
  writeState(root, { last_progress_at: '2026-12-01T21:13:58.000Z' });
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.cycles.json'), `${JSON.stringify({ type: 'sync_cycle_stamp', first_success_at: '2026-12-01T21:00:00.000Z', last_success_at: '2026-12-01T21:20:07.000Z' })}\n`);
  const result = view(root, 'status');
  assert.match(result.stdout, /last completed cycle 2026-12-01T21:20:07\.000Z/);
  assert.doesNotMatch(result.stdout, /21:13:58/);
});

test('remote.sh status under agmsgd mode reports the agmsgd-run engine and gives no unit advice; standalone keeps the unit advice', (t) => {
  const root = install(t, 'agmsgd');
  const sysctl = path.join(root, 'fake-systemctl');
  // an old unit that is installed but disabled and not running, as after a hand-over
  writeFileSync(sysctl, `#!/bin/sh
case "$*" in
  *show*) printf 'LoadState=loaded\\nActiveState=inactive\\nSubState=dead\\nMainPID=0\\n' ;;
  *) exit 1 ;;
esac
`);
  chmodSync(sysctl, 0o755);
  writeState(root, { pid: 4242 });
  const status = () => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'status', 'alpha'], { env: cleanEnv({ AGMSG_SYSTEMCTL: sysctl }), encoding: 'utf8' });
  const under = status();
  assert.match(under.stdout, /connected \(sync mode agmsgd: agmsgd runs the engine\)/);
  assert.match(under.stdout, /run by agmsgd: state running; pid 4242/);
  assert.doesNotMatch(under.stdout, /systemctl --user restart|engine inactive under systemd/);
  writeFileSync(path.join(root, 'run', 'sync-mode'), 'standalone\n');
  const alone = status();
  assert.match(alone.stdout, /engine inactive under systemd; run: systemctl --user restart agmsg-remote-sync-alpha\.service/);
});

test('status --json under agmsgd mode takes engine_state and engine_pid from the supervisor view and names who runs it; the other keys stay', (t) => {
  const root = install(t, 'agmsgd');
  writeState(root, { state: 'backoff', pid: null });
  const json = () => JSON.parse(spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'status', '--json', 'alpha'], { env: cleanEnv({}), encoding: 'utf8' }).stdout);
  const under = json();
  assert.equal(under.engine_runner, 'agmsgd');
  assert.equal(under.engine_state, 'backoff');
  assert.equal(under.engine_pid, null);
  for (const key of ['local_team', 'endpoint', 'state', 'refusal', 'skipped']) assert.ok(key in under, key);
  writeState(root, { state: 'running', pid: 4242 });
  assert.deepEqual([json().engine_state, json().engine_pid], ['running', 4242]);
  // a state file no live supervisor wrote lately is not reported as running
  writeState(root, { state: 'running', pid: 4242, supervisor_pid: 999999, updated_at: '2020-01-01T00:00:00.000Z' });
  assert.equal(json().engine_state, 'unknown');
  writeFileSync(path.join(root, 'run', 'sync-mode'), 'standalone\n');
  assert.equal(json().engine_runner, 'standalone');
});

test('sync status shows a next try only while the supervisor waits to start the engine, never beside a running one', (t) => {
  const root = install(t, 'agmsgd');
  const later = new Date(Date.now() + 60_000).toISOString();
  writeState(root, { state: 'running', pid: 4242, next_retry_at: later });
  assert.doesNotMatch(view(root, 'status').stdout, /next try/);
  writeState(root, { state: 'backoff', pid: null, next_retry_at: later });
  assert.match(view(root, 'status').stdout, /next try /);
});

test('status and sync status show the endpoint as scheme and host[:port]; the stored path is not printed, json and text, every mode, one team and all', (t) => {
  const root = install(t, 'agmsgd');
  const storedPath = ENDPOINT.split('/t/')[1]; // the path of the fixture's made-up address
  writeState(root, { state: 'running', pid: 4242 });
  const remote = (...args) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), ...args], { env: cleanEnv({}), encoding: 'utf8' });
  const outputs = () => [
    remote('status', '--json', 'alpha'), remote('status', '--json'), remote('status', 'alpha'), remote('status'),
    remote('sync', 'status', 'alpha'),
  ].map(r => `${r.stdout}\n${r.stderr}`);
  const json = JSON.parse(remote('status', '--json', 'alpha').stdout);
  assert.equal(json.endpoint, 'https://cloud.example');
  for (const mode of ['agmsgd', 'standalone']) {
    writeFileSync(path.join(root, 'run', 'sync-mode'), `${mode}\n`);
    for (const out of outputs()) assert.ok(!out.includes('agsy_') && !out.includes(storedPath), `${mode}: the stored path was printed`);
  }
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.mode'), 'fetch\nfrom-now\n');
  for (const out of outputs()) assert.ok(!out.includes('agsy_') && !out.includes(storedPath), 'fetch: the stored path was printed');
  assert.equal(JSON.parse(remote('status', '--json', 'alpha').stdout).sync_mode, 'fetch');
});

test('a fresh `sync mode standalone` process reads the mode from the file: it waits for agmsgd to end its engine, then starts the replacement', (t) => {
  const root = install(t, 'agmsgd');
  const old = fakeEngine(root, t);
  // agmsgd ends its engine on its next poll: here the old engine goes a moment after the switch begins.
  spawn('sh', ['-c', `sleep 2; kill ${old.pid}`], { detached: true, stdio: 'ignore' }).unref();
  const node = fakeNode(root, t);
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'standalone'], { env: cleanEnv({ AGMSG_NODE: node, AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /alpha: its sync engine is running \(standalone\)/);
  assert.doesNotMatch(result.stdout, /an engine is still running/);
});

test('session-start autostart under agmsgd mode starts nothing and says so only when agmsgd is down', (t) => {
  const root = install(t, 'agmsgd');
  const run = (health) => spawnSync('bash', ['-c', `. "${root}/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "${root}/scripts/remote.sh" alpha`], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: health }), encoding: 'utf8' });
  // the helper reads real daemon state; with no install.db that is not "ready"
  const down = run('ready');
  assert.match(down.stdout, /sync mode is agmsgd but agmsgd is not running/);
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false);
});

// The minimal install.db the daemon state reader asks: intent, owner, meta.
function writeDaemonState(root, desired, ownerState) {
  const db = path.join(root, 'run', 'install.db');
  const sql = `CREATE TABLE IF NOT EXISTS daemon_intent(desired TEXT); CREATE TABLE IF NOT EXISTS daemon_owner(state TEXT, executor_pid INTEGER, executor_boot_id TEXT, executor_started_at TEXT, last_end_at TEXT, started_at TEXT, last_end_reason TEXT);
CREATE TABLE IF NOT EXISTS meta(node_path TEXT); CREATE TABLE IF NOT EXISTS daemon_start_attempts(at TEXT, reason TEXT);
DELETE FROM daemon_intent; DELETE FROM daemon_owner; DELETE FROM meta;
INSERT INTO daemon_intent VALUES('${desired}'); INSERT INTO daemon_owner(state) VALUES('${ownerState}'); INSERT INTO meta VALUES('-');`;
  const r = spawnSync('sqlite3', [db, sql], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
}

test('session-start under agmsgd mode starts agmsgd again when it was turned on and is down, and says how to keep it', async (t) => {
  const root = install(t, 'agmsgd');
  writeDaemonState(root, 'on', 'none');
  const marker = path.join(root, 'started');
  const stub = path.join(root, 'start-stub.sh');
  writeFileSync(stub, `#!/bin/sh\n: > "${marker}"\n`, { mode: 0o755 });
  const run = () => spawnSync('bash', ['-c', `. "${root}/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "${root}/scripts/remote.sh" alpha`], { env: cleanEnv({ AGMSG_TEST_SESSION_DAEMON_START: stub }), encoding: 'utf8' });
  const first = run();
  assert.match(first.stdout, /agmsgd was not running; it is being started now/);
  assert.match(first.stdout, /agmsg daemon enable/);
  for (let i = 0; i < 50 && !existsSync(marker); i++) await new Promise(r => setTimeout(r, 100));
  assert.ok(existsSync(marker), 'the start ran');
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false, 'no engine is started here');
  const second = run();
  assert.match(second.stdout, /being started now/);
  assert.doesNotMatch(second.stdout, /daemon enable/, 'the enable line is said once per install');
});

test('session-start under agmsgd mode leaves agmsgd that was turned off, or never on, as it is', (t) => {
  const root = install(t, 'agmsgd');
  const marker = path.join(root, 'started');
  const stub = path.join(root, 'start-stub.sh');
  writeFileSync(stub, `#!/bin/sh\n: > "${marker}"\n`, { mode: 0o755 });
  for (const desired of ['off', 'unset']) {
    writeDaemonState(root, desired, 'none');
    const out = spawnSync('bash', ['-c', `. "${root}/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "${root}/scripts/remote.sh" alpha`], { env: cleanEnv({ AGMSG_TEST_SESSION_DAEMON_START: stub }), encoding: 'utf8' });
    assert.match(out.stdout, /sync mode is agmsgd but agmsgd is not running/, desired);
  }
  spawnSync('sleep', ['0.5']);
  assert.equal(existsSync(marker), false, 'nothing was started');
});

test('session-start under agmsgd mode does not call a state it cannot read down, and starts nothing for it', (t) => {
  const root = install(t, 'agmsgd');
  writeDaemonState(root, 'on', 'none');
  const marker = path.join(root, 'started');
  const stub = path.join(root, 'start-stub.sh');
  writeFileSync(stub, `#!/bin/sh\n: > "${marker}"\n`, { mode: 0o755 });
  const out = spawnSync('bash', ['-c', `. "${root}/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "${root}/scripts/remote.sh" alpha`],
    { env: cleanEnv({ AGMSG_TEST_SESSION_DAEMON_START: stub, AGMSG_TEST_SESSION_DAEMON_HEALTH: 'unchecked' }), encoding: 'utf8' });
  assert.doesNotMatch(out.stdout, /being started|not running/);
  spawnSync('sleep', ['0.5']);
  assert.equal(existsSync(marker), false, 'nothing was started');
});

test('the installer picks the sync mode: agmsgd for a new install with nothing connected, standalone for an existing one, nothing for an update with nothing connected, and it says which', (t) => {
  const source = readFileSync(path.join(REPO, 'install.sh'), 'utf8');
  const start = source.indexOf('agmsg_install_pin_sync_mode() {');
  const body = source.slice(start, source.indexOf('\n}\n', start) + 3);
  assert.ok(/agmsg_install_pin_sync_mode "\$SKILL_DIR" update\n[\s\S]*?\n\s+agmsg_install_restart_daemon "\$SKILL_DIR"\n/.test(source), 'called on the --update path');
  assert.ok(/agmsg_install_pin_sync_mode "\$SKILL_DIR" fresh\n[^\n]*\n\n# --- Done ---/.test(source), 'called on the fresh path');
  const home = mkdtempSync(path.join(tmpdir(), 'agmsg-home-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const pin = (dir, kind, homeDir = home) => spawnSync('bash', ['-c', `${body}\nagmsg_install_pin_sync_mode "$1" "$2"`, 'bash', dir, kind], { env: cleanEnv({ HOME: homeDir, CODEX_HOME: path.join(homeDir, '.codex') }), encoding: 'utf8' });
  const modeOf = (dir) => { try { return readFileSync(path.join(dir, 'run', 'sync-mode'), 'utf8').trim(); } catch { return null; } };
  const bare = () => { const d = mkdtempSync(path.join(tmpdir(), 'agmsg-bare-')); t.after(() => rmSync(d, { recursive: true, force: true })); return d; };

  // new install, nothing connected -> agmsgd, said
  let dir = bare();
  let out = pin(dir, 'fresh');
  assert.equal(modeOf(dir), 'agmsgd');
  assert.match(out.stdout, /sync mode: agmsgd \(new install/);
  // a team that is joined locally but not connected to a server does not count as connected
  dir = bare();
  mkdirSync(path.join(dir, 'teams', 'local'), { recursive: true });
  writeFileSync(path.join(dir, 'teams', 'local', 'config.json'), JSON.stringify({ name: 'local', remote_binding: { connected_at: null } }));
  pin(dir, 'fresh');
  assert.equal(modeOf(dir), 'agmsgd');
  // existing install (a connected team; no engine is running in this test, like after a reboot) -> standalone
  dir = install(t, null);
  out = pin(dir, 'fresh');
  assert.equal(modeOf(dir), 'standalone');
  assert.match(out.stdout, /sync mode: standalone \(this install already syncs a team/);
  dir = install(t, null);
  pin(dir, 'update');
  assert.equal(modeOf(dir), 'standalone');
  // one of our systemd units alone also marks an existing install
  const unitHome = mkdtempSync(path.join(tmpdir(), 'agmsg-unithome-'));
  t.after(() => rmSync(unitHome, { recursive: true, force: true }));
  mkdirSync(path.join(unitHome, '.config', 'systemd', 'user'), { recursive: true });
  writeFileSync(path.join(unitHome, '.config', 'systemd', 'user', 'agmsg-remote-sync-alpha.service'), '[Service]\n');
  dir = bare();
  pin(dir, 'fresh', unitHome);
  assert.equal(modeOf(dir), 'standalone');
  // an update with nothing connected writes nothing and says so
  dir = bare();
  out = pin(dir, 'update');
  assert.equal(modeOf(dir), null);
  assert.match(out.stdout, /sync mode: not set/);
  // an existing choice is kept, whatever it is
  dir = install(t, 'agmsgd');
  out = pin(dir, 'update');
  assert.equal(modeOf(dir), 'agmsgd');
  assert.match(out.stdout, /sync mode: agmsgd \(kept as it was\)/);
});

// ---- hand-over ----

function fakeSystemctl(root, { unit = false } = {}) {
  // By default no unit exists (LoadState=not-found); with { unit: true } there is an inactive one the
  // user wrote. The hand-over must never disable or stop it.
  const file = path.join(root, 'fake-systemctl');
  if (!unit) writeFileSync(path.join(root, 'unit-gone'), '');
  writeFileSync(file, `#!/bin/sh
echo "$@" >> "${root}/systemctl.log"
case "$*" in
  *show*) [ -f "${root}/unit-gone" ] && printf 'LoadState=not-found\\n' || printf 'LoadState=loaded\\nActiveState=inactive\\nSubState=dead\\nMainPID=0\\n' ;;
  *is-enabled*|*is-active*) [ -f "${root}/disabled" ] && exit 1; exit 0 ;;
  *disable*) : > "${root}/disabled"; exit 0 ;;
esac
`);
  chmodSync(file, 0o755);
  return file;
}
// Started through a shell that exits at once, so the engine is reparented and reaped by
// init: a child of this test process would stay a zombie that still answers signal 0.
function orphan(script, t) {
  const out = spawnSync('sh', ['-c', `"${process.execPath}" "${script}" run --team alpha >/dev/null 2>&1 </dev/null & echo $!`], { encoding: 'utf8' });
  const pid = Number.parseInt(out.stdout.trim(), 10);
  // The pid is only ever signalled while its command line still names this fixture's script:
  // a pid that ended and was reused by someone else's process is left alone.
  t.after(() => {
    const command = spawnSync('ps', ['-o', 'command=', '-p', String(pid)], { encoding: 'utf8' }).stdout;
    if (command.includes(script) && command.includes(' run --team alpha')) { try { process.kill(pid, 'SIGKILL'); } catch { /* gone */ } }
  });
  return { pid };
}
// An engine the pidfile names, whose command line matches what the stop path checks.
function fakeEngine(root, t) {
  const script = path.join(root, 'scripts', 'internal', 'remote-sync.mjs'); // the copy in this throwaway install
  writeFileSync(script, 'setInterval(() => {}, 1000);\n');
  const child = orphan(script, t);
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.pid'), `${child.pid}\n`);
  return child;
}
// A node that only waits (what an engine start runs under in these tests), and the cleanup of the engine
// it leaves: only a pid whose command line names this test's own install is ever signalled.
function fakeNode(root, t) {
  const file = path.join(root, 'fake-node');
  writeFileSync(file, '#!/bin/bash\nif [ "${1:-}" = "--version" ]; then echo v23.0.0; exit 0; fi\necho "{\\"event\\":\\"capabilities\\",\\"startup_nonce\\":\\"${AGMSG_SYNC_START_NONCE:-}\\"}"\ntrap "exit 0" TERM INT\nwhile :; do sleep 1; done\n', { mode: 0o755 });
  // Ended with the test: any process whose command line names this test's own unique install
  // directory, found by listing the process table (the install is removed by its own hook first).
  t.after(() => {
    const table = spawnSync('ps', ['-axo', 'pid=,command='], { encoding: 'utf8' }).stdout.split('\n');
    for (const line of table) {
      const match = /^\s*(\d+)\s+(.*)$/u.exec(line);
      if (match && match[2].includes(root) && Number(match[1]) !== process.pid) { try { process.kill(Number(match[1]), 'SIGTERM'); } catch { /* gone */ } }
    }
  });
  return file;
}
const handover = (root, env = {}) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'handover', '--team', 'alpha'], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: 'ready', ...env }), encoding: 'utf8' });

test('hand-over ends the running engine through the stop path and records done; running it again is a no-op', (t) => {
  const root = install(t, 'agmsgd');
  const child = fakeEngine(root, t);
  const first = handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root) });
  assert.equal(first.status, 0, first.stderr);
  assert.match(first.stdout, /Hand-over for 'alpha' is done/);
  assert.throws(() => process.kill(child.pid, 0), 'the old engine is gone');
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false);
  const record = JSON.parse(readFileSync(path.join(root, 'run', 'sync-handover', 'alpha.json'), 'utf8'));
  assert.equal(record.state, 'done');
  assert.equal(statSync(path.join(root, 'run', 'sync-handover', 'alpha.json')).mode & 0o777, 0o600);
  assert.equal(handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root) }).status, 0);
});

test('a systemd unit the user wrote is never disabled or stopped: the team stays as it is and the line says how to hand it over later', (t) => {
  const root = install(t, 'agmsgd');
  const child = fakeEngine(root, t);
  const sysctl = fakeSystemctl(root, { unit: true });
  const result = handover(root, { AGMSG_SYSTEMCTL: sysctl });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /alpha: stays under your own systemd unit agmsg-remote-sync-alpha\.service \(not touched\)/);
  assert.match(result.stdout, /disable that unit, then run: remote\.sh sync mode agmsgd/);
  assert.doesNotThrow(() => process.kill(child.pid, 0), 'the engine keeps serving');
  assert.doesNotMatch(readFileSync(path.join(root, 'systemctl.log'), 'utf8'), /disable|stop|kill/, 'no systemctl call changes the unit');
  assert.equal(existsSync(path.join(root, 'run', 'sync-handover', 'alpha.json')), false, 'nothing is recorded for a team left alone');
});

test('an engine the pidfile does not name (cron, a script) is left running and named, with how to hand it over later', (t) => {
  const root = install(t, 'agmsgd');
  // this install's engine script, replaced by a stub that only waits (the install is a throwaway copy)
  const script = path.join(root, 'scripts', 'internal', 'remote-sync.mjs');
  writeFileSync(script, 'setInterval(() => {}, 1000);\n');
  const foreign = orphan(script, t);
  const result = handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root) });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, new RegExp(`an engine you started yourself \\(pid ${foreign.pid}\\) keeps running`));
  assert.match(result.stdout, /stop what starts it .* then run: remote\.sh sync mode agmsgd/);
  assert.doesNotThrow(() => process.kill(foreign.pid, 0), 'not killed');
  assert.equal(JSON.parse(readFileSync(path.join(root, 'run', 'sync-handover', 'alpha.json'), 'utf8')).state, 'left');
});

// A stand-in engine whose command line is `<node> <script> <args...>`, not a child of this test.
function orphanWith(script, args, t) {
  const out = spawnSync('sh', ['-c', `"${process.execPath}" "${script}" ${args} >/dev/null 2>&1 </dev/null & echo $!`], { encoding: 'utf8' });
  const pid = Number.parseInt(out.stdout.trim(), 10);
  t.after(() => {
    const command = spawnSync('ps', ['-o', 'command=', '-p', String(pid)], { encoding: 'utf8' }).stdout;
    if (command.includes(script)) { try { process.kill(pid, 'SIGKILL'); } catch { /* gone */ } }
  });
  return { pid };
}

test('the engine of this install is found wherever --team sits among its options, and by --team=<team>', (t) => {
  for (const args of ['run --team alpha --interval 5', 'run --limit 10 --team alpha', 'run --team=alpha']) {
    const root = install(t, 'agmsgd');
    const script = path.join(root, 'scripts', 'internal', 'remote-sync.mjs');
    writeFileSync(script, 'setInterval(() => {}, 1000);\n');
    const foreign = orphanWith(script, args, t);
    const result = handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root) });
    assert.match(result.stdout, new RegExp(`an engine you started yourself \\(pid ${foreign.pid}\\) keeps running`), args);
  }
});

test('a team name is compared as text: an engine for "axb" is not an engine for "a.b"', (t) => {
  const root = install(t, 'agmsgd');
  // the team of this run is named with a dot; the other engine's team differs only where the dot is
  mkdirSync(path.join(root, 'teams', 'a.b'), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'a.b', 'config.json'), JSON.stringify({ name: 'a.b', remote_binding: { endpoint: ENDPOINT, connected_at: '2026-11-30T00:00:00Z', disconnected_at: null } }));
  const script = path.join(root, 'scripts', 'internal', 'remote-sync.mjs');
  writeFileSync(script, 'setInterval(() => {}, 1000);\n');
  orphanWith(script, 'run --team axb', t);
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'handover', '--team', 'a.b'], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: 'ready', AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.doesNotMatch(result.stdout, /an engine you started yourself/);
});

test('an install whose path merely contains this one\'s is not this install', (t) => {
  const root = install(t, 'agmsgd');
  const similar = `${root}-copy`;
  mkdirSync(path.join(similar, 'scripts', 'internal'), { recursive: true });
  t.after(() => rmSync(similar, { recursive: true, force: true }));
  const otherScript = path.join(similar, 'scripts', 'internal', 'remote-sync.mjs');
  writeFileSync(otherScript, 'setInterval(() => {}, 1000);\n');
  orphanWith(otherScript, 'run --team alpha', t);
  const result = handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root) });
  assert.doesNotMatch(result.stdout, /an engine you started yourself/);
});

test('sync mode agmsgd: when the mode file cannot be written, the engines the hand-over stopped are started again and said', (t) => {
  const root = install(t, 'standalone');
  const child = fakeEngine(root, t);
  const node = fakeNode(root, t);
  const bin = mkdtempSync(path.join(tmpdir(), 'agmsg-mvstub-'));
  t.after(() => rmSync(bin, { recursive: true, force: true }));
  writeFileSync(path.join(bin, 'mv'), '#!/bin/bash\nfor last; do :; done\ncase "$last" in */run/sync-mode) exit 1 ;; esac\nexec /bin/mv "$@"\n', { mode: 0o755 });
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'agmsgd'], { env: cleanEnv({ PATH: `${bin}:${process.env.PATH}`, AGMSG_NODE: node, AGMSG_TEST_DAEMON_HEALTH: 'ready', AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /could not write the sync mode/);
  assert.match(result.stderr, /alpha: its sync engine is running \(standalone\)/, 'the stopped team is started again, and its state is said');
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'standalone\n');
  assert.throws(() => process.kill(child.pid, 0), 'the old engine was ended by the hand-over');
});

test('a failing team mid-hand-over: every team already stopped is started again (the rollback is shared by the manual command and the update)', (t) => {
  const root = install(t, 'standalone');
  mkdirSync(path.join(root, 'teams', 'zeta'), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'zeta', 'config.json'), JSON.stringify({ name: 'zeta', remote_binding: { endpoint: ENDPOINT, connected_at: '2026-11-30T00:00:00Z', disconnected_at: null } }));
  const child = fakeEngine(root, t);          // alpha: handed over first
  const node = fakeNode(root, t);
  const bin = mkdtempSync(path.join(tmpdir(), 'agmsg-mvstub-'));
  t.after(() => rmSync(bin, { recursive: true, force: true }));
  // zeta's hand-over record cannot be written: it fails after alpha's engine has been stopped
  writeFileSync(path.join(bin, 'mv'), '#!/bin/bash\nfor last; do :; done\ncase "$last" in */sync-handover/zeta.json) exit 1 ;; esac\nexec /bin/mv "$@"\n', { mode: 0o755 });
  // zeta needs a running engine for the failure to matter: its record is written before the stop
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'agmsgd'], { env: cleanEnv({ PATH: `${bin}:${process.env.PATH}`, AGMSG_NODE: node, AGMSG_TEST_DAEMON_HEALTH: 'ready', AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /sync mode stays standalone/);
  assert.match(result.stderr, /alpha: its sync engine is running \(standalone\)/, 'alpha was stopped first and is started again');
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'standalone\n');
  assert.throws(() => process.kill(child.pid, 0), 'alpha\'s old engine is gone');
  // alpha is standalone again: its record says so, not that the hand-over is done or pending
  assert.match(readFileSync(path.join(root, 'run', 'sync-handover', 'alpha.json'), 'utf8'), /"state":"reverted"/);
});

test('an engine for a team of the same name in ANOTHER install is not this install\'s foreign engine', (t) => {
  const root = install(t, 'agmsgd');
  const otherScript = path.join(root, 'other-install', 'scripts', 'internal', 'remote-sync.mjs');
  mkdirSync(path.dirname(otherScript), { recursive: true });
  writeFileSync(otherScript, 'setInterval(() => {}, 1000);\n');
  const other = orphan(otherScript, t);
  const result = handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root) });
  assert.doesNotMatch(result.stdout, /an engine you started yourself/);
  assert.doesNotThrow(() => process.kill(other.pid, 0), 'the other install\'s engine is not touched');
});

test('sync mode agmsgd runs the hand-over for connected teams; mode standalone does not touch engines', (t) => {
  const root = install(t, null);
  const child = fakeEngine(root, t);
  const sh = (...args) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', ...args], { env: cleanEnv({ AGMSG_SYSTEMCTL: fakeSystemctl(root), AGMSG_TEST_DAEMON_HEALTH: 'ready' }), encoding: 'utf8' });
  assert.equal(sh('mode', 'standalone').status, 0);
  assert.doesNotThrow(() => process.kill(child.pid, 0));
  const result = sh('mode', 'agmsgd');
  assert.match(result.stdout, /Sync mode: agmsgd/);
  assert.match(result.stdout, /Hand-over for 'alpha' is done/);
  assert.throws(() => process.kill(child.pid, 0));
});

test('the hand-over does not begin when agmsgd is not running: no engine touched, mode unchanged', (t) => {
  const root = install(t, null);
  const child = fakeEngine(root, t);
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'agmsgd'], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: 'stopped', AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /agmsgd is not running.*no engine was touched/);
  assert.match(result.stderr, /agmsg daemon start/);
  assert.doesNotThrow(() => process.kill(child.pid, 0));
  assert.equal(existsSync(path.join(root, 'run', 'sync-mode')), false);
  assert.equal(existsSync(path.join(root, 'run', 'sync-handover')), false);
});

test('a team with an engine the user started is left as it is and the switch to agmsgd still completes, naming that team', (t) => {
  const root = install(t, 'standalone');
  const script = path.join(root, 'scripts', 'internal', 'remote-sync.mjs');
  writeFileSync(script, 'setInterval(() => {}, 1000);\n');
  const foreign = orphan(script, t);
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'agmsgd'], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: 'ready', AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /alpha: an engine you started yourself/);
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'agmsgd\n');
  assert.doesNotThrow(() => process.kill(foreign.pid, 0));
});

test('sync mode standalone: when the choice cannot be recorded the engines are still started again, and the command ends non-zero', (t) => {
  const root = install(t, 'agmsgd');
  mkdirSync(path.join(root, 'run', 'sync-mode-chosen'));   // a directory where the marker file goes: the write fails
  const node = fakeNode(root, t);
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'standalone'], { env: cleanEnv({ AGMSG_NODE: node, AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /the choice could not be recorded/);
  assert.match(result.stdout, /alpha: its sync engine is running \(standalone\)/, 'sync keeps running');
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'standalone\n');
});

test('the engine match reads a command line as text: a spaced install path matches, a glob character is only itself, other teams and options do not', () => {
  const source = readFileSync(path.join(REPO, 'scripts', 'remote.sh'), 'utf8');
  const start = source.indexOf('_remote_cmdline_is_engine_of() {');
  const body = source.slice(start, source.indexOf('\n}\n', start) + 3);
  const match = (command, script, team) => spawnSync('bash', ['-c', `${body}\n_remote_cmdline_is_engine_of "$1" "$2" "$3"`, 'bash', command, script, team], { env: cleanEnv({}), encoding: 'utf8' }).status === 0;
  const spaced = '/Users/some one/.agents/skills/agmsg/scripts/internal/remote-sync.mjs';
  assert.ok(match(`/usr/bin/node ${spaced} run --team alpha`, spaced, 'alpha'), 'a path with spaces');
  assert.ok(match(`/usr/bin/node ${spaced} run --interval 5 --team=alpha --verbose`, spaced, 'alpha'), '--team= among other options');
  assert.ok(!match(`/usr/bin/node ${spaced} run --team alphabet`, spaced, 'alpha'), 'a longer team name');
  assert.ok(!match(`/usr/bin/node ${spaced}-copy run --team alpha`, spaced, 'alpha'), 'a similar path');
  assert.ok(!match(`/usr/bin/node /other/remote-sync.mjs run --team alpha`, spaced, 'alpha'), 'another install');
  const glob = '/tmp/in*stall/scripts/internal/remote-sync.mjs';
  assert.ok(match(`/usr/bin/node ${glob} run --team alpha`, glob, 'alpha'), 'a glob character in the path is literal');
  assert.ok(!match('/usr/bin/node /tmp/inXstall/scripts/internal/remote-sync.mjs run --team alpha', glob, 'alpha'), 'and matches nothing else');
  assert.ok(!match(`/usr/bin/node ${spaced} run --team *`, spaced, 'alpha'), 'a glob in an argument is not a team');
  assert.ok(match(`/usr/bin/node ${spaced} run --team a.b`, spaced, 'a.b'), 'a dot is a dot');
  assert.ok(!match(`/usr/bin/node ${spaced} run --team axb`, spaced, 'a.b'));
});

test('sync mode standalone starts the engines agmsg ran and says per team what runs; a stopped-on-request team stays stopped; a user unit is not touched', (t) => {
  const root = install(t, 'agmsgd');
  mkdirSync(path.join(root, 'teams', 'beta'), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'beta', 'config.json'), JSON.stringify({ name: 'beta', remote_binding: { endpoint: ENDPOINT, connected_at: '2026-11-30T00:00:00Z', disconnected_at: null } }));
  mkdirSync(path.join(root, 'run', 'sync-supervisor'), { recursive: true });
  writeFileSync(path.join(root, 'run', 'sync-supervisor', 'beta.hold'), 'x\n');
  const node = fakeNode(root, t);
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'standalone'], { env: cleanEnv({ AGMSG_NODE: node, AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /alpha: its sync engine is running \(standalone\)/);
  assert.match(result.stdout, /beta: stopped on request/);
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'standalone\n');
});

test('session-start autostart under agmsgd mode starts nothing and says so only when agmsgd is down', (t) => {
  const root = install(t, 'agmsgd');
  const run = (health) => spawnSync('bash', ['-c', `. "${root}/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "${root}/scripts/remote.sh" alpha`], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: health }), encoding: 'utf8' });
  // the helper reads real daemon state; with no install.db that is not "ready"
  const down = run('ready');
  assert.match(down.stdout, /sync mode is agmsgd but agmsgd is not running/);
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false);
});

test('a hand-over whose record cannot be written changes nothing', (t) => {
  const root = install(t, 'agmsgd');
  const child = fakeEngine(root, t);
  writeFileSync(path.join(root, 'run', 'sync-handover'), 'not a directory\n');
  const result = handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root) });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /did not (begin|stop the engine).*nothing/);
  assert.doesNotThrow(() => process.kill(child.pid, 0), 'the engine keeps serving');
  assert.equal(existsSync(path.join(root, 'disabled')), false, 'the launcher was not touched');
});

test('a record that cannot be marked reverted is named with the way to retry, and the switch to standalone stands', (t) => {
  const root = install(t, 'agmsgd');
  const env = { AGMSG_TEST_DAEMON_HEALTH: 'ready', AGMSG_SYSTEMCTL: fakeSystemctl(root), AGMSG_NODE: fakeNode(root, t) };
  assert.equal(handover(root, env).status, 0);
  const dir = path.join(root, 'run', 'sync-handover');
  chmodSync(dir, 0o500);
  const back = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'mode', 'standalone'], { env: cleanEnv(env), encoding: 'utf8' });
  chmodSync(dir, 0o700);
  assert.notEqual(back.status, 0);
  assert.match(back.stdout, /Sync mode: standalone/);
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'standalone\n');
  assert.match(back.stderr, /alpha\.json could not be marked reverted/);
  assert.match(back.stderr, /remote\.sh sync mode standalone/);
  assert.equal(JSON.parse(readFileSync(path.join(dir, 'alpha.json'), 'utf8')).state, 'done');
});

test('sync handover in standalone mode is refused before anything is stopped', (t) => {
  const root = install(t, 'standalone');
  const child = fakeEngine(root, t);
  const result = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'handover', '--team', 'alpha'], { env: cleanEnv({ AGMSG_TEST_DAEMON_HEALTH: 'ready', AGMSG_SYSTEMCTL: fakeSystemctl(root) }), encoding: 'utf8' });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /refused in standalone mode; nothing was stopped/);
  assert.doesNotThrow(() => process.kill(child.pid, 0));
});

function health(t, mode, { desired, healthy, startFails = false, lateState = false }) {
  const root = install(t, mode);
  writeFileSync(path.join(root, 'run', 'h-desired'), desired);
  writeFileSync(path.join(root, 'run', 'h-health'), healthy);
  writeFileSync(path.join(root, 'scripts', 'lib', 'daemon-state.sh'),
    'agmsg_daemon_read_state() { AGMSGD_DESIRED="$(cat "$SKILL_DIR/run/h-desired")"; AGMSGD_HEALTH="$(cat "$SKILL_DIR/run/h-health")"; AGMSGD_REASON=""; }\n');
  const stateJson = JSON.stringify({ type: 'sync_supervisor_state', team: 'alpha', state: 'running', reason: '', pid: 4242, supervisor_pid: process.pid, restarts: 1, failures: 0, next_retry_at: null, last_progress_at: null });
  writeFileSync(path.join(root, 'scripts', 'daemon.sh'), startFails
    ? 'echo "no usable Node found" >&2\necho start >> "$(dirname "$0")/../run/daemon-start.log"\nexit 1\n'
    : lateState ? `echo start >> "$(dirname "$0")/../run/daemon-start.log"\nR="$(dirname "$0")/../run"\nmkdir -p "$R/sync-supervisor"\n( sleep 2; printf '%s\\n' '${stateJson.replace('}', ',"updated_at":"NOW"}')}' | sed "s/NOW/$(date -u +%Y-%m-%dT%H:%M:%S.000Z)/" > "$R/sync-supervisor/alpha.json" ) >/dev/null 2>&1 &\n`
    : `echo start >> "$(dirname "$0")/../run/daemon-start.log"\nmkdir -p "$(dirname "$0")/../run/sync-supervisor"\nprintf '%s\\n' '${stateJson.replace('}', ',"updated_at":"NOW"}')}' | sed "s/NOW/$(date -u +%Y-%m-%dT%H:%M:%S.000Z)/" > "$(dirname "$0")/../run/sync-supervisor/alpha.json"\n`);
  return root;
}

test('the update reads the real `remote.sh status` output: a team agmsgd runs, or an engine the user started holds, is up; a refused one is not', (t) => {
  const source = readFileSync(path.join(REPO, 'install.sh'), 'utf8');
  const start = source.indexOf('agmsg_install_teams_up() {');
  const body = source.slice(start, source.indexOf('\n}\n', start) + 3);
  for (const [patch, up] of [[{ state: 'running' }, true], [{ state: 'held_elsewhere', reason: 'an engine started outside agmsgd' }, true], [{ state: 'refused', reason: 'why' }, false]]) {
    const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
    writeState(root, patch);
    const out = spawnSync('bash', ['-c', `${body}\nagmsg_install_teams_up "$1"`, 'bash', root], { env: cleanEnv({}), encoding: 'utf8' });
    assert.equal(out.stdout.trim(), up ? 'alpha' : '', `${patch.state}: ${out.stdout}${out.stderr}`);
  }
});

// --- the restart helper of an update must end on agmsgd's answer, and say down only when it is ---------
//
// An update stands the old engine down, and that OLD engine starts a detached helper with its own
// script, which stays as it was written: for an update from 1.9.x it is the 1.9.6 script, kept
// verbatim in tests/fixtures. It stops on "started" or on "already ... running" under another pid and
// otherwise writes a down record after its last attempt. So what `remote.sh sync start` answers for an
// agmsgd team has to be a line that script accepts.
const HELPER_196 = readFileSync(path.join(REPO, 'tests', 'fixtures', 'stand-down-restart-helper-1.9.6.sh'), 'utf8');
const downRecords = (root) => {
  const dir = path.join(root, 'run', 'down');
  return existsSync(dir) ? readdirSync(dir).filter((name) => name.startsWith('sync.')) : [];
};
function runHelper(root, args, timeout = 60000) {
  return spawnSync('bash', args, { encoding: 'utf8', timeout, env: cleanEnv({ AGMSG_SYNC_CONNECTION_DIR: root }) });
}
function helper196(root) {
  return ['-c', HELPER_196, 'bash', path.join(root, 'scripts', 'remote.sh'), 'alpha', '0', '0', '0'];
}

test('the 1.9.6 restart helper, started by the old engine, ends on the real answer of sync start under agmsgd and writes no down record', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.pid'), '111\n');   // the predecessor
  writeState(root);                                                           // agmsgd runs the team, pid 4242
  const answer = spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'start', 'alpha'], { env: cleanEnv(), encoding: 'utf8' });
  assert.equal(answer.status, 0, answer.stderr);
  assert.match(answer.stdout, /already running under agmsgd \(pid 4242\)/);
  const result = runHelper(root, helper196(root));
  assert.equal(result.status, 0, `the helper must stop at the first attempt: ${result.stdout}${result.stderr}`);
  assert.deepEqual(downRecords(root), [], 'agmsgd runs the engine, so nothing is down');
});

test('the 1.9.6 restart helper still writes the down record when agmsgd cannot be started', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'stopped', startFails: true });
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.pid'), '111\n');
  const result = runHelper(root, helper196(root));
  assert.equal(result.status, 1, 'every attempt failed');
  const records = downRecords(root);
  assert.equal(records.length, 1, 'the one real down record');
  const record = JSON.parse(readFileSync(path.join(root, 'run', 'down', records[0]), 'utf8'));
  assert.equal(record.state, 'down');
  assert.match(record.recovery, /sync start alpha/);
});

test('the current restart helper ends on either wording of the agmsgd answer, and on a restart answer', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  const fake = path.join(root, 'scripts', 'remote.sh');
  for (const line of ["Sync for 'alpha' is already running under agmsgd (pid 4242).", "Sync for 'alpha' is running under agmsgd (pid 4242)."]) {
    writeFileSync(fake, `#!/usr/bin/env bash\necho ${JSON.stringify(line)}\n`, { mode: 0o755 });
    const result = runHelper(root, standDownRestartArgs('alpha', path.join(root, 'scripts'), [0, 0, 0]));
    assert.equal(result.status, 0, `${line}: ${result.stderr}`);
    assert.deepEqual(downRecords(root), [], line);
  }
});

test('the wording of sync start under agmsgd is the one the 1.9.6 helper reads; a restart keeps its own', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(root);
  const started = view(root, 'start');
  assert.match(started.stdout, /^Sync for 'alpha' is already running under agmsgd \(pid 4242\)\.$/m);
  // the 1.9.6 pattern, read straight from the fixture
  assert.match(HELPER_196, /\*already\*running\*\) case "\$out" in \*"pid \$old\)"\*\) ;; \*\) note_up; exit 0/);
  assert.match(started.stdout, /already.*running/);
});
