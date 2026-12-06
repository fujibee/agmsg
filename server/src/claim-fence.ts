import { AsyncLocalStorage } from "node:async_hooks";
import type { PoolClient } from "pg";
import { ProtocolError } from "./errors.js";

// The claim-generation fence.
//
// A gateway that fronts this server sends the generation of the claim it
// verified, as text, in an internal header. The generation only ever grows for
// one team id (it is the claim's time in microseconds), so "older" is a number
// comparison. A request without the header behaves exactly as it did before
// this existed: self-hosted servers, direct clients and an old gateway never
// meet the fence.
//
// The refusal is always 409 `claim-generation-mismatch` with nothing written.
// `details.reason` says which fence stopped it:
//   "row"      the team row exists with another generation (or none stored);
//   "released" a release tombstone covers the generation, so the team may not
//              be created by that claim any more.
// Recovery is a fresh connect by the new claim; there is nothing to retry with
// the same generation.

export const CLAIM_GENERATION_HEADER = "agmsg-claim-generation";
export const CLAIM_FENCE_FEATURE = "claim-fence";
export const CLAIM_MISMATCH_CODE = "claim-generation-mismatch";

// Up to 20 digits: a microsecond epoch is 16 today, and NUMERIC(20,0) holds it.
const GENERATION = /^[0-9]{1,20}$/u;

const store = new AsyncLocalStorage<{ generation: string }>();

// The generation the current request carries, or null when it carries none.
export function currentClaimGeneration(): string | null {
  return store.getStore()?.generation ?? null;
}

// Reads the header once, before any handler: absent -> null, present and not a
// single run of digits -> 400 with nothing done.
export function parseClaimGeneration(raw: string | string[] | undefined): string | null {
  if (raw === undefined) return null;
  if (typeof raw !== "string" || !GENERATION.test(raw)) {
    throw new ProtocolError(400, "invalid-request",
      "Agmsg-Claim-Generation must be a single run of up to 20 digits");
  }
  // Leading zeros name the same number; one spelling goes to the comparisons.
  return BigInt(raw).toString();
}

// Runs `next` with the generation visible to every query of the request.
export function withClaimGeneration(generation: string | null, next: () => void): void {
  if (generation === null) { next(); return; }
  store.run({ generation }, next);
}

export function claimMismatch(reason: "row" | "released", serverId: string, teamId: string): ProtocolError {
  return new ProtocolError(409, CLAIM_MISMATCH_CODE,
    "the request names an older claim of this team than the one the server holds",
    { reason }, { serverInstanceId: serverId, teamId });
}

// One lock per team id, shared by connect and by the release's purge, so the
// check "is this team released?" and the create cannot interleave with the
// purge and its tombstone. A SELECT that finds no row protects nothing; this
// lock is what orders them. Held until the transaction ends.
export async function lockTeamClaim(client: PoolClient, teamId: string): Promise<void> {
  await client.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [`claim:${teamId}`]);
}

// For the release, in the same transaction as the purge and before it: takes
// the lock and keeps the highest released generation for the team id.
export async function recordRelease(client: PoolClient, teamId: string, generation: string): Promise<void> {
  if (!GENERATION.test(generation)) throw new Error("a released generation is digits only");
  await lockTeamClaim(client, teamId);
  await client.query(
    `INSERT INTO team_release_tombstones (team_id, released_generation) VALUES ($1, $2)
     ON CONFLICT (team_id) DO UPDATE
       SET released_generation = greatest(team_release_tombstones.released_generation, EXCLUDED.released_generation)`,
    [teamId, generation],
  );
}

// True when a release covers `generation` (at or below the released one).
export async function isReleased(client: PoolClient, teamId: string, generation: string): Promise<boolean> {
  const result = await client.query<{ covered: boolean }>(
    "SELECT $2::numeric <= released_generation AS covered FROM team_release_tombstones WHERE team_id = $1",
    [teamId, generation],
  );
  return result.rows[0]?.covered === true;
}

// The check for any path that reaches a team by id: when the request carries a
// generation, a stored generation must equal it. A row with none stored was
// made before the fence existed (or without a header): it is accepted, and a
// path that writes stamps it with the generation carried (`stampIfUnset`), so
// from then on it is held to that claim. A stale connect cannot have made such
// a row, because a connect that carries a generation stores it.
export async function assertRowGeneration(
  client: PoolClient,
  stored: string | null | undefined,
  serverId: () => Promise<string>,
  teamId: string,
  stampIfUnset = false,
): Promise<void> {
  const carried = currentClaimGeneration();
  if (carried === null) return;
  if (stored === null || stored === undefined) {
    if (stampIfUnset) {
      await client.query(
        "UPDATE teams SET claim_generation = $2 WHERE team_id = $1 AND claim_generation IS NULL", [teamId, carried]);
    }
    return;
  }
  if (BigInt(stored) === BigInt(carried)) return;
  throw claimMismatch("row", await serverId(), teamId);
}

// For a path that reaches a team by id outside storage.ts (the key routes):
// reads the row's generation, under the row lock when it writes, and compares.
// A team with no row is left to the caller's own not-found answer.
export async function fenceTeamById(client: PoolClient, teamId: string, lock = false): Promise<void> {
  if (currentClaimGeneration() === null) return;
  const result = await client.query<{ claim_generation: string | null }>(
    `SELECT claim_generation::text FROM teams WHERE team_id = $1${lock ? " FOR UPDATE" : ""}`, [teamId]);
  const row = result.rows[0];
  if (!row) return;
  await assertRowGeneration(client, row.claim_generation, async () => {
    const id = await client.query<{ server_instance_id: string }>(
      "SELECT server_instance_id::text FROM server_metadata WHERE singleton = TRUE");
    return id.rows[0]?.server_instance_id ?? "";
  }, teamId, lock);
}
