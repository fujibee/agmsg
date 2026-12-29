import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { appendFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync, existsSync, statSync, utimesSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import {
  BACKOFF_BASE_MS, BACKOFF_CAP_MS, FETCH_TICK_MS, defaultSignalGroup, fetchIntervalMs, classifyRefusal, createSyncSupervisor, isAgmsgCloudEndpoint, listConnectedTeams, readSyncMode,
  supervisorStatePath, supervisorHoldPath, supervisorRestartPath, supervisorServesTeam, UNIT_WAIT_MS,
} from '../scripts/daemon/sync-supervisor.mjs';

const SECRET_ENDPOINT = 'https://sync.agmsg.cloud/t/agsy_deadbeef_SECRETSECRETSECRETSECRETSECRETSECRETSEC';
const SELF_HOSTED_ENDPOINT = 'https://sync.example.org/t/agsy_deadbeef_SECRETSECRETSECRETSECRETSECRETSECRETSEC';

function install(t, { teams = ['alpha'], mode = 'agmsgd' } = {}) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsgd-sync-sup-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(path.join(root, 'run'), { recursive: true });
  for (const team of teams) addTeam(root, team);
  if (mode) writeFileSync(path.join(root, 'run', 'sync-mode'), `${mode}\n`);
  return root;
}
function addTeam(root, team, { connected = true, endpoint = SECRET_ENDPOINT } = {}) {
  mkdirSync(path.join(root, 'teams', team), { recursive: true });
  writeFileSync(path.join(root, 'teams', team, 'config.json'), JSON.stringify({
    name: team,
    remote_binding: { endpoint, connected_at: '2026-11-30T00:00:00Z', disconnected_at: connected ? null : '2026-11-30T01:00:00Z' },
  }));
}

function harness(t, options = {}) {
  const root = install(t, options);
  const clock = { t: Date.parse('2026-11-30T10:00:00Z') };
  const spawned = [];
  const lines = [];
  const alive = new Set();
  const groupSignals = [];
  // No test may signal a real process: signals are recorded, and no process query runs.
  const signals = [];
  const spawnProcess = (command, args, opts) => {
    const child = new EventEmitter();
    child.pid = 5000 + spawned.length;
    child.kills = [];
    child.kill = (signal) => { child.kills.push(signal); if (signal === 'SIGKILL' || child.autoExit) { setImmediate(() => child.die(null, signal)); } return true; };
    child.die = (code, signal = null) => { alive.delete(child.pid); child.emit('exit', code, signal); };
    alive.add(child.pid);
    spawned.push({ command, args, opts, child });
    return child;
  };
  const supervisor = createSyncSupervisor({
    installRoot: root, now: () => clock.t, spawnProcess, log: (m) => lines.push(m),
    isAlive: (pid) => alive.has(pid), cmdlineOf: () => '',
    // A real group signal would hit a real process group: the fake pids are signalled through the fake child.
    signalGroup: (pid, signal) => { const found = spawned.find((entry) => entry.child.pid === pid); groupSignals.push([pid, signal]); found?.child.kill(signal); },
    signalProcess: (pid, signal) => { signals.push([pid, signal]); }, processFactsOf: () => null, ...options.supervisor,
  });
  const advance = (ms) => { clock.t += ms; };
  const state = (team = 'alpha') => supervisor.states().find((s) => s.team === team);
  const file = (team = 'alpha') => JSON.parse(readFileSync(supervisorStatePath(root, team), 'utf8'));
  return { root, clock, spawned, lines, alive, signals, supervisor, advance, state, file, groupSignals };
}

test('standalone mode (the default, and when the file is absent) starts nothing', async (t) => {
  const h = harness(t, { mode: null });
  assert.equal(readSyncMode(h.root), 'standalone');
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0);
});

test('agmsgd mode starts one engine per connected team, with only the script, run and the team on its command line', async (t) => {
  const h = harness(t, { teams: ['alpha', 'beta'] });
  addTeam(h.root, 'gone', { connected: false });
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  for (const { command, args, opts } of h.spawned) {
    assert.equal(command, 'bash');
    assert.equal(args.length, 4);
    assert.equal(args[0], path.join(h.root, 'scripts', 'remote-sync.sh'));
    assert.deepEqual(args.slice(1, 3), ['run', '--team']);
    assert.ok(['alpha', 'beta'].includes(args[3]));
    assert.equal(opts.env.AGMSG_SYNC_SUPERVISED, 'agmsgd');
    assert.deepEqual(opts.stdio.slice(0, 1), ['ignore']);
  }
  assert.deepEqual(listConnectedTeams(h.root), ['alpha', 'beta']);
  assert.equal(readFileSync(path.join(h.root, 'run', 'remote-sync.alpha.pid'), 'utf8').trim(), String(h.spawned[0].child.pid));
});

test('no secret is on the command line or in the child environment, and no capability URL is logged or stored', async (t) => {
  const h = harness(t, { supervisor: { env: { PATH: '/usr/bin', AGMSG_SYNC_TOKEN: 'tok', AGMSG_AGE_IDENTITY: 'AGE-SECRET-KEY-1X', AGMSG_SYNC_AGE_IDENTITY_FILE: '/k' } } });
  await h.supervisor.pollOnce();
  const { args, opts } = h.spawned[0];
  assert.ok(!args.join(' ').includes('agsy_') && !args.join(' ').includes('AGE-SECRET-KEY'));
  for (const key of Object.keys(opts.env)) assert.ok(!/^AGMSG_(AGE_IDENTITY|SYNC_AGE_IDENTITY|SYNC_TOKEN)/.test(key), key);
  h.spawned[0].child.die(1);
  await h.supervisor.pollOnce();
  const everything = `${h.lines.join('\n')}\n${readFileSync(supervisorStatePath(h.root, 'alpha'), 'utf8')}`;
  assert.ok(!everything.includes('agsy_') && !everything.includes('cloud.example'), 'a capability URL reached a log line or state file');
});

test('a failing engine is restarted with a doubling backoff capped at five minutes, and the state says so', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  const waits = [];
  for (let n = 1; n <= 9; n += 1) {
    h.spawned.at(-1).child.die(1);
    assert.equal(h.state().state, 'backoff');
    const expected = Math.min(BACKOFF_CAP_MS, BACKOFF_BASE_MS * 2 ** (n - 1));
    waits.push(expected);
    // Not yet: one millisecond short of the wait starts nothing.
    h.advance(expected - 1);
    await h.supervisor.pollOnce();
    assert.equal(h.spawned.length, n, `attempt ${n} must still be waiting`);
    h.advance(1);
    await h.supervisor.pollOnce();
    assert.equal(h.spawned.length, n + 1);
  }
  assert.equal(waits.at(-1), BACKOFF_CAP_MS);
  assert.equal(h.file().state, 'running');
  assert.ok(h.file().restarts >= 10);
  assert.ok(h.lines.some((line) => line.includes('alpha: backoff')));
});

test('a restart storm in one team does not delay another team', async (t) => {
  const h = harness(t, { teams: ['alpha', 'beta'] });
  await h.supervisor.pollOnce();
  const beta = h.spawned.find(({ args }) => args[3] === 'beta').child;
  for (let n = 0; n < 4; n += 1) {
    h.spawned.filter(({ args }) => args[3] === 'alpha').at(-1).child.die(1);
    h.advance(BACKOFF_CAP_MS);
    // beta keeps completing cycles, as a healthy engine does.
    writeFileSync(path.join(h.root, 'run', 'remote-sync.beta.cycles.json'), `${JSON.stringify({ last_success_at: new Date(h.clock.t).toISOString() })}\n`);
    await h.supervisor.pollOnce();
  }
  assert.equal(h.state('beta').state, 'running');
  assert.equal(h.state('beta').restarts, 1);
  assert.equal(beta.kills.length, 0);
});

test('a team whose engine cannot even be started is reported and does not stop the other team', async (t) => {
  const h = harness(t, { teams: ['alpha', 'beta'] });
  const real = h.supervisor;
  void real;
  const failing = harness(t, { teams: ['alpha', 'beta'], supervisor: {
    spawnProcess: (command, args) => {
      if (args[3] === 'alpha') { const error = new Error('no bash'); error.code = 'ENOENT'; throw error; }
      const child = new EventEmitter(); child.pid = 9001; child.kill = () => true; return child;
    },
  } });
  await failing.supervisor.pollOnce();
  assert.equal(failing.state('alpha').state, 'backoff');
  assert.match(failing.state('alpha').reason, /could not start/);
  assert.equal(failing.state('beta').state, 'running');
});

test('no completed cycle for the stall deadline: the engine is asked to end, then killed, then restarted', async (t) => {
  const h = harness(t, { supervisor: { limits: { STALL_MS: 60_000, KILL_GRACE_MS: 1000 } } });
  await h.supervisor.pollOnce();
  const first = h.spawned[0].child;
  // A cycle completes: progress is read from the engine's own cycle record.
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.cycles.json'), `${JSON.stringify({ last_success_at: new Date(h.clock.t).toISOString() })}\n`);
  h.advance(59_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(first.kills, []);
  h.advance(2_000);
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'stalled');
  assert.deepEqual(first.kills, ['SIGTERM']);
  h.advance(1_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(first.kills, ['SIGTERM', 'SIGKILL']);
  await new Promise((resolve) => setImmediate(resolve));
  assert.notEqual(h.state().state, 'stopping');
});

test('named states: the server\'s refusal, a removed device, a limit and a key wait are labels over a running engine, never a kill', async (t) => {
  assert.equal(classifyRefusal({ status: 401, code: 'unauthenticated' }).state, 'removed');
  assert.equal(classifyRefusal({ status: 410, code: 'revoked' }).state, 'removed');
  assert.equal(classifyRefusal({ status: 429, code: 'rate' }).state, 'over_limit');
  assert.equal(classifyRefusal({ status: 402, code: null }).state, 'over_limit');
  assert.equal(classifyRefusal({ status: null, code: 'key-import-required' }).state, 'fenced_awaiting_bundle');
  assert.equal(classifyRefusal({ status: 403, code: 'forbidden' }).state, 'refused');
  assert.equal(classifyRefusal(null), null);

  const h = harness(t, { supervisor: { limits: { STALL_MS: 60_000 } } });
  await h.supervisor.pollOnce();
  const child = h.spawned[0].child;
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), `${JSON.stringify({ type: 'sync_refusal', status: 401, code: 'unauthenticated', at: new Date(h.clock.t).toISOString() })}\n`);
  // Long past the stall deadline: a team that is being refused has no successful cycles
  // and is not killed for it.
  h.advance(10 * 60_000);
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'removed');
  assert.match(h.state().reason, /removed by the server/);
  assert.match(h.state().reason, /remote\.sh connect or pull/);
  // A device the server removed stops for good.
  assert.deepEqual(child.kills, ['SIGTERM']);
});

test('a removed device is not started again by any timer, and only a reconnect puts the team back', async (t) => {
  const h = harness(t, { supervisor: { limits: { STALL_MS: 60_000 } } });
  await h.supervisor.pollOnce();
  const child = h.spawned[0].child;
  child.autoExit = true;
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), `${JSON.stringify({ status: 401, code: 'unauthenticated', at: new Date(h.clock.t).toISOString() })}\n`);
  h.advance(1000);
  await h.supervisor.pollOnce();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(h.state().state, 'removed', 'its exit does not turn the state into a plain stop');
  for (let n = 0; n < 5; n += 1) { h.advance(24 * 60 * 60_000); await h.supervisor.pollOnce(); }
  assert.equal(h.spawned.length, 1, 'no timer starts it again, however long it waits');
  assert.equal(h.file().state, 'removed');
  // connect or pull rewrites the team config: the team is supervised again.
  await new Promise((resolve) => setTimeout(resolve, 15));
  addTeam(h.root, 'alpha');
  rmSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), { force: true });
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  assert.equal(h.state().state, 'running');
});

const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
function writeDeviceRecord(root, body) {
  mkdirSync(path.join(root, 'run', 'device'), { recursive: true });
  writeFileSync(path.join(root, 'run', 'device', 'device.json'), body);
}

test('device_replaced is a removed state whose recovery names remote.sh reapprove and the team', async (t) => {
  const named = classifyRefusal({ status: 401, code: 'device_replaced' });
  assert.equal(named.state, 'removed');
  assert.match(named.recovery, /remote\.sh reapprove <team>/);
  const h = harness(t, { teams: ['alpha', 'beta'] });
  await h.supervisor.pollOnce();
  writeFileSync(path.join(h.root, 'run', 'remote-sync.beta.refusal.json'), `${JSON.stringify({ status: 401, code: 'device_replaced', at: new Date(h.clock.t).toISOString() })}\n`);
  h.advance(1000);
  await h.supervisor.pollOnce();
  assert.equal(h.state('beta').state, 'removed');
  assert.match(h.state('beta').reason, /remote\.sh reapprove beta\b/);
  assert.doesNotMatch(h.state('beta').reason, /<team>/);
  assert.doesNotMatch(h.state('beta').reason, /connect or pull/);
  assert.notEqual(h.state('alpha').state, 'removed');
  // Another removal keeps the connect-or-pull recovery.
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), `${JSON.stringify({ status: 401, code: 'unauthenticated', at: new Date(h.clock.t).toISOString() })}\n`);
  h.advance(1000);
  await h.supervisor.pollOnce();
  assert.match(h.state('alpha').reason, /remote\.sh connect or pull/);
});

test('a removed team resumes when the device record changes (reapprove), with the team config untouched', async (t) => {
  const h = harness(t);
  writeDeviceRecord(h.root, '{"v":1}\n');
  await h.supervisor.pollOnce();
  h.spawned[0].child.autoExit = true;
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), `${JSON.stringify({ status: 401, code: 'device_replaced', at: new Date(h.clock.t).toISOString() })}\n`);
  h.advance(1000);
  await h.supervisor.pollOnce();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(h.state().state, 'removed');
  const configBefore = statSync(path.join(h.root, 'teams', 'alpha', 'config.json')).mtimeMs;
  // Nothing changed: it stays removed however long it waits.
  for (let n = 0; n < 3; n += 1) { h.advance(24 * 60 * 60_000); await h.supervisor.pollOnce(); }
  assert.equal(h.spawned.length, 1);
  assert.equal(h.state().state, 'removed');
  // reapprove rewrites the device record only.
  await wait(15);
  writeDeviceRecord(h.root, '{"v":2}\n');
  rmSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), { force: true });
  assert.equal(statSync(path.join(h.root, 'teams', 'alpha', 'config.json')).mtimeMs, configBefore, 'the team config was not touched');
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2, 'the engine is started again');
  assert.equal(h.state().state, 'running');
});

test('a removed fetch team resumes when the device record changes, with the team config untouched', async (t) => {
  const h = fetchHarness(t);
  writeDeviceRecord(h.root, '{"v":1}\n');
  await h.supervisor.pollOnce();
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.refusal.json'), `${JSON.stringify({ status: 401, code: 'device_replaced', at: new Date(h.clock.t).toISOString() })}\n`);
  h.spawned[0].child.die(1);
  assert.equal(h.state('od').state, 'removed');
  assert.match(h.state('od').reason, /remote\.sh reapprove od\b/);
  h.advance(FETCH_TICK_MS * 3);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'not asked again while nothing changed');
  await wait(15);
  writeDeviceRecord(h.root, '{"v":2}\n');
  rmSync(path.join(h.root, 'run', 'remote-sync.od.refusal.json'), { force: true });
  h.advance(FETCH_TICK_MS);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2, 'asked again after reapprove');
});

test('a team with no sync configuration is awaiting_unlock: asked again when its config changes, not on every backoff', async (t) => {
  const h = harness(t, { supervisor: { limits: { UNLOCK_RETRY_MS: 10 * 60_000 } } });
  await h.supervisor.pollOnce();
  // The engine says so by its exit status; nothing is read from its output.
  h.spawned[0].child.die(12);
  assert.equal(h.state().state, 'awaiting_unlock');
  h.advance(60_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'nothing changed: it is not started again');
  // unlock rewrites the team config.
  await new Promise((resolve) => setTimeout(resolve, 15));
  writeFileSync(path.join(h.root, 'teams', 'alpha', 'config.json'), JSON.stringify({ name: 'alpha', changed: true, remote_binding: { endpoint: SECRET_ENDPOINT, connected_at: '2026-11-30T00:00:00Z', disconnected_at: null } }));
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
});

test('an engine for this team that agmsgd did not start is not duplicated: held_elsewhere, asked again later', async (t) => {
  const holder = { alive: true };
  const h = harness(t, { supervisor: {
    cmdlineOf: (pid) => (pid === 777 ? 'node /x/scripts/internal/remote-sync.mjs run --team alpha' : ''),
    isAlive: (pid) => pid === 777 && holder.alive,
  } });
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.pid'), '777\n');
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0);
  assert.equal(h.state().state, 'held_elsewhere');
  // It exits: the next attempt after the wait starts ours.
  holder.alive = false;
  h.advance(29_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0, 'still inside the wait');
  h.advance(2_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  assert.equal(h.state().state, 'running');
});

test('a pidfile naming some other process is not an engine and does not block the start', async (t) => {
  const h = harness(t, { supervisor: { cmdlineOf: () => 'vim notes.txt', isAlive: (pid) => pid === 777 } });
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.pid'), '777\n');
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
});

test('switching to standalone ends the children; stopping the daemon ends them and removes only its own pidfiles', async (t) => {
  const h = harness(t, { teams: ['alpha', 'beta'] });
  await h.supervisor.pollOnce();
  for (const { child } of h.spawned) child.autoExit = true;
  await h.supervisor.stop();
  for (const { child } of h.spawned) assert.ok(child.kills.includes('SIGTERM'));
  assert.equal(existsSync(path.join(h.root, 'run', 'remote-sync.alpha.pid')), false);
  assert.notEqual(h.state().state, 'stopping');
  assert.equal(h.file().state, 'stopped');

  const h2 = harness(t);
  await h2.supervisor.pollOnce();
  writeFileSync(path.join(h2.root, 'run', 'sync-mode'), 'standalone\n');
  await h2.supervisor.pollOnce();
  assert.deepEqual(h2.spawned[0].child.kills, ['SIGTERM']);
});

test('the state file carries progress and restart facts for a CLI that cannot ask a dead daemon', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.cycles.json'), `${JSON.stringify({ last_success_at: '2026-11-30T10:00:05.000Z' })}\n`);
  h.advance(5000);
  await h.supervisor.pollOnce();
  h.advance(60_000);
  await h.supervisor.pollOnce();
  const file = h.file();
  assert.equal(file.type, 'sync_supervisor_state');
  assert.equal(file.team, 'alpha');
  assert.equal(file.state, 'running');
  assert.equal(file.last_progress_at, '2026-11-30T10:00:05.000Z');
  assert.equal(file.pid, h.spawned[0].child.pid);
  assert.equal(typeof file.updated_at, 'string');
  assert.equal(file.supervisor_pid, process.pid);
});

test('with a real child process: it starts with the team on its command line, its pidfile names it, a crash is seen, and stop ends it', async (t) => {
  const root = install(t);
  mkdirSync(path.join(root, 'scripts'), { recursive: true });
  // A stand-in engine: records its own arguments and then waits like the engine does.
  writeFileSync(path.join(root, 'scripts', 'remote-sync.sh'), `#!/bin/bash\nprintf '%s\\n' "$*" > "${root}/run/argv.txt"\nexec sleep 30\n`, { mode: 0o755 });
  const supervisor = createSyncSupervisor({ installRoot: root, log: () => {}, limits: { KILL_GRACE_MS: 3000 } });
  await supervisor.pollOnce();
  const started = supervisor.states()[0];
  assert.equal(started.state, 'running');
  assert.ok(Number.isInteger(started.pid) && started.pid > 1);
  for (let n = 0; n < 50 && !existsSync(path.join(root, 'run', 'argv.txt')); n += 1) await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(readFileSync(path.join(root, 'run', 'argv.txt'), 'utf8').trim(), 'run --team alpha');
  assert.equal(readFileSync(path.join(root, 'run', 'remote-sync.alpha.pid'), 'utf8').trim(), String(started.pid));
  process.kill(started.pid, 'SIGKILL');
  for (let n = 0; n < 50 && supervisor.states()[0].state === 'running'; n += 1) await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(supervisor.states()[0].state, 'backoff');
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.pid')), false, 'its pidfile goes with it');
  await supervisor.stop();
  assert.equal(supervisor.states()[0].state, 'stopped');
});

test('an engine that ignores SIGTERM is killed after the grace even while the mode says standalone, and the deadline is set once', async (t) => {
  const h = harness(t, { supervisor: { limits: { KILL_GRACE_MS: 5000 } } });
  await h.supervisor.pollOnce();
  const { child } = h.spawned[0];
  child.ignoreTerm = true;
  child.kill = (signal) => { child.kills.push(signal); if (signal === 'SIGKILL') setImmediate(() => child.die(null, signal)); return true; };
  writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(child.kills, ['SIGTERM']);
  for (let n = 0; n < 4; n += 1) { h.advance(1000); await h.supervisor.pollOnce(); }
  assert.deepEqual(child.kills, ['SIGTERM'], 'each poll must not ask again and push the deadline back');
  h.advance(1500);
  await h.supervisor.pollOnce();
  assert.deepEqual(child.kills, ['SIGTERM', 'SIGKILL']);
});

test('a team that is no longer connected has its engine killed after the grace too', async (t) => {
  const h = harness(t, { supervisor: { limits: { KILL_GRACE_MS: 2000 } } });
  await h.supervisor.pollOnce();
  const { child } = h.spawned[0];
  child.kill = (signal) => { child.kills.push(signal); if (signal === 'SIGKILL') setImmediate(() => child.die(null, signal)); return true; };
  addTeam(h.root, 'alpha', { connected: false });
  await h.supervisor.pollOnce();
  h.advance(2500);
  await h.supervisor.pollOnce();
  assert.deepEqual(child.kills, ['SIGTERM', 'SIGKILL']);
});

test('a refusal left by an earlier run is not about the engine started after a reconnect', async (t) => {
  const h = harness(t);
  // The day before: a 401 that nobody cleared (only a successful cycle clears it).
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), `${JSON.stringify({ status: 401, code: 'unauthenticated', at: new Date(h.clock.t - 24 * 3600_000).toISOString() })}\n`);
  await h.supervisor.pollOnce();
  h.advance(5000);
  await h.supervisor.pollOnce();
  h.advance(5000);
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'running');
  assert.deepEqual(h.spawned[0].child.kills, []);
  // The same answer given to THIS engine does count.
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), `${JSON.stringify({ status: 401, code: 'unauthenticated', at: new Date(h.clock.t + 1000).toISOString() })}\n`);
  h.advance(2000);
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'removed');
});

test('what the server said is shown only when it is a plain status and a short plain code: a URL or secret-shaped code is never copied to a state file or a log', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  const hostile = 'https://cloud.example/t/agsy_deadbeef_SECRETSECRETSECRETSECRETSECRETSECRETSEC';
  for (const code of [hostile, 'agsy_deadbeef_SECRETSECRETSECRETSECRETSECRETSECRETSEC', 'a b', 'x'.repeat(200)]) {
    writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.refusal.json'), `${JSON.stringify({ status: 403, code, at: new Date(h.clock.t + 1000).toISOString() })}\n`);
    h.advance(2000);
    await h.supervisor.pollOnce();
    assert.equal(h.state().state, 'refused');
    const everything = `${h.lines.join('\n')}\n${readFileSync(supervisorStatePath(h.root, 'alpha'), 'utf8')}`;
    assert.ok(!everything.includes('agsy_') && !everything.includes('cloud.example') && !everything.includes('SECRET'), 'a server-supplied value reached the state file or a log');
    h.advance(61_000);
    await h.supervisor.pollOnce();
  }
  assert.equal(classifyRefusal({ status: 'ninety', code: 'x' }).reason, 'the server answered x');
  assert.equal(classifyRefusal({ status: 99999, code: null }).reason, 'the server answered an answer this client does not name');
});

test('starting takes the team lock the CLI takes: a held lock means no spawn and no second writer, and it is released afterwards', async (t) => {
  const h = harness(t);
  const lockDir = path.join(h.root, 'teams', 'alpha', '.config.lock');
  mkdirSync(lockDir);
  writeFileSync(path.join(lockDir, '.owner'), '');
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0, 'a command holds the lock: nothing is started');
  // A held lock is not a failure and is never waited for: the poll returns at once and
  // the team is asked again on the next poll after the short retry, with no backoff.
  assert.equal(h.state().state, 'starting');
  assert.equal(h.supervisor.states()[0].failures, 0);
  rmSync(lockDir, { recursive: true, force: true });
  h.advance(5_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  assert.equal(existsSync(lockDir), false, 'its own lock is released after the start');
  assert.equal(existsSync(`${lockDir}.holder`), false);
});

test('if the pidfile cannot be published the engine is ended at once, never left running unrecorded', async (t) => {
  const h = harness(t);
  // A directory where the pidfile has to go.
  mkdirSync(path.join(h.root, 'run', 'remote-sync.alpha.pid'));
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  assert.deepEqual(h.spawned[0].child.kills, ['SIGKILL']);
  assert.equal(h.state().state, 'backoff');
  assert.match(h.state().reason, /pidfile/);
});

test('a program that cannot be run is reported as a failed start, not as an unhandled error that ends the daemon', async (t) => {
  const { spawn } = await import('node:child_process');
  const h = harness(t, { supervisor: { spawnProcess: () => spawn('/no-such-binary-for-agmsgd-sync-test', []) } });
  await h.supervisor.pollOnce();
  // The error arrives on the next tick; an unhandled one would end this process.
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.equal(h.state().state, 'backoff');
  assert.equal(h.state().failures, 1, 'one failed start is one failure, not two');
  assert.equal(h.supervisor.states()[0].pid, null);
});

test('a child that cannot be run and then reports its error is one failure even when the pidfile was published first', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  const { child } = h.spawned[0];
  child.emit('error', Object.assign(new Error('boom'), { code: 'EACCES' }));
  assert.equal(h.state().state, 'backoff');
  assert.equal(h.state().failures, 1);
});

test('a stop that arrives while a start waits for the team lock means nothing is started afterwards', async (t) => {
  const h = harness(t);
  const lockDir = path.join(h.root, 'teams', 'alpha', '.config.lock');
  mkdirSync(lockDir);
  writeFileSync(path.join(lockDir, '.owner'), '');
  const polling = h.supervisor.pollOnce();
  await new Promise((resolve) => setTimeout(resolve, 20));
  await h.supervisor.stop();
  rmSync(lockDir, { recursive: true, force: true });
  await polling;
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0, 'after stop() nothing is ever spawned');
});

test('a mode switch or a disconnect that happens while a start waits for the lock also means nothing is started', async (t) => {
  const h = harness(t);
  const lockDir = path.join(h.root, 'teams', 'alpha', '.config.lock');
  mkdirSync(lockDir);
  writeFileSync(path.join(lockDir, '.owner'), '');
  const polling = h.supervisor.pollOnce();
  await new Promise((resolve) => setTimeout(resolve, 20));
  writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
  rmSync(lockDir, { recursive: true, force: true });
  await polling;
  assert.equal(h.spawned.length, 0);
});

test('a lock held by a command for one team does not delay the next team in the same poll', async (t) => {
  const h = harness(t, { teams: ['alpha', 'beta'] });
  const lockDir = path.join(h.root, 'teams', 'alpha', '.config.lock');
  mkdirSync(lockDir);
  writeFileSync(path.join(lockDir, '.owner'), '');
  const began = Date.now();
  await h.supervisor.pollOnce();
  assert.ok(Date.now() - began < 500, 'the held lock was waited for');
  assert.equal(h.spawned.length, 1, 'beta started although alpha was contended');
  assert.equal(h.state('beta').state, 'running');
});

test('a hold file stops the engine and keeps it stopped; removing it starts it again', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  writeFileSync(supervisorHoldPath(h.root, 'alpha'), 'held\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(h.spawned[0].child.kills, ['SIGTERM']);
  h.spawned[0].child.die(0);
  h.advance(60_000);
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'held');
  assert.equal(h.spawned.length, 1, 'a held team is never started');
  rmSync(supervisorHoldPath(h.root, 'alpha'));
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
});

test('a restart file ends the running engine and starts a fresh one, once per request', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  writeFileSync(supervisorRestartPath(h.root, 'alpha'), 'now\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(h.spawned[0].child.kills, ['SIGTERM']);
  h.spawned[0].child.die(0);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  h.advance(10_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2, 'the same request is not served twice');
});

test('a hold request while an engine started outside agmsgd lives is shown as held_elsewhere and nothing is killed', async (t) => {
  const h = harness(t, { supervisor: { cmdlineOf: () => 'node remote-sync.mjs run --team alpha' } });
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.pid'), '777\n');
  h.alive.add(777);
  mkdirSync(path.join(h.root, 'run', 'sync-supervisor'), { recursive: true });
  writeFileSync(supervisorHoldPath(h.root, 'alpha'), 'held\n');
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'held_elsewhere');
  assert.match(h.state().reason, /pid 777.*still running/);
  assert.equal(h.spawned.length, 0);
});

test('restart_served names the request an engine was started for', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  writeFileSync(supervisorRestartPath(h.root, 'alpha'), 'now\n');
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(0);
  await h.supervisor.pollOnce();
  assert.equal(h.file().restart_served, statSync(supervisorRestartPath(h.root, 'alpha')).mtimeMs);
});

// A second agmsgd over the same install, as after a daemon restart.
function secondSupervisor(h, spawned) {
  const spawnProcess = (command, args, opts) => {
    const child = new EventEmitter();
    child.pid = 6000 + spawned.length;
    child.kills = [];
    child.kill = (signal) => { child.kills.push(signal); return true; };
    spawned.push({ command, args, opts, child });
    return child;
  };
  return createSyncSupervisor({
    installRoot: h.root, now: () => h.clock.t, spawnProcess, log: () => {},
    isAlive: () => false, cmdlineOf: () => '', signalGroup: () => {}, signalProcess: () => {}, processFactsOf: () => null,
  });
}

test('a restart request an earlier agmsgd already served is not new to the next agmsgd: no respawn', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  writeFileSync(supervisorRestartPath(h.root, 'alpha'), 'now\n');
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(0);
  await h.supervisor.pollOnce();
  const served = statSync(supervisorRestartPath(h.root, 'alpha')).mtimeMs;
  assert.equal(h.file().restart_served, served);
  const spawned = [];
  const next = secondSupervisor(h, spawned);
  await next.pollOnce();
  h.advance(10_000);
  await next.pollOnce();
  assert.equal(spawned.length, 1, 'one engine for the new agmsgd');
  assert.deepEqual(spawned[0].child.kills, [], 'the served request does not end the engine again');
  assert.equal(h.file().restart_served, served, 'the engine is started for the request already served');
  assert.equal(next.states()[0].failures, 0);
});

test('a restart request newer than the one an earlier agmsgd served is still served', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  writeFileSync(supervisorRestartPath(h.root, 'alpha'), 'now\n');
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(0);
  await h.supervisor.pollOnce();
  const served = statSync(supervisorRestartPath(h.root, 'alpha')).mtimeMs;
  const spawned = [];
  const next = secondSupervisor(h, spawned);
  await next.pollOnce();
  assert.equal(spawned.length, 1);
  const later = new Date(served + 60_000);
  utimesSync(supervisorRestartPath(h.root, 'alpha'), later, later);
  h.advance(10_000);
  await next.pollOnce();
  assert.deepEqual(spawned[0].child.kills, ['SIGTERM'], 'the newer request ends the engine so it can be started again');
});

test('a team whose mode record says fetch gets no engine, and one that switches to fetch has its engine ended', async (t) => {
  const h = harness(t, { teams: ['alpha', 'beta'] });
  writeFileSync(path.join(h.root, 'run', 'remote-sync.beta.mode'), 'fetch\nfrom-now\n');
  assert.deepEqual(listConnectedTeams(h.root), ['alpha']);
  await h.supervisor.pollOnce();
  // The engine team gets a `run` child; the fetch team gets a fetch child, never a `run` one.
  assert.deepEqual(h.spawned.filter((s) => s.args[1] === 'run').map((s) => s.args[3]), ['alpha']);
  assert.deepEqual(h.spawned.filter((s) => s.args[1] === 'fetch').map((s) => s.args[2]), ['beta']);
  const before = h.spawned.length;
  // A record that says anything else is the default: an engine runs.
  writeFileSync(path.join(h.root, 'run', 'remote-sync.beta.mode'), 'engine\n');
  assert.deepEqual(listConnectedTeams(h.root), ['alpha', 'beta']);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.spawned.filter((s) => s.args[1] === 'run').map((s) => s.args[3]).sort(), ['alpha', 'beta']);
  assert.equal(h.spawned.length, before + 1);
  // Switching a running team to fetch ends its child.
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.mode'), 'fetch\n');
  await h.supervisor.pollOnce();
  assert.ok(h.spawned[0].child.kills.length > 0, 'the engine of a team switched to fetch was not ended');
});

// ---- teams that sync on demand: one fetch child per tick ------------------

function fetchHarness(t, options = {}) {
  const h = harness(t, { teams: [], ...options });
  addTeam(h.root, 'od');
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.mode'), 'fetch\nfrom-now\n');
  return h;
}

test('a fetch team gets one fetch child at start, never two at once, and the next one only after the tick', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  assert.equal(h.spawned[0].command, 'bash');
  assert.deepEqual(h.spawned[0].args.slice(1), ['fetch', 'od', '--bound', '120']);
  assert.equal(h.state('od').state, 'fetching');
  // Still running: more polls, even past the tick, start nothing.
  h.advance(FETCH_TICK_MS * 2);
  await h.supervisor.pollOnce();
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  h.spawned[0].child.die(0);
  // The interval runs from the start of a round trip: this one began a full tick ago, so the next is due.
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  h.spawned[1].child.die(0);
  assert.equal(h.state('od').state, 'waiting');
  // Within the tick: nothing. At the tick: one more.
  h.advance(FETCH_TICK_MS - 1000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  h.advance(1000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 3);
});

test('a fetch team never gets an engine child, and the engine teams beside it are untouched', async (t) => {
  const h = fetchHarness(t);
  addTeam(h.root, 'plain');
  await h.supervisor.pollOnce();
  const engines = h.spawned.filter((s) => s.args[1] === 'run');
  const fetches = h.spawned.filter((s) => s.args[1] === 'fetch');
  assert.equal(engines.length, 1);
  assert.equal(engines[0].args[3], 'plain');
  assert.equal(fetches.length, 1);
  assert.equal(fetches[0].args[2], 'od');
});

test('a failed round trip is retried at the next tick with the failure in the state, and a busy one is not a failure', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(1);
  assert.equal(h.state('od').state, 'backoff');
  assert.match(h.state('od').reason, /exit 1.*next tick/);
  assert.equal(h.state('od').failures, 1);
  h.advance(FETCH_TICK_MS);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  h.spawned[1].child.die(75);
  assert.equal(h.state('od').state, 'waiting');
  assert.equal(h.state('od').failures, 0);
  assert.equal(h.file('od').state, 'waiting');
});

// A roster/read-position gap owed since unlock (scripts/remote.sh
// _remote_catch_up_owed) that is still not closed makes this round trip exit
// 13, not 0 -- but it is NOT a failure: the round trip itself delivered
// whatever was new. #2350 review: this must advance progress and clear
// failures exactly like 0/3, and the reason must say what is owed, not
// "the round trip failed".
test('exit 13 (a roster/read-position gap owed since unlock) advances progress like 0/3, and is never read as a failure', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  const before = h.clock.t;
  h.spawned[0].child.die(13);
  const entry = h.state('od');
  assert.equal(entry.state, 'waiting');
  assert.equal(entry.failures, 0);
  assert.match(entry.reason, /owed/);
  assert.doesNotMatch(entry.reason, /failed/);
  assert.equal(Date.parse(h.file('od').last_progress_at), before, 'progress must advance on 13, the same as on 0');
  assert.equal(h.file('od').state, 'waiting');
});

test('a fetch team names the same states as the engine: awaiting_unlock, removed, and a server refusal', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(12);
  assert.equal(h.state('od').state, 'awaiting_unlock');
  h.advance(FETCH_TICK_MS);
  await h.supervisor.pollOnce();
  // Nothing changed in the team's config: not asked again before the unlock retry window.
  assert.equal(h.spawned.length, 1);
  h.advance(5 * 60_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.refusal.json'),
    `${JSON.stringify({ type: 'sync_refusal', status: 402, code: 'limit-reached', at: new Date(h.clock.t).toISOString() })}\n`);
  h.spawned[1].child.die(1);
  assert.equal(h.state('od').state, 'over_limit');
  h.advance(FETCH_TICK_MS);
  await h.supervisor.pollOnce();
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.refusal.json'),
    `${JSON.stringify({ type: 'sync_refusal', status: 401, code: 'unauthorized', at: new Date(h.clock.t).toISOString() })}\n`);
  h.spawned[2].child.die(1);
  assert.equal(h.state('od').state, 'removed');
  h.advance(FETCH_TICK_MS * 3);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 3, 'a removed device is not asked again until it reconnects');
});

test('a fetch team waiting for its key tries again at once when a key install records a restart request, and starts no engine', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(12);
  assert.equal(h.state('od').state, 'awaiting_unlock');
  h.advance(FETCH_TICK_MS);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'no request: it waits for the retry window');
  // the key install asks for a retry (the same file an engine team's install writes)
  mkdirSync(path.join(h.root, 'run', 'sync-supervisor'), { recursive: true });
  writeFileSync(path.join(h.root, 'run', 'sync-supervisor', 'od.restart'), `${new Date().toISOString()}\n`);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2, 'the request ends the wait: one on-demand round trip');
  assert.match(h.spawned[1].args.join(' '), /fetch/);
  assert.doesNotMatch(h.spawned[1].args.join(' '), /\brun\b/, 'a round trip, not an engine');
  h.spawned[1].child.die(0);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2, 'one request is served once: the next round trip is the ordinary tick, not another request');
});

test('a restart request that arrives inside the tick throttle is kept, and served at the next poll that may run', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(12);
  assert.equal(h.state('od').state, 'awaiting_unlock');
  mkdirSync(path.join(h.root, 'run', 'sync-supervisor'), { recursive: true });
  writeFileSync(path.join(h.root, 'run', 'sync-supervisor', 'od.restart'), `${new Date().toISOString()}\n`);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'inside the tick throttle nothing starts yet');
  h.advance(FETCH_TICK_MS);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2, 'the request was kept, not lost');
});

test('a round trip that outlives its bound is ended, and one for a team switched back to the engine is ended too', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  h.advance(150_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.spawned[0].child.kills, ['SIGTERM']);
  h.advance(5_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.spawned[0].child.kills, ['SIGTERM', 'SIGKILL']);
  h.spawned[0].child.die(null, 'SIGKILL');
  h.advance(FETCH_TICK_MS);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.mode'), 'engine\n');
  await h.supervisor.pollOnce();
  assert.ok(h.spawned[1].child.kills.includes('SIGTERM'));
});

test('without agmsgd mode no fetch child starts', async (t) => {
  const h = fetchHarness(t, { mode: 'standalone' });
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0);
});

test('a fetch child is started as a process group leader and stopped as a group, TERM first and KILL after the grace', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned[0].opts.detached, true);
  const pid = h.spawned[0].child.pid;
  // The engine goes back to standalone mode: the fetch child is asked to stop...
  writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(h.groupSignals, [[pid, 'SIGTERM']]);
  // ...and, when it ignores that, killed on a later poll once the grace has passed. Not before.
  h.advance(4_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.groupSignals, [[pid, 'SIGTERM']]);
  h.advance(2_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.groupSignals, [[pid, 'SIGTERM'], [pid, 'SIGKILL']]);
  await h.supervisor.pollOnce();
  assert.equal(h.groupSignals.length, 2, 'a child is killed once');
});

test('a fetch team switched to the engine, or removed from the list, has its running round trip stopped the same way', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  const pid = h.spawned[0].child.pid;
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.mode'), 'engine\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(h.groupSignals.at(0), [pid, 'SIGTERM']);
  h.advance(6_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.groupSignals.at(-1), [pid, 'SIGKILL']);
});

test('stopping agmsgd ends a running round trip, and kills it when it does not end', async (t) => {
  const h = fetchHarness(t, { supervisor: { now: Date.now, limits: { KILL_GRACE_MS: 60 } } });
  await h.supervisor.pollOnce();
  const pid = h.spawned[0].child.pid;
  h.spawned[0].child.autoExit = false;
  const done = h.supervisor.stop();
  await new Promise((resolve) => setTimeout(resolve, 200));
  await done;
  assert.deepEqual(h.groupSignals.map((entry) => entry[1]), ['SIGTERM', 'SIGKILL']);
  assert.ok(h.groupSignals.every((entry) => entry[0] === pid));
});

test('the fetch interval is the operator\'s sync.fetch_interval_seconds, 10 to 3600, and the default otherwise', async (t) => {
  const h = fetchHarness(t);
  assert.equal(fetchIntervalMs(h.root), FETCH_TICK_MS);
  const config = path.join(h.root, 'db', 'config.yaml');
  mkdirSync(path.join(h.root, 'db'), { recursive: true });
  const write = (body) => writeFileSync(config, body);
  write('delivery:\n  monitor:\n    x: 1\n\nsync:\n  fetch_interval_seconds: 20 # seconds\n');
  assert.equal(fetchIntervalMs(h.root), 20_000);
  for (const bad of ['5', '4000', 'abc', '']) {
    write(`sync:\n  fetch_interval_seconds: ${bad}\n`);
    assert.equal(fetchIntervalMs(h.root), FETCH_TICK_MS, bad);
  }
  write('other:\n  fetch_interval_seconds: 20\n');
  assert.equal(fetchIntervalMs(h.root), FETCH_TICK_MS, 'only the sync section counts');
  // Read again at each tick: a change needs no restart.
  write('sync:\n  fetch_interval_seconds: 20\n');
  await h.supervisor.pollOnce();
  h.spawned[0].child.die(0);
  h.advance(19_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  h.advance(1_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
});

test('a stop signals the whole tree: the process group on POSIX, taskkill /T on Windows', () => {
  const calls = [];
  defaultSignalGroup(4242, 'SIGTERM', { platform: 'linux', kill: (...args) => calls.push(['kill', ...args]) });
  defaultSignalGroup(4242, 'SIGKILL', { platform: 'darwin', kill: (...args) => calls.push(['kill', ...args]) });
  defaultSignalGroup(4242, 'SIGTERM', { platform: 'win32', run: (...args) => calls.push(['run', args[0], args[1]]) });
  defaultSignalGroup(4242, 'SIGKILL', { platform: 'win32', run: (...args) => calls.push(['run', args[0], args[1]]) });
  assert.deepEqual(calls, [
    ['kill', -4242, 'SIGTERM'], ['kill', -4242, 'SIGKILL'],
    ['run', 'taskkill', ['/PID', '4242', '/T']], ['run', 'taskkill', ['/PID', '4242', '/T', '/F']],
  ]);
});

// ---- a wait on a server-bound fetch-mode team holds the engine ---------------

const runs = (h) => h.spawned.filter((s) => s.args[1] === 'run');
const fetchesOf = (h) => h.spawned.filter((s) => s.args[1] === 'fetch');
// The stamp an engine writes names its process (AGMSG_SYNC_ENGINE_ID, set by the supervisor at spawn);
// engineId: null writes one with no name, as a direct once or fetch run does.
const writeStamp = (h, team, at, durationMs, engineId = undefined) => {
  const latest = runs(h).filter((s) => s.args[3] === team).at(-1);
  const id = engineId === undefined ? latest?.opts?.env?.AGMSG_SYNC_ENGINE_ID : engineId;
  writeFileSync(path.join(h.root, 'run', `remote-sync.${team}.cycles.json`), JSON.stringify({ type: 'sync_cycle_stamp', first_success_at: at, last_success_at: at, last_duration_ms: durationMs, ...(id ? { engine_id: id } : {}) }));
};

test('an open wait runs the team engine instead of the fetch child, and never both at once', async (t) => {
  const h = fetchHarness(t);
  await h.supervisor.pollOnce();
  assert.equal(fetchesOf(h).length, 1);
  const release = h.supervisor.holdEngine('od');
  // The fetch child is still running: it is asked to end first, and no engine starts beside it.
  await h.supervisor.pollOnce();
  assert.equal(runs(h).length, 0);
  assert.ok(fetchesOf(h)[0].child.kills.length > 0 || h.groupSignals.length > 0, 'the running fetch child was not asked to end');
  fetchesOf(h)[0].child.die(0);
  await h.supervisor.pollOnce();
  assert.equal(runs(h).length, 1);
  assert.deepEqual(runs(h)[0].args.slice(1), ['run', '--team', 'od', '--interval', '15']);
  assert.equal(fetchesOf(h).length, 1, 'no further fetch child while the engine is held');
  h.advance(FETCH_TICK_MS * 3);
  await h.supervisor.pollOnce();
  assert.equal(fetchesOf(h).length, 1);
  assert.equal(runs(h).length, 1);
  release();
});

test('after the last wait ends the engine runs for the grace, then stops and the fetch ticks resume; a wait inside the grace reuses the child', async (t) => {
  const h = fetchHarness(t);
  const first = h.supervisor.holdEngine('od');
  await h.supervisor.pollOnce();
  assert.equal(runs(h).length, 1);
  const engine = runs(h)[0].child;
  first();
  h.advance(10_000);
  await h.supervisor.pollOnce();
  assert.equal(engine.kills.length, 0, 'the engine was stopped inside the grace');
  // A wait opening inside the grace reuses the running child.
  const second = h.supervisor.holdEngine('od');
  h.advance(60_000);
  await h.supervisor.pollOnce();
  assert.equal(runs(h).length, 1);
  assert.equal(engine.kills.length, 0);
  second();
  h.advance(31_000);
  await h.supervisor.pollOnce();
  assert.ok(engine.kills.includes('SIGTERM'), 'the engine was not stopped after the grace');
  engine.die(0, 'SIGTERM');
  await h.supervisor.pollOnce();
  assert.equal(fetchesOf(h).length, 1, 'the plain fetch ticks resume once the engine has ended');
  assert.equal(runs(h).length, 1);
});

test('a team without a server binding or in engine mode is not affected by holdEngine', async (t) => {
  const h = harness(t, { teams: ['alpha'] });
  await h.supervisor.pollOnce();
  assert.equal(runs(h).length, 1);
  const release = h.supervisor.holdEngine('alpha');
  release();
  h.advance(60_000);
  await h.supervisor.pollOnce();
  assert.equal(runs(h)[0].child.kills.length, 0, 'an engine-mode team keeps its engine whatever a wait does');
  // holdEngine for a team that is not connected starts nothing.
  const none = h.supervisor.holdEngine('nobody');
  await h.supervisor.pollOnce();
  assert.equal(runs(h).length, 1);
  none();
});

test('roundSince: only a round that began after the question and completed on this engine process counts', async (t) => {
  const h = fetchHarness(t);
  const release = h.supervisor.holdEngine('od');
  assert.equal(h.supervisor.roundSince('od', 0).ok, false, 'no engine yet');
  await h.supervisor.pollOnce();
  const startedAt = h.clock.t;
  assert.equal(h.supervisor.roundSince('od', startedAt).ok, false, 'a running engine with no completed round');
  const iso = (ms) => new Date(ms).toISOString();
  // A round from before this engine process started.
  writeStamp(h, 'od', iso(startedAt - 5_000), 1_000);
  assert.equal(h.supervisor.roundSince('od', startedAt - 100_000).ok, false, 'a stamp from an earlier engine process');
  // Completed after the engine started, but began before the question.
  h.advance(20_000);
  const asked = h.clock.t;
  writeStamp(h, 'od', iso(asked + 2_000), 5_000);
  const early = h.supervisor.roundSince('od', asked);
  assert.equal(early.ok, false, 'a round that began before the question');
  // Began after the question and completed.
  h.advance(10_000);
  writeStamp(h, 'od', iso(h.clock.t), 2_000);
  const ok = h.supervisor.roundSince('od', asked);
  assert.equal(ok.ok, true);
  assert.equal(ok.completed_at, iso(h.clock.t));
  // A stamp that cannot say how long the round took proves nothing.
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.cycles.json'), JSON.stringify({ type: 'sync_cycle_stamp', last_success_at: iso(h.clock.t), engine_id: runs(h).at(-1).opts.env.AGMSG_SYNC_ENGINE_ID }));
  assert.equal(h.supervisor.roundSince('od', asked).ok, false);
  // An engine that is failing (named state) completes nothing.
  writeStamp(h, 'od', iso(h.clock.t), 1_000);
  writeFileSync(path.join(h.root, 'run', 'remote-sync.od.refusal.json'), JSON.stringify({ at: iso(h.clock.t + 1), status: 429, code: 'rate_limited' }));
  await h.supervisor.pollOnce();
  assert.equal(h.supervisor.roundSince('od', asked).ok, false, 'an engine in a refused state does not count');
  release();
});

test('the wait chain with the real supervisor: the engine is held for the wait, and nothing is said only after a round that began after the question', async (t) => {
  const { createServerAwareWait } = await import('../scripts/daemon/agent-wait-cover.mjs');
  const { createWaitRegistry } = await import('../scripts/daemon/agent-wait.mjs');
  const h = fetchHarness(t);
  const NOTHING = { type: 'nothing', checked_at: 'x' };
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => h.supervisor });
  let slept = 0;
  const reg = createWaitRegistry({
    check: w.check, hold: w.hold, pollMs: 1000, now: () => h.clock.t, isoNow: () => new Date(h.clock.t).toISOString(),
    sleep: async (ms) => {
      slept += 1; h.advance(ms);
      await h.supervisor.pollOnce();
      // The engine completes a round that began after the question, on its second sleep.
      if (slept === 2) writeStamp(h, 'od', new Date(h.clock.t).toISOString(), 500);
    },
  });
  const answers = [];
  const ctx = { closed: false, respond: (o) => answers.push(o), onClose: () => () => {} };
  await reg.onWait({ team: 'od', member: 'me', timeout_ms: 30_000 }, ctx);
  for (let i = 0; i < 400 && answers.length === 0; i += 1) await new Promise((r) => setImmediate(r));
  assert.equal(runs(h).length, 1, 'the engine was started for the wait');
  assert.equal(answers[0]?.type, 'nothing');
  // The wait is over: the engine is released and stops after the grace.
  h.advance(40_000);
  await h.supervisor.pollOnce();
  assert.ok(runs(h)[0].child.kills.includes('SIGTERM'));
});

test('an engine started for a wait on an on-demand team is told to keep the read-state round to once a minute; an engine-mode team is not', async (t) => {
  const h = fetchHarness(t);
  addTeam(h.root, 'plain');
  const release = h.supervisor.holdEngine('od');
  await h.supervisor.pollOnce();
  const od = runs(h).find((s) => s.args[3] === 'od');
  const plain = runs(h).find((s) => s.args[3] === 'plain');
  assert.equal(od.opts.env.AGMSG_SYNC_READ_STATE_IDLE_MS, '1');
  assert.deepEqual(od.args.slice(1), ['run', '--team', 'od', '--interval', '15']);
  assert.deepEqual(plain.args.slice(1), ['run', '--team', 'plain']);
  assert.equal(plain.opts.env.AGMSG_SYNC_READ_STATE_IDLE_MS, undefined);
  release();
});

test('roundSince: a round written by anything but this engine process does not count (a direct once or fetch run, an earlier holder)', async (t) => {
  const h = fetchHarness(t);
  const release = h.supervisor.holdEngine('od');
  await h.supervisor.pollOnce();
  const first = runs(h).at(-1).opts.env.AGMSG_SYNC_ENGINE_ID;
  assert.match(first, /^[0-9a-f]{16}$/);
  const iso = (ms) => new Date(ms).toISOString();
  const asked = h.clock.t;
  h.advance(10_000);
  // An unrelated writer (no engine name) updates the shared stamp after the question.
  writeStamp(h, 'od', iso(h.clock.t), 1_000, null);
  assert.equal(h.supervisor.roundSince('od', asked).ok, false, 'a stamp with no engine name');
  // Another process's name.
  writeStamp(h, 'od', iso(h.clock.t), 1_000, 'ffffffffffffffff');
  assert.equal(h.supervisor.roundSince('od', asked).ok, false, 'a stamp naming another engine');
  // This engine's own round counts.
  writeStamp(h, 'od', iso(h.clock.t), 1_000, first);
  assert.equal(h.supervisor.roundSince('od', asked).ok, true);
  // A holder change: the engine is stopped and a new one started; the old one's stamp is not evidence.
  release();
  h.advance(31_000);
  await h.supervisor.pollOnce();
  runs(h).length; // the first engine is told to stop after the grace
  h.spawned.filter((s) => s.args[1] === 'run').at(-1).child?.die?.(0, 'SIGTERM');
  await h.supervisor.pollOnce();
  const release2 = h.supervisor.holdEngine('od');
  await h.supervisor.pollOnce();
  fetchesOf(h).at(-1)?.child?.die?.(0, 'SIGTERM');
  await h.supervisor.pollOnce();
  const second = runs(h).at(-1).opts.env.AGMSG_SYNC_ENGINE_ID;
  assert.notEqual(second, first);
  const asked2 = h.clock.t;
  h.advance(5_000);
  writeStamp(h, 'od', iso(h.clock.t), 1_000, first);
  assert.equal(h.supervisor.roundSince('od', asked2).ok, false, 'the stamp of the previous holder');
  writeStamp(h, 'od', iso(h.clock.t), 1_000, second);
  assert.equal(h.supervisor.roundSince('od', asked2).ok, true);
  release2();
});

test('an engine that ends with a stated error: status shows that line; a line with a URL or a secret-shaped word is not copied', async (t) => {
  const h = harness(t);
  await h.supervisor.pollOnce();
  const log = path.join(h.root, 'run', 'remote-sync.alpha.log');
  appendFileSync(log, 'connected team selected age-v1 but its authenticated sync configuration is missing\n');
  h.spawned[0].child.die(1);
  assert.match(h.state().reason, /exit 1\): connected team selected age-v1 but its authenticated sync configuration is missing; again in 5s/);
  h.advance(10_000);
  await h.supervisor.pollOnce();
  appendFileSync(log, `could not reach ${SECRET_ENDPOINT}\n`);
  h.spawned[1].child.die(1);
  assert.doesNotMatch(h.state().reason, /could not reach|:\/\//);
  assert.match(h.state().reason, /exit 1\); again in/);
});

function refuse(h, team, status, code = 'unauthenticated') {
  writeFileSync(path.join(h.root, 'run', `remote-sync.${team}.refusal.json`), `${JSON.stringify({ type: 'sync_refusal', status, code, at: new Date(h.clock.t).toISOString() })}\n`);
}

test('a 401 or 410 from a self-hosted server is a refusal the engine waits on: it keeps running, nothing ends it, and status names the answer', async (t) => {
  for (const status of [401, 410]) {
    const h = harness(t, { supervisor: { limits: { STALL_MS: 60_000 } } });
    addTeam(h.root, 'alpha', { endpoint: SELF_HOSTED_ENDPOINT });
    await h.supervisor.pollOnce();
    const child = h.spawned[0].child;
    refuse(h, 'alpha', status);
    h.advance(10 * 60_000);
    await h.supervisor.pollOnce();
    assert.equal(h.state().state, 'refused');
    assert.match(h.state().reason, new RegExp(`the server answered ${status}`));
    assert.deepEqual(child.kills, [], 'the engine is not ended');
    assert.equal(h.spawned.length, 1);
    for (let n = 0; n < 3; n += 1) { h.advance(24 * 60 * 60_000); await h.supervisor.pollOnce(); }
    assert.equal(h.state().state, 'refused', 'it stays a refusal, never a removed device');
  }
});

test('a 401 or 410 from agmsg cloud is a removed device: the engine is ended and not started again', async (t) => {
  for (const status of [401, 410]) {
    const h = harness(t, { supervisor: { limits: { STALL_MS: 60_000 } } });
    await h.supervisor.pollOnce();
    const child = h.spawned[0].child;
    child.autoExit = true;
    refuse(h, 'alpha', status);
    h.advance(1000);
    await h.supervisor.pollOnce();
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(h.state().state, 'removed');
    assert.match(h.state().reason, /removed by the server/);
    assert.deepEqual(child.kills, ['SIGTERM']);
    for (let n = 0; n < 3; n += 1) { h.advance(24 * 60 * 60_000); await h.supervisor.pollOnce(); }
    assert.equal(h.spawned.length, 1);
  }
});

test('a self-hosted server that answers device_replaced is still a removed device; a credential of the agmsg-cloud CLI makes a server agmsg cloud', async (t) => {
  assert.equal(classifyRefusal({ status: 401, code: 'device_replaced' }, { cloud: false }).state, 'removed');
  const home = mkdtempSync(path.join(tmpdir(), 'agmsgd-cloud-home-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  writeFileSync(path.join(home, 'credentials.json'), `${JSON.stringify({ 'https://sync.example.org': { token: 'x' } })}\n`);
  assert.equal(isAgmsgCloudEndpoint(SELF_HOSTED_ENDPOINT, { AGMSG_CLOUD_HOME: home }), true);
  assert.equal(isAgmsgCloudEndpoint('https://other.example.org/t/x', { AGMSG_CLOUD_HOME: home }), false);
  assert.equal(isAgmsgCloudEndpoint('https://other.agmsg.cloud/t/x', { AGMSG_CLOUD_HOME: path.join(home, 'none') }), true);
  assert.equal(isAgmsgCloudEndpoint('https://notagmsg.cloud/t/x', { AGMSG_CLOUD_HOME: path.join(home, 'none') }), false);
  assert.equal(isAgmsgCloudEndpoint('https://user@agmsg.cloud:8443/t/x', { AGMSG_CLOUD_HOME: path.join(home, 'none') }), true);
});

// A user unit for alpha under <root>/home/.config/systemd/user that runs `scripts` (this install's
// when it is <root>/scripts), enabled by a default.target.wants link (a plain copy is enough here).
// Sets env.HOME, which the supervisor reads on every check.
function userUnit(root, env, { scripts = path.join(root, 'scripts'), enabled = true, text: given = null } = {}) {
  env.HOME = path.join(root, 'home');
  const dir = path.join(env.HOME, '.config', 'systemd', 'user');
  mkdirSync(path.join(dir, 'default.target.wants'), { recursive: true });
  const text = given ?? `[Service]\nExecStart=/usr/bin/node ${scripts}/internal/remote-sync.mjs run --team alpha\n`;
  writeFileSync(path.join(dir, 'agmsg-remote-sync-alpha.service'), text);
  if (enabled) writeFileSync(path.join(dir, 'default.target.wants', 'agmsg-remote-sync-alpha.service'), text);
}

test('an enabled user unit of this install is given time at agmsgd start: no engine, a waiting state that does not count as serving, then taken and said', async (t) => {
  const env = { PATH: '/usr/bin' };
  const h = harness(t, { supervisor: { env } });
  userUnit(h.root, env);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0, 'the unit is waited for');
  assert.equal(h.state().state, 'waiting_for_unit');
  assert.equal(supervisorServesTeam(h.root, 'alpha', h.clock.t), false, 'an engine the unit starts now is not refused');
  h.advance(UNIT_WAIT_MS - 1_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0, 'still inside the wait');
  h.advance(6_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'taken after the wait, so sync is not left down');
  assert.equal(h.state().state, 'running');
  assert.ok(h.lines.some((l) => /alpha: your systemd unit agmsg-remote-sync-alpha\.service did not bring up its engine within 60 s; agmsgd runs the team so messages keep moving/.test(l)), h.lines.join('\n'));
});

test('when the unit brings its engine up inside the wait, agmsgd leaves the team to it, also after the wait', async (t) => {
  const env = { PATH: '/usr/bin' };
  const alive = new Set();
  const h = harness(t, { supervisor: {
    env,
    isAlive: (pid) => alive.has(pid),
    cmdlineOf: (pid) => (pid === 888 ? command : ''),
  } });
  let command = `node ${path.join(h.root, 'scripts', 'internal', 'remote-sync.mjs')} run --team alpha`;
  userUnit(h.root, env);
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'waiting_for_unit');
  // The unit's engine takes the lifetime lock (no supervisor named, no pidfile).
  alive.add(888);
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime'), JSON.stringify({ format: 1, team: 'alpha', pid: 888, supervisor: null }));
  h.advance(10_000);
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'held_elsewhere');
  h.advance(UNIT_WAIT_MS + 60_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0, 'no second engine beside the unit');
  assert.equal(h.state().state, 'held_elsewhere');
  // A pid in the record that now runs another install's engine is not this team's holder.
  command = 'node /elsewhere/agmsg-other/scripts/internal/remote-sync.mjs run --team alpha';
  h.advance(31_000);
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'another install\'s engine does not hold this team');
});

test('a unit that is not enabled, runs another install, a nested install or another team, or only mentions the path or passes it as data, is not waited for', async (t) => {
  const mentions = (root) => `[Service]\n# ${root}/scripts/internal/remote-sync.mjs run --team alpha\nEnvironment=SKILL_DIR=${root}\nExecStart=/usr/bin/true\n`;
  for (const unit of [{ enabled: false }, { scripts: '/elsewhere/agmsg-other/scripts' }, { text: 'mentions' },
    { text: 'otherteam' }, { text: 'nested' }, { text: 'data' }, { text: 'subcommand' }]) {
    const env = { PATH: '/usr/bin' };
    const h = harness(t, { supervisor: { env } });
    const given = unit.text === 'mentions' ? { text: mentions(h.root) }
      : unit.text === 'otherteam' ? { text: `[Service]\nExecStart=/usr/bin/node ${h.root}/scripts/internal/remote-sync.mjs run --team alphabet\n` }
      : unit.text === 'nested' ? { text: `[Service]\nExecStart=/usr/bin/node /x${h.root}/scripts/internal/remote-sync.mjs run --team alpha\n` }
      : unit.text === 'data' ? { text: `[Service]\nExecStart=/usr/bin/printf %s ${h.root}/scripts/remote-sync.sh run --team alpha\n` }
      : unit.text === 'subcommand' ? { text: `[Service]\nExecStart=/bin/bash ${h.root}/scripts/remote-sync.sh status run --team alpha\n` } : unit;
    userUnit(h.root, env, given);
    await h.supervisor.pollOnce();
    assert.equal(h.spawned.length, 1, JSON.stringify(unit));
  }
});

test('a unit that names the install through %h, as a hand-written user unit often does, is waited for', async (t) => {
  const env = { PATH: '/usr/bin' };
  const h = harness(t, { supervisor: { env } });
  userUnit(h.root, env, { text: '[Service]\nExecStart=/usr/bin/node %h/scripts/internal/remote-sync.mjs run --team alpha\n' });
  // The install sits right under the home here (as ~/.agents/skills/<name> does under a real one);
  // the unit directory is found through XDG_CONFIG_HOME.
  env.XDG_CONFIG_HOME = path.join(env.HOME, '.config');
  env.HOME = h.root;
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0);
  assert.equal(h.state().state, 'waiting_for_unit');
});

test('a unit whose ExecStart has a prefix, or runs remote-sync.sh with --team=, is waited for', async (t) => {
  for (const exec of ['-/usr/bin/node SCRIPTS/internal/remote-sync.mjs run --team alpha', '/bin/bash SCRIPTS/remote-sync.sh run --team=alpha --interval 5', '/usr/bin/env node SCRIPTS/internal/remote-sync.mjs run --team alpha', 'SCRIPTS/remote-sync.sh run --team alpha']) {
    const env = { PATH: '/usr/bin' };
    const h = harness(t, { supervisor: { env } });
    userUnit(h.root, env, { text: `[Service]\nExecStart=${exec.replace('SCRIPTS', path.join(h.root, 'scripts'))}\n` });
    await h.supervisor.pollOnce();
    assert.equal(h.spawned.length, 0, exec);
    assert.equal(h.state().state, 'waiting_for_unit', exec);
  }
});

test('on a stop, the engine this agmsgd started is ended even when it runs beside the child (Windows: bash execs node as its own process)', async (t) => {
  const signals = [];
  const engine = { pid: 9001, alive: true };
  const h = harness(t, {
    supervisor: {
      limits: { KILL_GRACE_MS: 5000 },
      signalProcess: (pid, signal) => { signals.push([pid, signal]); if (signal === 'SIGKILL') engine.alive = false; },
      cmdlineOf: (pid) => (pid === engine.pid ? 'node /x/scripts/internal/remote-sync.mjs run --team alpha' : ''),
    },
  });
  const isAlive = h.alive.has.bind(h.alive);
  h.alive.has = (pid) => (pid === engine.pid ? engine.alive : isAlive(pid));
  await h.supervisor.pollOnce();
  const { child } = h.spawned[0];
  // The engine's lifetime lock names this agmsgd, as the engine writes it from AGMSG_SYNC_SUPERVISED_BY.
  const lock = path.join(h.root, 'run', 'remote-sync.alpha.lifetime');
  writeFileSync(lock, JSON.stringify({ format: 1, team: 'alpha', pid: engine.pid, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } }));
  // The wrapper ends on SIGTERM; the engine beside it does not.
  child.kill = (signal) => { child.kills.push(signal); setImmediate(() => child.die(null, signal)); return true; };
  writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(child.kills, ['SIGTERM']);
  assert.deepEqual(signals, [[engine.pid, 'SIGTERM']]);
  await new Promise((resolve) => setImmediate(resolve));
  // The wrapper is gone but the engine is not: not reported stopped, and its pidfile stays, so a
  // standalone start waits instead of meeting the engine's lock.
  await h.supervisor.pollOnce();
  assert.equal(h.state().state, 'stopping');
  assert.ok(existsSync(path.join(h.root, 'run', 'remote-sync.alpha.pid')));
  h.advance(5000);
  await h.supervisor.pollOnce();
  assert.deepEqual(signals, [[engine.pid, 'SIGTERM'], [engine.pid, 'SIGKILL']], 'still running at the deadline, so it is killed');
  await h.supervisor.pollOnce();
  assert.notEqual(h.state().state, 'stopping');
  assert.ok(!existsSync(path.join(h.root, 'run', 'remote-sync.alpha.pid')));
});

test('on a stop, an engine beside the child whose command line cannot be read is tracked, never signalled, and the team is not reported stopped', async (t) => {
  for (const unreadableFrom of ['the stop', 'the deadline']) {
    const signals = [];
    let readable = unreadableFrom !== 'the stop';
    const h = harness(t, {
      supervisor: {
        limits: { KILL_GRACE_MS: 5000 },
        signalProcess: (pid, signal) => { signals.push([pid, signal]); },
        cmdlineOf: (pid) => (pid === 9001 && readable ? 'node /x/scripts/internal/remote-sync.mjs run --team alpha' : ''),
      },
    });
    h.alive.add(9001);
    await h.supervisor.pollOnce();
    const { child } = h.spawned[0];
    writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime'), JSON.stringify({ format: 1, team: 'alpha', pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } }));
    child.kill = (signal) => { child.kills.push(signal); setImmediate(() => child.die(null, signal)); return true; };
    writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
    await h.supervisor.pollOnce();
    const term = unreadableFrom === 'the stop' ? [] : [[9001, 'SIGTERM']];
    assert.deepEqual(signals, term, unreadableFrom);
    await new Promise((resolve) => setImmediate(resolve));
    readable = false;
    h.advance(5000);
    await h.supervisor.pollOnce();
    assert.deepEqual(signals, term, `no kill without a fresh check (${unreadableFrom})`);
    assert.equal(h.state().state, 'stopping', unreadableFrom);
    assert.match(h.file().reason, /could not be checked/u);
    assert.ok(existsSync(path.join(h.root, 'run', 'remote-sync.alpha.pid')));
    // Once it is gone, the stop is taken in.
    h.alive.delete(9001);
    await h.supervisor.pollOnce();
    assert.notEqual(h.state().state, 'stopping');
  }
});

test('a wrapper that ends on its own while its engine still runs beside it: that engine is ended before the team is restarted', async (t) => {
  const signals = [];
  const h = harness(t, {
    supervisor: {
      limits: { KILL_GRACE_MS: 5000, BACKOFF_BASE_MS: 1000 },
      signalProcess: (pid, signal) => { signals.push([pid, signal]); if (signal === 'SIGKILL') h.alive.delete(9001); },
      cmdlineOf: (pid) => (pid === 9001 ? 'node /x/scripts/internal/remote-sync.mjs run --team alpha' : ''),
    },
  });
  h.alive.add(9001);
  await h.supervisor.pollOnce();
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime'), JSON.stringify({ format: 1, team: 'alpha', pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } }));
  h.spawned[0].child.die(1);
  assert.deepEqual(signals, [[9001, 'SIGTERM']]);
  assert.equal(h.state().state, 'stopping');
  for (let n = 0; n < 3; n += 1) { h.advance(1000); await h.supervisor.pollOnce(); }
  assert.equal(h.spawned.length, 1, 'no second engine while the first still runs');
  h.advance(5000);
  await h.supervisor.pollOnce();
  assert.deepEqual(signals, [[9001, 'SIGTERM'], [9001, 'SIGKILL']]);
  for (let n = 0; n < 5; n += 1) { h.advance(5000); await h.supervisor.pollOnce(); }
  assert.equal(h.spawned.length, 2, 'started again once the old engine is gone');
});
test('on a stop, an engine beside the child that another agmsgd or a user started is not touched', async (t) => {
  for (const supervisor of [null, { pid: process.pid + 1, started_at: '2026-11-30T10:00:00.000Z' }, { pid: process.pid, started_at: '2026-11-29T10:00:00.000Z' }]) {
    const signals = [];
    const h = harness(t, {
      supervisor: {
        signalProcess: (pid, signal) => { signals.push([pid, signal]); },
        cmdlineOf: (pid) => (pid === 9001 ? 'node /x/scripts/internal/remote-sync.mjs run --team alpha' : ''),
      },
    });
    h.alive.add(9001);
    await h.supervisor.pollOnce();
    writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime'), JSON.stringify({ format: 1, team: 'alpha', pid: 9001, supervisor }));
    writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
    await h.supervisor.pollOnce();
    assert.deepEqual(h.spawned[0].child.kills, ['SIGTERM']);
    assert.deepEqual(signals, [], JSON.stringify(supervisor));
  }
});

test('a restart with an engine beside the child starts the fresh one only after that engine is gone', async (t) => {
  const signals = [];
  const h = harness(t, {
    supervisor: {
      signalProcess: (pid, signal) => { signals.push([pid, signal]); },
      cmdlineOf: (pid) => (pid === 9001 ? 'node /x/scripts/internal/remote-sync.mjs run --team alpha' : ''),
    },
  });
  h.alive.add(9001);
  await h.supervisor.pollOnce();
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime'), JSON.stringify({ format: 1, team: 'alpha', pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } }));
  writeFileSync(supervisorRestartPath(h.root, 'alpha'), 'now\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(signals, [[9001, 'SIGTERM']]);
  h.spawned[0].child.die(null, 'SIGTERM');
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'no second engine while the first may still hold the team');
  assert.ok(!h.lines.some((l) => /restart requested|stopped by agmsgd/u.test(l)) || h.state().state === 'stopping');
  h.alive.delete(9001);
  await h.supervisor.pollOnce();
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 2);
});

test('on Windows the engine is started as node itself, with what remote-sync.sh gives it, so the child is the engine', async (t) => {
  const env = { PATH: 'C:\\Windows', CURL_CA_BUNDLE: 'C:\\ca.pem', AGMSG_STORAGE_PATH: 'D:\\store\\' };
  const h = harness(t, { supervisor: { platform: 'win32', env } });
  await h.supervisor.pollOnce();
  const { command, args, opts } = h.spawned[0];
  assert.equal(command, process.execPath);
  assert.deepEqual(args, [path.join(h.root, 'scripts', 'internal', 'remote-sync.mjs'), 'run', '--team', 'alpha']);
  assert.equal(opts.env.SKILL_DIR, h.root);
  assert.equal(opts.env.AGMSG_SYNC_STORAGE_DIR, 'D:\\store');
  assert.equal(opts.env.AGMSG_SYNC_TRUST_DIR, path.join(h.root, 'run', 'remote-trust'));
  assert.equal(opts.env.AGMSG_SYNC_DRIVER, path.join(h.root, 'scripts', 'internal', 'storage-sync-driver.sh'));
  assert.equal(opts.env.AGMSG_SYNC_NODE_BIN, process.execPath);
  assert.equal(opts.env.AGMSG_SYNC_CIPHER_HELPER, path.join(h.root, 'scripts', 'internal', 'sync-cipher-cli.mjs'));
  // The helper path names a file with an entry point: given a request it
  // cannot parse it fails loudly, where a library file ends with exit 0 and no
  // output and every push cycle would then seal nothing.
  const helper = spawnSync(process.execPath, [path.join(import.meta.dirname, '..', 'scripts', 'internal', 'sync-cipher-cli.mjs'), 'seal'], { input: 'not json', encoding: 'utf8', timeout: 20000 });
  assert.equal(path.basename(opts.env.AGMSG_SYNC_CIPHER_HELPER), 'sync-cipher-cli.mjs');
  assert.equal(helper.status, 1, helper.stderr);
  assert.equal(opts.env.NODE_EXTRA_CA_CERTS, 'C:\\ca.pem');
  assert.equal(opts.env.AGMSG_SYNC_SUPERVISED, 'agmsgd');
  // AGMSG_NODE chooses the node, as remote-sync.sh's agmsg_resolve_node does.
  const h2 = harness(t, { supervisor: { platform: 'win32', env: { AGMSG_NODE: 'C:\\node\\node.exe' } } });
  await h2.supervisor.pollOnce();
  assert.equal(h2.spawned[0].command, 'C:\\node\\node.exe');
  assert.equal(h2.spawned[0].opts.env.AGMSG_SYNC_STORAGE_DIR, path.join(h2.root, 'db'));
  // Elsewhere it stays bash remote-sync.sh, whose exec replaces the bash.
  const h3 = harness(t, { supervisor: { platform: 'darwin' } });
  await h3.supervisor.pollOnce();
  assert.equal(h3.spawned[0].command, 'bash');
});

const settled = () => new Promise((resolve) => setImmediate(resolve));
const engineLine = (root, team = 'alpha') => `"C:\\Program Files\\nodejs\\node.exe" ${path.join(root, 'scripts', 'internal', 'remote-sync.mjs')} run --team ${team}`;
const ENGINE_STARTED = '2026-11-30T10:00:01.000Z';
const lockFile = (root, record) => writeFileSync(path.join(root, 'run', 'remote-sync.alpha.lifetime'), JSON.stringify({ format: 1, team: 'alpha', token: 't1', started_at: ENGINE_STARTED, ...record }));

test('on Windows the engine beside the child is signalled only when proven by its command line and creation time', async (t) => {
  const before = Date.parse(ENGINE_STARTED) - 500;
  const after = Date.parse(ENGINE_STARTED) + 60_000;
  for (const [label, facts, expected] of [
    ['this engine', (root) => ({ startMs: before, command: engineLine(root) }), [[9001, 'SIGTERM']]],
    ['another program', () => ({ startMs: before, command: 'notepad.exe' }), []],
    ['an unrelated node program', () => ({ startMs: before, command: 'node.exe C:\\dev\\server.js' }), []],
    ['another install\'s engine', () => ({ startMs: before, command: '"C:\\node\\node.exe" C:\\elsewhere\\scripts\\internal\\remote-sync.mjs run --team alpha' }), []],
    ['created after the record', (root) => ({ startMs: after, command: engineLine(root) }), []],
    ['unreadable', () => null, []],
  ]) {
    let cmdlineReads = 0;
    let root = '';
    const h = harness(t, {
      supervisor: {
        platform: 'win32',
        processFactsOf: (pid) => Promise.resolve(pid === 9001 ? facts(root) : null),
        cmdlineOf: () => { cmdlineReads += 1; return ''; },
      },
    });
    root = h.root;
    h.alive.add(9001);
    await h.supervisor.pollOnce();
    lockFile(h.root, { pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } });
    writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
    await h.supervisor.pollOnce();
    await settled();
    assert.deepEqual(h.signals, expected, label);
    assert.equal(cmdlineReads, 0, label);
  }
});

test('an engine whose check failed once is checked again on later polls, so a stop does not wait for ever', async (t) => {
  let facts = null;
  const h = harness(t, {
    supervisor: {
      platform: 'win32', limits: { KILL_GRACE_MS: 5000 },
      signalProcess: (pid, signal) => { h.signals.push([pid, signal]); if (signal === 'SIGKILL') h.alive.delete(9001); },
      processFactsOf: (pid) => Promise.resolve(pid === 9001 ? facts : null),
    },
  });
  h.alive.add(9001);
  await h.supervisor.pollOnce();
  const { child } = h.spawned[0];
  lockFile(h.root, { pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } });
  // A real child reports its exit once.
  child.kill = (signal) => { child.kills.push(signal); if (!child.exited) { child.exited = true; setImmediate(() => child.die(null, signal)); } return true; };
  writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
  await h.supervisor.pollOnce();
  await settled();
  h.advance(5000);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.signals, []);
  assert.equal(h.state().state, 'stopping');
  facts = { startMs: Date.parse(ENGINE_STARTED) - 500, command: engineLine(h.root) };
  h.advance(1000);
  await h.supervisor.pollOnce();
  await settled();
  assert.deepEqual(h.signals, [], 'a failed read is not retried on every poll');
  h.advance(30_000);
  await h.supervisor.pollOnce();
  await settled();
  assert.deepEqual(h.signals, [[9001, 'SIGKILL']]);
  await h.supervisor.pollOnce();
  assert.notEqual(h.state().state, 'stopping');
});

test('on Windows an engine left by an agmsgd that was killed is ended only when proven, with a fresh query for each signal', async (t) => {
  const queries = [];
  let root = '';
  const h = harness(t, {
    supervisor: {
      platform: 'win32', limits: { KILL_GRACE_MS: 5000 },
      processFactsOf: (pid) => { queries.push(pid); return Promise.resolve({ startMs: Date.parse(ENGINE_STARTED) - 500, command: engineLine(root) }); },
    },
  });
  root = h.root;
  h.alive.add(7001);
  lockFile(h.root, { pid: 7001, supervisor: { pid: 999999, started_at: '2026-11-29T10:00:00.000Z' } });
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 0, 'not started beside it');
  assert.match(h.state().reason, /checking whether pid 7001/u);
  await settled();
  assert.deepEqual(h.signals, [[7001, 'SIGTERM']]);
  h.advance(1000);
  await h.supervisor.pollOnce();
  assert.match(h.state().reason, /ending the engine \(pid 7001\) that a previous agmsgd started/u);
  assert.deepEqual(queries, [7001]);
  // Still alive after the grace: SIGKILL, after a query of its own.
  h.advance(5000);
  await h.supervisor.pollOnce();
  await settled();
  assert.deepEqual(queries, [7001, 7001], 'the SIGKILL waits for a query of its own');
  assert.deepEqual(h.signals, [[7001, 'SIGTERM'], [7001, 'SIGKILL']]);
  assert.equal(h.spawned.length, 0);
});

test('on Windows the SIGKILL to an engine beside the child waits for a query of its own, never the SIGTERM\'s answer', async (t) => {
  const queries = [];
  let root = '';
  const h = harness(t, {
    supervisor: {
      platform: 'win32', limits: { KILL_GRACE_MS: 5000 },
      processFactsOf: (pid) => { queries.push(pid); return Promise.resolve({ startMs: Date.parse(ENGINE_STARTED) - 500, command: engineLine(root) }); },
    },
  });
  root = h.root;
  h.alive.add(9001);
  await h.supervisor.pollOnce();
  const { child } = h.spawned[0];
  lockFile(h.root, { pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } });
  child.kill = (signal) => { child.kills.push(signal); if (!child.exited) { child.exited = true; setImmediate(() => child.die(null, signal)); } return true; };
  writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
  await h.supervisor.pollOnce();
  await settled();
  assert.deepEqual(h.signals, [[9001, 'SIGTERM']]);
  // The engine ignores it; at the deadline the SIGKILL is sent only after a new query.
  h.advance(5000);
  await h.supervisor.pollOnce();
  await settled();
  assert.deepEqual(queries, [9001, 9001]);
  assert.deepEqual(h.signals, [[9001, 'SIGTERM'], [9001, 'SIGKILL']]);
});

test('off Windows an engine left by an agmsgd that was killed is ended through the signal seam when its command line is this team\'s engine', async (t) => {
  let root = '';
  const h = harness(t, { supervisor: { platform: 'linux', cmdlineOf: (pid) => (pid === 7001 ? `node ${path.join(root, 'scripts', 'internal', 'remote-sync.mjs')} run --team alpha` : '') } });
  root = h.root;
  h.alive.add(7001);
  lockFile(h.root, { pid: 7001, supervisor: { pid: 999999, started_at: '2026-11-29T10:00:00.000Z' } });
  await h.supervisor.pollOnce();
  assert.deepEqual(h.signals, [[7001, 'SIGTERM']]);
  assert.equal(h.spawned.length, 0);
});

test('on Windows a stale lock whose pid now runs an unrelated node program (a reused pid, a reboot) never gets it signalled and does not hold the team', async (t) => {
  const h = harness(t, {
    supervisor: {
      platform: 'win32',
      processFactsOf: (pid) => Promise.resolve(pid === 7001 ? { startMs: Date.parse(ENGINE_STARTED) + 3_600_000, command: '"C:\\Program Files\\nodejs\\node.exe" C:\\dev\\app\\server.js' } : null),
    },
  });
  h.alive.add(7001);
  lockFile(h.root, { pid: 7001, supervisor: { pid: 999999, started_at: '2026-11-29T10:00:00.000Z' } });
  await h.supervisor.pollOnce();
  await settled();
  h.advance(1000);
  await h.supervisor.pollOnce();
  assert.deepEqual(h.signals, []);
  assert.ok(h.alive.has(7001));
  assert.equal(existsSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime')), false, 'the stale lock is removed');
  assert.equal(h.spawned.length, 1, 'agmsgd runs the team');
  assert.ok(h.lines.some((line) => /no longer an agmsg engine; the stale lock was removed and nothing was signalled/u.test(line)));
});

test('on Windows a left engine that cannot be proven is not signalled, no second engine starts, and it is said', async (t) => {
  const early = Date.parse(ENGINE_STARTED) - 500;
  for (const facts of [
    () => null,
    (root) => ({ startMs: Date.parse(ENGINE_STARTED) + 60_000, command: engineLine(root) }),
    // An engine started by a node binary under another name, or through a path the install roots do
    // not cover, may still be the real engine: its lock is kept.
    (root) => ({ startMs: early, command: engineLine(root).replace('node.exe', 'node22.exe') }),
    () => ({ startMs: early, command: '"C:\\node\\node.exe" D:\\link\\agmsg\\scripts\\internal\\remote-sync.mjs run --team alpha' }),
  ]) {
    let root = '';
    const h = harness(t, {
      supervisor: {
        platform: 'win32',
        processFactsOf: () => Promise.resolve(facts(root)),
      },
    });
    root = h.root;
    h.alive.add(7001);
    lockFile(h.root, { pid: 7001, supervisor: { pid: 999999, started_at: '2026-11-29T10:00:00.000Z' } });
    await h.supervisor.pollOnce();
    await settled();
    h.advance(1000);
    await h.supervisor.pollOnce();
    assert.deepEqual(h.signals, []);
    assert.equal(h.spawned.length, 0);
    assert.match(h.state().reason, /pid 7001.*could not be checked; it is not ended and no second engine is started.*taskkill \/PID 7001 \/F/u);
    assert.ok(existsSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime')), 'the lock is kept');
  }
});

test('on Windows a pid that ends, or a lock that changes, while the query runs is not signalled', async (t) => {
  for (const change of ['pid ends', 'lock changes']) {
    const pending = [];
    let root = '';
    const h = harness(t, {
      supervisor: { platform: 'win32', processFactsOf: () => new Promise((resolve) => pending.push(resolve)) },
    });
    root = h.root;
    h.alive.add(7001);
    lockFile(h.root, { pid: 7001, supervisor: { pid: 999999, started_at: '2026-11-29T10:00:00.000Z' } });
    await h.supervisor.pollOnce();
    if (change === 'pid ends') h.alive.delete(7001);
    else lockFile(h.root, { pid: 7001, token: 't2', supervisor: { pid: 999999, started_at: '2026-11-29T10:00:00.000Z' } });
    pending.shift()({ startMs: Date.parse(ENGINE_STARTED) - 500, command: engineLine(root) });
    await settled();
    assert.deepEqual(h.signals, [], change);
  }
});

test('agmsgd stopping with an engine it could not end says so with the pid and how to end it, never stopped', async (t) => {
  const h = harness(t, {
    supervisor: { platform: 'win32', limits: { KILL_GRACE_MS: 0 } },
  });
  h.alive.add(9001);
  await h.supervisor.pollOnce();
  const { child } = h.spawned[0];
  lockFile(h.root, { pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } });
  child.kill = (signal) => { child.kills.push(signal); setImmediate(() => child.die(null, signal)); return true; };
  await h.supervisor.stop();
  assert.equal(h.file().state, 'stopping');
  assert.match(h.file().reason, /^agmsgd stopped, but the engine \(pid 9001\) it started may still run.*taskkill \/PID 9001 \/F$/u);
  assert.deepEqual(h.signals, []);
});

test('on Windows the process query does not hold agmsgd up, runs one at a time, is spaced out when it fails, and is skipped for a pid that is gone', async (t) => {
  const calls = [];
  const pending = [];
  let root = '';
  const h = harness(t, {
    teams: ['alpha', 'beta'],
    supervisor: {
      platform: 'win32', limits: { KILL_GRACE_MS: 5000 },
      processFactsOf: (pid) => { calls.push(pid); return new Promise((resolve) => pending.push(resolve)); },
    },
  });
  root = h.root;
  h.alive.add(9001);
  await h.supervisor.pollOnce();
  const alpha = h.spawned.find((s) => s.args.includes('alpha')).child;
  lockFile(h.root, { pid: 9001, supervisor: { pid: process.pid, started_at: '2026-11-30T10:00:00.000Z' } });
  writeFileSync(path.join(h.root, 'run', 'sync-mode'), 'standalone\n');
  await h.supervisor.pollOnce();
  // The query is under way: the poll returned without waiting, and nothing is signalled yet.
  assert.deepEqual(calls, [9001]);
  assert.deepEqual(h.signals, []);
  assert.deepEqual(alpha.kills, ['SIGTERM']);
  for (let n = 0; n < 5; n += 1) { h.advance(1000); await h.supervisor.pollOnce(); }
  assert.deepEqual(calls, [9001], 'one query at a time');
  pending.shift()(null);
  await settled();
  for (let n = 0; n < 10; n += 1) { h.advance(1000); await h.supervisor.pollOnce(); }
  assert.deepEqual(calls, [9001], 'a failed query is tried again only after 30 s');
  h.advance(30_000);
  await h.supervisor.pollOnce();
  assert.deepEqual(calls, [9001, 9001]);
  // Once the pid is gone, no signal and no further query.
  h.alive.delete(9001);
  pending.shift()({ startMs: Date.parse(ENGINE_STARTED) - 500, command: engineLine(root) });
  await settled();
  for (let n = 0; n < 5; n += 1) { h.advance(30_000); await h.supervisor.pollOnce(); }
  assert.deepEqual(calls, [9001, 9001]);
  assert.deepEqual(h.signals, []);
});
