import type { Pool } from "pg";
import { inTransaction } from "../db.js";

// Removing a device revokes it, so its capability secret stops at once and then
// answers exactly like an unknown one. It does not rotate the team's key and
// places no fence: the team's other devices keep writing under the same key and
// epoch. Rotation is a separate, opt-in operation.

export type RemovalResult = { ok: true; teamId: string } | { ok: false };

export async function removeDevice(pool: Pool, deviceId: string): Promise<RemovalResult> {
  return inTransaction(pool, async (client) => {
    // Lock the row first: two removals of one device, or a removal racing an
    // activation or a key registration, see each other's committed state.
    const { rows } = await client.query<{ team_id: string }>(
      `SELECT team_id FROM devices WHERE device_id = $1 AND revoked_at IS NULL FOR UPDATE`,
      [deviceId],
    );
    const device = rows[0];
    if (!device) return { ok: false as const };
    await client.query(
      `UPDATE devices SET revoked_at = clock_timestamp() WHERE device_id = $1`,
      [deviceId],
    );
    return { ok: true as const, teamId: device.team_id };
  });
}
