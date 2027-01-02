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
//   fn(team uuid, device uuid, members uuid[], counters bigint[]) -> setof uuid
//
// `team` is the team the commit has locked (a member id is only meaningful
// inside its team). `members` is sorted, `counters[i]` is the holder counter the client stamped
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
  teamId: string,
  updates: ReadonlyArray<MarkUpdate>,
): Promise<Set<string>> {
  const deviceId = currentReadDevice();
  if (guardFunction === null || deviceId === null || updates.length === 0) return new Set();
  if (!GUARD_FUNCTION.test(guardFunction)) throw new Error("READ_MARK_GUARD_FN is not a plain function name");
  // The protocol refuses a request that names a member twice, so each member is
  // here once. Sorted, so a function that locks per member does so in one order.
  const sorted = [...updates].sort((x, y) => (x.member_id < y.member_id ? -1 : x.member_id > y.member_id ? 1 : 0));
  const members = sorted.map((update) => update.member_id);
  const counters = sorted.map((update) => update.holder_counter ?? null);
  const result = await client.query<{ member_id: string }>(
    `SELECT m::text AS member_id FROM ${guardFunction}($1::uuid, $2::uuid, $3::uuid[], $4::bigint[]) AS m`,
    [teamId, deviceId, members, counters],
  );
  return new Set(result.rows.map((row) => row.member_id));
}

// At boot, when a function is configured: it must exist with the four argument
// types and return a set of uuid, or the server refuses to start naming the
// setting. Otherwise every read-state sync that carries the header would fail
// with a 500.
export async function assertGuardFunction(
  pool: { query: (text: string, values?: unknown[]) => Promise<{ rows: Array<{ found: boolean; returns_uuid_set: boolean | null; can_execute: boolean | null }> }> },
  guardFunction: string | null,
): Promise<void> {
  if (guardFunction === null) return;
  const signature = `${guardFunction}(uuid, uuid, uuid[], bigint[])`;
  const result = await pool.query(
    `SELECT p.oid IS NOT NULL AS found, (p.proretset AND p.prorettype = 'uuid'::regtype) AS returns_uuid_set,
           has_function_privilege(current_user, p.oid, 'EXECUTE') AS can_execute
       FROM (SELECT to_regprocedure($1)::oid AS oid) r
       LEFT JOIN pg_proc p ON p.oid = r.oid`,
    [signature],
  );
  const row = result.rows[0];
  if (row?.found !== true) {
    throw new Error(
      `READ_MARK_GUARD_FN names ${guardFunction}, which does not exist with the arguments (uuid, uuid, uuid[], bigint[]). ` +
      "Create the function first, or unset READ_MARK_GUARD_FN.");
  }
  if (row.returns_uuid_set !== true) {
    throw new Error(
      `READ_MARK_GUARD_FN names ${guardFunction}, which must return a set of uuid (the members whose marks are stale).`);
  }
  if (row.can_execute !== true) {
    throw new Error(
      `READ_MARK_GUARD_FN names ${guardFunction}, which the database role this server connects as may not execute. ` +
      "Grant EXECUTE on it to that role, or unset READ_MARK_GUARD_FN.");
  }
}
