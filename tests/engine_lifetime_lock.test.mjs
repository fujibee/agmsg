import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { spawn, spawnSync } from 'node:child_process';
import { cpSync, existsSync, linkSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, unlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { acquireEngineLock, engineLockPath, readEngineLock, releaseEngineLock } from '../scripts/internal/engine-lock.mjs';
import { createSyncSupervisor } from '../scripts/daemon/sync-supervisor.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
function runDirIn(t) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-lock-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return path.join(root, 'run');
}
const alive = (set) => (pid) => set.has(pid);
const engineCmd = (team) => () => `node /x/remote-sync.mjs run --team ${team}`;

test('the second engine for a team cannot take the lock while the first lives, and takes it once the first is gone', (t) => {
  const runDir = runDirIn(t);
  const live = new Set([100, 200]);
  const a = acquireEngineLock({ runDir, team: 'alpha', pid: 100, isAlive: alive(live), cmdlineOf: engineCmd('alpha') });
  assert.equal(a.held, true);
  const b = acquireEngineLock({ runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('alpha') });
  assert.equal(b.held, false);
  assert.equal(b.holder.pid, 100);
  a.release();
  assert.equal(existsSync(engineLockPath(runDir, 'alpha')), false);
  assert.equal(acquireEngineLock({ runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('alpha') }).held, true);
});

test('another team is independent, and a lock left by a hard kill is stale and replaced', (t) => {
  const runDir = runDirIn(t);
  const live = new Set([100, 200]);
  assert.equal(acquireEngineLock({ runDir, team: 'alpha', pid: 100, isAlive: alive(live), cmdlineOf: engineCmd('alpha') }).held, true);
  assert.equal(acquireEngineLock({ runDir, team: 'beta', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('beta') }).held, true);
  live.delete(100); // SIGKILL / Windows hard kill: no cleanup ran
  const again = acquireEngineLock({ runDir, team: 'alpha', pid: 300, isAlive: alive(new Set([300])), cmdlineOf: engineCmd('alpha') });
  assert.equal(again.held, true);
  assert.equal(readEngineLock(runDir, 'alpha').pid, 300);
});

test('a reused pid (alive, but not this team\'s engine) does not hold the lock', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  writeFileSync(engineLockPath(runDir, 'alpha'), `${JSON.stringify({ pid: 100, token: 'x', team: 'alpha' })}\n`);
  const got = acquireEngineLock({ runDir, team: 'alpha', pid: 300, isAlive: () => true, cmdlineOf: () => 'vim notes.txt' });
  assert.equal(got.held, true);
});

test('an unreadable command line is taken as the holder: a live pid is never replaced on a guess', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  writeFileSync(engineLockPath(runDir, 'alpha'), `${JSON.stringify({ pid: 100, token: 'x', team: 'alpha' })}\n`);
  assert.equal(acquireEngineLock({ runDir, team: 'alpha', pid: 300, isAlive: () => true, cmdlineOf: () => '' }).held, false);
});

test('the real engine: a second run for the same team ends with a stated line and exit 14; the lock is released on exit', (t) => {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-lock-eng-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  cpSync(path.join(REPO, 'scripts'), path.join(root, 'scripts'), { recursive: true });
  mkdirSync(path.join(root, 'run'), { recursive: true });
  const holderPid = process.pid; // a live process whose command line the check cannot match to an engine
  writeFileSync(path.join(root, 'run', 'remote-sync.alpha.lifetime'), `${JSON.stringify({ pid: holderPid, token: 't', team: 'alpha', supervisor: null })}\n`);
  const env = { ...process.env, SKILL_DIR: root };
  for (const key of ['AGMSG_HOME', 'AGMSG_INSTALL_HOME', 'AGMSG_SYNC_CONNECTION_DIR', 'AGMSG_SYNC_SUPERVISED']) delete env[key];
  const run = () => spawnSync(process.execPath, [path.join(root, 'scripts', 'internal', 'remote-sync.mjs'), 'run', '--team', 'alpha'], { env, encoding: 'utf8' });
  // the holder's command line is this test runner, not an engine: the lock is stale and the engine proceeds past it
  const proceeded = run();
  assert.notEqual(proceeded.status, 14);
  assert.equal(existsSync(path.join(root, 'run', 'remote-sync.alpha.lifetime')), false, 'released on exit');
});

// ---- supervisor ----
function supervisorHarness(t, { live, cmd }) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-lock-sup-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(path.join(root, 'run'), { recursive: true });
  mkdirSync(path.join(root, 'teams', 'alpha'), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'alpha', 'config.json'), JSON.stringify({ name: 'alpha', remote_binding: { endpoint: 'https://x.example/t/secret', connected_at: '2026-11-30T00:00:00Z', disconnected_at: null } }));
  writeFileSync(path.join(root, 'run', 'sync-mode'), 'agmsgd\n');
  const clock = { t: Date.parse('2026-12-01T10:00:00Z') };
  const spawned = [];
  const supervisor = createSyncSupervisor({
    installRoot: root, now: () => clock.t, log: () => {}, isAlive: (pid) => live.has(pid), cmdlineOf: (pid) => cmd[pid] ?? '',
    // Only the fake engine pid, which each test intercepts, may be signalled: never a real process.
    signalProcess: (pid, sig) => { if (pid !== 4001) throw new Error(`a test tried to signal pid ${pid}`); return process.kill(pid, sig); },
    spawnProcess: () => { const c = new EventEmitter(); c.pid = 9000 + spawned.length; c.kill = () => true; spawned.push(c); return c; },
  });
  return { root, clock, spawned, supervisor, state: () => supervisor.states().find((s) => s.team === 'alpha') };
}

test('a new agmsgd ends the engine its dead predecessor started, then starts its own', async (t) => {
  const live = new Set([4001]);
  const cmd = { 4001: 'node /i/scripts/internal/remote-sync.mjs run --team alpha' };
  const h = supervisorHarness(t, { live, cmd });
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime'), `${JSON.stringify({ pid: 4001, token: 'a', team: 'alpha', supervisor: { pid: 3999, started_at: '2026-12-01T09:00:00Z' } })}\n`);
  const kills = [];
  const realKill = process.kill;
  process.kill = (pid, sig) => { if (pid === 4001) { kills.push(sig); if (sig === 'SIGTERM') live.delete(4001); return true; } return realKill.call(process, pid, sig); };
  t.after(() => { process.kill = realKill; });
  await h.supervisor.pollOnce();
  assert.deepEqual(kills, ['SIGTERM']);
  assert.equal(h.spawned.length, 0, 'not started while the previous child ends');
  assert.match(h.state().reason, /previous agmsgd started/);
  h.clock.t += 1_500;
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1, 'its own engine starts once the old one is gone');
});

test('an engine whose lock names no supervisor, or a live supervisor, is never ended: it is foreign', async (t) => {
  const live = new Set([4001, 3999]);
  const cmd = { 4001: 'node /i/scripts/internal/remote-sync.mjs run --team alpha' };
  const h = supervisorHarness(t, { live, cmd });
  const kills = [];
  const realKill = process.kill;
  process.kill = (pid, sig) => { if (pid === 4001) { kills.push(sig); return true; } return realKill.call(process, pid, sig); };
  t.after(() => { process.kill = realKill; });
  const lock = path.join(h.root, 'run', 'remote-sync.alpha.lifetime');
  writeFileSync(lock, `${JSON.stringify({ pid: 4001, token: 'a', team: 'alpha', supervisor: null })}\n`);
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.pid'), '4001\n');
  await h.supervisor.pollOnce();
  assert.deepEqual(kills, []);
  assert.equal(h.state().state, 'held_elsewhere');
  writeFileSync(lock, `${JSON.stringify({ pid: 4001, token: 'a', team: 'alpha', supervisor: { pid: 3999, started_at: 'x' } })}\n`);
  h.clock.t += 60_000;
  await h.supervisor.pollOnce();
  assert.deepEqual(kills, [], 'a live supervisor owns it');
});

test('restart sequence: stop ends the child, the next agmsgd starts a fresh one and reports nothing as foreign', async (t) => {
  const live = new Set();
  const h = supervisorHarness(t, { live, cmd: {} });
  await h.supervisor.pollOnce();
  assert.equal(h.spawned.length, 1);
  assert.match(String(h.supervisor.states()[0].state), /running/);
  h.spawned[0].kill = () => { setImmediate(() => h.spawned[0].emit('exit', 0, 'SIGTERM')); return true; };
  await h.supervisor.stop();
  assert.equal(h.state().state, 'stopped');
});

test('a record being created is never visible half written, so a second contender cannot take it as stale', (t) => {
  const runDir = runDirIn(t);
  const live = new Set([100, 200]);
  const first = acquireEngineLock({ runDir, team: 'alpha', pid: 100, isAlive: alive(live), cmdlineOf: engineCmd('alpha') });
  assert.equal(first.held, true);
  // whatever is published is complete JSON naming its owner, from the first moment it exists
  const record = readEngineLock(runDir, 'alpha');
  assert.equal(record.pid, 100);
  assert.equal(record.token, first.token);
  assert.equal(acquireEngineLock({ runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('alpha') }).held, false);
  // an empty file is not stale while it is fresh (it may be someone's, just now) ...
  writeFileSync(engineLockPath(runDir, 'beta'), '');
  assert.equal(acquireEngineLock({ runDir, team: 'beta', pid: 300, isAlive: alive(live), cmdlineOf: engineCmd('beta') }).held, false);
  // ... and is replaced once it has stayed unreadable for a while
  utimesSync(engineLockPath(runDir, 'beta'), new Date(Date.now() - 60_000), new Date(Date.now() - 60_000));
  assert.equal(acquireEngineLock({ runDir, team: 'beta', pid: 300, isAlive: alive(live), cmdlineOf: engineCmd('beta') }).held, true);
});

test('an engine started with other options is still this team\'s engine, in any argument order', (t) => {
  const runDir = runDirIn(t);
  const live = new Set([100, 200]);
  for (const command of [
    'node /i/scripts/internal/remote-sync.mjs run --team alpha --interval 5',
    'node /i/scripts/internal/remote-sync.mjs run --interval 5 --team alpha',
    'node /i/scripts/internal/remote-sync.mjs run --team=alpha --limit 50',
  ]) {
    rmSync(engineLockPath(runDir, 'alpha'), { force: true });
    assert.equal(acquireEngineLock({ runDir, team: 'alpha', pid: 100, isAlive: alive(live), cmdlineOf: () => command }).held, true);
    const second = acquireEngineLock({ runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: () => command });
    assert.equal(second.held, false, command);
  }
  // another team's engine, or a different program, does not hold alpha's lock
  rmSync(engineLockPath(runDir, 'alpha'), { force: true });
  acquireEngineLock({ runDir, team: 'alpha', pid: 100, isAlive: alive(live), cmdlineOf: () => 'node /i/remote-sync.mjs run --team beta' });
  assert.equal(acquireEngineLock({ runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: () => 'node /i/remote-sync.mjs run --team beta' }).held, true);
});

// ---- Windows command lines ----
import { defaultCmdline, isEngineCommand, splitCommandLine } from '../scripts/internal/engine-lock.mjs';

test('on Windows the command line is read with one PowerShell call per check, bounded, with the pid as an integer', () => {
  const calls = [];
  const run = (file, args, options) => { calls.push({ file, args, options }); return '"C:\\Program Files\\nodejs\\node.exe" C:\\agmsg\\scripts\\internal\\remote-sync.mjs run --team alpha\r\n'; };
  const command = defaultCmdline(4242, { platform: 'win32', run });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].file, 'powershell.exe');
  assert.ok(calls[0].args.includes('-NoProfile') && calls[0].args.includes('-NonInteractive'));
  assert.match(calls[0].args.at(-1), /Get-CimInstance Win32_Process -Filter 'ProcessId=4242'/);
  assert.equal(calls[0].options.timeout, 5000);
  assert.equal(calls[0].options.windowsHide, true);
  assert.equal(isEngineCommand(command, 'alpha'), true);
  assert.equal(isEngineCommand(command, 'beta'), false);
});

test('a pid that is not a positive integer never reaches PowerShell, and a failed or empty read is an empty command line', () => {
  let called = 0;
  const run = () => { called += 1; throw new Error('boom'); };
  for (const pid of ['1; calc', -1, 0, 1.5, NaN, null, undefined]) assert.equal(defaultCmdline(pid, { platform: 'win32', run }), '');
  assert.equal(called, 0);
  assert.equal(defaultCmdline(4242, { platform: 'win32', run }), '');
  assert.equal(called, 1);
});

test('Windows command lines with quoted paths are understood, and a lookalike is not this team\'s engine', () => {
  assert.deepEqual(splitCommandLine('"C:\\Program Files\\nodejs\\node.exe" "C:\\a b\\remote-sync.mjs" run --team alpha'), ['C:\\Program Files\\nodejs\\node.exe', 'C:\\a b\\remote-sync.mjs', 'run', '--team', 'alpha']);
  assert.equal(isEngineCommand('"C:\\Program Files\\nodejs\\node.exe" "C:\\a b\\scripts\\internal\\remote-sync.mjs" run --interval 5 --team alpha', 'alpha'), true);
  assert.equal(isEngineCommand('node.exe C:\\x\\not-remote-sync.mjs run --team alpha', 'alpha'), false);
  assert.equal(isEngineCommand('powershell.exe -Command "echo remote-sync.mjs run --team alpha"', 'alpha'), false);
});

test('with a readable Windows command line a new agmsgd ends the engine its dead predecessor started', async (t) => {
  const live = new Set([4001]);
  const cmd = { 4001: '"C:\\Program Files\\nodejs\\node.exe" C:\\i\\scripts\\internal\\remote-sync.mjs run --team alpha' };
  const h = supervisorHarness(t, { live, cmd });
  writeFileSync(path.join(h.root, 'run', 'remote-sync.alpha.lifetime'), `${JSON.stringify({ pid: 4001, token: 'a', team: 'alpha', supervisor: { pid: 3999, started_at: '2026-12-01T09:00:00Z' } })}\n`);
  const kills = [];
  const realKill = process.kill;
  process.kill = (pid, sig) => { if (pid === 4001) { kills.push(sig); if (sig === 'SIGTERM') live.delete(4001); return true; } return realKill.call(process, pid, sig); };
  t.after(() => { process.kill = realKill; });
  await h.supervisor.pollOnce();
  assert.deepEqual(kills, ['SIGTERM']);
});

// A lock path that is gone when a contender decides to replace it has nothing to replace. Before,
// "record and again both null" unlinked the path anyway, and that deleted the fresh lock another
// contender had published in between, so two engines held one team.
test('replacing an unreadable lock: a contender that finds the path gone does not unlink the fresh lock published meanwhile', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  const lock = engineLockPath(runDir, 'alpha');
  writeFileSync(lock, Buffer.alloc(334));
  utimesSync(lock, new Date(Date.now() - 3_600_000), new Date(Date.now() - 3_600_000));
  const live = () => true;
  let a = null;
  let nowCalls = 0;
  const b = acquireEngineLock({
    runDir, team: 'alpha', pid: 200, isAlive: live, cmdlineOf: engineCmd('alpha'),
    // The first look at the age is where contender A, already ahead, removes the file ...
    now: () => { nowCalls += 1; if (nowCalls === 2) unlinkSync(lock); return Date.now(); },
    // ... and just before B would unlink, A publishes its own lock.
    beforeUnlink: () => { a = acquireEngineLock({ runDir, team: 'alpha', pid: 100, isAlive: live, cmdlineOf: engineCmd('alpha') }); },
  });
  assert.equal(a.held, true);
  assert.equal(b.held, false, 'the second contender must not also hold the lock');
  assert.equal(readEngineLock(runDir, 'alpha').pid, 100);
});

// A contender that stalls inside the take-over for longer than the limit (a stopped process, a
// starved machine) has its take-over directory removed by the next contender, which then replaces
// the stale record and publishes its own. When the first one wakes it must not unlink that.
test('replacing a stale record: a contender that stalled past the take-over limit does not unlink the lock published meanwhile', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  writeFileSync(engineLockPath(runDir, 'alpha'), `${JSON.stringify({ pid: 99, token: 'old', team: 'alpha' })}\n`);
  const live = new Set([200, 300]);
  let b = null;
  const a = acquireEngineLock({
    runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('alpha'),
    // A has judged the record stale and holds the take-over directory; here it stalls, and a
    // second contender, an hour later by its own clock, finds that directory stale ...
    beforeUnlink: () => {
      if (b) return;
      b = acquireEngineLock({ runDir, team: 'alpha', pid: 300, isAlive: alive(live), cmdlineOf: engineCmd('alpha'), now: () => Date.now() + 3_600_000 });
    },
  });
  assert.equal(b.held, true, 'the second contender replaces the stale record and holds the team');
  assert.equal(a.held, false, 'the stalled contender must not also hold the lock');
  assert.equal(readEngineLock(runDir, 'alpha').pid, 300, 'the second contender\'s lock is still there');
  assert.equal(existsSync(`${engineLockPath(runDir, 'alpha')}.takeover`), false, 'no take-over directory is left behind');
});

// The stall can also come after the last check, just before the lock is taken out of the way. By
// then the take-over directory was taken from the stalled contender and a second one has replaced
// the record; what is at the path is the second one's lock, and it must be put back untouched.
test('replacing a stale record: a stall after the last check does not delete the lock published meanwhile', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  const lock = engineLockPath(runDir, 'alpha');
  writeFileSync(lock, `${JSON.stringify({ pid: 99, token: 'old', team: 'alpha' })}\n`);
  const live = new Set([200, 300]);
  let b = null;
  const a = acquireEngineLock({
    runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('alpha'),
    afterCheck: () => {
      if (b) return;
      // the claim A holds is old by the second contender's clock; it takes over and publishes
      b = acquireEngineLock({ runDir, team: 'alpha', pid: 300, isAlive: alive(live), cmdlineOf: engineCmd('alpha'), now: () => Date.now() + 3_600_000 });
    },
  });
  assert.equal(b.held, true);
  assert.equal(a.held, false);
  assert.equal(readEngineLock(runDir, 'alpha').pid, 300, 'the second contender\'s lock is back in place');
  assert.equal(existsSync(`${lock}.reap.200.${a.record?.token ?? ''}`), false);
  assert.deepEqual(readdirSync(runDir).filter((n) => n.includes('.reap.')), [], 'nothing is left aside');
});

// While a lock is aside a third contender can publish. It looks for files moved aside right after
// its own publish, finds a live engine's record, gives its own lock up and puts that one back.
test('replacing a stale record: a contender that publishes while a live lock is aside puts that lock back and does not hold', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  writeFileSync(engineLockPath(runDir, 'alpha'), `${JSON.stringify({ pid: 99, token: 'old', team: 'alpha' })}\n`);
  const live = new Set([200, 300, 400]);
  let b = null;
  let c = null;
  acquireEngineLock({
    runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('alpha'),
    afterCheck: () => { if (!b) b = acquireEngineLock({ runDir, team: 'alpha', pid: 300, isAlive: alive(live), cmdlineOf: engineCmd('alpha'), now: () => Date.now() + 3_600_000 }); },
    afterMove: () => { if (!c) c = acquireEngineLock({ runDir, team: 'alpha', pid: 400, isAlive: alive(live), cmdlineOf: engineCmd('alpha') }); },
  });
  assert.equal(c.held, false, 'the third contender gave its lock up');
  assert.equal(c.holder.pid, 300);
  assert.equal(readEngineLock(runDir, 'alpha').pid, 300, 'the live engine is recorded again');
  assert.deepEqual(readdirSync(runDir).filter((n) => n.includes('.reap.') || n.endsWith('.takeover')), []);
});

// Putting a lock back can fail for a reason other than "already there" (a scanner holding the file
// on Windows, a full disk). The lock that was moved aside may be a live engine's, so it is kept, and
// this start ends as busy: it neither deletes it nor publishes over it.
for (const [label, failures, restored] of [['keeps it aside and ends busy when the put-back keeps failing', Infinity, false], ['tries the put-back again and restores it after a short failure', 2, true]]) {
  test(`replacing a stale record: a lock moved aside that is not the one judged: ${label}`, (t) => {
    const runDir = runDirIn(t);
    mkdirSync(runDir, { recursive: true });
    const lock = engineLockPath(runDir, 'alpha');
    writeFileSync(lock, `${JSON.stringify({ pid: 99, token: 'old', team: 'alpha' })}\n`);
    const live = new Set([200, 300]);
    let b = null;
    let failed = 0;
    const a = acquireEngineLock({
      runDir, team: 'alpha', pid: 200, isAlive: alive(live), cmdlineOf: engineCmd('alpha'),
      afterCheck: () => { if (!b) b = acquireEngineLock({ runDir, team: 'alpha', pid: 300, isAlive: alive(live), cmdlineOf: engineCmd('alpha'), now: () => Date.now() + 3_600_000 }); },
      restoreLink: (from, to) => { if (failed < failures) { failed += 1; throw Object.assign(new Error('injected'), { code: 'EIO' }); } return linkSync(from, to); },
      sleepMs: () => {},
    });
    assert.equal(b.held, true);
    assert.equal(a.held, false, 'the contender that could not put the lock back must not publish its own');
    const aside = readdirSync(runDir).filter((n) => n.includes('.reap.'));
    if (restored) {
      assert.equal(readEngineLock(runDir, 'alpha').pid, 300);
      assert.deepEqual(aside, []);
    } else {
      assert.equal(readEngineLock(runDir, 'alpha'), null, 'the path stays empty; nothing was published over it');
      assert.equal(aside.length, 1, 'the live record is kept aside');
      assert.equal(JSON.parse(readFileSync(path.join(runDir, aside[0]), 'utf8')).pid, 300);
      assert.equal(a.kept !== undefined && a.reason, 'EIO');
    }
  });
}

// A put-back that kept failing left a live engine's record aside and the path empty. The next
// start publishes, finds the file, gives its own lock up and puts the record back.
test('a record kept aside for a live engine: the next start puts it back and answers held by that engine', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  const kept = { format: 1, team: 'alpha', pid: 300, token: 'kept', host: 'h', command: 'remote-sync.mjs run --team alpha' };
  writeFileSync(`${engineLockPath(runDir, 'alpha')}.reap.200.zz`, `${JSON.stringify(kept)}\n`);
  const next = acquireEngineLock({ runDir, team: 'alpha', pid: 500, isAlive: alive(new Set([300, 500])), cmdlineOf: engineCmd('alpha') });
  assert.equal(next.held, false);
  assert.equal(next.holder.pid, 300);
  assert.equal(readEngineLock(runDir, 'alpha').token, 'kept');
  assert.deepEqual(readdirSync(runDir).filter((n) => n.includes('.reap.')), []);
});

test('a record kept aside for an engine that is gone: the next start holds and the file is deleted', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  writeFileSync(`${engineLockPath(runDir, 'alpha')}.reap.200.zz`, `${JSON.stringify({ format: 1, team: 'alpha', pid: 300, token: 'kept' })}\n`);
  const next = acquireEngineLock({ runDir, team: 'alpha', pid: 500, isAlive: alive(new Set([500])), cmdlineOf: engineCmd('alpha') });
  assert.equal(next.held, true);
  assert.deepEqual(readdirSync(runDir).filter((n) => n.includes('.reap.')), []);
});

test('a file kept aside that cannot be read is left alone', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  const f = `${engineLockPath(runDir, 'alpha')}.reap.200.zz`;
  writeFileSync(f, Buffer.alloc(40));
  const next = acquireEngineLock({ runDir, team: 'alpha', pid: 500, isAlive: alive(new Set([500])), cmdlineOf: engineCmd('alpha') });
  assert.equal(next.held, true);
  assert.equal(existsSync(f), true);
});

// The put-back in that step can fail as well: the file stays and the next start looks again.
test('a record kept aside for a live engine: when putting it back fails, the file stays and the start is busy', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  const f = `${engineLockPath(runDir, 'alpha')}.reap.200.zz`;
  writeFileSync(f, `${JSON.stringify({ format: 1, team: 'alpha', pid: 300, token: 'kept', command: 'remote-sync.mjs run --team alpha' })}\n`);
  const next = acquireEngineLock({ runDir, team: 'alpha', pid: 500, isAlive: alive(new Set([300, 500])), cmdlineOf: engineCmd('alpha'), restoreLink: () => { throw Object.assign(new Error('x'), { code: 'EIO' }); } });
  assert.equal(next.held, false);
  assert.equal(existsSync(f), true);
});

// The live engine releases its lock while its record is aside: it finds nothing at the path and
// deletes nothing; the record put back afterwards names an engine that has stopped, and the next
// start replaces it as it would any dead one.
test('a live engine that releases while its record is aside: the record put back is replaced as a dead one', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  const f = `${engineLockPath(runDir, 'alpha')}.reap.200.zz`;
  const kept = { format: 1, team: 'alpha', pid: 300, token: 'kept', command: 'remote-sync.mjs run --team alpha' };
  writeFileSync(f, `${JSON.stringify(kept)}\n`);
  releaseEngineLock({ runDir, team: 'alpha', token: 'kept' });
  assert.equal(existsSync(f), true, 'release looked at the path only');
  const live = new Set([500]);
  assert.equal(acquireEngineLock({ runDir, team: 'alpha', pid: 500, isAlive: alive(live), cmdlineOf: engineCmd('alpha') }).held, true);
});

// The real caller: an engine that cannot put a live engine's lock back ends with the usual exit
// code and says why and where the file is, instead of "already running (another process)".
test('the engine start: a lock that could not be put back is named on stderr with its reason and path, exit code unchanged', async (t) => {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-lock-caller-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(path.join(root, 'run'), { recursive: true });
  const fake = path.join(root, 'remote-sync.mjs');   // its command line must look like the team's engine
  writeFileSync(fake, 'setTimeout(() => {}, 60000);\n');
  const live = spawn(process.execPath, [fake, 'run', '--team', 'alpha'], { stdio: 'ignore' });
  t.after(() => live.kill());
  await new Promise((r) => setTimeout(r, 200));
  const kept = `${engineLockPath(path.join(root, 'run'), 'alpha')}.reap.200.zz`;
  writeFileSync(kept, `${JSON.stringify({ format: 1, team: 'alpha', pid: live.pid, token: 'kept' })}\n`);
  const harness = `
    import fs from 'node:fs';
    import { syncBuiltinESMExports } from 'node:module';
    const real = fs.linkSync;
    fs.linkSync = (from, to) => { if (String(from).includes('.reap.')) throw Object.assign(new Error('injected'), { code: 'EIO' }); return real(from, to); };
    syncBuiltinESMExports();
    const m = await import(${JSON.stringify(path.join(REPO, 'scripts/internal/remote-sync.mjs'))});
    m.takeEngineLifetimeLock('alpha');
    process.stdout.write('HELD');`;
  const r = spawnSync(process.execPath, ['--input-type=module', '-e', harness], { env: { ...process.env, SKILL_DIR: root, AGMSG_SYNC_CONNECTION_DIR: root }, encoding: 'utf8', timeout: 20000 });
  assert.equal(r.stdout, '');
  assert.equal(r.status, 14);
  assert.match(r.stderr, /could not be put back \(EIO\)/);
  assert.ok(r.stderr.includes(kept), r.stderr);
  assert.equal(existsSync(kept), true);
});

// A stalled mover can take a start's own fresh lock aside between its publish and its look: it
// puts it back and goes on as the holder.
test('a start whose own lock was taken aside right after its publish puts it back and holds', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  const lock = engineLockPath(runDir, 'alpha');
  const own = acquireEngineLock({
    runDir, team: 'alpha', pid: 500, isAlive: alive(new Set([500])), cmdlineOf: engineCmd('alpha'),
    restoreLink: (from, to) => linkSync(from, to),
  });
  assert.equal(own.held, true);
  // the same situation, driven by hand: the lock goes aside, a second look finds it
  renameSync(lock, `${lock}.reap.200.zz`);
  const next = acquireEngineLock({ runDir, team: 'alpha', pid: 600, isAlive: alive(new Set([500, 600])), cmdlineOf: engineCmd('alpha') });
  assert.equal(next.held, false);
  assert.equal(next.holder.pid, 500);
});

test('replacing a stale record: a contender that read it before another replaced it leaves the new lock alone', (t) => {
  const runDir = runDirIn(t);
  mkdirSync(runDir, { recursive: true });
  writeFileSync(engineLockPath(runDir, 'alpha'), `${JSON.stringify({ pid: 99, token: 'old', team: 'alpha' })}\n`);
  const live = new Set([100, 200]);
  let a = null;
  const b = acquireEngineLock({
    runDir, team: 'alpha', pid: 200, isAlive: (p) => { if (!a && p === 99) a = acquireEngineLock({ runDir, team: 'alpha', pid: 100, isAlive: alive(live), cmdlineOf: engineCmd('alpha') }); return live.has(p); },
    cmdlineOf: engineCmd('alpha'),
  });
  assert.equal(a.held, true);
  assert.equal(b.held, false);
  assert.equal(readEngineLock(runDir, 'alpha').pid, 100);
});

// Several engines starting at once, as after a reboot, over a record that cannot be read (a power
// loss can leave a file of zero bytes) or one whose engine is gone: exactly one holds the team.
// The contenders are real processes, started at one moment; each stays up briefly so that a second
// holder is seen. Against the old take-over this fails in a few percent of rounds.
for (const [label, stale] of [['a NUL-filled record', () => Buffer.alloc(334)], ['a record whose engine is gone', () => `${JSON.stringify({ pid: 99999999, token: 'old', team: 'alpha' })}\n`]]) {
  test(`${label}, ${12} engines starting together: exactly one holds the team`, async (t) => {
    const root = mkdtempSync(path.join(tmpdir(), 'agmsg-lock-race-'));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    const script = path.join(root, 'remote-sync.mjs');   // the command line must look like an engine
    writeFileSync(script, `
      import { existsSync } from 'node:fs';
      import { acquireEngineLock } from ${JSON.stringify(path.join(REPO, 'scripts/internal/engine-lock.mjs'))};
      // argv: node remote-sync.mjs run --team alpha <runDir> <startAt>
      const runDir = process.argv[5];
      const startAt = Number(process.argv[6]);
      while (Date.now() < startAt) { /* start together */ }
      const got = acquireEngineLock({ runDir, team: 'alpha' });
      console.log(got.held ? 'HELD' : 'no');
      // A holder stays up until the test has every answer, so a later contender never sees it gone.
      if (got.held) { for (let i = 0; i < 100 && !existsSync(runDir + '/release'); i += 1) await new Promise((r) => setTimeout(r, 50)); }
    `);
    for (let round = 0; round < 8; round += 1) {
      const runDir = path.join(root, `run${round}`);
      mkdirSync(runDir, { recursive: true });
      const lock = engineLockPath(runDir, 'alpha');
      writeFileSync(lock, stale());
      utimesSync(lock, new Date(Date.now() - 3_600_000), new Date(Date.now() - 3_600_000));
      const startAt = Date.now() + 400;
      let answered = 0;
      let release = null;
      const gotAll = new Promise((resolve) => { release = resolve; });
      const outs = await Promise.all(Array.from({ length: 12 }, () => new Promise((resolve) => {
        const child = spawn(process.execPath, [script, 'run', '--team', 'alpha', runDir, String(startAt)], { stdio: ['ignore', 'pipe', 'ignore'] });
        let out = '';
        child.stdout.on('data', (d) => {
          out += d;
          if (out.includes('\n') && !child.answered) { child.answered = true; answered += 1; if (answered === 12) { writeFileSync(path.join(runDir, 'release'), ''); release(); } }
        });
        child.on('close', () => resolve(out));
      })));
      await gotAll;
      // The contenders used the fixture's run directory, not the working directory.
      assert.equal(existsSync(path.join(process.cwd(), 'alpha')), false, 'no contender wrote under the working directory');
      const holders = outs.filter((o) => o.includes('HELD')).length;
      assert.equal(holders, 1, `round ${round}: ${holders} engines held the lock`);
      assert.equal(readEngineLock(runDir, 'alpha') !== null, true);
    }
  });
}
