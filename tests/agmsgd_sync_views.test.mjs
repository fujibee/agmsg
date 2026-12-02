import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, cpSync, statSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { EventEmitter } from 'node:events';
import { createSyncSupervisor } from '../scripts/daemon/sync-supervisor.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const ENDPOINT = 'https://cloud.example/t/agsy_deadbeef_SECRETSECRETSECRETSECRETSECRETSECRETSEC';

// A throwaway install: the scripts are copied so the files they derive their install
// root from point at the copy, never at a real one.
function install(t, mode) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-sync-views-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  cpSync(path.join(REPO, 'scripts'), path.join(root, 'scripts'), { recursive: true });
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
  const sh = (...args) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), 'sync', ...args], { env: cleanEnv(), encoding: 'utf8' });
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

