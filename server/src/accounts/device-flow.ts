import type { Pool, PoolClient } from "pg";
import { v7 as uuidv7 } from "uuid";
import { inTransaction } from "../db.js";
import { deviceCodeHashOf, generateCodes, type CodeMaterial } from "./codes.js";
import { IDLE_EXPIRY_DAYS, issueNonce } from "./token.js";

// Device authorization (RFC 8628 shaped). A machine asks for a code and sends
// its keys, the owner approves it in a browser, and the machine polls for a
// device id and a nonce -- the keys are bound into the device row in the
// same transaction as the approval, so no device ever exists without both.
//
// Every transition is a row-locked compare-and-set, and the target (machine name,
// team) is fixed at issuance or approval: no later call substitutes it.

const GRANT_TTL_SECONDS = 900;
const POLL_INTERVAL_SECONDS = 5;
// Resource bound: stop issuing new grants past this many outstanding ones.
// In-flight approvals and polls are never affected.
const MAX_OUTSTANDING_GRANTS = 5000;

export class AdmissionError extends Error {}

export type Issued = {
  material: CodeMaterial;
  expiresIn: number;
  interval: number;
};

export async function issueGrant(
  pool: Pool,
  input: {
    clientId: string; machineName: string; deviceType: string; teamId: string | null;
    envMarkers: string[]; deviceRecipient: string | null; deviceSignKey: string | null;
    // Set only for a grant-add request (an already-approved device asking for
    // more teams): the grant names the existing device up front, so approval
    // and the next poll bind the team without minting a second device.
    existingDeviceId?: string | null;
  },
): Promise<Issued> {
  return inTransaction(pool, async (client) => {
    // Old finished grants carry nothing; drop them here rather than run a worker.
    await client.query(
      `DELETE FROM device_grants WHERE expires_at < clock_timestamp() - interval '1 day'`,
    );
    const outstanding = await client.query<{ n: string }>(
      `SELECT count(*)::text AS n FROM device_grants
        WHERE state IN ('pending', 'approved') AND expires_at > clock_timestamp()`,
    );
    if (BigInt(outstanding.rows[0]?.n ?? "0") >= BigInt(MAX_OUTSTANDING_GRANTS)) {
      throw new AdmissionError("too many outstanding grants");
    }
    const material = generateCodes();
    await client.query(
      `INSERT INTO device_grants
         (grant_id, device_code_hash, user_code_digest, client_id, machine_name,
          device_type, team_id, expires_at, env_markers, device_recipient, device_sign_key, device_id)
       VALUES ($1, $2, $3, $4, $5, $6, $7,
               clock_timestamp() + make_interval(secs => $8), $9, $10, $11, $12)`,
      [uuidv7(), material.deviceCodeHash, material.userCodeDigest, input.clientId,
        input.machineName, input.deviceType, input.teamId, GRANT_TTL_SECONDS,
        input.envMarkers, input.deviceRecipient, input.deviceSignKey, input.existingDeviceId ?? null],
    );
    return { material, expiresIn: GRANT_TTL_SECONDS, interval: POLL_INTERVAL_SECONDS };
  });
}

export type GrantView = {
  clientId: string;
  machineName: string;
  teamId: string | null;
};

// What the owner is shown before deciding: a pending, unexpired grant.
export async function findPendingGrant(
  pool: Pool,
  userCodeDigest: Buffer,
): Promise<GrantView | null> {
  const { rows } = await pool.query<{
    client_id: string; machine_name: string; team_id: string | null;
  }>(
    `SELECT client_id, machine_name, team_id FROM device_grants
      WHERE user_code_digest = $1 AND state = 'pending'
        AND expires_at > clock_timestamp()`,
    [userCodeDigest],
  );
  const row = rows[0];
  return row ? { clientId: row.client_id, machineName: row.machine_name, teamId: row.team_id } : null;
}

export async function listTeams(
  pool: Pool,
): Promise<Array<{ teamId: string; teamName: string }>> {
  const { rows } = await pool.query<{ team_id: string; team_name: string }>(
    `SELECT team_id, team_name FROM teams ORDER BY team_name, team_id LIMIT 200`,
  );
  return rows.map((row) => ({ teamId: row.team_id, teamName: row.team_name }));
}

// The advisory lock a mint takes while a device limit is set (an arbitrary,
// fixed key, distinct from the team limit's lock in storage.ts).
export const DEVICES_LIMIT_LOCK = 4120300148;

export type DecideResult =
  | { ok: true }
  | { ok: false; reason: "not_found" | "already_decided" | "team_required" | "team_mismatch" | "unknown_team" };

export async function decideGrant(
  pool: Pool,
  input: {
    userCodeDigest: Buffer;
    decision: "approve" | "deny";
    teamId: string | null;
  },
): Promise<DecideResult> {
  return inTransaction(pool, async (client) => {
    const { rows } = await client.query<{
      grant_id: string; state: string; team_id: string | null; expired: boolean;
    }>(
      `SELECT grant_id, state, team_id, expires_at <= clock_timestamp() AS expired
         FROM device_grants WHERE user_code_digest = $1 FOR UPDATE`,
      [input.userCodeDigest],
    );
    const grant = rows[0];
    if (!grant || grant.expired) return { ok: false as const, reason: "not_found" as const };
    if (grant.state !== "pending") return { ok: false as const, reason: "already_decided" as const };
    if (input.decision === "deny") {
      await client.query(`UPDATE device_grants SET state = 'denied' WHERE grant_id = $1`, [grant.grant_id]);
      return { ok: true as const };
    }
    // The team a grant was issued for cannot be swapped at approval; a grant
    // issued without one takes the owner's choice, which must be a real team.
    let teamId = grant.team_id;
    if (teamId !== null) {
      if (input.teamId !== null && input.teamId !== teamId) {
        return { ok: false as const, reason: "team_mismatch" as const };
      }
    } else {
      if (input.teamId === null) return { ok: false as const, reason: "team_required" as const };
      const known = await client.query(`SELECT 1 FROM teams WHERE team_id = $1`, [input.teamId]);
      if (known.rowCount === 0) return { ok: false as const, reason: "unknown_team" as const };
      teamId = input.teamId;
    }
    await client.query(
      `UPDATE device_grants SET state = 'approved', team_id = $2 WHERE grant_id = $1`,
      [grant.grant_id, teamId],
    );
    return { ok: true as const };
  });
}

export type PollResult =
  | { status: "authorization_pending" | "access_denied" | "expired_token" | "machine_exists" }
  // The server's device limit is reached. The grant stays approved, so the same
  // machine succeeds on a later poll once a device is removed or the limit raised.
  | { status: "limit_reached"; value: bigint }
  // The same answer as expired_token on the wire; `unknown` lets the caller
  // count device codes that matched no grant at all.
  | { status: "expired_token"; unknown: true }
  | { status: "slow_down"; interval: number }
  | {
      status: "ready"; deviceId: string; nonce: string; nonceExpiresIn: number;
      machineName: string; teamId: string; teamName: string | null; accountId: string;
    };

export async function pollToken(
  pool: Pool,
  input: { deviceCode: string; clientId: string; accountId: string },
  deviceLimit: bigint | null = null,
): Promise<PollResult> {
  return inTransaction(pool, async (client) => {
    const { rows } = await client.query<{
      grant_id: string; state: string; machine_name: string; device_type: string; team_id: string | null;
      env_markers: string[]; expired: boolean; too_soon: boolean;
      device_recipient: string | null; device_sign_key: string | null; device_id: string | null;
    }>(
      `SELECT grant_id, state, machine_name, device_type, team_id, env_markers,
              expires_at <= clock_timestamp() AS expired,
              coalesce(last_poll_at > clock_timestamp() - make_interval(secs => $3), false) AS too_soon,
              device_recipient, device_sign_key, device_id
         FROM device_grants
        WHERE device_code_hash = $1 AND client_id = $2 FOR UPDATE`,
      [deviceCodeHashOf(input.deviceCode), input.clientId, POLL_INTERVAL_SECONDS],
    );
    const grant = rows[0];
    if (!grant) return { status: "expired_token" as const, unknown: true as const };
    if (grant.expired || grant.state === "consumed") {
      return { status: "expired_token" as const };
    }
    if (grant.state === "denied") return { status: "access_denied" as const };
    if (grant.state === "pending") {
      await client.query(`UPDATE device_grants SET last_poll_at = clock_timestamp() WHERE grant_id = $1`, [grant.grant_id]);
      return grant.too_soon
        ? { status: "slow_down" as const, interval: POLL_INTERVAL_SECONDS * 2 }
        : { status: "authorization_pending" as const };
    }
    // approved: mint (or, for a grant-add, just bind the grant) exactly once.
    if (grant.team_id === null) return { status: "expired_token" as const };
    let deviceId: string;
    if (grant.device_id !== null) {
      // Grant-add: the device named itself at issuance with its own
      // signature, so there is nothing to mint, but the team it asked for
      // must actually be added to its live grants (null means "its own team
      // only", not "every team" -- the Bearer scope's own reading of it).
      // array_agg(DISTINCT ...) both seeds the list with the device's
      // existing home team on the very first grant-add and is idempotent
      // against asking for a team it already holds.
      await client.query(
        `UPDATE devices SET team_grants = (
           SELECT array_agg(DISTINCT t ORDER BY t) FROM unnest(coalesce(team_grants, ARRAY[team_id]) || ARRAY[$2::uuid]) AS t
         ) WHERE device_id = $1`,
        [grant.device_id, grant.team_id],
      );
      await client.query(`UPDATE device_grants SET state = 'consumed' WHERE grant_id = $1`, [grant.grant_id]);
      deviceId = grant.device_id;
    } else {
      const minted = await mintDevice(client, {
        grantId: grant.grant_id, teamId: grant.team_id, machineName: grant.machine_name,
        deviceType: grant.device_type, envMarkers: grant.env_markers,
        deviceRecipient: grant.device_recipient ?? "", deviceSignKey: grant.device_sign_key ?? "",
      }, deviceLimit);
      if (minted === "limit") {
        return { status: "limit_reached" as const, value: deviceLimit ?? 0n };
      }
      if (!minted) return { status: "machine_exists" as const };
      deviceId = minted.deviceId;
    }
    const named = await client.query<{ team_name: string }>(
      `SELECT team_name FROM teams WHERE team_id = $1`, [grant.team_id],
    );
    const nonce = await issueNonce(client, deviceId);
    return {
      status: "ready" as const,
      deviceId,
      nonce: nonce.nonce,
      nonceExpiresIn: nonce.expiresIn,
      machineName: grant.machine_name,
      teamId: grant.team_id,
      teamName: named.rows[0]?.team_name ?? null,
      accountId: input.accountId,
    };
  });
}

// Inserts the device and consumes the grant, inside the poll transaction
// under the grant's row lock. The device goes live in the same transaction
// that binds its keys (the approval already fixed them on the grant): there
// is no provisional window and no activate step to lose a key in. A machine
// name already held by a live device in the team is refused terminally: the
// machine starts a fresh login under another name instead of retrying this grant.
async function mintDevice(
  client: PoolClient,
  grant: {
    grantId: string; teamId: string; machineName: string; deviceType: string; envMarkers: string[];
    deviceRecipient: string; deviceSignKey: string;
  },
  deviceLimit: bigint | null,
): Promise<{ deviceId: string } | "limit" | null> {
  // The device limit counts the devices that hold a slot now: not revoked.
  // Without a limit nothing is added. Every limited mint takes the same lock
  // first and decides under it, so no other mint can land between the checks
  // and the insert; the only change that can still happen in that window (a
  // revoke) lowers the count. A name a live device already holds is not a new
  // device: it skips the count and falls through to the insert below, which
  // answers machine_exists (terminal, grant consumed) exactly as it does
  // without a limit.
  // A device that sat idle past the expiry holds a live row it can no longer use. Approving the same
  // machine name again replaces it: the old row is revoked here, so the name is free, the slot is
  // free and the team keeps one live device per name. A device that is still in use keeps its name
  // (machine_exists below).
  await client.query(
    `UPDATE devices SET revoked_at = clock_timestamp()
      WHERE team_id = $1 AND name = $2 AND revoked_at IS NULL
        AND coalesce(last_token_at, activated_at) < clock_timestamp() - make_interval(days => $3)`,
    [grant.teamId, grant.machineName, IDLE_EXPIRY_DAYS],
  );
  if (deviceLimit !== null) {
    await client.query("SELECT pg_advisory_xact_lock($1)", [DEVICES_LIMIT_LOCK]);
    const held = await client.query(
      `SELECT 1 FROM devices WHERE team_id = $1 AND name = $2 AND revoked_at IS NULL`,
      [grant.teamId, grant.machineName],
    );
    if (held.rowCount === 0) {
      const counted = await client.query<{ n: string }>(
        `SELECT count(*)::text AS n FROM devices WHERE revoked_at IS NULL`,
      );
      if (BigInt(counted.rows[0]?.n ?? "0") >= deviceLimit) return "limit";
    }
  }
  const deviceId = uuidv7();
  await client.query("SAVEPOINT mint");
  try {
    await client.query(
      `INSERT INTO devices (device_id, team_id, name, device_type, device_pubkey,
                            device_sign_key, activated_at, env_markers)
       VALUES ($1, $2, $3, $4, $5, $6, clock_timestamp(), $7)`,
      [deviceId, grant.teamId, grant.machineName, grant.deviceType,
        grant.deviceRecipient, grant.deviceSignKey, grant.envMarkers],
    );
  } catch (error) {
    if (typeof error === "object" && error !== null && "code" in error && error.code === "23505") {
      await client.query("ROLLBACK TO SAVEPOINT mint");
      await client.query(`UPDATE device_grants SET state = 'consumed' WHERE grant_id = $1`, [grant.grantId]);
      return null;
    }
    throw error;
  }
  await client.query(
    `UPDATE device_grants SET state = 'consumed', device_id = $2 WHERE grant_id = $1`,
    [grant.grantId, deviceId],
  );
  return { deviceId };
}
