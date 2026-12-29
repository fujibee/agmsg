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
function conditionalWake(root) {
  return spawnSync(process.execPath, [path.join(root, 'scripts/internal/sync-view.mjs'),
    'request-restart', 'alpha', '--if-not-running'], { env: cleanEnv(), encoding: 'utf8' });
}
function writeState(root, patch = {}) {
  mkdirSync(path.join(root, 'run', 'sync-supervisor'), { recursive: true });
  writeFileSync(path.join(root, 'run', 'sync-supervisor', 'alpha.json'), `${JSON.stringify({
    type: 'sync_supervisor_state', team: 'alpha', state: 'running', reason: '', pid: 4242, started_at: new Date().toISOString(),
    restarts: 1, failures: 0, next_retry_at: null, last_progress_at: null, updated_at: new Date().toISOString(), supervisor_pid: process.pid, ...patch,
  })}\n`);
}

// ---- agmsgd up / down / turned off, against sync start, sync stop and a hand-started run ----

// A copied install whose daemon-state reader and daemon.sh are stubs, so "up", "down" and "off"
// are what a test says they are: the stub reader answers from run/h-desired and run/h-health, and
// the stub `daemon.sh start` records the call and (unless told to fail) writes a fresh state file
// the way a starting agmsgd would for the team.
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
const remote = (root, ...args) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', ...args], { env: cleanEnv({ AGMSG_TEST_DAEMON_OFFER: 'agmsgd=on' }), encoding: 'utf8' });
const daemonStarts = (root) => existsSync(path.join(root, 'run', 'daemon-start.log')) ? readFileSync(path.join(root, 'run', 'daemon-start.log'), 'utf8').trim().split('\n').length : 0;

// A stand-in for an engine started by hand: a long-lived process whose command line names this
// install's engine script, with its pidfile.
function foreignEngine(t, root) {
  // Started through a shell that exits, so it is not this test's child (an ended child of a
  // process blocked in spawnSync stays a zombie, which still answers kill -0).
  const out = spawnSync('bash', ['-c', '"$0" -e "setInterval(() => {}, 1000)" "$1" run --team alpha >/dev/null 2>&1 & echo $!', process.execPath, path.join(root, 'scripts', 'internal', 'remote-sync.mjs')], { encoding: 'utf8' });
  const child = { pid: Number(out.stdout.trim()) };
  t.after(() => { try { process.kill(child.pid, 'SIGKILL'); } catch { /* gone */ } });
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.pid'), `${child.pid}\n`);
  return child;
}
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
const gone = async (pid) => { for (let i = 0; i < 40 && alive(pid); i += 1) await new Promise((r) => setTimeout(r, 100)); return !alive(pid); };

test('an unchanged key import leaves a live team engine alone but wakes stopped, waiting, stale and foreign processes', (t) => {
  const root = install(t, 'agmsgd');
  const child = foreignEngine(t, root);
  assert.equal(view(root, 'is-running').status, 0);
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.pid'), `${process.pid}\n`);
  assert.equal(view(root, 'is-running').status, 1);
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.pid'), `${child.pid}\n`);
  writeState(root, { pid: child.pid });
  const request = path.join(root, 'run/sync-supervisor/alpha.restart');
  assert.equal(conditionalWake(root).status, 0);
  assert.equal(existsSync(request), false);
  // A previous request is not erased or refreshed by an equal import.
  writeFileSync(request, 'previous request\n');
  const before = statSync(request).mtimeMs;
  assert.equal(conditionalWake(root).status, 0);
  assert.equal(statSync(request).mtimeMs, before);
  for (const patch of [
    { state: 'awaiting_unlock', pid: null },
    { state: 'fenced_awaiting_bundle', pid: child.pid },
    { state: 'held', pid: null },
    { state: 'stopped', pid: null },
    { pid: 999999 },
    { pid: process.pid },
    { pid: child.pid, updated_at: '2000-01-01T00:00:00Z' },
  ]) {
    rmSync(request);
    writeState(root, patch);
    const result = conditionalWake(root);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(existsSync(request), true, JSON.stringify(patch));
  }
  // A genuine key change requests one even while the old engine is running.
  rmSync(request);
  writeState(root, { pid: child.pid });
  assert.equal(view(root, 'request-restart').status, 0);
  assert.equal(existsSync(request), true);
});

test('an engine started outside agmsgd under agmsgd mode ends with a line naming agmsgd and the unit to disable', (t) => {
  const root = install(t, 'agmsgd');
  writeState(root);   // agmsgd is up and serving the team
  const plain = engine(root, {});
  assert.equal(plain.status, 13);
  assert.match(plain.stderr, /run by agmsgd/);
  assert.match(plain.stderr, /sync mode standalone/);
  assert.doesNotMatch(plain.stderr, /systemctl/);
  const unit = engine(root, { INVOCATION_ID: 'abc' });
  assert.equal(unit.status, 13);
  assert.match(unit.stderr, /systemctl --user disable --now agmsg-remote-sync-alpha\.service/);
});

test('a hand-started engine is refused only while agmsgd is up and serving that team: down, crashed or stale-state agmsgd lets it run', (t) => {
  const root = install(t, 'agmsgd');
  // no state file at all (agmsgd off, never ran): runs as in 1.9
  assert.notEqual(engine(root, {}).status, 13);
  // a state file whose supervisor is gone (agmsgd crashed or was turned off)
  writeState(root, { supervisor_pid: 999999 });
  assert.notEqual(engine(root, {}).status, 13);
  // a live supervisor that stopped writing (hung)
  writeState(root, { updated_at: '2020-01-01T00:00:00.000Z' });
  assert.notEqual(engine(root, {}).status, 13);
  // serving: refused
  writeState(root);
  assert.equal(engine(root, {}).status, 13);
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
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.ca.json'), JSON.stringify({ curl_ca_bundle: 'relative.pem', node_extra_ca_certs: '/x\u0001y' }));
  env = await run();
  assert.equal(env.CURL_CA_BUNDLE, undefined);
  assert.equal(env.NODE_EXTRA_CA_CERTS, undefined);
  assert.equal(logs.filter((m) => /recorded CA file paths are not usable/.test(m)).length, 1, 'said once');
  for (const [curl, node] of [['C:\\certs\\root.pem', 'C:/certs/root.pem'], ['\\\\host\\share\\ca.pem', '/etc/ca/b.pem'], ['C:\\Users\\太郎\\root.pem', '/Users/太郎/ca.pem']]) {
    writeFileSync(path.join(root, 'run', 'remote-sync.alpha.ca.json'), JSON.stringify({ curl_ca_bundle: curl, node_extra_ca_certs: node }));
    env = await run();
    assert.equal(env.CURL_CA_BUNDLE, curl, 'a Windows drive or UNC path reaches the supervised engine');
    assert.equal(env.NODE_EXTRA_CA_CERTS, node);
  }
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
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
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
  const start = source.indexOf('_remote_ca_path_ok() {');
  const body = source.slice(start, source.indexOf('\n}\n', source.indexOf('_remote_record_ca_paths() {')) + 3);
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
  const said = record({ CURL_CA_BUNDLE: 'relative.pem' });
  assert.match(said.stderr, /CURL_CA_BUNDLE is not an absolute path/, 'a refused value is said, not dropped quietly');
  record({ CURL_CA_BUNDLE: '/etc/ca/"x.pem' });
  assert.equal(JSON.parse(readFileSync(file, 'utf8')).curl_ca_bundle, '/etc/ca/"x.pem', 'a quote is data, not a reason to refuse');
  rmSync(file);
  record({ CURL_CA_BUNDLE: '/etc/ca/a\u0001z.pem' });
  assert.equal(existsSync(file), false, 'a control character is not recorded');
});

test('a Windows drive path (either slash) or a UNC path is recorded as the same string, in valid JSON', (t) => {
  const root = install(t, null);
  const source = readFileSync(path.join(REPO, 'scripts', 'remote.sh'), 'utf8');
  const start = source.indexOf('_remote_ca_path_ok() {');
  const body = source.slice(start, source.indexOf('\n}\n', source.indexOf('_remote_record_ca_paths() {')) + 3);
  const file = path.join(root, 'run', 'remote-sync.alpha.ca.json');
  for (const value of ['C:\\certs\\root.pem', 'C:/certs/root.pem', '\\\\host\\share\\root.pem', 'D:\\a b\\c.pem', 'C:\\Users\\太郎\\root.pem', '\\\\ホスト\\共有\\root.pem', '/Users/太郎/root.pem']) {
    rmSync(file, { force: true });
    spawnSync('bash', ['-c', `CONNECTION_ROOT="$1"; ${body}\n_remote_record_ca_paths alpha`, 'bash', root], { env: cleanEnv({ CURL_CA_BUNDLE: value, NODE_EXTRA_CA_CERTS: value }), encoding: 'utf8' });
    assert.deepEqual(JSON.parse(readFileSync(file, 'utf8')), { curl_ca_bundle: value, node_extra_ca_certs: value }, value);
  }
});

test('a restart is reported done only for an engine started for that request, never for the old one still running', (t) => {
  const root = install(t, 'agmsgd');
  writeState(root);
  const result = view(root, 'restart');
  assert.equal(result.status, 1, 'no supervisor consumed the request');
  assert.match(result.stderr, /has not started sync/);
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

// ---- hand-over ----

function fakeSystemctl(root, { unit = false, active = false } = {}) {
  // By default no unit exists (LoadState=not-found); with { unit: true } there is one the user
  // wrote, inactive, or running with { active: true }. The hand-over must never disable or stop it.
  const state = active ? 'ActiveState=active\\nSubState=running\\nMainPID=0' : 'ActiveState=inactive\\nSubState=dead\\nMainPID=0';
  const file = path.join(root, 'fake-systemctl');
  if (!unit) writeFileSync(path.join(root, 'unit-gone'), '');
  writeFileSync(file, `#!/bin/sh
echo "$@" >> "${root}/systemctl.log"
case "$*" in
  *show*) [ -f "${root}/unit-gone" ] && printf 'LoadState=not-found\\n' || printf 'LoadState=loaded\\n${state}\\n' ;;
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

test('sync start: agmsgd up goes through agmsgd and starts nothing else', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(root);
  const out = remote(root, 'start', 'alpha');
  assert.equal(out.status, 0, out.stderr);
  assert.match(out.stdout, /running under agmsgd/);
  assert.equal(daemonStarts(root), 0);
});

test('sync start: agmsgd turned on but down is started, waited for, then reported', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'stopped' });
  const out = remote(root, 'start', 'alpha');
  assert.equal(out.status, 0, out.stderr);
  assert.equal(daemonStarts(root), 1);
  assert.match(out.stdout, /running under agmsgd/);
});

test('sync start: when agmsgd cannot be started the reason and what to type are given', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'stopped', startFails: true });
  const out = remote(root, 'start', 'alpha');
  assert.equal(out.status, 1);
  assert.match(out.stderr, /starting it failed/);
  assert.match(out.stderr, /no usable Node found/);
  assert.match(out.stderr, /agmsg daemon start/);
});

test('sync start: agmsgd turned off runs the engine directly as in 1.9, never turns agmsgd on, clears a stale hold', (t) => {
  const root = health(t, 'agmsgd', { desired: 'off', healthy: 'stopped' });
  mkdirSync(path.join(root, 'run', 'sync-supervisor'), { recursive: true });
  writeFileSync(path.join(root, 'run', 'sync-supervisor', 'alpha.hold'), 'x\n');
  const out = remote(root, 'start', 'alpha');
  assert.equal(daemonStarts(root), 0, 'agmsgd is not turned on for the user');
  assert.match(out.stderr, /agmsgd is turned off here/);
  assert.doesNotMatch(out.stderr, /nothing was started here/);
  assert.equal(existsSync(path.join(root, 'run', 'sync-supervisor', 'alpha.hold')), false);
  assert.equal(readFileSync(path.join(root, 'run', 'sync-mode'), 'utf8'), 'agmsgd\n', 'the mode file is not changed');
});

for (const [name, opts, state] of [
  ['agmsgd up', { desired: 'on', healthy: 'ready' }, { state: 'held_elsewhere', pid: null, reason: 'an engine for this team was started outside agmsgd' }],
  ['agmsgd down', { desired: 'on', healthy: 'stopped' }, null],
  ['agmsgd turned off', { desired: 'off', healthy: 'stopped' }, null],
]) {
  test(`sync stop with an engine started outside agmsgd (${name}): the engine is stopped, a hold is left, agmsgd is not told to bring it back`, async (t) => {
    const root = health(t, 'agmsgd', opts);
    if (state) writeState(root, state);
    const child = foreignEngine(t, root);
    const out = remote(root, 'stop', 'alpha');
    assert.equal(out.status, 0, out.stdout + out.stderr);
    assert.ok(await gone(child.pid), 'the engine really ended');
    assert.ok(existsSync(path.join(root, 'run', 'sync-supervisor', 'alpha.hold')), 'the hold keeps agmsgd from starting one');
    assert.match(out.stdout, /is stopped/);
  });
}

test('sync stop ends an engine that holds the lifetime lock but wrote no pidfile (a cron line or a unit), and never reports stopped while it runs', async (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(root, { state: 'held_elsewhere', pid: null, reason: 'an engine for this team was started outside agmsgd' });
  const child = foreignEngine(t, root);
  rmSync(path.join(root, 'run', 'remote-sync.alpha.pid'));
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.lifetime'), `${JSON.stringify({ pid: child.pid, token: 'unit', supervisor: null })}\n`);
  const out = remote(root, 'stop', 'alpha');
  assert.equal(out.status, 0, out.stdout + out.stderr);
  assert.ok(await gone(child.pid), 'the engine really ended');
  assert.match(out.stdout, /is stopped/);
});

test('sync stop sends no KILL once the lifetime lock no longer confirms the engine after the TERM (a reused pid is never signalled)', async (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(root, { state: 'held_elsewhere', pid: null, reason: 'an engine for this team was started outside agmsgd' });
  const lock = path.join(root, 'run', 'remote-sync.alpha.lifetime');
  // An engine that ignores the first TERM and, as it does, rewrites the lock under a new token:
  // from then on the lock names a different owner than the one the stop started with.
  const script = 'process.on("SIGTERM", () => require("node:fs").writeFileSync(process.argv[2], JSON.stringify({ pid: process.pid, token: "changed", supervisor: null }))); setInterval(() => {}, 1000)';
  const out = spawnSync('bash', ['-c', '"$0" -e "$1" "$2" "$3" run --team alpha >/dev/null 2>&1 & echo $!', process.execPath, script, path.join(root, 'scripts', 'internal', 'remote-sync.mjs'), lock], { encoding: 'utf8' });
  const pid = Number(out.stdout.trim());
  t.after(() => { try { process.kill(pid, 'SIGKILL'); } catch { /* gone */ } });
  writeFileSync(lock, `${JSON.stringify({ pid, token: 'first', supervisor: null })}\n`);
  const res = remote(root, 'stop', 'alpha');
  assert.notEqual(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stderr, new RegExp(`pid ${pid}`));
  assert.match(res.stderr, /nothing more was sent/);
  assert.doesNotMatch(res.stdout, /is stopped/);
  assert.ok(alive(pid), 'no KILL followed the TERM');
});

test('sync stop names the pid and stops nothing when the lifetime lock names a live process it cannot identify as the engine', async (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(root, { state: 'held_elsewhere', pid: null, reason: 'an engine for this team was started outside agmsgd' });
  const child = foreignEngine(t, root);
  rmSync(path.join(root, 'run', 'remote-sync.alpha.pid'));
  const other = spawnSync('bash', ['-c', 'sleep 30 >/dev/null 2>&1 & echo $!'], { encoding: 'utf8' });
  const pid = Number(other.stdout.trim());
  t.after(() => { try { process.kill(pid, 'SIGKILL'); } catch { /* gone */ } });
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.lifetime'), `${JSON.stringify({ pid, token: 'unit', supervisor: null })}\n`);
  const out = remote(root, 'stop', 'alpha');
  assert.notEqual(out.status, 0);
  assert.match(out.stderr, new RegExp(`pid ${pid}`));
  assert.doesNotMatch(out.stdout, /is stopped/);
  assert.ok(alive(pid), 'the unidentified process was not touched');
  void child;
});

test('sync stop with agmsgd up and its own engine running leaves the stopping to agmsgd', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(root, { state: 'held', pid: null });
  const out = remote(root, 'stop', 'alpha');
  assert.equal(out.status, 0, out.stdout + out.stderr);
  assert.ok(existsSync(path.join(root, 'run', 'sync-supervisor', 'alpha.hold')));
});

test('a hand-started engine under agmsgd mode: refused only while agmsgd serves the team (up), runs when it is down or turned off', (t) => {
  const up = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(up);
  assert.equal(engine(up, {}).status, 13);
  const down = health(t, 'agmsgd', { desired: 'on', healthy: 'stopped' });
  assert.notEqual(engine(down, {}).status, 13);
  const off = health(t, 'agmsgd', { desired: 'off', healthy: 'stopped' });
  assert.notEqual(engine(off, {}).status, 13);
});

test('standalone mode writes no CA record (1.9 never wrote one); agmsgd mode records the path', (t) => {
  const standalone = health(t, 'standalone', { desired: 'off', healthy: 'stopped' });
  const run = (root) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', 'start', 'alpha'], { env: cleanEnv({ CURL_CA_BUNDLE: '/etc/ca/a.pem' }), encoding: 'utf8' });
  run(standalone);
  assert.equal(existsSync(path.join(standalone, 'run', 'remote-sync.alpha.ca.json')), false);
  const agmsgd = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(agmsgd);
  run(agmsgd);
  assert.equal(JSON.parse(readFileSync(path.join(agmsgd, 'run', 'remote-sync.alpha.ca.json'), 'utf8')).curl_ca_bundle, '/etc/ca/a.pem');
});

test('disconnect leaves no hold or restart request; connect under agmsgd mode says when a team is held', (t) => {
  const source = readFileSync(path.join(REPO, 'scripts', 'remote.sh'), 'utf8');
  assert.match(source, /A disconnected team is not held or restarted/);
  assert.match(source, /agmsgd is holding sync for '\$team'/);
});

test('a restart request an earlier agmsgd already served is not treated as a new request by the next agmsgd', async (t) => {
  const root = install(t, 'agmsgd');
  const request = path.join(root, 'run', 'sync-supervisor', 'alpha.restart');
  mkdirSync(path.dirname(request), { recursive: true });
  writeFileSync(request, 'x\n');
  const served = statSync(request).mtimeMs;
  writeState(root, { state: 'backoff', pid: null, restart_served: served, failures: 3, supervisor_pid: 999999 });
  const spawned = [];
  const supervisor = createSyncSupervisor({
    installRoot: root, log: () => {}, isAlive: () => false, cmdlineOf: () => '',
    spawnProcess: (cmd, args, opts) => { const child = new EventEmitter(); child.pid = 777; child.kill = () => true; spawned.push(opts); return child; },
  });
  await supervisor.pollOnce();
  // the served request is not new: the first start is the ordinary one and the failure count is not wiped
  assert.equal(JSON.parse(readFileSync(path.join(root, 'run', 'sync-supervisor', 'alpha.json'), 'utf8')).restart_served, served);
});

test('sync start: agmsgd started but not yet reporting is waited for (bounded), then the team is reported', (t) => {
  const root = health(t, 'agmsgd', { desired: 'on', healthy: 'stopped', lateState: true });
  const out = remote(root, 'start', 'alpha');
  assert.equal(out.status, 0, out.stdout + out.stderr);
  assert.equal(daemonStarts(root), 1);
  assert.match(out.stdout, /running under agmsgd/);
});

test('sync restart: down starts agmsgd and waits; up goes through agmsgd; off replaces the directly started engine as in 1.9', async (t) => {
  const down = health(t, 'agmsgd', { desired: 'on', healthy: 'stopped', lateState: true });
  const out = remote(down, 'restart', 'alpha');
  assert.equal(daemonStarts(down), 1);
  assert.doesNotMatch(out.stderr, /not running/);
  const up = health(t, 'agmsgd', { desired: 'on', healthy: 'ready' });
  writeState(up);
  assert.equal(daemonStarts(up), 0);
  remote(up, 'restart', 'alpha');
  assert.equal(daemonStarts(up), 0);
  const off = health(t, 'agmsgd', { desired: 'off', healthy: 'stopped' });
  const child = foreignEngine(t, off);
  const result = remote(off, 'restart', 'alpha');
  assert.equal(daemonStarts(off), 0, 'agmsgd is not turned on for the user');
  assert.match(result.stderr, /agmsgd is turned off here/);
  assert.ok(await gone(child.pid), 'the directly started engine was ended (and the 1.9 start path ran)');
});

test('the on/off setting could not be read: agmsgd is tried first and the line says so', (t) => {
  const root = health(t, 'agmsgd', { desired: 'unknown', healthy: 'stopped' });
  const out = remote(root, 'start', 'alpha');
  assert.match(out.stderr, /could not read whether agmsgd is turned on/);
  assert.equal(daemonStarts(root), 1);
});

test('status with three connected teams starts one node process in agmsgd mode and none in standalone', (t) => {
  for (const [mode, expected] of [['agmsgd', 1], ['standalone', 0]]) {
    const root = health(t, mode, { desired: 'on', healthy: 'ready' });
    for (const name of ['beta', 'gamma']) {
      mkdirSync(path.join(root, 'teams', name), { recursive: true });
      writeFileSync(path.join(root, 'teams', name, 'config.json'), JSON.stringify({ name, remote_binding: { endpoint: ENDPOINT, connected_at: '2026-11-30T00:00:00Z', disconnected_at: null } }));
    }
    writeState(root);
    const bin = mkdtempSync(path.join(tmpdir(), 'agmsg-nodestub-'));
    t.after(() => rmSync(bin, { recursive: true, force: true }));
    const log = path.join(bin, 'starts.log');
    writeFileSync(path.join(bin, 'node'), `#!/bin/bash\nfor a in "$@"; do case "$a" in *sync-view.mjs) echo start >> "${log}" ;; esac; done\nexec "${process.execPath}" "$@"\n`, { mode: 0o755 });
    spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'status'], { env: cleanEnv({ PATH: `${bin}:${process.env.PATH}`, AGMSG_NODE: path.join(bin, 'node') }), encoding: 'utf8' });
    const starts = existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').length : 0;
    assert.equal(starts, expected, `${mode}: sync-view.mjs starts`);
  }
});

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
  const sysctl = fakeSystemctl(root, { unit: true, active: true });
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

test('during an update, an engine the user started is named as ending by itself, with agmsgd taking the team after it', (t) => {
  const root = install(t, 'agmsgd');
  const script = path.join(root, 'scripts', 'internal', 'remote-sync.mjs');
  writeFileSync(script, 'setInterval(() => {}, 1000);\n');
  const foreign = orphan(script, t);
  const result = handover(root, { AGMSG_SYSTEMCTL: fakeSystemctl(root), AGMSG_HANDOVER_FROM_UPDATE: '1' });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, new RegExp(`an engine you started yourself \\(pid ${foreign.pid}\\) still runs the code from before this update and stops by itself at its next check; agmsg cannot start it again, so agmsgd runs this team after it`));
  assert.doesNotMatch(result.stdout, /keeps running/);
  assert.doesNotThrow(() => process.kill(foreign.pid, 0), 'not killed');
});

test('a systemd unit that is not running is not started or changed, and the line says agmsgd runs the team', (t) => {
  const root = install(t, 'agmsgd');
  const sysctl = fakeSystemctl(root, { unit: true, active: false });
  const result = handover(root, { AGMSG_SYSTEMCTL: sysctl });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /alpha: your own systemd unit agmsg-remote-sync-alpha\.service is not running and is left as it is; agmsgd runs this team now/);
  assert.doesNotMatch(result.stdout, /stays under your own systemd unit/);
  assert.doesNotMatch(readFileSync(path.join(root, 'systemctl.log'), 'utf8'), /disable|stop|start|enable/, 'no systemctl call changes the unit');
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

test('session-start under agmsgd mode does not call a state it cannot read down, and starts nothing for it', (t) => {
  const root = install(t, 'agmsgd');
  const run = (env) => spawnSync('bash', ['-c', `. "${root}/scripts/lib/sync-autostart.sh"; agmsg_sync_autostart "${root}/scripts/remote.sh" alpha`], { env: cleanEnv(env), encoding: 'utf8' });
  const unread = run({ AGMSG_TEST_SESSION_DAEMON_HEALTH: 'unchecked' });
  assert.doesNotMatch(unread.stdout, /not running|could not be started/);
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false);
  // the same install, read normally, still says agmsgd is not running
  assert.match(run({}).stdout, /sync mode is agmsgd but agmsgd is not running/);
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

test('the installer picks the sync mode: agmsgd for a new install with nothing connected, standalone for an existing one, nothing for an update with nothing connected, and it says which', (t) => {
  const source = readFileSync(path.join(REPO, 'install.sh'), 'utf8');
  const start = source.indexOf('agmsg_install_pin_sync_mode() {');
  const body = source.slice(start, source.indexOf('\n}\n', start) + 3);
  assert.ok(/agmsg_install_pin_sync_mode "\$SKILL_DIR" update\n\s+agmsg_install_restart_daemon/.test(source), 'called on the --update path');
  assert.ok(/agmsg_install_pin_sync_mode "\$SKILL_DIR" fresh\n(\[ -n "\$AGMSG_INSTALL_RESTORE_STOP" \] \|\| agmsg_install_duet_setup_script "\$SKILL_DIR" fresh\n)?\n# --- Done ---/.test(source), 'called on the fresh path');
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
