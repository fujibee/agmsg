import test from 'node:test';
import assert from 'node:assert/strict';
import { repairRosterSnapshot } from '../scripts/internal/remote-sync.mjs';

const config = { local_team: 'od', server_instance_id: 's', remote_team_id: 't' };

function run({ features = ['roster-snapshot'], floor = '0', snapshot = { sequence: '10' }, known = 0n } = {}) {
  const writes = [];
  const result = repairRosterSnapshot(config, {
    requestCall: async () => ({ features, min_available_seq: floor, current_seq: '99' }),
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

test('a server that does not list roster-snapshot is left alone', async () => {
  const { value, writes } = await run({ features: [], known: 99n });
  assert.deepEqual(value, { repaired: false, reason: 'no-feature' });
  assert.equal(writes.length, 0);
});
