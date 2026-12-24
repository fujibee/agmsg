import { AsyncLocalStorage } from "node:async_hooks";
import type { PoolClient } from "pg";
import { ProtocolError } from "./errors.js";

// The read-mark guard.
//
// A gateway that fronts this server may send the id of the device whose read
// marks a request carries, in an internal header it has verified, and the
// operator may name a SQL function (READ_MARK_GUARD_FN) that decides which
// members' marks that device may still write. Both must be present for the
// guard to act; with either one missing the read-state commit is exactly what
// it was: self-hosted servers, direct clients and an old gateway never meet it.
//
// The function is called once per request, inside the commit's transaction,
// after the team lock and before any validation of the updates:
//
//   fn(device uuid, members uuid[], counters bigint[]) -> setof uuid
//
// `members` is sorted, `counters[i]` is the holder counter the client stamped
// on the mark of `members[i]` when it was queued (NULL when it stamped none).
// The rows it returns are members whose marks are stale; those updates are
// dropped whole (frontier and exact ids), they do not fail validation and do
// not count toward the exact-read limits. The answer still lists every member,
// the status is the same 200, and no new error exists.

export const READ_DEVICE_HEADER = "agmsg-read-device";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
// A plain function name, optionally schema-qualified. It is put into the query
// text, so nothing else is accepted.
export const GUARD_FUNCTION = /^[a-z_][a-z0-9_]*(\.[a-z_][a-z0-9_]*)?$/u;

const store = new AsyncLocalStorage<{ deviceId: string }>();

export function currentReadDevice(): string | null {
  return store.getStore()?.deviceId ?? null;
}

// Reads the header once, before any handler: absent -> null, present and not a
// UUID -> 400 with nothing done.
export function parseReadDevice(raw: string | string[] | undefined): string | null {
  if (raw === undefined) return null;
  if (typeof raw !== "string" || !UUID.test(raw.toLowerCase())) {
    throw new ProtocolError(400, "invalid-request", "Agmsg-Read-Device must be a single UUID");
  }
  return raw.toLowerCase();
}

export function withReadDevice(deviceId: string | null, next: () => void): void {
  if (deviceId === null) { next(); return; }
  store.run({ deviceId }, next);
}

export type MarkUpdate = { member_id: string; holder_counter?: number | undefined };

// The members whose marks must be dropped. Called with no device or no
// function, it asks nothing and drops nothing.
export async function staleMarkMembers(
  client: PoolClient,
  guardFunction: string | null,
  updates: ReadonlyArray<MarkUpdate>,
): Promise<Set<string>> {
  const deviceId = currentReadDevice();
  if (guardFunction === null || deviceId === null || updates.length === 0) return new Set();
  if (!GUARD_FUNCTION.test(guardFunction)) throw new Error("READ_MARK_GUARD_FN is not a plain function name");
  // One counter per member: where a member is named twice, the lowest one
  // decides (a mark queued earlier cannot be fresher than a later one).
  const lowest = new Map<string, number | null>();
  for (const update of updates) {
    const counter = update.holder_counter ?? null;
    const known = lowest.get(update.member_id);
    if (known === undefined) lowest.set(update.member_id, counter);
    else if (counter === null || known === null) lowest.set(update.member_id, known === null ? counter : null);
    else lowest.set(update.member_id, Math.min(known, counter));
  }
  const members = [...lowest.keys()].sort();
  const counters = members.map((member) => lowest.get(member) ?? null);
  const result = await client.query<{ member_id: string }>(
    `SELECT m::text AS member_id FROM ${guardFunction}($1::uuid, $2::uuid[], $3::bigint[]) AS m`,
    [deviceId, members, counters],
  );
  return new Set(result.rows.map((row) => row.member_id));
}
