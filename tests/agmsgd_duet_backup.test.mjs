import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync, utimesSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { createDuetBackupChannel, newestStoreChange, recordedTerminal, runBackup } from '../scripts/daemon/channels/duet-backup.mjs';

function fixture(t) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsgd-duet-backup-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(path.join(root, 'run'));
  mkdirSync(path.join(root, 'db'));
  return root;
}

function channel(root, overrides = {}) {
  const calls = [];
  let clock = 1_000_000;
  const ch = createDuetBackupChannel({
    installRoot: root,
    now: () => clock,
    run: async () => { calls.push(clock); return { ok: true }; },
    log: () => {},
    ...overrides,
  });
  return { ch, calls, advance: (ms) => { clock += ms; } };
}

test('the recorded terminal is the first line of run/install-terminal; absent reads as none', (t) => {
  const root = fixture(t);
  assert.equal(recordedTerminal(root), '');
  writeFileSync(path.join(root, 'run', 'install-terminal'), 'claude-code-remote\n');
  assert.equal(recordedTerminal(root), 'claude-code-remote');
});

test('the newest change is read from the store files only, one folder level down', (t) => {
  const root = fixture(t);
  assert.equal(newestStoreChange(root), 0);
  writeFileSync(path.join(root, 'db', 'messages.db'), 'x');
  writeFileSync(path.join(root, 'db', 'config.yaml'), 'x');
  mkdirSync(path.join(root, 'db', 'team'));
  writeFileSync(path.join(root, 'db', 'team', 'a.db-wal'), 'x');
  utimesSync(path.join(root, 'db', 'messages.db'), 100, 100);
  utimesSync(path.join(root, 'db', 'config.yaml'), 9000, 9000);
  utimesSync(path.join(root, 'db', 'team', 'a.db-wal'), 500, 500);
  assert.equal(newestStoreChange(root), 500_000);
});

test('on any other terminal nothing runs, however much changes', async (t) => {
  const root = fixture(t);
  writeFileSync(path.join(root, 'run', 'install-terminal'), 'muse\n');
  writeFileSync(path.join(root, 'db', 'messages.db'), 'x');
  const { ch, calls } = channel(root);
  await ch.pollOnce({});
  await ch.pollOnce({});
  assert.equal(calls.length, 0);
});

test('a changed store is backed up once, and not again until it changes and ten minutes passed', async (t) => {
  const root = fixture(t);
  writeFileSync(path.join(root, 'run', 'install-terminal'), 'claude-code-remote\n');
  writeFileSync(path.join(root, 'db', 'messages.db'), 'x');
  let newest = 10;
  const { ch, calls, advance } = channel(root, { newest: () => newest });
  await ch.pollOnce({});
  assert.equal(calls.length, 1);
  await ch.pollOnce({});
  assert.equal(calls.length, 1, 'unchanged store: no second backup');
  newest = 20;
  advance(5 * 60 * 1000);
  await ch.pollOnce({});
  assert.equal(calls.length, 1, 'changed, but under ten minutes since the last backup');
  advance(6 * 60 * 1000);
  await ch.pollOnce({});
  assert.equal(calls.length, 2);
});

test('a failed backup is logged, not repeated before the interval, and tried again after it', async (t) => {
  const root = fixture(t);
  writeFileSync(path.join(root, 'run', 'install-terminal'), 'claude-code-remote\n');
  const lines = [];
  let ok = false;
  const { ch, calls, advance } = channel(root, {
    newest: () => 10,
    run: async () => { calls.push(1); return ok ? { ok: true } : { ok: false, reason: 'no space left' }; },
    log: (m) => lines.push(m),
  });
  await ch.pollOnce({});
  await ch.pollOnce({});
  assert.equal(calls.length, 1);
  assert.match(lines[0], /could not back up: no space left/);
  ok = true;
  advance(11 * 60 * 1000);
  await ch.pollOnce({});
  assert.equal(calls.length, 2);
  await ch.pollOnce({});
  advance(11 * 60 * 1000);
  await ch.pollOnce({});
  assert.equal(calls.length, 2, 'covered now, so nothing more');
});

test('a stopped channel does nothing', async (t) => {
  const root = fixture(t);
  writeFileSync(path.join(root, 'run', 'install-terminal'), 'claude-code-remote\n');
  const { ch, calls } = channel(root, { newest: () => 10 });
  await ch.stop();
  await ch.pollOnce({});
  assert.equal(calls.length, 0);
});

test('a backup that times out stops the whole process group, not only the shell', async (t) => {
  const root = fixture(t);
  const script = path.join(root, 'slow.sh');
  const pidFile = path.join(root, 'child.pid');
  writeFileSync(script, `#!/bin/bash\nsleep 30 &\necho $! > '${pidFile}'\nwait\n`);
  const result = await runBackup({ scriptPath: script, installRoot: root, timeoutMs: 300 });
  assert.equal(result.ok, false);
  assert.ok(existsSync(pidFile));
  const pid = Number(readFileSync(pidFile, 'utf8').trim());
  let alive = true;
  for (let i = 0; i < 20 && alive; i += 1) {
    try { process.kill(pid, 0); await new Promise((r) => setTimeout(r, 50)); } catch { alive = false; }
  }
  assert.equal(alive, false, 'the child of the backup script is gone');
});
