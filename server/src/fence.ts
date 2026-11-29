import type { Pool, PoolClient } from "pg";
import { ProtocolError } from "./errors.js";

// The epoch fence, part of the data plane in every profile. When a device that
// could read a team's key is removed, the key is no longer secret from it. Until
// the key is rotated, writes sealed under that epoch are refused with a stated
// error (epoch-fenced) rather than accepted into a stream the removed device may
// still read. Rotation (publishing the next epoch) lifts the fence in the same
// transaction. A team with no fence rows behaves exactly as it did before.

// Records the fence for a team's current epoch. A team with no epoch key (a
// plaintext team, or one with no escrow) has nothing to fence and records none.
export async function fenceEpoch(
  client: PoolClient,
  teamId: string,
  keyId: string | null,
): Promise<void> {
  if (keyId === null) return;
  await client.query(
    `INSERT INTO team_epoch_fences (team_id, key_id) VALUES ($1, $2)
     ON CONFLICT (team_id, key_id) DO NOTHING`,
    [teamId, keyId],
  );
}

// Called by rotation, inside the transaction that publishes the new epoch.
export async function liftEpochFence(
  client: PoolClient,
  teamId: string,
  keyId: string,
): Promise<void> {
  await client.query(
    `UPDATE team_epoch_fences SET lifted_at = clock_timestamp()
      WHERE team_id = $1 AND key_id = $2 AND lifted_at IS NULL`,
    [teamId, keyId],
  );
}

// Called when epoch `epoch` is published: lifts every unlifted fence on a key of
// an earlier epoch, not only the one just before it. A fence on any key older than
// the epoch being published guards nothing the new epoch does not already replace,
// so none may outlive it, whatever order removals and registrations ran in.
export async function liftFencesBefore(
  client: PoolClient,
  teamId: string,
  epoch: bigint,
): Promise<void> {
  await client.query(
    `UPDATE team_epoch_fences SET lifted_at = clock_timestamp()
      WHERE team_id = $1 AND lifted_at IS NULL
        AND key_id IN (SELECT key_id FROM team_key_epochs WHERE team_id = $1 AND epoch < $2)`,
    [teamId, epoch.toString()],
  );
}

// The key ids among `keyIds` that are currently fenced for the team.
export async function fencedKeyIds(
  pool: Pick<Pool, "query">,
  teamId: string,
  keyIds: readonly string[],
): Promise<string[]> {
  if (keyIds.length === 0) return [];
  const { rows } = await pool.query<{ key_id: string }>(
    `SELECT key_id FROM team_epoch_fences
      WHERE team_id = $1 AND key_id = ANY($2::text[]) AND lifted_at IS NULL`,
    [teamId, [...keyIds]],
  );
  return rows.map((row) => row.key_id);
}

// Refuses a write that carries an envelope sealed under a fenced key id.
// Plaintext (no key id) is never fenced. One indexed lookup, skipped when no
// envelope names a key.
//
// The one exception is a fenced key whose epoch has no message yet (the team's
// next sequence is still the epoch's first). Nothing sealed under that key can
// have been stored for the removed device to read, and the next epoch cannot
// start until a message exists, so the write goes out under the old key and
// rotation follows it. Returns true when a write was let through that way, so
// the caller can start the rotation once the write has committed.
//
// The error carries the server and team binding like every other refusal made
// after the team is resolved: a client treats a 409 without it as malformed.
//
// Call it inside the write's own transaction, after the team row is locked:
// removal takes the same lock before it records a fence, so the check and the
// store are ordered against it and a write cannot slip in past a fence that was
// committing.
export async function assertNotFenced(
  db: Pick<Pool, "query">,
  teamId: string,
  keyIds: ReadonlyArray<string | null>,
  currentSeq: bigint,
  binding: { serverInstanceId?: string; teamId?: string } = {},
): Promise<boolean> {
  const named = [...new Set(keyIds.filter((id): id is string => id !== null))];
  const fenced = await fencedKeyIds(db, teamId, named);
  if (fenced.length === 0) return false;
  const { rows } = await db.query<{ key_id: string }>(
    `SELECT key_id FROM team_key_epochs
      WHERE team_id = $1 AND key_id = ANY($2::text[])
        AND (snapshot->'history'->-1->>'effective_from_seq') ~ '^[0-9]+$'
        AND (snapshot->'history'->-1->>'effective_from_seq')::numeric = $3::numeric + 1`,
    [teamId, fenced, currentSeq.toString()],
  );
  const empty = new Set(rows.map((row) => row.key_id));
  const blocked = fenced.find((id) => !empty.has(id));
  if (blocked === undefined) return true;
  throw new ProtocolError(
    409,
    "epoch-fenced",
    "writes under this key epoch are paused while the key is rotated after a device was removed; try again shortly",
    { team_id: teamId, key_id: blocked },
    binding,
  );
}
