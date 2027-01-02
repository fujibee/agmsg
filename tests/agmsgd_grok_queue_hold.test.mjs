import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, writeFileSync, readFileSync, rmSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { GROK_NOTICE_HOLD_MS, updateHold, readHold, holdPath } from '../scripts/internal/grok-notice-hold.mjs';

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'grok-hold-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, 'run'));
  const path = join(dir, 'run', 'grok-seat.test.json');
  const witness = { session_id: 's', pid: '1', pid_start: '10', leader_socket: '/sock', cwd: '/project' };
  writeFileSync(path, JSON.stringify(witness));
  return { path, witness };
}
test('fixed deadline never renews, including after expiry, until matched release', (t) => {
  const { path, witness } = fixture(t);
  updateHold('begin', path, 's', '', 1000);
  const token = updateHold('capture', path, 's');
  assert.ok(token);
  updateHold('begin', path, 's', '', 2000);
  assert.equal(readHold(path, witness, 2000).deadline, 1000 + GROK_NOTICE_HOLD_MS);
  updateHold('begin', path, 's', '', 300000);
  assert.equal(readHold(path, witness, 300000), null);
  updateHold('release', path, 's', token);
  updateHold('release', path, 's', token);
  updateHold('begin', path, 's', '', 300001);
  assert.equal(readHold(path, witness, 300002).started, 300001);
});
test('missing, malformed, future and mismatched markers allow delivery', (t) => {
  const { path, witness } = fixture(t);
  assert.equal(readHold(path, witness), null);
  writeFileSync(holdPath(path), 'broken');
  assert.equal(readHold(path, witness), null);
  updateHold('begin', path, 's', '', 2000);
  assert.equal(readHold(path, witness, 1999), null);
  for (const key of ['session_id', 'pid', 'pid_start', 'leader_socket', 'cwd']) {
    assert.equal(readHold(path, { ...witness, [key]: 'other' }, 2001), null);
  }
});
test('old session and old release token cannot remove the next generation', (t) => {
  const { path, witness } = fixture(t);
  updateHold('begin', path, 'wrong', '', 1000);
  assert.equal(readHold(path, witness, 1001), null);
  updateHold('begin', path, 's', '', 1000);
  const old = updateHold('capture', path, 's');
  writeFileSync(path, JSON.stringify({ ...witness, leader_socket: '/new' }));
  updateHold('begin', path, 's', '', 2000);
  const next = readFileSync(holdPath(path), 'utf8');
  updateHold('release', path, 's', old);
  assert.equal(readFileSync(holdPath(path), 'utf8'), next);
  updateHold('finish', path, 's');
  assert.equal(readHold(path, { ...witness, leader_socket: '/new' }, 2001), null);
});
test('a missing witness and an unwriteable hold both fail open', (t) => {
  const { path, witness } = fixture(t);
  rmSync(path);
  updateHold('begin', path, 's', '', 1000);
  assert.equal(readHold(path, witness, 1001), null);
  writeFileSync(path, JSON.stringify(witness));
  // A different writer owns this operation. Hooks must return immediately.
  writeFileSync(holdPath(path) + '.lock', 'busy');
  updateHold('begin', path, 's', '', 1000);
  assert.equal(readHold(path, witness, 1001), null);
});

const cli = fileURLToPath(new URL('../scripts/internal/grok-notice-hold.mjs', import.meta.url));
function beginCli(path, session, { socket, resolved = "", active } = {}) {
  const env = { ...process.env };
  delete env.GROK_LEADER_SOCKET;
  if (socket !== undefined) env.GROK_LEADER_SOCKET = socket;
  const result = spawnSync(process.execPath, [cli, "begin", path, session, "", resolved],
    { env, input: active ? JSON.stringify(active) : "", encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, "");
}
test('CLI accepts a missing socket environment only after active-session and destination verification', (t) => {
  const { path, witness } = fixture(t);
  beginCli(path, 's', { resolved: '/sock', active: witness });
  assert.ok(readHold(path, witness));
});
test('CLI keeps explicit socket matching and logs mismatches without paths', (t) => {
  const { path, witness } = fixture(t);
  beginCli(path, 's', { socket: '/different', resolved: '/sock', active: witness });
  assert.equal(readHold(path, witness), null);
  const log = readFileSync(join(path, '..', 'agmsgd.log'), 'utf8');
  assert.match(log, /socket_mismatch/);
  assert.equal(log.includes('/different'), false);
  beginCli(path, 's', { socket: '/sock' });
  assert.ok(readHold(path, witness));
});
test('CLI refuses stale active sessions, missing resolution and changed sessions', (t) => {
  const { path, witness } = fixture(t);
  for (const key of ['session_id', 'pid', 'pid_start', 'cwd']) {
    beginCli(path, 's', { resolved: '/sock', active: { ...witness, [key]: 'changed' } });
    assert.equal(readHold(path, witness), null);
  }
  beginCli(path, 's', { resolved: '/different', active: witness });
  assert.equal(readHold(path, witness), null);
  beginCli(path, 's', { active: witness });
  assert.equal(readHold(path, witness), null);
  beginCli(path, 's', { resolved: '/sock' });
  assert.equal(readHold(path, witness), null);
  beginCli(path, 'new-session', { socket: '/sock' });
  assert.equal(readHold(path, witness), null);
});
test('writer rechecks the destination generation under its lock', (t) => {
  const { path, witness } = fixture(t);
  writeFileSync(path, JSON.stringify({ ...witness, pid_start: 'next' }));
  updateHold('begin', path, 's', '', 1000, witness);
  assert.equal(readHold(path, { ...witness, pid_start: 'next' }, 1001), null);
});
