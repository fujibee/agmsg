import test from 'node:test';
import assert from 'node:assert/strict';
import { readStateCycle, repairRosterSnapshot, rosterRepairFailureLine } from '../scripts/internal/remote-sync.mjs';

const config = { local_team: 'od', server_instance_id: 's', remote_team_id: 't' };

function run({ features = ['roster-snapshot'], floor = '0', snapshot = { sequence: '10' }, known = 0n, current = '99' } = {}) {
  const writes = [];
  const result = repairRosterSnapshot(config, {
    requestCall: async () => ({ features, min_available_seq: floor, current_seq: current }),
    publicCall: async () => snapshot,
    lastKnownCall: async () => known,
    writeCall: async (args) => { writes.push(args); },
  });
  return result.then((value) => ({ value, writes }));
}

test('a snapshot at or past the newest roster event this machine knows, and above the floor, is left alone', async () => {
  const { value, writes } = await run({ snapshot: { sequence: '10' }, known: 10n, floor: '5' });
  assert.equal(value.repaired, false);
  assert.equal(writes.length, 0);
});

test('a snapshot older than the newest roster event this machine knows is rewritten', async () => {
  const { value, writes } = await run({ snapshot: { sequence: '10' }, known: 12n });
  assert.equal(value.repaired, true);
  assert.deepEqual(writes, [{ team: 'od' }]);
  assert.equal(value.known_roster_sequence, '12');
});

test('a snapshot below the retention floor is rewritten even when it is newer than every roster event known', async () => {
  const { value, writes } = await run({ snapshot: { sequence: '10' }, known: 3n, floor: '20' });
  assert.equal(value.repaired, true);
  assert.equal(writes.length, 1);
  assert.equal(value.retention_floor, '20');
});

test('no snapshot yet is written when this machine knows a roster event, and left alone when it knows none', async () => {
  assert.equal((await run({ snapshot: { sequence: null }, known: 4n })).value.repaired, true);
  assert.equal((await run({ snapshot: { sequence: null }, known: 0n })).value.repaired, false);
});

test('a quiet team whose snapshot is more than 100 messages behind the server is rewritten, and at 100 it is not', async () => {
  assert.equal((await run({ snapshot: { sequence: '0' }, current: '101' })).value.repaired, true);
  assert.equal((await run({ snapshot: { sequence: '0' }, current: '100' })).value.repaired, false);
  assert.equal((await run({ snapshot: { sequence: '22' }, current: '123' })).value.repaired, true);
  const done = await run({ snapshot: { sequence: '0' }, current: '150' });
  assert.equal(done.value.current_sequence, '150');
});

test('no snapshot at all is written once the team has more than 100 messages, even with no roster event known', async () => {
  assert.equal((await run({ snapshot: { sequence: null }, current: '150' })).value.repaired, true);
  assert.equal((await run({ snapshot: { sequence: null }, current: '5' })).value.repaired, false);
});

test('a server that does not list roster-snapshot is left alone', async () => {
  const { value, writes } = await run({ features: [], known: 99n });
  assert.deepEqual(value, { repaired: false, reason: 'no-feature' });
  assert.equal(writes.length, 0);
});

// ---- the round trip's bound ------------------------------------------------

import http from 'node:http';
import { expireRoundTrip, requestIdentity, roundTripExpired, startRoundTripDeadline, stopRoundTripDeadline } from '../scripts/internal/remote-sync.mjs';

function silentServer() {
  return new Promise((resolve) => {
    const server = http.createServer(() => { /* never answers */ });
    server.listen(0, '127.0.0.1', () => resolve(server));
  });
}

test('the bound aborts the request in flight and no new request starts, so the round trip ends at its next network call', async (t) => {
  const server = await silentServer();
  t.after(() => { stopRoundTripDeadline(); server.closeAllConnections?.(); server.close(); });
  const url = `http://127.0.0.1:${server.address().port}/v1/health`;
  startRoundTripDeadline(1);
  const started = Date.now();
  await assert.rejects(requestIdentity(url, {}));
  assert.ok(Date.now() - started < 5000, 'the request outlived the bound');
  assert.equal(roundTripExpired(), true);
  // After the bound, a request is refused before it is made.
  assert.throws(() => requestIdentity(url, {}), (error) => error.code === 'round-trip-deadline');
});

test('a stop request (SIGTERM or SIGINT) expires the round trip the same way, and a finished round trip leaves no bound behind', async (t) => {
  const server = await silentServer();
  t.after(() => { stopRoundTripDeadline(); server.closeAllConnections?.(); server.close(); });
  const url = `http://127.0.0.1:${server.address().port}/v1/health`;
  startRoundTripDeadline(null);
  const pending = requestIdentity(url, {});
  setTimeout(() => expireRoundTrip('the round trip was asked to stop (SIGTERM)'), 50);
  await assert.rejects(pending);
  assert.equal(roundTripExpired(), true);
  stopRoundTripDeadline();
  // No bound is active any more: the module answers a plain request as before.
  const second = await silentServer();
  t.after(() => { second.closeAllConnections?.(); second.close(); });
  second.removeAllListeners('request');
  second.on('request', (_request, response) => { response.end('{}'); });
  const response = await requestIdentity(`http://127.0.0.1:${second.address().port}/`, {});
  assert.equal(response.statusCode ?? response.status, 200);
});

test('a busy storage driver is not retried once the round trip has expired: only a call already running is waited for', async (t) => {
  const { mkdtempSync, writeFileSync, readFileSync, rmSync, chmodSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const path = await import('node:path');
  const { driver } = await import('../scripts/internal/remote-sync.mjs');
  const dir = mkdtempSync(path.join(tmpdir(), 'agmsg-busy-'));
  t.after(() => { stopRoundTripDeadline(); rmSync(dir, { recursive: true, force: true }); delete process.env.AGMSG_SYNC_DRIVER; });
  const counter = path.join(dir, 'attempts');
  const script = path.join(dir, 'driver.sh');
  // Every call is "busy" (exit 11) and counts itself.
  writeFileSync(script, `#!/usr/bin/env bash\necho x >> '${counter}'\nexit 11\n`);
  chmodSync(script, 0o755);
  process.env.AGMSG_SYNC_DRIVER = script;
  startRoundTripDeadline(null);
  await assert.rejects(
    driver('prepare', { local_team: 'od', server_instance_id: 's', remote_team_id: 't', protocol_version: 1 }, [], [],
      { eventCall: async () => {}, sleepCall: async () => { expireRoundTrip('the round trip did not finish within 1s'); } }),
    (error) => error.code === 'round-trip-deadline');
  assert.equal(readFileSync(counter, 'utf8').trim().split('\n').length, 1, 'a new storage call started after the bound');
});

test('the round trip bound also caps the busy wait: a busy store is not waited on past the bound', async (t) => {
  const { mkdtempSync, writeFileSync, readFileSync, rmSync, chmodSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const path = await import('node:path');
  const { driver } = await import('../scripts/internal/remote-sync.mjs');
  const dir = mkdtempSync(path.join(tmpdir(), 'agmsg-busy-cap-'));
  t.after(() => { stopRoundTripDeadline(); rmSync(dir, { recursive: true, force: true }); delete process.env.AGMSG_SYNC_DRIVER; });
  const counter = path.join(dir, 'attempts');
  const script = path.join(dir, 'driver.sh');
  writeFileSync(script, `#!/usr/bin/env bash\necho x >> '${counter}'\nexit 11\n`);
  chmodSync(script, 0o755);
  process.env.AGMSG_SYNC_DRIVER = script;
  startRoundTripDeadline(2);
  const started = Date.now();
  await assert.rejects(driver('prepare', { local_team: 'od', server_instance_id: 's', remote_team_id: 't', protocol_version: 1 }, [], [],
    { eventCall: async () => {} }));
  assert.ok(Date.now() - started < 6000, 'the busy wait outlived the bound');
  assert.ok(readFileSync(counter, 'utf8').trim().split('\n').length <= 3);
});

test('the snapshot is read through the engine\'s own public request when no reader is injected', async () => {
  const { createServer } = await import('node:http');
  const server = createServer((req, res) => {
    res.writeHead(200, { 'content-type': 'application/json', 'agmsg-protocol-version': '1' });
    res.end(JSON.stringify({ protocol_version: 1, server_instance_id: 's', team_id: 't', sequence: '10' }));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  try {
    const writes = [];
    const value = await repairRosterSnapshot(
      { ...config, server_url: `http://127.0.0.1:${server.address().port}` },
      {
        requestCall: async () => ({ features: ['roster-snapshot'], min_available_seq: '0', current_seq: '99' }),
        lastKnownCall: async () => 12n,
        writeCall: async (args) => { writes.push(args); },
      });
    assert.equal(value.repaired, true);
    assert.deepEqual(writes, [{ team: 'od' }]);
  } finally { server.close(); }
});

test('a snapshot refused because the server keeps encrypted teams only names the way out, not a retry', () => {
  const refused = Object.assign(new Error('HTTP 403 e2ee_required'), { status: 403, code: 'e2ee_required' });
  const line = rosterRepairFailureLine('od', refused);
  assert.match(line, /stores end-to-end encrypted teams only/);
  assert.match(line, /connect it again without --plain/);
  assert.doesNotMatch(line, /tried again/);
  const other = rosterRepairFailureLine('od', new Error('HTTP 500 server-error'));
  assert.match(other, /HTTP 500 server-error/);
  assert.match(other, /tried again at the next round trip/);
});

// One round trip reads the server's capabilities once: the read-state round and the
// roster-snapshot check are handed what the pull already read.
const roundCapabilities = { protocol_version: 1, server_instance_id: 's', team_id: 't', team_name: 'od',
  min_available_seq: '0', current_seq: '5', next_sequence_boundary: '6', accepted_envelope_versions: [1],
  write_allowed_ciphers: ['none'], policy_revision: '0', effective_from_seq: '1', max_blob_bytes: '1048576',
  features: ['roster-snapshot'],
  policy_history: [{ policy_revision: '0', effective_from_seq: '1', accepted_envelope_versions: [1], write_allowed_ciphers: ['none'] }] };

test('the read-state round uses the capabilities the round trip already read instead of asking again', async () => {
  const paths = [];
  const stop = new Error('stop after the first read');
  await assert.rejects(readStateCycle(config, 100, {
    driverCall: async () => [{ type: 'sync_driver_capabilities', capabilities: ['stage1-sync', 'stage2-read-state'] }],
    requestCall: async (_config, path) => { paths.push(path); throw stop; },
    eventCall: async () => {},
  }, roundCapabilities), stop);
  assert.deepEqual(paths, ['/v1/members']);
});

test('the read-state round on its own still reads capabilities first', async () => {
  const paths = [];
  const stop = new Error('stop after the first read');
  await assert.rejects(readStateCycle(config, 100, {
    driverCall: async () => [{ type: 'sync_driver_capabilities', capabilities: ['stage1-sync', 'stage2-read-state'] }],
    requestCall: async (_config, path) => { paths.push(path); throw stop; },
    eventCall: async () => {},
  }), stop);
  assert.deepEqual(paths, ['/v1/capabilities']);
});

test('the roster-snapshot check uses the capabilities it is handed and asks the server for none', async () => {
  const writes = [];
  const value = await repairRosterSnapshot(config, {
    capabilities: roundCapabilities,
    requestCall: async () => { throw new Error('capabilities must not be read again'); },
    publicCall: async () => ({ sequence: '5' }),
    lastKnownCall: async () => 5n,
    writeCall: async (args) => { writes.push(args); },
  });
  assert.deepEqual(value, { repaired: false, reason: 'current' });
  assert.equal(writes.length, 0);
});
