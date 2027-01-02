// A fixture never inherits the developer's terminal or agent session (#2046):
// every child of this file starts outside any pane, with self-naming off.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import childProcess from 'node:child_process';
import { syncBuiltinESMExports } from 'node:module';
import { EventEmitter } from 'node:events';
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import { DatabaseSync } from 'node:sqlite';
import test from 'node:test';

import {
  classifyCodexSeat,
  inboxNudge,
  newNonce,
  runCodexQueue,
} from '../scripts/daemon/channels/codex-queue-io.mjs';
import {
  CODEX_CHANNEL_SCHEMA,
  ensureCodexChannelSchema,
  listCodexRegistrations,
  messageStorePath,
  readRoleSession,
  readStorageDriver,
  readUnreadSnapshot,
} from '../scripts/daemon/channels/codex-queue-store.mjs';
import { createCodexQueueChannel } from '../scripts/daemon/channels/codex-queue.mjs';
import { openInstallDb } from '../scripts/daemon/db.mjs';
import { readOwnerAndIntentReadOnly } from '../scripts/daemon/status.mjs';
import { captureProcessGroup, observeProcessGroup, processStartWitness } from '../scripts/daemon/channels/process-group.mjs';
import { checkWindowsCodexQueueGate, resolveWindowsCodexExe } from '../scripts/daemon/channels/windows-codex-queue.mjs';

const thread = '01a0ea97-c011-73f3-8470-fd59db15adba';
const itemId = '01a0ea98-2235-7f02-b477-7c130e602fcd';
const notYetVisibleItemId = '01a0ea99-3509-7d03-a588-8d241f7130de';

// What the channel last observed about a seat, held in memory (never in
// install.db).
function seatBrief(channel, seat) {
  const rows = channel.seats().seats;
  const row = seat ? rows.find((item) => item.seat === seat) : rows[0];
  return row && { state: row.state, reason: row.reason };
}

function temporaryDirectory(t) {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'agmsgd-codex-queue-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function fakeChild({ stdout, stderr = '', code = 0, autoClose = true }) {
  const child = new EventEmitter();
  child.stdout = new PassThrough();
  child.stderr = new PassThrough();
  child.pid = 4242;
  child.kill = () => true;
  if (autoClose) {
    setImmediate(() => {
      child.emit('spawn');
      child.stdout.end(stdout);
      child.stderr.end(stderr);
      child.emit('close', code, null);
    });
  }
  return child;
}

function executableFixture(t) {
  const root = mkdtempSync(path.join(os.tmpdir(), 'agmsgd-codex-queue-'));
  mkdirSync(path.join(root, 'run'));
  const home = path.join(root, 'profile');
  mkdirSync(path.join(home, 'sessions'), { recursive: true });
  writeFileSync(path.join(home, 'sessions', `rollout-test-${thread}.jsonl`), [
    JSON.stringify({ type: 'session_meta', payload: { id: thread } }),
    JSON.stringify({ type: 'event_msg', payload: { type: 'user_message', message: 'earlier prompt' } }), '',
  ].join('\n'));
  const db = openInstallDb(path.join(root, 'run', 'install.db'));
  // A single teardown enforces close-before-removal regardless of hook order.
  t.after(() => {
    db.close();
    rmSync(root, { recursive: true, force: true });
  });
  ensureCodexChannelSchema(db);
  db.exec("UPDATE daemon_intent SET desired='on', op_gen=1");
  const options = {
    db, installRoot: root, expectedOpGen: 1,
    env: { PATH: '/usr/bin:/bin:/usr/sbin:/sbin', AGMSG_STORAGE_PATH: root },
    listSeats: () => ({ state: 'ok', seats: [{ team: 'test', agent: 'alice', teamConfig: { agents: { alice: { registrations: [{ type: 'codex', project: root }] } } } }] }),
    readSession: () => ({ state: 'present', record: { team: 'test', agent: 'alice', type: 'codex', project: root, thread, codex_home: home } }),
    readDriver: () => ({ state: 'ok', driver: 'sqlite' }),
    openStore: () => ({ close() {} }),
    readSnapshot: () => ({ state: 'ok', unread: true, upTo: '{}' }),
    captureGroup: () => ({ state: 'absent' }),
    // Exercise the Windows gate path on every host without asking the real
    // Codex binary resolver to accept this suite's Node executable fixture.
    hostPlatform: 'win32',
    windowsGate: ({ executable }) => ({ state: 'ok', executable }),
  };
  return { root, db, options };
}

function mockProcessEvidence(t, { platform = 'win32', probe = () => {}, execute = () => {
  throw Object.assign(new Error('executable missing'), { code: 'ENOENT' });
} } = {}) {
  t.mock.method(os, 'platform', () => platform);
  t.mock.method(process, 'kill', probe);
  t.mock.method(childProcess, 'execFileSync', execute);
  syncBuiltinESMExports();
  t.after(() => { t.mock.restoreAll(); syncBuiltinESMExports(); });
}

test('an unwitnessed Windows queue child that is gone becomes absent', (t) => {
  const probes = [];
  mockProcessEvidence(t, { probe: (pid, signal) => {
    probes.push([pid, signal]);
    throw Object.assign(new Error('gone'), { code: 'ESRCH' });
  } });
  const captured = captureProcessGroup(4242);
  assert.equal(captured.reason, 'child_start_witness_unavailable');
  assert.deepEqual(observeProcessGroup(captured), { state: 'absent' });
  assert.deepEqual(probes, [[4242, 0]], 'native Windows probes the pid, not a negative POSIX group');
});

test('an unwitnessed POSIX child still probes the negative process group', (t) => {
  const probes = [];
  mockProcessEvidence(t, { platform: 'linux', probe: (pid, signal) => {
    probes.push([pid, signal]);
    throw Object.assign(new Error('gone'), { code: 'ESRCH' });
  } });
  assert.deepEqual(observeProcessGroup({ state: 'unreadable', reason: 'child_start_witness_unavailable', pgid: 4242 }), { state: 'absent' });
  assert.deepEqual(probes, [[-4242, 0]]);
});

for (const code of [null, 'EPERM', 'EIO']) {
  test(`an unwitnessed Windows queue child stays unknown when its pid probe is ${code ?? 'alive'}`, (t) => {
    mockProcessEvidence(t, { probe: () => {
      if (code) throw Object.assign(new Error(code), { code });
    } });
    const captured = captureProcessGroup(4242);
    assert.equal(observeProcessGroup(captured).state, 'unreadable');
    assert.equal(captured.state, 'unreadable', 'no new witness is adopted for a possibly reused pid');
  });
}

test('a witnessed Windows queue child still rejects a reused pid', (t) => {
  mockProcessEvidence(t, { execute: () => '456\n' });
  assert.deepEqual(observeProcessGroup({
    state: 'complete', kind: 'windows-native-process', pgid: 4242,
    boot_id: 'test-boot', witness: 'windows:123',
  }), { state: 'unreadable', reason: 'child_process_pid_reused' });
});

test('a missing Windows start witness records both executable failures', (t) => {
  const commands = [];
  mockProcessEvidence(t, { execute: (command) => {
    commands.push(command);
    throw Object.assign(new Error('probe failed'), command === 'powershell.exe'
      ? { status: 1, stderr: Buffer.from('Get-Process: process not found\n') }
      : { code: 'ENOENT' });
  } });
  const logged = [];
  const captured = captureProcessGroup(4242, detail => logged.push(detail));
  assert.deepEqual(commands, ['powershell.exe', 'pwsh.exe']);
  assert.equal(captured.reason, 'child_start_witness_unavailable');
  assert.match(captured.witness_failures[0], /powershell\.exe failed:.*status=1.*process not found/);
  assert.match(captured.witness_failures[1], /pwsh\.exe failed:.*code=ENOENT/);
  assert.deepEqual(logged, captured.witness_failures);
});

test('Windows start-witness fallback reports invalid output and accepts pwsh evidence', (t) => {
  mockProcessEvidence(t, { execute: command => command === 'powershell.exe' ? '' : '123\n' });
  const logged = [];
  assert.equal(processStartWitness(4242, detail => logged.push(detail)), 'windows:123');
  assert.match(logged[0], /powershell\.exe.*no start time/);
});

test('a live unwitnessed Windows child expires after its maximum lifetime and permits a later nudge', async (t) => {
  const { db, options } = executableFixture(t);
  let clock = Date.parse('2026-10-23T00:00:00Z');
  let nudges = 0;
  const channel = createCodexQueueChannel({
    ...options, now: () => clock, timeoutMs: 100, hostPlatform: 'win32',
    executable: process.execPath,
    windowsGate: () => ({ state: 'ok', executable: process.execPath }),
    captureGroup: pid => ({ state: 'unreadable', reason: 'child_start_witness_unavailable', pgid: pid }),
    observeGroup: () => ({ state: 'unreadable', reason: 'child_start_witness_unavailable' }),
    queue: async request => {
      nudges += 1;
      request.onChildStart(4242);
      return { kind: 'queued', queueItemId: itemId };
    },
  });
  t.after(() => channel.stop());
  await channel.pollOnce();
  const firstNotice = db.prepare('SELECT id, nonce FROM beta_codex_queue').get();
  const first = firstNotice.id;
  assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce: firstNotice.nonce }), true);
  clock += 1099; // queue timeout 100ms plus the existing 1000ms hard-kill grace.
  await channel.pollOnce();
  assert.equal(nudges, 1);
  assert.equal(db.prepare('SELECT state FROM beta_codex_queue WHERE id=?').get(first).state, 'pending');
  clock += 1;
  await channel.pollOnce();
  const expired = db.prepare('SELECT state, children FROM beta_codex_queue WHERE id=?').get(first);
  assert.equal(expired.state, 'expired');
  assert.equal(JSON.parse(expired.children).expiration_reason, 'queue_child_timeout:child_start_witness_unavailable');
  assert.equal(seatBrief(channel).reason, 'queue_child_timeout:child_start_witness_unavailable');
  await channel.pollOnce();
  assert.equal(nudges, 2);
  assert.equal(db.prepare("SELECT count(*) AS n FROM beta_codex_queue WHERE state='pending'").get().n, 1);
  assert.equal(db.prepare('SELECT state FROM beta_codex_queue WHERE id=?').get(first).state, 'expired');
});

for (const scenario of [
  { platform: 'win32', children: { state: 'complete', kind: 'windows-native-process', pgid: 4242, boot_id: 'test', witness: 'windows:123' } },
  { platform: 'linux', children: { state: 'unreadable', reason: 'child_start_witness_unavailable', pgid: 4242 } },
]) {
  test(`the common writer lifetime expires ${scenario.platform} ${scenario.children.state} evidence`, async (t) => {
    const { db, options } = executableFixture(t);
    let clock = Date.parse('2026-10-23T00:00:00Z');
    let nudges = 0;
    const channel = createCodexQueueChannel({
      ...options, now: () => clock, timeoutMs: 100, hostPlatform: scenario.platform,
      executable: process.execPath,
      windowsGate: () => ({ state: 'ok', executable: process.execPath }),
      captureGroup: () => scenario.children,
      observeGroup: () => ({ state: 'unreadable', reason: 'identity_unknown' }),
      queue: async request => {
        nudges += 1;
        request.onChildStart(4242);
        return { kind: 'queued', queueItemId: itemId };
      },
    });
    t.after(() => channel.stop());
    await channel.pollOnce();
    clock += 60_000;
    await channel.pollOnce();
    assert.equal(nudges, 1);
    assert.equal(db.prepare('SELECT state FROM beta_codex_queue').get().state, 'expired');
  });
}

test('recorded absolute Codex runs with an env-node shebang under a minimal service PATH', async (t) => {
  if (process.platform === 'win32') return t.skip('POSIX env-node launcher');
  const { root, db, options } = executableFixture(t);
  const binary = path.join(root, 'custom codex');
  writeFileSync(binary, `#!/usr/bin/env node\nconsole.log('Queued message ${itemId} for thread ${thread}.');\n`);
  chmodSync(binary, 0o755);
  const channel = createCodexQueueChannel(options);
  await channel.pollOnce();
  assert.equal(seatBrief(channel).state, 'blocked');
  assert.match(seatBrief(channel).reason, /codex_executable_unavailable/);
  db.prepare('UPDATE meta SET codex_path=?, node_path=?').run(binary, process.execPath);
  await channel.pollOnce();
  const row = db.prepare('SELECT state, queue_item_id FROM beta_codex_queue').get();
  assert.equal(row.queue_item_id, itemId);
  assert.equal(row.state, 'confirmed', 'a successful receipt is delivery confirmation');
  await channel.stop();
});

test('a pre-spawn failure expires its reservation and allows the next poll to retry', async (t) => {
  const { db, options } = executableFixture(t);
  db.prepare('UPDATE meta SET codex_path=?, node_path=?').run(process.execPath, process.execPath);
  let attempts = 0;
  let witnesses = 0;
  const channel = createCodexQueueChannel({ ...options, captureGroup: () => {
    witnesses += 1;
    return { state: 'unreadable' };
  }, queue: (request) => {
    attempts += 1;
    // Model a recorded executable disappearing between validation and spawn.
    return runCodexQueue({ ...request, executable: path.join(options.installRoot, 'missing-codex') });
  } });
  await channel.pollOnce();
  let rows = db.prepare('SELECT state, queue_item_id, children FROM beta_codex_queue').all();
  assert.equal(rows[0].state, 'expired');
  assert.equal(rows[0].queue_item_id, null);
  const children = JSON.parse(rows[0].children);
  assert.equal(children.state, 'absent');
  assert.match(children.reason, /spawn_failed:ENOENT/);
  await channel.pollOnce();
  rows = db.prepare('SELECT state FROM beta_codex_queue').all();
  assert.equal(attempts, 2);
  assert.equal(witnesses, 0, 'a failed spawn must never request a process witness');
  assert.deepEqual(rows.map(row => row.state), ['expired', 'expired']);
  await channel.stop();
});

test('queue invocation is shell-free, pins CODEX_HOME, and parses only a successful matching receipt', async () => {
  const calls = [];
  const nonce = newNonce();
  const message = inboxNudge(nonce);
  assert.match(message, new RegExp(`^\\[agmsg:${nonce}\\]`));

  const result = await runCodexQueue({
    executable: '/opt/codex',
    codexHome: '/tmp/profile with spaces',
    thread,
    message,
    timeoutMs: 5000,
    spawnProcess: (file, args, options) => {
      calls.push({ file, args, options });
      return fakeChild({ stdout: `Queued message ${itemId} for thread ${thread}.\n` });
    },
  });

  assert.deepEqual(result, { kind: 'queued', queueItemId: itemId });
  assert.equal(calls[0].file, '/opt/codex');
  assert.deepEqual(calls[0].args, ['queue', '--thread', thread, '--message', message]);
  assert.equal(calls[0].options.env.CODEX_HOME, '/tmp/profile with spaces');
  assert.equal(calls[0].options.detached, process.platform !== 'win32');

  const archived = await runCodexQueue({
    executable: '/opt/codex', codexHome: '/tmp/profile', thread, message, timeoutMs: 5000,
    spawnProcess: () => fakeChild({ stdout: 'failed (code -32600)', code: 1 }),
  });
  assert.deepEqual(archived, { kind: 'archived', reason: 'thread_archived' });

  let timeoutSignal;
  const timedOut = await runCodexQueue({
    executable: '/opt/codex', codexHome: '/tmp/profile', thread, message, timeoutMs: 10,
    spawnProcess: () => {
      const child = fakeChild({ stdout: '', autoClose: false });
      child.pid = 1;
      child.kill = (signal) => {
        timeoutSignal = signal;
        setImmediate(() => child.emit('close', null, signal));
        return true;
      };
      return child;
    },
  });
  assert.equal(timedOut.kind, 'timeout');
  assert.equal(timeoutSignal, 'SIGTERM');
});

test('seat classification never treats an uncertain destination or bridge as addressable', () => {
  // A profile with no rollout for the thread is named as such, not as an unobservable conversation.
  const record = { thread, codex_home: '/tmp/profile' };
  assert.deepEqual(classifyCodexSeat({ roleSession: record, bridgeState: 'stopped', rolloutState: 'valid' }), { state: 'addressable', reason: '' });
  assert.deepEqual(classifyCodexSeat({ roleSession: record, bridgeState: 'running' }), { state: 'bridged', reason: 'bridge_running' });
  assert.deepEqual(classifyCodexSeat({ roleSession: null }), { state: 'unaddressable', reason: 'role_session_missing' });
  assert.deepEqual(classifyCodexSeat({ roleSession: record, bridgeState: 'unknown' }), { state: 'blocked', reason: 'bridge_state_unknown' });
  assert.deepEqual(classifyCodexSeat({ roleSession: record }), { state: 'blocked', reason: 'bridge_state_unknown' });
  assert.deepEqual(classifyCodexSeat({ roleSession: record, bridgeState: 'stopped' }), { state: 'addressable', reason: '' });
});

test('Windows queue requires a native executable and a stable release at or above the measured minimum', (t) => {
  const root = temporaryDirectory(t);
  const nativeExe = path.join(root, 'codex.exe');
  writeFileSync(nativeExe, 'fixture, never executed');
  const env = { PATH: root };
  assert.equal(resolveWindowsCodexExe('codex', env), nativeExe);
  assert.equal(resolveWindowsCodexExe(nativeExe, env), nativeExe);
  assert.equal(resolveWindowsCodexExe(path.join(root, 'codex.cmd'), env), null);
  assert.equal(resolveWindowsCodexExe('codex', { PATH: path.join(root, 'missing') }), null);
  const npmRoot = path.join(root, 'npm');
  const vendor = path.join(npmRoot, 'node_modules', '@openai', 'codex', 'node_modules', '@openai', 'codex-win32-x64', 'vendor', 'x86_64-pc-windows-msvc', 'bin');
  mkdirSync(vendor, { recursive: true });
  writeFileSync(path.join(npmRoot, 'codex.cmd'), 'fixture shim, never executed');
  writeFileSync(path.join(vendor, 'codex.exe'), 'fixture native binary, never executed');
  assert.equal(resolveWindowsCodexExe('codex', { Path: npmRoot }, 'x64'), path.join(vendor, 'codex.exe'));
  // enable records npm's extensionless shim by absolute path; it resolves like the bare name.
  assert.equal(resolveWindowsCodexExe(path.join(npmRoot, 'codex'), {}, 'x64'), path.join(vendor, 'codex.exe'), 'an absolute shim falls through to the vendor exe');
  writeFileSync(path.join(npmRoot, 'codex.exe'), 'fixture native binary beside the shim');
  assert.equal(resolveWindowsCodexExe(path.join(npmRoot, 'codex'), {}, 'x64'), path.join(npmRoot, 'codex.exe'), 'codex.exe beside the shim wins');
  assert.equal(resolveWindowsCodexExe(path.join(root, 'other', 'codex'), {}, 'x64'), null, 'a shim with no native exe near it stays unresolved');
  assert.equal(resolveWindowsCodexExe(path.join(npmRoot, 'codex-other'), {}, 'x64'), null, 'only a codex-named file is expanded');
  rmSync(path.join(npmRoot, 'codex.exe'));
  const probe = (file, args, options) => {
    assert.equal(file, nativeExe);
    assert.deepEqual(args, ['--version']);
    assert.equal(options.timeout, 2000);
    return 'codex-cli 0.157.0\n';
  };
  assert.deepEqual(checkWindowsCodexQueueGate({ executable: 'codex', env, probe }), { state: 'ok', executable: nativeExe, version: '0.157.0' });
  assert.deepEqual(checkWindowsCodexQueueGate({ executable: 'codex', env: {} }), { state: 'blocked', reason: 'windows_codex_executable_unresolved' });
  for (const version of ['0.0.999', '0.156.999']) {
    assert.deepEqual(checkWindowsCodexQueueGate({ executable: 'codex', env, probe: () => `codex-cli ${version}\n` }), { state: 'blocked', reason: `windows_codex_version_below_minimum:${version}` });
  }
  for (const version of ['0.157.0', '0.158.0', '0.160.0', '0.1000.0', '1.0.0']) {
    assert.deepEqual(checkWindowsCodexQueueGate({ executable: 'codex', env, probe: () => `codex-cli ${version}\n` }), { state: 'ok', executable: nativeExe, version });
  }
  for (const probe of [() => 'codex-cli 0.157.0-beta\n', () => { throw new Error('timeout'); }]) {
    assert.deepEqual(checkWindowsCodexQueueGate({ executable: 'codex', env, probe }), { state: 'blocked', reason: 'windows_codex_version_unreadable' });
  }
});

test('store discovery is fail-closed and unread snapshots advance both event and legacy cursors', async (t) => {
  const root = temporaryDirectory(t);
  const teamsDir = path.join(root, 'teams');
  const runDir = path.join(root, 'run');
  const storageDir = path.join(root, 'store');
  mkdirSync(path.join(teamsDir, 'alpha'), { recursive: true });
  mkdirSync(runDir, { recursive: true });
  mkdirSync(storageDir, { recursive: true });
  writeFileSync(path.join(teamsDir, 'alpha', 'config.json'), JSON.stringify({
    agents: {
      alice: { registrations: [{ type: 'codex', project: root }] },
      bob: { registrations: [{ type: 'claude-code', project: root }] },
    },
  }));
  writeFileSync(path.join(runDir, 'role-session.alpha__alice'), `team=alpha\nagent=alice\ntype=codex\nsession=${thread}\ncodex_home=/tmp/codex-profile\n`);
  writeFileSync(path.join(root, 'config.json'), JSON.stringify({ storage: 'jsonl' }));

  assert.deepEqual(listCodexRegistrations(teamsDir).seats.map(({ team, agent }) => `${team}:${agent}`), ['alpha:alice']);
  assert.deepEqual(readRoleSession(runDir, 'alpha', 'alice').record, {
    team: 'alpha', agent: 'alice', type: 'codex', project: '', thread, codex_home: '/tmp/codex-profile',
  });
  assert.deepEqual(readStorageDriver(path.join(root, 'config.json')), { state: 'ok', driver: 'jsonl' });
  assert.equal(messageStorePath({ storageDir, team: 'alpha', teamConfig: {} }), path.join(storageDir, 'messages.db'));
  assert.equal(messageStorePath({ storageDir, team: 'alpha', teamConfig: { drivers: { partition: 'per-team' } } }), path.join(storageDir, 'teams', 'alpha', 'messages.db'));

  const installDb = new DatabaseSync(path.join(root, 'install.db'));
  ensureCodexChannelSchema(installDb);
  assert.equal(installDb.prepare("SELECT count(*) AS n FROM sqlite_master WHERE type='table' AND name LIKE 'beta_codex_%'").get().n, 3);
  assert.match(CODEX_CHANNEL_SCHEMA, /beta_codex_queue_one_pending/);
  installDb.close();

  const msgDb = new DatabaseSync(path.join(storageDir, 'messages.db'));
  msgDb.exec(`
    CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT, id TEXT, team TEXT, from_agent TEXT, to_agent TEXT, body TEXT, msg_id TEXT, agent TEXT, at TEXT, legacy_id INTEGER);
    CREATE TABLE messages (id INTEGER PRIMARY KEY, team TEXT, to_agent TEXT, read_at TEXT, created_at TEXT, body TEXT);
    CREATE TABLE read_cursors (team TEXT, agent TEXT, local_position INTEGER, PRIMARY KEY(team, agent));
  `);
  msgDb.prepare('INSERT INTO events VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
    .run('message_sent', 'event-1', 'alpha', 'sender', 'alice', 'secret body', null, null, '2026-09-29T00:00:00Z', null);
  msgDb.prepare('INSERT INTO messages VALUES (?, ?, ?, ?, ?, ?)').run(1, 'alpha', 'alice', null, '2026-09-29T00:00:00Z', 'legacy body');
  msgDb.close();

  const readDb = new DatabaseSync(path.join(storageDir, 'messages.db'), { readOnly: true });
  const first = readUnreadSnapshot(readDb, 'alpha', 'alice');
  assert.equal(first.state, 'ok');
  assert.equal(first.unread, true);
  assert.equal(first.upTo, JSON.stringify({ eventSeq: 1, legacyId: 1 }));
  assert.equal(readUnreadSnapshot(readDb, 'alpha', 'alice', first.upTo).unread, false);
  readDb.close();
});

test('Codex channel advances accepted snapshots while reserving only active writers', async (t) => {
  const root = temporaryDirectory(t);
  const teamsDir = path.join(root, 'teams');
  const runDir = path.join(root, 'run');
  const storageDir = path.join(root, 'store');
  const codexHome = path.join(root, 'codex');
  const sessionDir = path.join(codexHome, 'sessions', '2026', '09', '29');
  mkdirSync(path.join(teamsDir, 'alpha'), { recursive: true });
  mkdirSync(runDir, { recursive: true });
  mkdirSync(storageDir, { recursive: true });
  mkdirSync(sessionDir, { recursive: true });
  writeFileSync(path.join(teamsDir, 'alpha', 'config.json'), JSON.stringify({
    agents: { alice: { registrations: [{ type: 'codex', project: root }] } },
  }));
  writeFileSync(path.join(runDir, 'role-session.alpha__alice'), `team=alpha\nagent=alice\ntype=codex\nproject=${root}\nsession=${thread}\ncodex_home=${codexHome}\n`);
  writeFileSync(path.join(sessionDir, `rollout-2026-09-29T00-00-00-${thread}.jsonl`), [
    JSON.stringify({ type: 'session_meta', payload: { id: thread } }),
    JSON.stringify({ type: 'event_msg', payload: { type: 'user_message', message: 'an earlier prompt' } }),
    '',
  ].join('\n'));

  const messageDb = new DatabaseSync(path.join(storageDir, 'messages.db'));
  messageDb.exec(`
    CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT, id TEXT, team TEXT, from_agent TEXT, to_agent TEXT, body TEXT, msg_id TEXT, agent TEXT, at TEXT, legacy_id INTEGER);
    CREATE TABLE messages (id INTEGER PRIMARY KEY, team TEXT, to_agent TEXT, read_at TEXT, created_at TEXT, body TEXT);
    CREATE TABLE read_cursors (team TEXT, agent TEXT, local_position INTEGER, PRIMARY KEY(team, agent));
  `);
  messageDb.prepare('INSERT INTO events VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
    .run('message_sent', 'event-1', 'alpha', 'sender', 'alice', 'do not include this in the nudge', null, null, '2026-09-29T00:00:00Z', null);
  messageDb.close();

  const queueDb = new DatabaseSync(path.join(codexHome, 'queue_1.sqlite'));
  queueDb.exec('CREATE TABLE queued_items (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, payload_json TEXT NOT NULL)');
  queueDb.close();

  const installDb = openInstallDb(path.join(runDir, 'install.db'));
  installDb.prepare('UPDATE meta SET codex_path=?, node_path=?').run(process.execPath, process.execPath);
  ensureCodexChannelSchema(installDb);
  installDb.exec("UPDATE daemon_intent SET desired='on', op_gen=4");
  const queued = [];
  let childGroupState = 'present';
  const channel = createCodexQueueChannel({
    db: installDb,
    installRoot: root,
    expectedOpGen: 4,
    env: { AGMSG_STORAGE_PATH: storageDir },
    hostPlatform: 'win32',
    windowsGate: ({ executable }) => ({ state: 'ok', executable }),
    readDriver: () => ({ state: 'ok', driver: 'sqlite' }),
    captureGroup: (pid) => ({ state: 'complete', pgid: pid, boot_id: 'test-boot', witness: 'test-start' }),
    observeGroup: () => ({ state: childGroupState }),
    queue: async (request) => {
      queued.push(request);
      request.onChildStart(4242);
      const db = new DatabaseSync(path.join(codexHome, 'queue_1.sqlite'));
      db.prepare('INSERT INTO queued_items VALUES (?, ?, ?)').run(itemId, thread, '{}');
      db.close();
      return { kind: 'queued', queueItemId: itemId };
    },
  });

  await channel.pollOnce();
  assert.equal(queued.length, 1);
  assert.equal(queued[0].thread, thread);
  assert.match(queued[0].message, /^\[agmsg:[A-Za-z0-9-]+\] New messages are waiting\./);
  assert.doesNotMatch(queued[0].message, /do not include this/);
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ?").get(JSON.stringify(['alpha', 'alice'])).state, 'pending');
  await channel.pollOnce();
  assert.equal(queued.length, 1, 'a still-running child group must not be retried on the next poll');
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ?").get(JSON.stringify(['alpha', 'alice'])).state, 'pending');
  childGroupState = 'absent';
  await channel.pollOnce();
  assert.equal(queued.length, 1, 'the queued snapshot is not retried after the child exits');
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ?").get(JSON.stringify(['alpha', 'alice'])).state, 'confirmed');
  assert.equal(seatBrief(channel, JSON.stringify(['alpha', 'alice'])).state, 'addressable');
  assert.equal(channel.seats().polled, true);
  assert.equal(channel.seats().seats[0].state, 'addressable');

  await channel.pollOnce();
  assert.equal(queued.length, 1, 'the confirmed cursor prevents another nudge for the same unread snapshot');
  const firstNotice = installDb.prepare('SELECT nonce FROM beta_codex_queue').get();
  assert.equal(channel.acknowledgeNotice({ team: 'alpha', agent: 'alice', nonce: firstNotice.nonce }), true);
  await channel.stop();

  const windowsChannel = createCodexQueueChannel({
    db: installDb,
    installRoot: root,
    expectedOpGen: 4,
    env: { AGMSG_STORAGE_PATH: storageDir },
    hostPlatform: 'win32',
    windowsGate: () => ({ state: 'blocked', reason: 'windows_codex_version_below_minimum:0.156.0' }),
    queue: async () => { throw new Error('Windows queue must stay closed until live delivery is verified'); },
  });
  await windowsChannel.pollOnce();
  assert.equal(seatBrief(windowsChannel, JSON.stringify(['alpha', 'alice'])).reason, 'windows_codex_version_below_minimum:0.156.0');
  installDb.prepare(`
    INSERT INTO beta_codex_queue (seat, codex_home, thread, up_to, nonce, queue_item_id, state, children, created_at)
    VALUES (?, ?, ?, ?, ?, ?, 'pending', ?, ?)
  `).run(JSON.stringify(['alpha', 'alice']), codexHome, thread, JSON.stringify({ eventSeq: 1, legacyId: 0 }), 'windows-pending-nonce', notYetVisibleItemId, JSON.stringify({ state: 'absent' }), new Date().toISOString());
  await windowsChannel.pollOnce();
  const windowsSeat = seatBrief(windowsChannel, JSON.stringify(['alpha', 'alice']));
  assert.equal(windowsSeat.state, 'blocked');
  assert.equal(windowsSeat.reason, 'windows_codex_version_below_minimum:0.156.0');
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ? ORDER BY id DESC LIMIT 1").get(JSON.stringify(['alpha', 'alice'])).state, 'confirmed');
  const windowsQueueDb = new DatabaseSync(path.join(codexHome, 'queue_1.sqlite'));
  windowsQueueDb.prepare('INSERT INTO queued_items VALUES (?, ?, ?)').run(notYetVisibleItemId, thread, '{}');
  windowsQueueDb.close();
  await windowsChannel.pollOnce();
  const confirmedWindowsSeat = seatBrief(windowsChannel, JSON.stringify(['alpha', 'alice']));
  assert.equal(confirmedWindowsSeat.state, 'blocked');
  assert.equal(confirmedWindowsSeat.reason, 'windows_codex_version_below_minimum:0.156.0');
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ? ORDER BY id DESC LIMIT 1").get(JSON.stringify(['alpha', 'alice'])).state, 'confirmed');
  await windowsChannel.stop();

  const nextMessageDb = new DatabaseSync(path.join(storageDir, 'messages.db'));
  nextMessageDb.prepare('INSERT INTO events VALUES (2, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
    .run('message_sent', 'event-2', 'alpha', 'sender', 'alice', 'next unread message', null, null, '2026-10-01T00:00:00Z', null);
  nextMessageDb.close();
  const nativeExe = path.join(root, 'codex.exe');
  writeFileSync(nativeExe, 'native fixture, never executed');
  chmodSync(nativeExe, 0o755);
  installDb.prepare('UPDATE meta SET codex_path=?').run(nativeExe);
  let windowsQueues = 0;
  let windowsChildState = 'present';
  const verifiedWindowsChannel = createCodexQueueChannel({
    db: installDb, installRoot: root, expectedOpGen: 4, hostPlatform: 'win32',
    env: { AGMSG_STORAGE_PATH: storageDir, PATH: root },
    windowsGate: (options) => checkWindowsCodexQueueGate({ ...options, probe: () => 'codex-cli 0.157.0\n' }),
    captureGroup: (pid) => ({ state: 'complete', kind: 'windows-native-process', pgid: pid, boot_id: 'test-boot', witness: 'test-start' }),
    observeGroup: () => ({ state: windowsChildState }),
    queue: async (request) => {
      windowsQueues += 1;
      assert.equal(request.executable, nativeExe, 'queue bypasses the npm shim');
      request.onChildStart(4242);
      return { kind: 'queued', queueItemId: itemId };
    },
  });
  await verifiedWindowsChannel.pollOnce();
  assert.equal(windowsQueues, 1);
  assert.equal(seatBrief(verifiedWindowsChannel, JSON.stringify(['alpha', 'alice'])).state, 'addressable');
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ? ORDER BY id DESC LIMIT 1").get(JSON.stringify(['alpha', 'alice'])).state, 'pending');
  windowsChildState = 'absent';
  await verifiedWindowsChannel.pollOnce();
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ? ORDER BY id DESC LIMIT 1").get(JSON.stringify(['alpha', 'alice'])).state, 'confirmed');
  await verifiedWindowsChannel.pollOnce();
  assert.equal(windowsQueues, 1, 'a confirmed Windows snapshot is not requeued');
  const windowsNotice = installDb.prepare('SELECT nonce FROM beta_codex_queue ORDER BY id DESC LIMIT 1').get();
  assert.equal(verifiedWindowsChannel.acknowledgeNotice({ team: 'alpha', agent: 'alice', nonce: windowsNotice.nonce }), true);
  await verifiedWindowsChannel.stop();

  // The seat is known to this channel from an earlier poll, then leaves the
  // roster (it left, or was renamed): its row is dropped rather than kept under
  // the old name until agmsgd restarts (#2050).
  const missingSeatChannel = createCodexQueueChannel({ db: installDb, installRoot: root, expectedOpGen: 4, env: { AGMSG_STORAGE_PATH: storageDir } });
  await missingSeatChannel.pollOnce();
  assert.ok(seatBrief(missingSeatChannel, JSON.stringify(['alpha', 'alice'])));
  writeFileSync(path.join(teamsDir, 'alpha', 'config.json'), JSON.stringify({ agents: {} }));
  await missingSeatChannel.pollOnce();
  assert.equal(seatBrief(missingSeatChannel, JSON.stringify(['alpha', 'alice'])), undefined);
  await missingSeatChannel.stop();

  installDb.prepare(`
    INSERT INTO beta_codex_queue (seat, codex_home, thread, up_to, nonce, queue_item_id, state, children, created_at)
    VALUES (?, ?, ?, ?, ?, ?, 'pending', ?, ?)
  `).run(JSON.stringify(['alpha', 'alice']), codexHome, thread, JSON.stringify({ eventSeq: 1, legacyId: 0 }), 'retired-seat-nonce', itemId, JSON.stringify({ state: 'absent' }), new Date().toISOString());
  const retiredChannel = createCodexQueueChannel({ db: installDb, installRoot: root, expectedOpGen: 4, env: { AGMSG_STORAGE_PATH: storageDir } });
  await retiredChannel.pollOnce();
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ? ORDER BY id DESC LIMIT 1").get(JSON.stringify(['alpha', 'alice'])).state, 'confirmed');
  const retiredSeat = seatBrief(retiredChannel, JSON.stringify(['alpha', 'alice']));
  assert.equal(retiredSeat.state, 'unaddressable');
  assert.equal(retiredSeat.reason, 'seat_registration_missing');
  await retiredChannel.stop();

  writeFileSync(path.join(teamsDir, 'alpha', 'config.json'), JSON.stringify({
    agents: { alice: { registrations: [{ type: 'codex', project: root }] } },
  }));
  // A child whose start could not be witnessed is still observed by its group
  // id: a group that is gone no longer holds the seat, and a reservation for a
  // thread the seat no longer names is dropped and delivered to the current
  // thread only once that group is gone.
  const unwitnessed = JSON.stringify({ state: 'unreadable', reason: 'child_start_witness_unavailable', pgid: 4242, result: 'failed' });
  const insertPending = (forThread, nonce, queueItem) => installDb.prepare(`
    INSERT INTO beta_codex_queue (seat, codex_home, thread, up_to, nonce, queue_item_id, state, children, created_at)
    VALUES (?, ?, ?, ?, ?, ?, 'pending', ?, ?)
  `).run(JSON.stringify(['alpha', 'alice']), codexHome, forThread, JSON.stringify({ eventSeq: 1, legacyId: 0 }), nonce, queueItem, unwitnessed, new Date().toISOString());
  const latestState = () => installDb.prepare("SELECT state FROM beta_codex_queue WHERE seat = ? ORDER BY id DESC LIMIT 1").get(JSON.stringify(['alpha', 'alice'])).state;
  const sentThreads = [];
  const logs = [];
  let groupState = 'absent';
  const staleChannel = createCodexQueueChannel({
    db: installDb, installRoot: root, expectedOpGen: 4, env: { AGMSG_STORAGE_PATH: storageDir },
    hostPlatform: 'win32',
    windowsGate: ({ executable }) => ({ state: 'ok', executable }),
    observeGroup: () => ({ state: groupState }),
    log: (message) => logs.push(message),
    captureGroup: (pid, onFailure) => { onFailure('ps failed: status=1'); return { state: 'unreadable', reason: 'child_start_witness_unavailable', pgid: pid }; },
    queue: async (request) => { request.onChildStart(4243); sentThreads.push(request.thread); return { kind: 'failed', started: false, reason: 'spawn_failed:test' }; },
  });
  insertPending(thread, 'unwitnessed-nonce', itemId);
  await staleChannel.pollOnce();
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE nonce='unwitnessed-nonce'").get().state, 'confirmed', 'a gone group settles the accepted receipt without consumption evidence');
  assert.deepEqual(sentThreads, [thread], 'new unread can be queued once the old writer is gone');
  sentThreads.length = 0;
  insertPending('01a0ea97-c011-73f3-8470-fd59db15adbb', 'old-thread-nonce', null);
  groupState = 'present';
  await staleChannel.pollOnce();
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE nonce = 'old-thread-nonce'").get().state, 'pending', 'a group that may still write keeps the old reservation');
  assert.deepEqual(sentThreads, []);
  groupState = 'absent';
  installDb.prepare("UPDATE beta_codex_queue SET children = 'incomplete' WHERE nonce = 'old-thread-nonce'").run();
  await staleChannel.pollOnce();
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE nonce = 'old-thread-nonce'").get().state, 'pending', 'a reservation that never recorded its child keeps the old one');
  assert.deepEqual(sentThreads, []);
  installDb.prepare("UPDATE beta_codex_queue SET children = ? WHERE nonce = 'old-thread-nonce'").run(unwitnessed);
  await staleChannel.pollOnce();
  assert.equal(installDb.prepare("SELECT state FROM beta_codex_queue WHERE nonce = 'old-thread-nonce'").get().state, 'expired');
  assert.deepEqual(sentThreads, [thread], 'the nudge goes to the thread the seat names now');
  assert.ok(logs.some((line) => line.includes('ps failed: status=1')), 'a missing start witness leaves its cause in the log');
  await staleChannel.stop();

  const bridgePid = String(process.pid);
  const bridgeBase = path.join(runDir, 'codex-bridge.alpha.alice');
  const bridgeWitness = processStartWitness(process.pid);
  assert.ok(bridgeWitness, 'the test process has a readable start witness');
  const witnessSeparator = bridgeWitness.indexOf(':');
  const witnessPlatform = bridgeWitness.slice(0, witnessSeparator);
  const witnessToken = bridgeWitness.slice(witnessSeparator + 1);
  const bridgePairHash = createHash('sha1').update('alpha\talice').digest('hex');
  const bridgePairsHash = createHash('sha1').update(bridgePairHash).digest('hex');
  const bridgeProjectHash = createHash('sha1').update(root).digest('hex');
  const startsrc = { linux: 'proc', darwin: 'ps', windows: 'pwsh' }[witnessPlatform];
  writeFileSync(`${bridgeBase}.pid`, `${bridgePid}\n`);
  writeFileSync(`${bridgeBase}.meta`, `pid=${bridgePid}\nproject=${root}\nidentities=alpha/alice\ntype=codex\n`);
  writeFileSync(path.join(runDir, `codex-bridge-lease.${bridgePid}`), [
    'v=1', `project=${bridgeProjectHash}`, `pairs=${bridgePairsHash}`, `host=${os.hostname()}`,
    `pid=${bridgePid}`, `start=${witnessToken}`, `startsrc=${startsrc}`, '',
  ].join('\n'));
  const bridgedChannel = createCodexQueueChannel({
    db: installDb,
    installRoot: root,
    expectedOpGen: 4,
    env: { AGMSG_STORAGE_PATH: storageDir },
    queue: async () => { throw new Error('a verified live bridge retains delivery ownership'); },
  });
  await bridgedChannel.pollOnce();
  assert.equal(seatBrief(bridgedChannel, JSON.stringify(['alpha', 'alice'])).state, 'bridged');
  // Seat state is held in memory: more polls with the same answer write
  // nothing to install.db, and `since` stays where the state began.
  installDb.exec(`CREATE TABLE seat_writes (n INTEGER);
    CREATE TRIGGER seat_writes_i AFTER INSERT ON beta_codex_seat BEGIN INSERT INTO seat_writes VALUES (1); END;
    CREATE TRIGGER seat_writes_u AFTER UPDATE ON beta_codex_seat BEGIN INSERT INTO seat_writes VALUES (1); END;`);
  const sinceBefore = bridgedChannel.seats().seats.find((row) => row.seat === JSON.stringify(['alpha', 'alice'])).since;
  await bridgedChannel.pollOnce();
  await bridgedChannel.pollOnce();
  assert.equal(installDb.prepare('SELECT count(*) AS n FROM seat_writes').get().n, 0);
  assert.equal(installDb.prepare('SELECT count(*) AS n FROM beta_codex_seat').get().n, 0);
  assert.equal(bridgedChannel.seats().seats.find((row) => row.seat === JSON.stringify(['alpha', 'alice'])).since, sinceBefore);
  await bridgedChannel.stop();
  const leaseFile = path.join(runDir, `codex-bridge-lease.${bridgePid}`);
  const goodLease = readFileSync(leaseFile, 'utf8');
  const seatStateAfter = async (lease) => {
    writeFileSync(leaseFile, lease);
    const channel = createCodexQueueChannel({
      db: installDb, installRoot: root, expectedOpGen: 4, env: { AGMSG_STORAGE_PATH: storageDir },
      queue: async () => ({ kind: 'failed', started: false, reason: 'spawn_failed:test' }),
    });
    await channel.pollOnce();
    await channel.stop();
    return seatBrief(channel, JSON.stringify(['alpha', 'alice']));
  };
  const reusedPairs = await seatStateAfter(goodLease.replace(/^pairs=.*$/m, `pairs=${'0'.repeat(40)}`));
  assert.notEqual(reusedPairs.state, 'bridged', 'a live PID whose lease names another bridge is not this seat\'s bridge');
  assert.doesNotMatch(reusedPairs.reason, /^bridge_state_unknown/, 'a lease that says the process is not ours is a stopped bridge, not an unknown one');
  const reusedStart = await seatStateAfter(goodLease.replace(/^start=.*$/m, 'start=1'));
  assert.notEqual(reusedStart.state, 'bridged', 'a live PID with a different start token is a reused PID');
  assert.doesNotMatch(reusedStart.reason, /^bridge_state_unknown/);
  const damaged = await seatStateAfter(goodLease.replace(/^host=.*\n/m, ''));
  assert.match(damaged.reason, /^bridge_state_unknown/, 'a lease with missing fields stays unknown');
  const brokenValues = await seatStateAfter(goodLease.replace(/^project=.*$/m, 'project=broken').replace(/^startsrc=.*$/m, 'startsrc=broken'));
  assert.match(brokenValues.reason, /^bridge_state_unknown/, 'a lease with malformed values is damaged, not a mismatch');
  const realKill = process.kill;
  process.kill = (pid, signal) => {
    if (pid === process.pid && signal === 0) throw Object.assign(new Error('EPERM'), { code: 'EPERM' });
    return realKill(pid, signal);
  };
  try {
    const refused = await seatStateAfter(goodLease);
    assert.equal(refused.state, 'bridged', 'a probe refused with EPERM is not proof of a reused PID; a verified lease still holds the seat');
  } finally { process.kill = realKill; }
  writeFileSync(leaseFile, goodLease);
  unlinkSync(`${bridgeBase}.pid`);
  unlinkSync(`${bridgeBase}.meta`);
  unlinkSync(path.join(runDir, `codex-bridge-lease.${bridgePid}`));
  installDb.close();
});

test('a queue receipt advances the notified cursor without a queue DB or readable rollout', async (t) => {
  const { db, options, root } = executableFixture(t);
  let calls = 0;
  let latest = '{"eventSeq":1,"legacyId":0}';
  const cursors = [];
  // No queue_1.sqlite exists, and the rollout cannot establish consumption.
  writeFileSync(path.join(root, 'profile', 'sessions', `rollout-test-${thread}.jsonl`), 'malformed\n');
  const channel = createCodexQueueChannel({ ...options, executable: process.execPath,
    readSnapshot: (_store, _team, _agent, cursor) => {
      cursors.push(cursor);
      return { state: 'ok', unread: cursor !== latest, upTo: latest };
    },
    queue: async (request) => { calls++; request.onChildStart(4242); return { kind: 'queued', queueItemId: itemId }; },
  });
  await channel.pollOnce();
  await channel.pollOnce();
  assert.equal(calls, 1);
  assert.equal(cursors.at(-1), latest);
  latest = '{"eventSeq":2,"legacyId":0}';
  await channel.pollOnce();
  assert.equal(calls, 1, 'a queue receipt does not release the notice hold');
  const { nonce } = db.prepare('SELECT nonce FROM beta_codex_queue').get();
  assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce }), true);
  await channel.pollOnce();
  assert.equal(calls, 2, 'after acknowledgement only new unread prompts a new nudge');
  assert.equal(db.prepare("SELECT count(*) AS n FROM beta_codex_queue WHERE state='confirmed'").get().n, 2);
  await channel.stop();
});

for (const platform of ['linux', 'darwin', 'win32']) {
  for (const children of ['incomplete', '{broken', JSON.stringify({ state: 'complete', pgid: 4242, witness: 'old', boot_id: 'test' }), JSON.stringify({ state: 'unreadable', reason: 'child_record_failed' })]) {
    test(`every unresolved ${platform} child reservation has a lifetime bound: ${children}`, async (t) => {
      const { db, options } = executableFixture(t);
      let clock = Date.parse('2026-10-23T00:00:00Z');
      let calls = 0;
      db.prepare(`INSERT INTO beta_codex_queue (seat,codex_home,thread,up_to,nonce,state,children,created_at)
        VALUES (?,?,?,?,?,'pending',?,?)`).run('["test","alice"]', options.readSession().record.codex_home, thread, '{}', 'old', children, new Date(clock).toISOString());
      const channel = createCodexQueueChannel({ ...options, executable: process.execPath, hostPlatform: platform,
        windowsGate: () => ({ state: 'ok', executable: process.execPath }), timeoutMs: 100, now: () => clock,
        observeGroup: () => ({ state: 'unreadable', reason: 'child_group_leader_reused' }),
        queue: async request => { calls++; request.onChildStart(4242); return { kind: 'queued', queueItemId: itemId }; },
      });
      clock += 1099;
      await channel.pollOnce();
      assert.equal(calls, 0);
      clock++;
      await channel.pollOnce();
      assert.equal(db.prepare('SELECT state FROM beta_codex_queue WHERE id=1').get().state, 'expired');
      assert.match(JSON.parse(db.prepare('SELECT children FROM beta_codex_queue WHERE id=1').get().children).expiration_reason, /timeout/);
      await channel.pollOnce();
      assert.equal(calls, 1);
      await channel.stop();
    });
  }
}

for (const failure of [
  { kind: 'failed', started: true, reason: 'queue_exit_1' },
  { kind: 'failed', reason: 'queue_output_unrecognized' },
  { kind: 'timeout' },
  { kind: 'failed', reason: 'child_record_failed' },
]) {
  test(`an uncertain queue result is visible and retries after the notice hold: ${failure.reason ?? failure.kind}`, async (t) => {
    const { db, options } = executableFixture(t);
    let clock = 100_000;
    let calls = 0;
    const cursors = [];
    const channel = createCodexQueueChannel({ ...options, executable: process.execPath, now: () => clock,
      readSnapshot: (_store, _team, _agent, cursor) => {
        cursors.push(cursor);
        return { unread: true, upTo: '{"eventSeq":1,"legacyId":0}' };
      },
      queue: async request => {
        calls++;
        request.onChildStart(4242);
        return failure;
      },
    });
    try {
      await channel.pollOnce();
      assert.match(channel.seats().seats[0].reason, new RegExp(failure.reason ?? failure.kind));
      assert.equal(db.prepare('SELECT queue_item_id FROM beta_codex_queue').get().queue_item_id, null);
      clock += 59_999;
      await channel.pollOnce();
      assert.equal(calls, 1, 'the hold outlives the writer reservation');
      clock++;
      await channel.pollOnce();
      assert.equal(calls, 2, 'an actually failed notification can be retried');
      assert.deepEqual(cursors, ['', '', ''], 'no receipt means the notified cursor stays unchanged');
    } finally { await channel.stop(); }
  });
}

for (const scenario of ['dead bridge', 'another seat malformed meta', 'own malformed meta']) {
  test(`bridge ownership: ${scenario}`, async (t) => {
    const { options, root, db } = executableFixture(t);
    let calls = 0;
    const own = scenario !== 'another seat malformed meta';
    const base = path.join(root, 'run', `codex-bridge.test.${own ? 'alice' : 'bob'}`);
    writeFileSync(`${base}.pid`, '4242\n');
    writeFileSync(`${base}.meta`, scenario === 'dead bridge'
      ? `pid=4242\nidentities=test/alice\ntype=codex\nproject=${root}\n` : 'pid=4242\n');
    if (scenario === 'dead bridge') {
      t.mock.method(process, 'kill', () => { throw Object.assign(new Error('gone'), { code: 'ESRCH' }); });
    }
    const channel = createCodexQueueChannel({ ...options, executable: process.execPath,
      queue: async request => { calls++; request.onChildStart(4242); return { kind: 'queued', queueItemId: itemId }; },
    });
    await channel.pollOnce();
    const seat = seatBrief(channel);
    if (scenario === 'own malformed meta') {
      assert.equal(calls, 0);
      assert.match(seat.reason, /codex-bridge.test.alice.meta.*identities_missing/);
    } else {
      assert.equal(calls, 1);
      assert.equal(seat.state, 'addressable');
    }
    await channel.stop();
  });
}

for (const recordFailure of [false, true]) {
  test(`a queue child that never emits close still returns within the hard deadline (record failure: ${recordFailure})`, async (t) => {
    t.mock.method(process, 'kill', () => true);
    let child;
    const start = Date.now();
    const result = await runCodexQueue({ executable: process.execPath, codexHome: os.tmpdir(), thread,
      message: 'test', timeoutMs: 10,
      spawnProcess: () => {
        child = fakeChild({ stdout: '', autoClose: false });
        setImmediate(() => child.emit('spawn'));
        return child;
      },
      onChildStart: () => { if (recordFailure) throw new Error('record failed'); },
    });
    assert.equal(result.kind, recordFailure ? 'failed' : 'timeout');
    if (recordFailure) assert.equal(result.reason, 'child_record_failed');
    assert.ok(Date.now() - start < 5000);
    assert.equal(child.stdout.destroyed, true);
  });
}

for (const retired of [false, true]) {
  test(`a writer from a later or retired seat reserves a shared CODEX_HOME before roster traversal (retired: ${retired})`, async (t) => {
    const { options, db } = executableFixture(t);
    const home = options.readSession().record.codex_home;
    let calls = 0;
    let groupState = 'present';
    db.prepare(`INSERT INTO beta_codex_queue (seat,codex_home,thread,up_to,nonce,state,children,created_at)
      VALUES (?,?,?,?,?,'pending',?,?)`).run('["test","bob"]', home, thread, '{}', 'other-writer', JSON.stringify({ state: 'complete', pgid: 4242 }), new Date().toISOString());
    const alice = options.listSeats().seats[0];
    const bob = { team: 'test', agent: 'bob', teamConfig: { agents: { bob: { registrations: [{ type: 'codex', project: options.installRoot }] } } } };
    const channel = createCodexQueueChannel({ ...options, executable: process.execPath,
      listSeats: () => ({ state: 'ok', seats: retired ? [alice] : [alice, bob] }),
      readSession: (_run, _team, agent) => ({ state: 'present', record: { ...options.readSession().record, agent } }),
      observeGroup: () => ({ state: groupState }),
      queue: async request => { calls++; request.onChildStart(4242); return { kind: 'failed', started: false, reason: 'spawn_failed:test' }; },
    });
    await channel.pollOnce();
    assert.equal(calls, 0);
    assert.equal(seatBrief(channel, '["test","alice"]').reason, 'shared_codex_home_queue_pending');
    groupState = 'absent';
    await channel.pollOnce();
    assert.ok(calls >= 1);
    await channel.stop();
  });
}

for (const receipt of [true, false]) {
  test(`upgrade releases old pending rows without consumption checks (receipt: ${receipt})`, async (t) => {
    const { options, db } = executableFixture(t);
    let calls = 0;
    const cursor = '{"eventSeq":1,"legacyId":0}';
    db.prepare(`INSERT INTO beta_codex_queue (seat,codex_home,thread,up_to,nonce,queue_item_id,state,children,created_at)
      VALUES (?,?,?,?,?,?,'pending',?,?)`).run('["test","alice"]', options.readSession().record.codex_home, thread, cursor, 'legacy', receipt ? itemId : null,
      JSON.stringify({ state: 'complete', pgid: 4242, result: receipt ? 'queued' : 'failed' }), '2026-09-01T00:00:00Z');
    const channel = createCodexQueueChannel({ ...options, executable: process.execPath,
      observeGroup: () => ({ state: 'unreadable', reason: 'child_group_leader_unreadable' }),
      readSnapshot: (_db, _team, _agent, previous) => ({ unread: previous !== cursor, upTo: cursor }),
      queue: async request => { calls++; request.onChildStart(4243); return { kind: 'queued', queueItemId: itemId }; },
    });
    await channel.pollOnce();
    assert.equal(db.prepare('SELECT state FROM beta_codex_queue WHERE id=1').get().state, 'expired');
    await channel.pollOnce();
    assert.equal(calls, receipt ? 0 : 1, 'accepted snapshots stay notified even when their old writer reservation expires');
    await channel.stop();
  });
}

for (const kind of ['archived', 'no_rollout']) {
  test(`queue CLI owns thread classification and retries next poll: ${kind}`, async (t) => {
    const { options, db } = executableFixture(t);
    let calls = 0;
    const channel = createCodexQueueChannel({ ...options, executable: process.execPath,
      queue: async request => { calls++; request.onChildStart(4242); return { kind }; },
    });
    await channel.pollOnce();
    assert.equal(seatBrief(channel).reason, kind === 'archived' ? 'thread_archived' : 'codex_home_mismatch');
    await channel.pollOnce();
    assert.equal(calls, 2);
    await channel.stop();
  });
}

test('a stuck seat times out, the next seat sends, and late completion cannot change status', async (t) => {
  const { options, db } = executableFixture(t);
  const first = options.listSeats().seats[0];
  const second = { team: 'test', agent: 'bob', teamConfig: { agents: { bob: { registrations: [{ type: 'codex', project: options.installRoot }] } } } };
  let release;
  const logs = [];
  const channel = createCodexQueueChannel({ ...options, executable: process.execPath, seatDeadlineMs: 20, log: line => logs.push(line),
    listSeats: () => ({ state: 'ok', seats: [first, second] }),
    readSession: (_run, _team, agent) => ({ state: 'present', record: { ...options.readSession().record, agent, codex_home: path.join(options.installRoot, agent) } }),
    queue: async request => {
      request.onChildStart(4242);
      if (request.codexHome.endsWith('alice')) return new Promise(resolve => { release = resolve; });
      return { kind: 'queued', queueItemId: itemId };
    },
  });
  await channel.pollOnce();
  const alice = () => seatBrief(channel, '["test","alice"]');
  assert.equal(alice().reason, 'seat_poll_deadline');
  assert.equal(seatBrief(channel, '["test","bob"]').state, 'addressable');
  assert.ok(logs.some(line => line.includes('poll_timeout') && line.includes('alice')));
  assert.ok(logs.some(line => line.includes('sent') && line.includes('bob')));
  release({ kind: 'queued', queueItemId: itemId });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(alice().reason, 'seat_poll_deadline');
  assert.equal(db.prepare('SELECT queue_item_id FROM beta_codex_queue WHERE seat=?').get('["test","alice"]').queue_item_id, null);
  await channel.stop();
});

test('a notice survives new messages, manual inbox reads, and a daemon restart until its lease expires', async (t) => {
  const { options } = executableFixture(t);
  let clock = 100_000;
  let tip = 1;
  let readThrough = 0;
  const notices = [];
  const channelOptions = {
    ...options, executable: process.execPath, now: () => clock,
    readSnapshot: (_store, _team, _agent, cursor) => ({
      unread: tip > Math.max(readThrough, Number(cursor)), upTo: String(tip),
    }),
    queue: async request => {
      notices.push(request.message);
      request.onChildStart(4242);
      return { kind: 'queued', queueItemId: itemId };
    },
  };
  let channel = createCodexQueueChannel(channelOptions);
  await channel.pollOnce();
  for (const sequence of [2, 3, 4]) {
    readThrough = tip;
    clock += 10_000;
    await channel.pollOnce();
    tip = sequence;
    await channel.pollOnce();
  }
  assert.equal(notices.length, 1);
  await channel.stop();
  channel = createCodexQueueChannel(channelOptions);
  try {
    clock = 159_999;
    await channel.pollOnce();
    assert.equal(notices.length, 1, 'restart and new messages do not renew or clear the hold');
    clock++;
    await channel.pollOnce();
    assert.equal(notices.length, 2, 'unread messages wait no longer than the hold plus a poll');
    assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce: notices[0].match(/agmsg:([^\]]+)/)[1] }), false);
    await channel.pollOnce();
    assert.equal(notices.length, 2);
  } finally { await channel.stop(); }
});

test('an acknowledgement during the queue call only clears its matching seat, destination and nonce', async (t) => {
  const { db, options } = executableFixture(t);
  let calls = 0;
  let tip = 'first';
  let currentThread = thread;
  const channel = createCodexQueueChannel({
    ...options, executable: process.execPath,
    readSession: () => ({ state: 'present', record: { ...options.readSession().record, thread: currentThread } }),
    readSnapshot: (_store, _team, _agent, cursor) => ({ unread: cursor !== tip, upTo: tip }),
    queue: async request => {
      calls++;
      request.onChildStart(4242);
      if (calls === 1) {
        const nonce = request.message.match(/agmsg:([^\]]+)/)[1];
        assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'bob', nonce }), false);
        assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce: 'another-notice' }), false);
        currentThread = notYetVisibleItemId;
        assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce }), false);
        currentThread = thread;
        assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce }), true);
      }
      return { kind: 'queued', queueItemId: itemId };
    },
  });
  try {
    await channel.pollOnce();
    assert.equal(db.prepare('SELECT count(*) AS n FROM beta_codex_notice').get().n, 0, 'receipt does not restore an acknowledged hold');
    tip = 'second';
    await channel.pollOnce();
    assert.equal(calls, 2);
  } finally { await channel.stop(); }
});

test('stopping a channel cancels a never-settling seat immediately', async (t) => {
  const { options } = executableFixture(t);
  let entered;
  const ready = new Promise(resolve => { entered = resolve; });
  const channel = createCodexQueueChannel({ ...options, executable: process.execPath,
    queue: () => { entered(); return new Promise(() => {}); },
  });
  const polling = channel.pollOnce();
  await ready;
  await channel.stop();
  await polling;
});

test('delivery log records sends, failures, expirations and changes without repeating stable states or bodies', async (t) => {
  const { db, options } = executableFixture(t);
  const logs = [];
  let cursor = 'first';
  let fail = false;
  const channel = createCodexQueueChannel({ ...options, executable: process.execPath, log: line => logs.push(JSON.parse(line)),
    readSnapshot: (_db, _team, _agent, previous) => ({ unread: previous !== cursor, upTo: cursor }),
    queue: async request => { request.onChildStart(4242); return fail ? { kind: 'failed', started: false, reason: 'fixture_exit_1' } : { kind: 'queued', queueItemId: itemId }; },
  });
  await channel.pollOnce();
  const stableCount = logs.length;
  await channel.pollOnce();
  assert.equal(logs.length, stableCount);
  const { nonce } = db.prepare('SELECT nonce FROM beta_codex_queue').get();
  assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce }), true);
  cursor = 'second'; fail = true;
  await channel.pollOnce();
  for (const event of ['sent', 'failed', 'expired', 'seat_state']) assert.ok(logs.some(row => row.event === event), event);
  assert.equal(logs.find(row => row.event === 'sent').cursor, 'first');
  assert.ok(logs.every(row => row.channel === 'codex' && row.seat === '["test","alice"]'));
  assert.ok(logs.every(row => !('body' in row) && !('message' in row)));
  await channel.stop();
});

test('a channel cutoff resumes after the interrupted seat on the next cycle', async (t) => {
  const { pollChannelHooks } = await import('../scripts/daemon/main.mjs');
  const { options, db } = executableFixture(t);
  const first = options.listSeats().seats[0];
  const second = { team: 'test', agent: 'bob', teamConfig: { agents: { bob: { registrations: [{ type: 'codex', project: options.installRoot }] } } } };
  let sends = 0;
  const channel = createCodexQueueChannel({ ...options, executable: process.execPath,
    listSeats: () => ({ state: 'ok', seats: [first, second] }),
    readSession: (_run, _team, agent) => ({ state: 'present', record: { ...options.readSession().record, agent, codex_home: path.join(options.installRoot, agent) } }),
    queue: async request => {
      request.onChildStart(4242);
      if (request.codexHome.endsWith('alice')) return new Promise(() => {});
      sends++; return { kind: 'queued', queueItemId: itemId };
    },
  });
  await pollChannelHooks([channel], () => {}, { timeoutMs: 15, installRoot: options.installRoot });
  assert.equal(seatBrief(channel, '["test","alice"]').reason, 'channel_poll_deadline');
  await pollChannelHooks([channel], () => {}, { timeoutMs: 15, installRoot: options.installRoot });
  assert.equal(sends, 1);
  await channel.stop();
});

test('one unusable team is skipped alone: the other teams are still polled and the reason is shown', async (t) => {
  const root = temporaryDirectory(t);
  const runDir = path.join(root, 'run');
  mkdirSync(runDir, { recursive: true });
  const seat = (name) => ({ agents: { [name]: { registrations: [{ type: 'codex', project: root }] } } });
  for (const team of ['one', 'two', 'broken', 'linked']) mkdirSync(path.join(root, 'teams', team), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'one', 'config.json'), JSON.stringify(seat('alice')));
  writeFileSync(path.join(root, 'teams', 'two', 'config.json'), JSON.stringify(seat('bob')));
  writeFileSync(path.join(root, 'teams', 'broken', 'config.json'), '{ not json');
  writeFileSync(path.join(root, 'elsewhere.json'), JSON.stringify(seat('carol')));
  symlinkSync(path.join(root, 'elsewhere.json'), path.join(root, 'teams', 'linked', 'config.json'));
  const installDb = openInstallDb(path.join(runDir, 'install.db'));
  t.after(() => installDb.close());
  ensureCodexChannelSchema(installDb);
  installDb.exec("UPDATE daemon_intent SET desired='on', op_gen=4");
  const logs = [];
  const channel = createCodexQueueChannel({
    db: installDb, installRoot: root, expectedOpGen: 4, env: { AGMSG_STORAGE_PATH: root },
    readDriver: () => ({ state: 'ok', driver: 'sqlite' }), log: (line) => logs.push(line),
  });
  await channel.pollOnce();
  await channel.pollOnce();
  const rows = channel.seats().seats.map((row) => ({ seat: JSON.parse(row.seat), reason: row.reason }));
  assert.ok(rows.some(({ seat }) => seat[0] === 'one' && seat[1] === 'alice'), 'team one is still polled');
  assert.ok(rows.some(({ seat }) => seat[0] === 'two' && seat[1] === 'bob'), 'team two is still polled');
  assert.equal(rows.find(({ seat }) => seat[0] === 'broken' && seat[1] === '')?.reason, 'team_roster_malformed');
  assert.equal(rows.find(({ seat }) => seat[0] === 'linked' && seat[1] === '')?.reason, 'team_roster_symlink');
  assert.equal(logs.filter((line) => /roster for team broken skipped/.test(line)).length, 1, 'logged when it first appears, not every poll');
  writeFileSync(path.join(root, 'teams', 'broken', 'config.json'), JSON.stringify(seat('dave')));
  await channel.pollOnce();
  const after = channel.seats().seats.map((row) => JSON.parse(row.seat));
  assert.equal(after.some((seat) => seat[0] === 'broken' && seat[1] === ''), false, 'the reason goes away once the team is readable');
  await channel.stop();
});

// role_session_project_mismatch on a Codex seat was saved to the seat book
// only: daemon status --all said it, doctor, session start and senders did not.
test('a Codex seat refused for its project gets a down record after 10 minutes, cleared when it is right; a subdirectory is the project', async (t) => {
  const { root, db, options } = executableFixture(t);
  db.prepare('UPDATE meta SET codex_path=?, node_path=?').run(process.execPath, process.execPath);
  let clock = Date.UTC(2026, 11, 22);
  let project = path.dirname(root);
  const sets = [];
  const clears = [];
  let nudges = 0;
  const channel = createCodexQueueChannel({
    ...options,
    now: () => clock,
    readSession: () => ({ state: 'present', record: { team: 'test', agent: 'alice', type: 'codex', project, thread, codex_home: path.join(root, 'profile') } }),
    queue: async (request) => { nudges += 1; request.onChildStart(4242); return { kind: 'queued', queueItemId: itemId }; },
    downSet: (key, st, reason, recovery) => { sets.push({ key, st, reason, recovery }); return true; },
    downClear: (key) => { clears.push(key); return true; },
  });
  t.after(() => channel.stop());
  await channel.pollOnce();
  assert.equal(`${seatBrief(channel).state}/${seatBrief(channel).reason}`, 'blocked/role_session_project_mismatch');
  clock += 9 * 60_000; await channel.pollOnce();
  assert.equal(sets.length, 0);
  clock += 60_000; await channel.pollOnce();
  assert.equal(sets.length, 1);
  assert.match(sets[0].key, /^agmsgd\.seat\.test-alice-[0-9a-f]{8}$/);
  assert.match(sets[0].reason, /role_session_project_mismatch\); messages are stored but not delivered$/);
  assert.equal(sets[0].recovery, 'run /agmsg actas alice in that session');
  assert.equal(nudges, 0);
  const clearsBefore = clears.length;
  project = path.join(root, 'sub', 'dir');
  clock += 60_000; await channel.pollOnce();
  assert.notEqual(seatBrief(channel).state, 'blocked');
  assert.ok(clears.length > clearsBefore);
  assert.equal(nudges, 1);
});

// A seat removed or renamed while it had a down record: the record went with
// the seat book row, or doctor kept naming a seat that no longer exists.
test('a Codex seat that leaves the roster loses its down record; a seat of an unreadable team keeps it', async (t) => {
  const { root, db, options } = executableFixture(t);
  db.prepare('UPDATE meta SET codex_path=?, node_path=?').run(process.execPath, process.execPath);
  const aliceSeat = { team: 'test', agent: 'alice', teamConfig: { agents: { alice: { registrations: [{ type: 'codex', project: root }] } } } };
  const bobSeat = { team: 'other', agent: 'bob', teamConfig: { agents: { bob: { registrations: [{ type: 'codex', project: root }] } } } };
  let roster = { state: 'ok', seats: [aliceSeat, bobSeat], skipped: [] };
  const clears = [];
  const channel = createCodexQueueChannel({
    ...options,
    listSeats: () => roster,
    readSession: () => ({ state: 'present', record: { team: 'x', agent: 'y', type: 'codex', project: root, thread, codex_home: path.join(root, 'profile') } }),
    downSet: () => true,
    downClear: (key) => { clears.push(key); return true; },
  });
  t.after(() => channel.stop());
  await channel.pollOnce();
  clears.length = 0;
  roster = { state: 'ok', seats: [], skipped: [{ team: 'other', reason: 'team_roster_malformed' }] };
  await channel.pollOnce();
  assert.equal(seatBrief(channel, JSON.stringify(['test', 'alice'])), undefined);
  assert.equal(clears.filter((key) => /^agmsgd\.seat\.test-alice-/.test(key)).length, 1, 'the departed seat record is cleared');
  assert.equal(clears.filter((key) => /^agmsgd\.seat\.other-bob-/.test(key)).length, 0, 'a seat of an unreadable team keeps its record');
});
