import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { EventEmitter, once } from 'node:events';
import { DatabaseSync } from 'node:sqlite';
import { readUnreadSnapshot } from '../scripts/daemon/channels/codex-queue-store.mjs';

import { createServer } from 'node:net';
import {
  sendClaudeCodeMessage,
  resolveTranscriptPath,
  latestPermissionMode,
  encodeClaudeProjectDir,
  nativePath,
  isNamedPipePath,
  checkSocketOwnership,
} from '../scripts/daemon/channels/claude-code-queue-io.mjs';
import { createClaudeCodeQueueChannel } from '../scripts/daemon/channels/claude-code-queue.mjs';
import { blockedRecovery, projectContains } from '../scripts/daemon/channels/codex-queue.mjs';
import { ensureClaudeCodeChannelSchema, listClaudeCodeRegistrations, readClaudeRoleSession } from '../scripts/daemon/channels/claude-code-queue-store.mjs';
import { readOwnerAndIntentReadOnly } from '../scripts/daemon/status.mjs';
import { openInstallDb } from '../scripts/daemon/db.mjs';

function temporaryDirectory(t) {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'agmsg-cc-queue-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

// What the channel last observed about its seat, held in memory (never in
// install.db).
function seatBrief(channel, seat) {
  const rows = channel.seats().seats;
  const row = seat ? rows.find((item) => item.seat === seat) : rows[0];
  return row && { state: row.state, reason: row.reason };
}

function channelFixture(t, hostPlatform = 'linux') {
  const root = mkdtempSync(path.join(os.tmpdir(), 'agmsgd-claude-queue-'));
  mkdirSync(path.join(root, 'run'));
  const db = openInstallDb(path.join(root, 'run', 'install.db'));
  ensureClaudeCodeChannelSchema(db);
  db.exec("UPDATE daemon_intent SET desired='on', op_gen=1");
  t.after(() => { db.close(); rmSync(root, { recursive: true, force: true }); });
  const state = { session: 'sess-1', socket: '/tmp/cc-socks/1.sock', sent: 0, sequence: 1, hours: 0, alive: { state: 'ok' } };
  const options = {
    db, installRoot: root, expectedOpGen: 1, env: { AGMSG_STORAGE_PATH: root },
    now: () => Date.UTC(2026, 9, 14) + state.hours * 3_600_000 + (state.elapsedMs ?? 0),
    log: () => {},
    listSeats: () => ({ state: 'ok', seats: [{ team: 'test', agent: 'alice', teamConfig: { agents: { alice: { registrations: [{ type: 'claude-code', project: root }] } } } }] }),
    readSession: () => ({ state: 'present', record: { team: 'test', agent: 'alice', type: 'claude-code', project: root, claude_config_dir: root, messaging_socket: state.socket, session: state.session, ...state.record } }),
    readDriver: () => ({ state: 'ok', driver: 'sqlite' }),
    openStore: () => ({ close() {} }),
    readSnapshot: (_store, _team, _agent, cursor = '') => ({
      state: 'ok', unread: state.unread !== false && state.sequence > (cursor ? JSON.parse(cursor).eventSeq : 0),
      upTo: JSON.stringify({ eventSeq: state.sequence, legacyId: 0 }),
    }),
    send: async (args) => { state.sent += 1; (state.modes ??= []).push(args.fromMode); return { state: 'sent' }; },
    readMode: () => state.mode ?? '',
    socketAlive: () => state.alive,
    hostPlatform,
    transcriptPathOf: hostPlatform === 'win32' ? () => path.join(root, 'session.jsonl') : undefined,
  };
  state.options = options;
  const channel = createClaudeCodeQueueChannel(options);
  return { db, channel, state };
}

function acknowledgeClaudeNotice(db, channel) {
  const { nonce } = db.prepare('SELECT nonce FROM beta_claude_queue ORDER BY id DESC LIMIT 1').get();
  assert.equal(channel.acknowledgeNotice({ team: 'test', agent: 'alice', nonce }), true);
}

test('socket send success immediately advances the notified cursor and suppresses the same unread', async (t) => {
  const { db, channel, state } = channelFixture(t);
  await channel.pollOnce();
  const row = db.prepare('SELECT state, up_to FROM beta_claude_queue').get();
  assert.equal(row.state, 'confirmed');
  assert.deepEqual(JSON.parse(row.up_to), { eventSeq: 1, legacyId: 0 });
  assert.equal(db.prepare("SELECT count(*) AS n FROM beta_claude_queue WHERE state='pending'").get().n, 0);
  for (const hours of [1, 9, 40]) { state.hours = hours; await channel.pollOnce(); }
  assert.equal(state.sent, 1);
  state.sequence = 2;
  await channel.pollOnce();
  assert.equal(state.sent, 2, 'new unread past the notified cursor gets another nudge');
  assert.equal(JSON.parse(db.prepare('SELECT up_to FROM beta_claude_queue ORDER BY id DESC LIMIT 1').get().up_to).eventSeq, 2);
  await channel.stop();
});

test('a Claude Code acknowledgement uses the nonce in the socket payload and does not resurrect the hold', async (t) => {
  const { db, state } = channelFixture(t);
  const channel = createClaudeCodeQueueChannel({ ...state.options, send: async ({ body }) => {
    const nonce = body.match(/^\[agmsg:([A-Za-z0-9-]+)\]/)?.[1];
    assert.ok(nonce);
    const notice = { team: 'test', agent: 'alice', nonce };
    state.session = 'other-session';
    assert.equal(channel.acknowledgeNotice(notice), false);
    state.session = 'sess-1';
    assert.equal(channel.acknowledgeNotice(notice), true);
    return { state: 'sent' };
  } });
  try {
    await channel.pollOnce();
    assert.equal(db.prepare('SELECT state FROM beta_claude_queue').get().state, 'confirmed');
    assert.equal(db.prepare('SELECT count(*) AS n FROM beta_native_notice').get().n, 0);
  } finally { await channel.stop(); }
});

test('changing a session or socket does not resend old unread, and new unread still gets nudged', async (t) => {
  const { db, channel, state } = channelFixture(t);
  await channel.pollOnce();
  state.session = 'sess-2';
  state.socket = '/tmp/cc-socks/2.sock';
  await channel.pollOnce();
  assert.equal(state.sent, 1);
  state.sequence += 1;
  await channel.pollOnce();
  assert.equal(state.sent, 2);
  assert.deepEqual(db.prepare('SELECT state FROM beta_claude_queue ORDER BY id').all().map((row) => row.state), ['confirmed', 'confirmed']);
  await channel.stop();
});

test('a seat whose recorded socket is gone gets no new nudge rows until its record names a socket that exists', async (t) => {
  const { db, channel, state } = channelFixture(t);
  state.alive = { state: 'unreadable', reason: 'messaging_socket_missing' };
  for (let i = 0; i < 5; i += 1) await channel.pollOnce();
  assert.equal(state.sent, 0);
  assert.equal(db.prepare('SELECT COUNT(*) AS n FROM beta_claude_queue').get().n, 0);
  state.alive = { state: 'ok' };
  state.socket = '/tmp/cc-socks/2.sock';
  await channel.pollOnce();
  assert.equal(state.sent, 1);
  await channel.stop();
});

for (const unread of [false, true]) {
  test(`a closed seat is unaddressable when unread is ${unread}`, async (t) => {
    const { db, state } = channelFixture(t);
    state.alive = { state: 'unreadable', reason: 'messaging_socket_missing' };
    const channel = createClaudeCodeQueueChannel({
      ...state.options, readSnapshot: () => ({ state: 'ok', unread, upTo: '{}' }),
    });
    await channel.pollOnce();
    assert.deepEqual(seatBrief(channel),
      { state: 'unaddressable', reason: 'messaging_socket_missing' });
    assert.equal(state.sent, 0);
    assert.equal(db.prepare('SELECT count(*) AS n FROM beta_claude_queue').get().n, 0);
    await channel.stop();
  });
}

test('an idle seat is addressable only after its socket check succeeds', async (t) => {
  const { db, state } = channelFixture(t);
  let checks = 0;
  const channel = createClaudeCodeQueueChannel({
    ...state.options, readSnapshot: () => ({ state: 'ok', unread: false, upTo: '{}' }),
    socketAlive: () => { checks += 1; return { state: 'ok' }; },
  });
  await channel.pollOnce();
  assert.equal(checks, 1);
  assert.equal(seatBrief(channel).state, 'addressable');
  await channel.stop();
});

test('an idle seat whose socket cannot be checked reports the uncertainty', async (t) => {
  const { db, state } = channelFixture(t);
  state.alive = { state: 'unreadable', reason: 'messaging_socket_stat_failed' };
  const channel = createClaudeCodeQueueChannel({
    ...state.options, readSnapshot: () => ({ state: 'ok', unread: false, upTo: '{}' }),
  });
  await channel.pollOnce();
  assert.deepEqual(seatBrief(channel),
    { state: 'blocked', reason: 'messaging_socket_stat_failed' });
  assert.equal(state.sent, 0);
  await channel.stop();
});

test('a nudge opens with the session token as an auth line and claims no permission mode unless asked to', async (t) => {
  const dir = temporaryDirectory(t);
  const socketPath = path.join(dir, 's.sock');
  const received = new Promise((resolve) => {
    const server = createServer((connection) => {
      let data = '';
      connection.on('data', (chunk) => { data += chunk; });
      connection.on('end', () => { server.close(); resolve(data); });
    });
    server.listen(socketPath);
    t.after(() => server.close());
  });
  await new Promise((resolve) => setTimeout(resolve, 50));
  const result = await sendClaudeCodeMessage({ socketPath, nonce: 'n1', body: '[agmsg:n1] hello', token: 'tok-1', checkOwnership: () => ({ state: 'ok' }) });
  assert.equal(result.state, 'sent');
  const lines = (await received).trim().split('\n');
  assert.deepEqual(JSON.parse(lines[0]), { type: 'auth', token: 'tok-1' });
  assert.ok(!lines[1].includes('from-mode'));
});

test('a bypass seat is told from-mode=bypass; any other mode, or none readable, claims nothing', async (t) => {
  const dir = temporaryDirectory(t);
  const transcript = path.join(dir, 's.jsonl');
  const row = (mode) => `${JSON.stringify({ type: 'user', permissionMode: mode, message: { role: 'user', content: 'hi' } })}\n`;
  assert.equal(latestPermissionMode(path.join(dir, 'none.jsonl')), '');
  writeFileSync(transcript, `${JSON.stringify({ type: 'assistant' })}\n`);
  assert.equal(latestPermissionMode(transcript), '');
  writeFileSync(transcript, row('bypassPermissions') + row('auto') + `${JSON.stringify({ type: 'assistant' })}\n`);
  assert.equal(latestPermissionMode(transcript), 'auto', 'the latest row decides');
  writeFileSync(transcript, row('auto') + row('bypassPermissions'));
  assert.equal(latestPermissionMode(transcript), 'bypassPermissions');
  // shift+tab writes a row of its own, between user rows.
  writeFileSync(transcript, row('bypassPermissions') + `${JSON.stringify({ type: 'permission-mode', permissionMode: 'auto', sessionId: 's' })}\n` + `${JSON.stringify({ type: 'assistant' })}\n`);
  assert.equal(latestPermissionMode(transcript), 'auto', 'a permission-mode row counts');
  writeFileSync(transcript, row('auto') + `${JSON.stringify({ type: 'permission-mode', permissionMode: 'bypassPermissions' })}\n`);
  assert.equal(latestPermissionMode(transcript), 'bypassPermissions');

  for (const [mode, expected] of [['bypassPermissions', 'bypass'], ['auto', ''], ['default', ''], ['acceptEdits', ''], ['dontAsk', ''], ['plan', ''], ['', '']]) {
    const { channel, state } = channelFixture(t);
    state.mode = mode;
    await channel.pollOnce();
    assert.deepEqual(state.modes, [expected], mode || 'unreadable');
    await channel.stop();
  }

  const socketPath = path.join(dir, 'b.sock');
  const received = new Promise((resolve) => {
    const server = createServer((connection) => {
      let data = '';
      connection.on('data', (chunk) => { data += chunk; });
      connection.on('end', () => { server.close(); resolve(data); });
    });
    server.listen(socketPath);
    t.after(() => server.close());
  });
  await new Promise((resolve) => setTimeout(resolve, 50));
  await sendClaudeCodeMessage({ socketPath, nonce: 'n2', body: '[agmsg:n2] hi', fromMode: 'bypass', checkOwnership: () => ({ state: 'ok' }) });
  assert.match(JSON.parse((await received).trim()).message.content, /^<cross-session-message from="agmsgd" from-name="agmsgd" from-mode="bypass">/);
});

test('transcript evidence is not read and cannot block subsequent nudges', async (t) => {
  const { db, state } = channelFixture(t);
  const channel = createClaudeCodeQueueChannel({ ...state.options, observe: () => { throw new Error('must not observe'); } });
  await channel.pollOnce();
  acknowledgeClaudeNotice(db, channel);
  state.sequence += 1;
  await channel.pollOnce();
  assert.equal(state.sent, 2);
  assert.deepEqual(seatBrief(channel), { state: 'addressable', reason: '' });
  await channel.stop();
});

for (const [name, override] of [
  ['unreadable mode', { readMode() { throw new Error('unreadable transcript'); } }],
  ['missing path', { transcriptPathOf() { return ''; } }],
  ['unreadable path', { transcriptPathOf() { throw new Error('no transcript path'); } }],
]) {
  test(`permission metadata is best effort: ${name}`, async (t) => {
    const { state } = channelFixture(t);
    const channel = createClaudeCodeQueueChannel({ ...state.options, ...override });
    await channel.pollOnce();
    assert.equal(state.sent, 1);
    assert.deepEqual(state.modes, ['']);
    await channel.stop();
  });
}

test('missing transcript metadata does not prevent a socket send', async (t) => {
  const { channel, state } = channelFixture(t);
  state.record = { claude_config_dir: '', session: '' };
  await channel.pollOnce();
  assert.equal(state.sent, 1);
  await channel.stop();
});

test('a conversation stored under another project directory is found by its session id, only when exactly one matches', (t) => {
  const config = temporaryDirectory(t);
  const session = '0d7c2a52-5d4c-4d0f-8c0a-6b6f5f3f9a11';
  const expected = `${config}/projects/-proj-recorded/${session}.jsonl`;
  const elsewhere = `${config}/projects/-proj-started-elsewhere/${session}.jsonl`;
  mkdirSync(path.dirname(elsewhere), { recursive: true });
  writeFileSync(elsewhere, '');
  assert.equal(resolveTranscriptPath(config, '/proj/recorded', session), elsewhere);
  const second = `${config}/projects/-proj-another/${session}.jsonl`;
  mkdirSync(path.dirname(second), { recursive: true });
  writeFileSync(second, '');
  assert.equal(resolveTranscriptPath(config, '/proj/recorded', session), expected, 'two matches decide nothing');
  mkdirSync(path.dirname(expected), { recursive: true });
  writeFileSync(expected, '');
  assert.equal(resolveTranscriptPath(config, '/proj/recorded', session), expected, 'the recorded project wins when it has the file');
});

// Native Windows (measured on a real machine 2026-10-21): the inbox is the named
// pipe \\.\pipe\LOCAL\cc-msg-<hex>, the profile has no CLAUDE_CONFIG_DIR, and
// the transcript directory is the project path with every character that is not
// a letter, digit or "-" turned into "-".
test('Windows: the transcript directory name, shell-style paths and pipe paths are read the way Claude Code writes them', () => {
  assert.equal(encodeClaudeProjectDir('C:\\Users\\koich\\agmsg-agents\\win-test', 'win32'), 'C--Users-koich-agmsg-agents-win-test');
  assert.equal(encodeClaudeProjectDir('C:/Users/koich/agmsg-agents/win-test', 'win32'), 'C--Users-koich-agmsg-agents-win-test');
  assert.equal(encodeClaudeProjectDir('/home/u/a_b.c', 'linux'), '-home-u-a_b.c');
  assert.equal(nativePath('/c/Users/koich/.claude', 'win32'), 'C:/Users/koich/.claude');
  assert.equal(nativePath('/c', 'win32'), 'C:/');
  assert.equal(nativePath('C:\\Users\\x', 'win32'), 'C:\\Users\\x');
  assert.equal(nativePath('/c/Users/x', 'linux'), '/c/Users/x');
  assert.equal(isNamedPipePath('\\\\.\\pipe\\LOCAL\\cc-msg-ab12'), true);
  assert.equal(isNamedPipePath('/tmp/cc-socks/1.sock'), false);
  assert.equal(isNamedPipePath('\\\\.\\pipe\\'), false);
  // A pipe is never probed: no filesystem call can be made on this name, so the
  // answer is "unknown, go on" for a name that is not there.
  assert.deepEqual(checkSocketOwnership('\\\\.\\pipe\\LOCAL\\cc-msg-not-here', 'win32'), { state: 'ok' });
});

test('Windows: a seat is no longer blocked as unsupported', async (t) => {
  const { db, channel, state } = channelFixture(t, 'win32');
  await channel.pollOnce();
  assert.equal(state.sent, 1);
  assert.equal(channel.seats().seats.filter((row) => row.reason === 'windows_not_supported_yet').length, 0);
  await channel.stop();
});

for (const reason of ['socket_error:ENOENT', 'messaging_socket_missing', 'connect_failed', 'socket_write_error:EPIPE', 'send_timeout', 'socket_error:ECONNREFUSED']) {
  test(`send failure records its reason and retries when the notice hold allows it: ${reason}`, async (t) => {
    const { db, state } = channelFixture(t, 'win32');
    let calls = 0;
    const channel = createClaudeCodeQueueChannel({ ...state.options, send: async () => ++calls === 1 ? { state: 'failed', reason } : { state: 'sent' } });
    await channel.pollOnce();
    const missing = ['socket_error:ENOENT', 'messaging_socket_missing'].includes(reason);
    assert.equal(seatBrief(channel).reason, missing ? 'messaging_socket_missing' : `send_failed:${reason}`);
    assert.equal(db.prepare('SELECT state FROM beta_claude_queue').get().state, 'expired');
    if (missing) {
      // A pipe that answered "not there" is not dialed again each poll; the
      // sessions file is asked for the session's live pipe instead (#2039).
      await channel.pollOnce();
      assert.equal(calls, 1);
      await channel.stop();
      return;
    }
    await channel.pollOnce();
    if (reason === 'socket_write_error:EPIPE' || reason === 'send_timeout') {
      assert.equal(calls, 1, 'the write may have arrived, so a second attempt waits');
      state.elapsedMs = 179_999;
      await channel.pollOnce();
      assert.equal(calls, 1, 'an uncertain write is still held immediately before expiry');
      state.elapsedMs++;
      await channel.pollOnce();
    }
    assert.equal(calls, 2, 'the same path is retried without a new destination record');
    assert.deepEqual(db.prepare('SELECT state FROM beta_claude_queue ORDER BY id').all().map((row) => row.state), ['expired', 'confirmed']);
    await channel.pollOnce();
    assert.equal(calls, 2, 'success suppresses the already-notified unread');
    await channel.stop();
  });
}

// Only on a Windows machine: a real pipe, probed by the preflight, then nudged.
test('Windows pipe: the preflight makes no connection, and an authenticated nudge is delivered', { skip: process.platform !== 'win32' }, async (t) => {
  const name = `\\\\.\\pipe\\LOCAL\\agmsg-test-${process.pid}`;
  let connections = 0;
  const lines = [];
  const server = createServer((connection) => {
    connections += 1;
    let data = '';
    connection.on('data', (chunk) => { data += chunk; });
    connection.on('end', () => lines.push(...data.trim().split('\n')));
  });
  await new Promise((resolve) => server.listen(name, resolve));
  t.after(() => server.close());
  assert.deepEqual(checkSocketOwnership(name, 'win32'), { state: 'ok' });
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.equal(connections, 0, 'the preflight connected to the pipe');
  const result = await sendClaudeCodeMessage({ socketPath: name, nonce: 'w1', body: '[agmsg:w1] hi', token: 'tok-w' });
  assert.equal(result.state, 'sent');
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.equal(connections, 1);
  assert.deepEqual(JSON.parse(lines[0]), { type: 'auth', token: 'tok-w' });
});

// #2095: a seat that was joined and named but never given a destination was
// only logged (messaging_destination_missing), for days. It gets the same down
// record as a seat whose socket went away, after the same 10 minutes, and the
// record goes once a destination is recorded and answers.
test('a seat with no recorded destination gets a down record after 10 minutes, cleared once it has one', async (t) => {
  const f = missingSocketFixture(t, () => ({ state: 'unknown', reason: 'unused' }), () => ({ state: 'ok' }));
  f.state.record = { messaging_socket: '' };
  await f.channel.pollOnce();
  assert.equal(`${seatBrief(f.channel).state}/${seatBrief(f.channel).reason}`, 'unaddressable/messaging_destination_missing');
  assert.equal(f.calls.sets.length, 0);
  f.state.minutes = 9; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 0);
  f.state.minutes = 10; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  assert.equal(f.calls.sets[0].st, 'down');
  assert.match(f.calls.sets[0].key, /^agmsgd\.seat\.test-alice-[0-9a-f]{8}$/);
  assert.match(f.calls.sets[0].reason, /messaging_destination_missing\); messages are stored but not delivered$/);
  assert.equal(f.calls.sets[0].recovery, 'run /agmsg actas alice in that session');
  assert.equal(f.calls.sends.length, 0);
  // actas (or the self-repair) records a destination that answers.
  f.state.record = {};
  f.state.minutes = 12; await f.channel.pollOnce();
  assert.equal(seatBrief(f.channel).state, 'addressable');
  assert.ok(f.calls.clears.length >= 1);
});

test('a seat whose hook could not publish a destination is reported with that reason, and the record is read from disk', async (t) => {
  const { root, db, state } = (() => { const f = channelFixture(t); return { root: f.state.options.installRoot, db: f.db, state: f.state }; })();
  const record = (extra) => `team=test\nagent=alice\ntype=claude-code\nproject=${root}\nsession=sess-1\n${extra}`;
  for (const reason of ['seat_pid_unresolved', 'agmsgd_not_ready_stopped', 'native_storage_not_ready']) {
    writeFileSync(path.join(root, 'run', 'role-session.test__alice'), record(`messaging_blocked=${reason}\n`));
    const read = readClaudeRoleSession(path.join(root, 'run'), 'test', 'alice');
    assert.equal(read.record.messaging_blocked, reason);
    const channel = createClaudeCodeQueueChannel({ ...state.options, readSession: () => read });
    await channel.pollOnce();
    assert.equal(`${seatBrief(channel).state}/${seatBrief(channel).reason}`, `unaddressable/${reason}`);
    assert.equal(state.sent, 0);
    await channel.stop();
  }
  // A value that is not a plain word is ignored, not shown.
  writeFileSync(path.join(root, 'run', 'role-session.test__alice'), record('messaging_blocked=bad value;\n'));
  assert.equal(readClaudeRoleSession(path.join(root, 'run'), 'test', 'alice').record.messaging_blocked, '');
});

test('a project that opts out gets no new nudges, and choosing agmsgd again resumes new unread', async (t) => {
  const { db, channel, state } = channelFixture(t);
  const root = state.options.installRoot;
  await channel.pollOnce();
  assert.equal(state.sent, 1, 'no choice recorded: agmsgd delivers as before');
  acknowledgeClaudeNotice(db, channel);
  state.sequence += 1;
  writeFileSync(path.join(root, 'run', 'delivery-choice'), `claude-code\t${root}\tmonitor\n`);
  for (let i = 0; i < 3; i += 1) await channel.pollOnce();
  assert.equal(state.sent, 1, 'no further nudge for an opted-out project');
  assert.equal(`${seatBrief(channel).state}/${seatBrief(channel).reason}`, 'unaddressable/delivery_chosen_monitor');
  assert.equal(db.prepare("SELECT COUNT(*) AS n FROM beta_claude_queue WHERE state = 'pending'").get().n, 0);
  writeFileSync(path.join(root, 'run', 'delivery-choice'), `claude-code\t${root}\tagmsgd\n`);
  await channel.pollOnce();
  assert.equal(seatBrief(channel).state, 'addressable');
  assert.equal(state.sent, 2, 'the previously opted-out new unread gets a nudge');
});

for (const prepareSchema of [false, true]) {
  test(`a 1.6.0 pending row never blocks delivery after upgrade (schema preparation: ${prepareSchema})`, async (t) => {
    const { db, channel, state } = channelFixture(t);
    db.prepare(`INSERT INTO beta_claude_queue
      (seat, messaging_socket, transcript_path, up_to, nonce, state, created_at, tried_modes)
      VALUES (?, ?, ?, ?, ?, 'pending', ?, 'plain,bypass')`)
      .run('["test","alice"]', state.socket, '/old/transcript', '{"eventSeq":1,"legacyId":0}', 'old-nonce', '2026-10-23');
    if (prepareSchema) {
      ensureClaudeCodeChannelSchema(db);
      assert.equal(db.prepare('SELECT state FROM beta_claude_queue').get().state, 'expired');
    }
    await channel.pollOnce();
    assert.equal(state.sent, 1);
    assert.deepEqual(db.prepare('SELECT state FROM beta_claude_queue ORDER BY id').all().map((row) => row.state), ['expired', 'confirmed']);
    assert.equal(db.prepare('SELECT transcript_path FROM beta_claude_queue ORDER BY id LIMIT 1').get().transcript_path, '/old/transcript', 'historical columns and data are retained');
    await channel.stop();
  });
}

test('a daemon restart keeps the notified cursor and holds a new snapshot until expiry', async (t) => {
  const { db, channel, state } = channelFixture(t);
  await channel.pollOnce();
  await channel.stop();
  ensureClaudeCodeChannelSchema(db);
  const restarted = createClaudeCodeQueueChannel(state.options);
  await restarted.pollOnce();
  assert.equal(state.sent, 1);
  state.sequence += 1;
  await restarted.pollOnce();
  assert.equal(state.sent, 1, 'the unacknowledged hold survives restart');
  state.elapsedMs = 179_999;
  await restarted.pollOnce();
  assert.equal(state.sent, 1, 'the notice is still held immediately before expiry');
  state.elapsedMs++;
  await restarted.pollOnce();
  assert.equal(state.sent, 2);
  await restarted.stop();
});

test('the notified cursor advances only to the snapshot sent, preserving arrivals during the write', async (t) => {
  const { db, state } = channelFixture(t);
  const channel = createClaudeCodeQueueChannel({ ...state.options, send: async () => {
    state.sent += 1;
    if (state.sent === 1) state.sequence += 1;
    return { state: 'sent' };
  } });
  await channel.pollOnce();
  assert.equal(JSON.parse(db.prepare('SELECT up_to FROM beta_claude_queue').get().up_to).eventSeq, 1);
  await channel.pollOnce();
  assert.equal(state.sent, 1, 'a later arrival does not enqueue another outstanding notice');
  acknowledgeClaudeNotice(db, channel);
  await channel.pollOnce();
  assert.equal(state.sent, 2);
  assert.equal(JSON.parse(db.prepare('SELECT up_to FROM beta_claude_queue ORDER BY id DESC LIMIT 1').get().up_to).eventSeq, 2);
  await channel.stop();
});

test('real unread snapshots suppress already-notified messages without marking the inbox read', async (t) => {
  const { db, state } = channelFixture(t);
  const store = new DatabaseSync(':memory:');
  t.after(() => store.close());
  store.exec(`
    CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT, type TEXT, team TEXT, to_agent TEXT, agent TEXT, msg_id TEXT, legacy_id INTEGER);
    CREATE TABLE messages (id INTEGER PRIMARY KEY, team TEXT, to_agent TEXT, read_at TEXT);
    CREATE TABLE read_cursors (team TEXT, agent TEXT, local_position INTEGER);
    INSERT INTO events (id,type,team,to_agent) VALUES ('first','message_sent','test','alice');
  `);
  const channel = createClaudeCodeQueueChannel({ ...state.options,
    openStore: () => ({ exec: store.exec.bind(store), prepare: store.prepare.bind(store), close() {} }),
    readSnapshot: readUnreadSnapshot,
  });
  await channel.pollOnce();
  await channel.pollOnce();
  assert.equal(state.sent, 1);
  store.exec("INSERT INTO events (id,type,team,to_agent) VALUES ('second','message_sent','test','alice');");
  acknowledgeClaudeNotice(db, channel);
  await channel.pollOnce();
  assert.equal(state.sent, 2);
  assert.equal(store.prepare("SELECT count(*) AS n FROM events WHERE type='message_read'").get().n, 0);
  assert.equal(store.prepare('SELECT count(*) AS n FROM read_cursors').get().n, 0);
  assert.deepEqual(JSON.parse(db.prepare('SELECT up_to FROM beta_claude_queue ORDER BY id DESC LIMIT 1').get().up_to), { eventSeq: 2, legacyId: 0 });
  await channel.stop();
});

test('a Unix socket recreated at the same recorded path is used again', { skip: process.platform === 'win32' }, async (t) => {
  const { state } = channelFixture(t);
  state.socket = path.join(state.options.installRoot, 'seat.sock');
  const connections = new Set();
  let server;
  const listen = async () => {
    server = createServer((connection) => {
      connections.add(connection);
      connection.once('close', () => connections.delete(connection));
    });
    const listening = once(server, 'listening');
    server.listen(state.socket);
    await listening;
  };
  const notice = async () => {
    const [connection] = await once(server, 'connection');
    // Subscribe to both before draining: an early close/error cannot be lost.
    const finished = Promise.all([once(connection, 'end'), once(connection, 'close')]);
    connection.resume();
    await finished;
  };
  const close = async () => {
    for (const connection of connections) connection.destroy();
    if (server?.listening) {
      const closed = once(server, 'close');
      server.close();
      await closed;
    }
  };
  const channel = createClaudeCodeQueueChannel({ ...state.options,
    socketAlive: checkSocketOwnership,
    send: async (options) => { state.sent += 1; return sendClaudeCodeMessage(options); },
  });
  const cleanup = async () => { await channel.stop(); await close(); };
  t.after(cleanup);
  try {
    await channel.pollOnce();
    assert.equal(state.sent, 0);
    await listen();
    let delivered = notice();
    await channel.pollOnce();
    await delivered;
    assert.equal(state.sent, 1);
    await close();
    state.sequence += 1;
    await channel.pollOnce();
    assert.equal(state.sent, 1);
    state.elapsedMs = 180_000;
    await listen();
    delivered = notice();
    await channel.pollOnce();
    await delivered;
    assert.equal(state.sent, 2);
  } finally {
    await cleanup();
  }
});

for (const failure of ['throw', 'callback']) {
  test(`socket write ${failure} is a failure rather than delivery`, async () => {
    const result = await sendClaudeCodeMessage({ socketPath: '/fixture/socket', nonce: 'n', body: 'notice',
      checkOwnership: () => ({ state: 'ok' }),
      connect: () => {
        const socket = new EventEmitter();
        socket.destroy = () => {};
        socket.end = (_line, callback) => {
          const error = Object.assign(new Error('write failed'), { code: 'EPIPE' });
          if (failure === 'throw') throw error;
          callback(error);
        };
        queueMicrotask(() => socket.emit('connect'));
        return socket;
      },
    });
    assert.deepEqual(result, { state: 'failed', reason: 'socket_write_error:EPIPE' });
  });
}

test('a connection that never becomes writable times out', async () => {
  const result = await sendClaudeCodeMessage({ socketPath: '/fixture/socket', nonce: 'n', body: 'notice', timeoutMs: 1,
    checkOwnership: () => ({ state: 'ok' }),
    connect: () => Object.assign(new EventEmitter(), { destroy() {} }),
  });
  assert.deepEqual(result, { state: 'failed', reason: 'send_timeout' });
});

for (const reason of ['messaging_socket_stat_failed', 'messaging_socket_symlink', 'messaging_socket_not_a_socket', 'messaging_socket_not_owned_by_self']) {
  test(`a notified seat reports blocked when its next socket check fails: ${reason}`, async (t) => {
    const { db, channel, state } = channelFixture(t);
    await channel.pollOnce();
    state.alive = { state: 'unreadable', reason };
    await channel.pollOnce();
    assert.deepEqual(seatBrief(channel), { state: 'blocked', reason });
    assert.equal(state.sent, 1);
    assert.equal(db.prepare("SELECT COUNT(*) AS n FROM beta_claude_queue WHERE state='pending'").get().n, 0);
    assert.equal(db.prepare("SELECT COUNT(*) AS n FROM beta_claude_queue WHERE state='confirmed'").get().n, 1);
    await channel.stop();
  });
}

test('a stuck Claude send has a seat deadline and late success cannot publish delivery', async (t) => {
  const { db, channel: unused, state } = channelFixture(t);
  let release;
  const logs = [];
  const channel = createClaudeCodeQueueChannel({ ...state.options, seatDeadlineMs: 20, log: line => logs.push(line),
    send: () => new Promise(resolve => { release = resolve; }),
  });
  await channel.pollOnce();
  assert.equal(seatBrief(channel).reason, 'seat_poll_deadline');
  assert.ok(logs.some(line => line.includes('poll_timeout')));
  release({ state: 'sent' });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(seatBrief(channel).reason, 'seat_poll_deadline');
  await channel.stop();
  await unused.stop();
});

test('one unusable team is skipped alone: the other teams are still notified and the reason is shown once', async (t) => {
  const { db, state } = channelFixture(t);
  const root = state.options.installRoot;
  const seat = (name) => ({ agents: { [name]: { registrations: [{ type: 'claude-code', project: root }] } } });
  for (const team of ['one', 'two', 'broken', 'linked']) mkdirSync(path.join(root, 'teams', team), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'one', 'config.json'), JSON.stringify(seat('alice')));
  writeFileSync(path.join(root, 'teams', 'two', 'config.json'), JSON.stringify(seat('bob')));
  writeFileSync(path.join(root, 'teams', 'broken', 'config.json'), '{ not json');
  writeFileSync(path.join(root, 'elsewhere.json'), JSON.stringify(seat('carol')));
  symlinkSync(path.join(root, 'elsewhere.json'), path.join(root, 'teams', 'linked', 'config.json'));
  const logs = [];
  const channel = createClaudeCodeQueueChannel({
    ...state.options,
    listSeats: listClaudeCodeRegistrations,
    readSession: (_run, team, agent) => ({ state: 'present', record: { team, agent, type: 'claude-code', project: root, claude_config_dir: root, messaging_socket: state.socket, session: `sess-${team}` } }),
    log: (line) => logs.push(line),
  });
  await channel.pollOnce();
  await channel.pollOnce();
  assert.equal(state.sent, 2, 'the two healthy teams are notified');
  const reasons = Object.fromEntries(channel.seats().seats
    .filter((row) => JSON.parse(row.seat)[1] === '').map((row) => [JSON.parse(row.seat)[0], row.reason]));
  assert.deepEqual(reasons, { broken: 'team_roster_malformed', linked: 'team_roster_symlink' });
  assert.equal(logs.filter((line) => /roster for team broken skipped/.test(line)).length, 1, 'logged when it first appears, not every poll');
  writeFileSync(path.join(root, 'teams', 'broken', 'config.json'), JSON.stringify(seat('dave')));
  await channel.pollOnce();
  assert.equal(channel.seats().seats.some((row) => JSON.parse(row.seat)[0] === 'broken' && JSON.parse(row.seat)[1] === ''), false, 'the reason goes away once the team is readable');
  await channel.stop();
});

function countSeatTableWrites(db) {
  db.exec(`CREATE TABLE seat_writes (n INTEGER);
    CREATE TRIGGER seat_writes_i AFTER INSERT ON beta_claude_seat BEGIN INSERT INTO seat_writes VALUES (1); END;
    CREATE TRIGGER seat_writes_u AFTER UPDATE ON beta_claude_seat BEGIN INSERT INTO seat_writes VALUES (1); END;`);
  return () => db.prepare('SELECT count(*) AS n FROM seat_writes').get().n;
}

test('seat state lives in memory: polling writes nothing to install.db and the seat is readable from the channel', async (t) => {
  const { db, state } = channelFixture(t);
  const writes = countSeatTableWrites(db);
  const before = db.prepare('PRAGMA data_version').get().data_version;
  let nowMs = Date.UTC(2026, 9, 14);
  const channel = createClaudeCodeQueueChannel({
    ...state.options, now: () => nowMs, readSnapshot: () => ({ state: 'ok', unread: false, upTo: '{}' }),
    socketAlive: () => state.alive,
  });
  assert.deepEqual(channel.seats(), { polled: false, seats: [] });
  for (let i = 0; i < 25; i += 1) { await channel.pollOnce(); nowMs += 5000; }
  assert.equal(writes(), 0);
  assert.equal(db.prepare('SELECT count(*) AS n FROM beta_claude_seat').get().n, 0);
  assert.equal(db.prepare('PRAGMA data_version').get().data_version, before);
  const first = channel.seats();
  assert.equal(first.polled, true);
  assert.equal(first.seats.length, 1);
  assert.equal(first.seats[0].state, 'addressable');
  const since = first.seats[0].since;

  // Same answer: `since` stays. A different answer: it moves to that poll.
  await channel.pollOnce();
  assert.equal(channel.seats().seats[0].since, since);
  state.alive = { state: 'blocked', reason: 'messaging_socket_unreadable' };
  await channel.pollOnce();
  const changed = channel.seats().seats[0];
  assert.equal(changed.state, 'blocked');
  assert.notEqual(changed.since, since);
  assert.equal(writes(), 0);
  await channel.stop();
});

test('a seat that left the roster (left or renamed) is dropped, not kept under its old name, and a skipped team row goes when its team is readable again', async (t) => {
  const { state } = channelFixture(t);
  let roster = { state: 'ok', seats: state.options.listSeats().seats, skipped: [] };
  const channel = createClaudeCodeQueueChannel({
    ...state.options, listSeats: () => roster, readSnapshot: () => ({ state: 'ok', unread: false, upTo: '{}' }),
  });
  await channel.pollOnce();
  assert.equal(seatBrief(channel, JSON.stringify(['test', 'alice'])).state, 'addressable');
  roster = { state: 'ok', seats: [], skipped: [{ team: 'broken', reason: 'team_roster_unreadable' }] };
  await channel.pollOnce();
  assert.equal(seatBrief(channel, JSON.stringify(['test', 'alice'])), undefined);
  assert.equal(seatBrief(channel, JSON.stringify(['broken', ''])).reason, 'team_roster_unreadable');
  roster = { state: 'ok', seats: [], skipped: [] };
  await channel.pollOnce();
  assert.equal(seatBrief(channel, JSON.stringify(['broken', ''])), undefined);
  await channel.stop();
});

// --- #1910: a live seat whose recorded socket is gone ---

function missingSocketFixture(t, lookup, socketAlive = null, alive = () => true) {
  const calls = { sets: [], clears: [], sends: [], lookups: 0 };
  const { db, state } = channelFixture(t);
  state.record = { messaging_token: 'tok-1' };
  state.minutes = 0;
  const options = {
    ...state.options,
    now: () => Date.UTC(2026, 9, 14) + state.minutes * 60_000,
    socketAlive: socketAlive ?? ((p) => (p === state.socket ? { state: 'unreadable', reason: 'messaging_socket_missing' } : { state: 'ok' })),
    lookupSession: async (args) => { calls.lookups += 1; calls.args = args; return lookup(state); },
    alive,
    send: async (args) => { calls.sends.push(args); return { state: 'sent' }; },
    downSet: (key, st, reason, recovery) => { calls.sets.push({ key, st, reason, recovery }); return true; },
    downClear: (key) => { calls.clears.push(key); return true; },
  };
  return { db, state, calls, channel: createClaudeCodeQueueChannel(options) };
}

test('a missing recorded socket is replaced by the live process socket of the same session, token kept', async (t) => {
  const { channel, calls } = missingSocketFixture(t, () => ({ state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }));
  await channel.pollOnce();
  assert.equal(calls.sends.length, 1);
  assert.equal(calls.sends[0].socketPath, '/tmp/cc-socks/9.sock');
  assert.equal(calls.sends[0].token, 'tok-1');
  assert.equal(calls.args.sessionId, 'sess-1');
  const seat = channel.seats().seats[0];
  assert.deepEqual({ state: seat.state, reason: seat.reason, messaging_socket: seat.messaging_socket }, { state: 'addressable', reason: 'socket_from_sessions_file', messaging_socket: '/tmp/cc-socks/9.sock' });
  assert.equal(calls.sets.length, 0);
});

test('the sessions file is not read again while the found socket still answers', async (t) => {
  const { state, channel, calls } = missingSocketFixture(t, () => ({ state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }));
  await channel.pollOnce();
  state.sequence += 1;
  await channel.pollOnce();
  assert.equal(calls.lookups, 1);
  assert.equal(calls.sends.length, 1);
  state.minutes = 3;
  await channel.pollOnce();
  assert.equal(calls.lookups, 1, 'expiry uses the same still-live socket');
  assert.equal(calls.sends.length, 2);
});

test('a live session that cannot be reached gets a down record after 10 minutes, not before', async (t) => {
  const f = missingSocketFixture(t, () => ({ state: 'unknown', reason: 'sessions_dir_unreadable' }));
  await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 0);
  f.state.minutes = 9; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 0);
  f.state.minutes = 10; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  assert.equal(f.calls.sets[0].st, 'degraded');
  assert.match(f.calls.sets[0].key, /^agmsgd\.seat\.test-alice-[0-9a-f]{8}$/);
  assert.match(f.calls.sets[0].reason, /stored but not delivered/);
  assert.equal(seatBrief(f.channel).state, 'unaddressable');
});

test('a process that is alive but whose socket is gone is down; an ended session is no record and clears one', async (t) => {
  const down = missingSocketFixture(t, () => ({ state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }), () => ({ state: 'unreadable', reason: 'messaging_socket_missing' }));
  await down.channel.pollOnce();
  down.state.minutes = 10; await down.channel.pollOnce();
  assert.equal(down.calls.sets.length, 1);
  assert.equal(down.calls.sets[0].st, 'down');
  const gone = missingSocketFixture(t, () => ({ state: 'ended' }));
  gone.state.minutes = 0; await gone.channel.pollOnce();
  gone.state.minutes = 30; await gone.channel.pollOnce();
  assert.equal(gone.calls.sets.length, 0);
  assert.ok(gone.calls.clears.length >= 1);
  assert.equal(seatBrief(gone.channel).reason, 'session_ended');
});

test('a seat that answers again clears its record', async (t) => {
  let mode = 'unknown';
  const f = missingSocketFixture(t, () => (mode === 'unknown' ? { state: 'unknown', reason: 'x' } : { state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }));
  await f.channel.pollOnce();
  f.state.minutes = 11; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  mode = 'found';
  f.state.minutes = 13; await f.channel.pollOnce();
  assert.ok(f.calls.clears.length >= 1);
  assert.equal(seatBrief(f.channel).state, 'addressable');
});

test('a found socket that stops answering is down after 10 minutes without waiting for the next lookup', async (t) => {
  let up = true;
  const f = missingSocketFixture(t, () => ({ state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }),
    (p) => (p === '/tmp/cc-socks/9.sock' && up ? { state: 'ok' } : { state: 'unreadable', reason: 'messaging_socket_missing' }));
  await f.channel.pollOnce();
  assert.equal(f.calls.sends.length, 1);
  up = false;
  f.state.minutes = 0.5; await f.channel.pollOnce();
  f.state.minutes = 11; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  assert.equal(f.calls.sets[0].st, 'down');
});

test('a new session on the same seat starts from a fresh lookup, even inside the throttle minute', async (t) => {
  const f = missingSocketFixture(t, (state) => (state.session === 'sess-1'
    ? { state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }
    : { state: 'found', socket: '/tmp/cc-socks/10.sock', pid: 10 }));
  await f.channel.pollOnce();
  assert.equal(f.calls.sends.at(-1).socketPath, '/tmp/cc-socks/9.sock');
  f.state.session = 'sess-2';
  f.state.sequence += 1;
  f.state.minutes = 0.2; await f.channel.pollOnce();
  assert.equal(f.calls.lookups, 2);
  assert.equal(f.calls.args.sessionId, 'sess-2');
  assert.equal(f.calls.sends.at(-1).socketPath, '/tmp/cc-socks/10.sock');
});

test('a clear that failed is tried again on the next healthy poll', async (t) => {
  const f = missingSocketFixture(t, () => ({ state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }));
  let results = [false, true];
  const clears = [];
  const channel = createClaudeCodeQueueChannel({
    ...f.state.options,
    now: () => Date.UTC(2026, 9, 14),
    socketAlive: () => ({ state: 'ok' }),
    send: async () => ({ state: 'sent' }),
    downSet: () => true,
    downClear: (key) => { clears.push(key); return results.shift() ?? true; },
  });
  await channel.pollOnce();
  f.state.sequence += 1;
  await channel.pollOnce();
  f.state.sequence += 1;
  await channel.pollOnce();
  assert.equal(clears.length, 2, 'false then true: two calls, then no more');
  await channel.stop();
});

test('a cached pid that cannot be checked is unknown: the seat is degraded, not ended, and no record is cleared', async (t) => {
  let pid = true;
  const f = missingSocketFixture(t, () => ({ state: 'found', socket: '/tmp/cc-socks/9.sock', pid: 9 }),
    (p) => (p === '/tmp/cc-socks/9.sock' && pid === true ? { state: 'ok' } : { state: 'unreadable', reason: 'messaging_socket_missing' }),
    () => pid);
  await f.channel.pollOnce();
  assert.equal(f.calls.sends.length, 1);
  const clearsBefore = f.calls.clears.length;
  pid = null;
  f.state.minutes = 0.5; await f.channel.pollOnce();
  f.state.minutes = 11; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  assert.equal(f.calls.sets[0].st, 'degraded');
  assert.match(f.calls.sets[0].reason, /session_pid_unreadable/);
  assert.equal(f.calls.clears.length, clearsBefore);
  const seat = f.channel.seats().seats[0];
  assert.notEqual(seat.reason, 'session_ended');
  assert.equal(seat.state, 'unaddressable');
});

// --- #2039: Windows, a named pipe that changed under a live session ---

// On Windows the preflight cannot see a pipe without connecting, so a gone
// pipe shows only as ENOENT on the send. Model that: every pipe "exists" to
// socketAlive, and the send fails for the recorded one.
function windowsPipeFixture(t, lookup) {
  const calls = { sends: [], lookups: 0, args: null };
  const { db, state } = channelFixture(t, 'win32');
  state.socket = '\\\\.\\pipe\\LOCAL\\cc-msg-old';
  state.record = { messaging_token: 'tok-1', claude_config_dir: '/c/Users/me/.claude' };
  state.minutes = 0;
  const live = '\\\\.\\pipe\\LOCAL\\cc-msg-new';
  const channel = createClaudeCodeQueueChannel({
    ...state.options,
    now: () => Date.UTC(2026, 10, 25) + state.minutes * 60_000,
    socketAlive: () => ({ state: 'ok' }),
    lookupSession: async (args) => { calls.lookups += 1; calls.args = args; return lookup(live); },
    send: async (args) => {
      calls.sends.push(args.socketPath);
      return args.socketPath === live ? { state: 'sent' } : { state: 'failed', reason: 'socket_error:ENOENT' };
    },
    downSet: () => true,
    downClear: () => true,
  });
  return { db, state, calls, channel, live };
}

test('Windows: after the recorded pipe answers ENOENT, the live pipe of the same session is found and used', async (t) => {
  const { channel, calls, live } = windowsPipeFixture(t, (socket) => ({ state: 'found', socket, pid: 9 }));
  await channel.pollOnce();
  assert.deepEqual(calls.sends, ['\\\\.\\pipe\\LOCAL\\cc-msg-old']);
  assert.equal(calls.lookups, 0);
  await channel.pollOnce();
  assert.deepEqual(calls.sends, ['\\\\.\\pipe\\LOCAL\\cc-msg-old', live]);
  assert.deepEqual(calls.args, { configDir: 'C:/Users/me/.claude', sessionId: 'sess-1', platform: 'win32' });
  assert.deepEqual(seatBrief(channel), { state: 'addressable', reason: 'socket_from_sessions_file' });
  await channel.stop();
});

test('Windows: a pipe known to be gone is dialed at most once a minute while no live pipe is found', async (t) => {
  const { db, state, channel, calls } = windowsPipeFixture(t, () => ({ state: 'unknown', reason: 'sessions_dir_unreadable' }));
  await channel.pollOnce();
  for (const minutes of [0, 0.25, 0.5, 0.75]) { state.minutes = minutes; state.sequence += 1; await channel.pollOnce(); }
  assert.equal(calls.sends.length, 1);
  assert.equal(db.prepare('SELECT count(*) AS n FROM beta_claude_queue').get().n, 1);
  assert.deepEqual(seatBrief(channel), { state: 'unaddressable', reason: 'messaging_socket_missing' });
  state.minutes = 1; await channel.pollOnce();
  assert.equal(calls.sends.length, 2);
  // A new record path is tried again at once.
  state.socket = '\\\\.\\pipe\\LOCAL\\cc-msg-renewed';
  await channel.pollOnce();
  assert.equal(calls.sends.at(-1), '\\\\.\\pipe\\LOCAL\\cc-msg-renewed');
  await channel.stop();
});

test('Windows: when the sessions file lists the same pipe name again, it is dialed again', async (t) => {
  const { state, channel, calls } = windowsPipeFixture(t, () => ({ state: 'found', socket: '\\\\.\\pipe\\LOCAL\\cc-msg-old', pid: 9 }));
  await channel.pollOnce();
  state.sequence += 1;
  await channel.pollOnce();
  assert.deepEqual(calls.sends, ['\\\\.\\pipe\\LOCAL\\cc-msg-old', '\\\\.\\pipe\\LOCAL\\cc-msg-old']);
  assert.equal(calls.lookups, 1);
  await channel.stop();
});

test('Windows: a pipe that comes back under the same name is used again within a minute, even with no readable sessions file', async (t) => {
  const { state, channel, calls } = windowsPipeFixture(t, () => ({ state: 'unknown', reason: 'sessions_dir_missing' }));
  let first = true;
  const revived = createClaudeCodeQueueChannel({
    ...state.options,
    now: () => Date.UTC(2026, 10, 25) + state.minutes * 60_000,
    socketAlive: () => ({ state: 'ok' }),
    lookupSession: async () => ({ state: 'unknown', reason: 'sessions_dir_missing' }),
    send: async (args) => { calls.sends.push(args.socketPath); if (first) { first = false; return { state: 'failed', reason: 'socket_error:ENOENT' }; } return { state: 'sent' }; },
    downSet: () => true,
    downClear: () => true,
  });
  await channel.stop();
  await revived.pollOnce();
  state.minutes = 0.5; await revived.pollOnce();
  assert.equal(calls.sends.length, 1);
  state.minutes = 1; await revived.pollOnce();
  assert.deepEqual(calls.sends, ['\\\\.\\pipe\\LOCAL\\cc-msg-old', '\\\\.\\pipe\\LOCAL\\cc-msg-old']);
  assert.deepEqual(seatBrief(revived), { state: 'addressable', reason: '' });
  await revived.stop();
});

// A session's recorded project inside its registered project is the same
// project; agmsgd refused it (role_session_project_mismatch) and said so only in
// daemon status --all, so a seat started under a subdirectory received nothing
// for 17 days while the sender saw "Sent".
test('a record whose project is a subdirectory of the registered project is delivered to', async (t) => {
  const { channel, state } = channelFixture(t);
  state.record = { project: path.join(state.options.installRoot, '.claude', 'skills') };
  await channel.pollOnce();
  assert.equal(seatBrief(channel).state, 'addressable');
  assert.equal(state.sent, 1);
});

test('a record whose project is above the registered project stays refused', async (t) => {
  const { channel, state } = channelFixture(t);
  state.record = { project: path.dirname(state.options.installRoot) };
  await channel.pollOnce();
  assert.equal(`${seatBrief(channel).state}/${seatBrief(channel).reason}`, 'blocked/role_session_project_mismatch');
  assert.equal(state.sent, 0);
});

test('projectContains: a registration contains itself and what is under it, never a sibling, and / or home contain only themselves', () => {
  const home = '/home/u';
  assert.equal(projectContains('/p/web-app', '/p/web-app', home), true);
  assert.equal(projectContains('/p/web-app', '/p/web-app/.claude/skills', home), true);
  assert.equal(projectContains('/p/web-app/', '/p/web-app/sub', home), true);
  assert.equal(projectContains('/p/web', '/p/web-app', home), false, 'a name that only starts the same is a sibling');
  assert.equal(projectContains('/p/web-app', '/p', home), false, 'a parent is not the project');
  assert.equal(projectContains('/', '/p/web-app', home), false);
  assert.equal(projectContains(home, `${home}/work`, home), false);
  assert.equal(projectContains(home, home, home), true);
  assert.equal(projectContains('relative/dir', 'relative/dir/sub', home), false);
});

test('a refused seat names the command that fixes it', () => {
  for (const reason of ['role_session_project_mismatch', 'role_session_identity_mismatch', 'role_session_type_mismatch', 'thread_archived', 'codex_home_mismatch']) {
    assert.equal(blockedRecovery('alice', reason), 'run /agmsg actas alice in that session', reason);
  }
  for (const reason of ['storage_driver_unsupported', 'message_store_unreadable:EACCES', 'storage_config_unreadable:bad']) {
    assert.equal(blockedRecovery('alice', reason, '/opt/agmsg'), 'run: bash "/opt/agmsg/scripts/doctor.sh"', reason);
  }
  // The agmsg CLI does not take "doctor" yet; the recovery must be runnable.
  assert.doesNotMatch(blockedRecovery('alice', 'storage_driver_unsupported', '/opt/agmsg'), /agmsg doctor/);
});

test('a refused seat gets a down record after 10 minutes with its recovery, cleared once the record is right', async (t) => {
  const f = missingSocketFixture(t, () => ({ state: 'unknown', reason: 'unused' }), () => ({ state: 'ok' }));
  f.state.record = { messaging_token: 'tok-1', project: '/somewhere/else' };
  await f.channel.pollOnce();
  assert.equal(`${seatBrief(f.channel).state}/${seatBrief(f.channel).reason}`, 'blocked/role_session_project_mismatch');
  f.state.minutes = 9; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 0);
  f.state.minutes = 10; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  assert.equal(f.calls.sets[0].st, 'down');
  assert.match(f.calls.sets[0].key, /^agmsgd\.seat\.test-alice-[0-9a-f]{8}$/);
  assert.match(f.calls.sets[0].reason, /role_session_project_mismatch\); messages are stored but not delivered$/);
  assert.equal(f.calls.sets[0].recovery, 'run /agmsg actas alice in that session');
  assert.equal(f.calls.sends.length, 0);
  const clearsBefore = f.calls.clears.length;
  f.state.record = { messaging_token: 'tok-1' };
  f.state.minutes = 11; await f.channel.pollOnce();
  assert.equal(seatBrief(f.channel).state, 'addressable');
  assert.ok(f.calls.clears.length > clearsBefore);
  assert.equal(f.calls.sends.length, 1);
});

test('a refused seat whose session record goes away loses its down record', async (t) => {
  const f = missingSocketFixture(t, () => ({ state: 'unknown', reason: 'unused' }), () => ({ state: 'ok' }));
  f.state.record = { messaging_token: 'tok-1', project: '/somewhere/else' };
  await f.channel.pollOnce();
  f.state.minutes = 10; await f.channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  const clearsBefore = f.calls.clears.length;
  const channel = createClaudeCodeQueueChannel({
    ...f.state.options,
    now: () => Date.UTC(2026, 9, 14) + 11 * 60_000,
    readSession: () => ({ state: 'missing', reason: 'role_session_missing' }),
    downSet: () => true,
    downClear: (key) => { f.calls.clears.push(key); return true; },
  });
  await channel.pollOnce();
  assert.equal(seatBrief(channel).reason, 'role_session_missing');
  assert.ok(f.calls.clears.length > clearsBefore);
});

test('a seat refused for its store names the doctor script of this install', async (t) => {
  const f = missingSocketFixture(t, () => ({ state: 'unknown', reason: 'unused' }), () => ({ state: 'ok' }));
  const channel = createClaudeCodeQueueChannel({
    ...f.state.options,
    now: () => Date.UTC(2026, 9, 14) + f.state.minutes * 60_000,
    readDriver: () => ({ state: 'ok', driver: 'postgres' }),
    downSet: (key, st, reason, recovery) => { f.calls.sets.push({ key, st, reason, recovery }); return true; },
    downClear: () => true,
  });
  await channel.pollOnce();
  assert.equal(`${seatBrief(channel).state}/${seatBrief(channel).reason}`, 'blocked/storage_driver_unsupported');
  f.state.minutes = 10; await channel.pollOnce();
  assert.equal(f.calls.sets.length, 1);
  assert.equal(f.calls.sets[0].recovery, `run: bash "${path.join(f.state.options.installRoot, 'scripts', 'doctor.sh')}"`);
});

// A seat removed or renamed while it had a down record: the record went with
// the seat book row, or doctor kept naming a seat that no longer exists.
test('a Claude Code seat that leaves the roster loses its down record; a seat of an unreadable team keeps it', async (t) => {
  const { state } = channelFixture(t);
  const [alice] = state.options.listSeats().seats;
  const bob = { ...alice, team: 'other', agent: 'bob' };
  let roster = { state: 'ok', seats: [alice, bob], skipped: [] };
  const clears = [];
  const channel = createClaudeCodeQueueChannel({
    ...state.options, listSeats: () => roster, readSnapshot: () => ({ state: 'ok', unread: false, upTo: '{}' }),
    downSet: () => true,
    downClear: (key) => { clears.push(key); return true; },
  });
  await channel.pollOnce();
  clears.length = 0;
  roster = { state: 'ok', seats: [], skipped: [{ team: 'other', reason: 'team_roster_unreadable' }] };
  await channel.pollOnce();
  assert.equal(seatBrief(channel, JSON.stringify(['test', 'alice'])), undefined);
  assert.equal(clears.filter((key) => /^agmsgd\.seat\.test-alice-/.test(key)).length, 1, 'the departed seat record is cleared');
  assert.equal(clears.filter((key) => /^agmsgd\.seat\.other-bob-/.test(key)).length, 0, 'a seat of an unreadable team keeps its record');
  await channel.stop();
});
