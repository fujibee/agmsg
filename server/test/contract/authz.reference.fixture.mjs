// Reference-server state adapter for the token contract (authz.contract.mjs).
// All protocol assertions stay in the shared file; this only drives state the
// contract itself cannot reach over HTTP (the owner's decision, revocation,
// idle expiry, and a token's own lifetime).
import { generateX25519Identity, identityToRecipient } from "age-encryption";
import { Pool } from "pg";
import { userCodeDigestOf } from "../../src/accounts/codes.ts";
import { decideGrant } from "../../src/accounts/device-flow.ts";
import { normalizeAudience } from "../../src/accounts/token.ts";

export async function createFixture({ baseUrl }) {
  const origin = new URL(baseUrl);
  if (origin.protocol !== "http:" || origin.hostname !== "127.0.0.1") {
    throw new Error("the reference adapter requires an isolated loopback server");
  }
  const schema = process.env.CONTRACT_TEST_SCHEMA;
  const databaseUrl = process.env.CONTRACT_TEST_DATABASE_URL;
  if (!databaseUrl || !/^agmsg_contract_[a-f0-9]{16}$/.test(schema ?? "")) {
    throw new Error("the reference adapter requires its integration test database and schema");
  }
  const pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
  try {
    const primaryTeam = "018f3f7e-0000-7000-8000-0000000000a1";
    const foreignTeam = "018f3f7e-0000-7000-8000-0000000000b2";
    for (const [teamId, name] of [[primaryTeam, "contract-primary"], [foreignTeam, "contract-foreign"]]) {
      await pool.query("INSERT INTO teams (team_id, team_name) VALUES ($1, $2)", [teamId, name]);
      await pool.query(
        `INSERT INTO team_policy_history (team_id, policy_revision, effective_from_seq,
           accepted_envelope_versions, write_allowed_ciphers)
         VALUES ($1, 0, 1, ARRAY[1], ARRAY['none', 'age-v1']::TEXT[])`, [teamId],
      );
    }
    return {
      audience: normalizeAudience(baseUrl),
      perDeviceGrants: true,
      teams: { primary: { teamId: primaryTeam }, foreign: { teamId: foreignTeam } },
      async newRecipient() { return identityToRecipient(await generateX25519Identity()); },
      async approveGrant({ userCode, decision, teamIds }) {
        const digest = userCodeDigestOf(userCode);
        if (!digest) throw new Error("reference fixture: not a decodable user code");
        const result = await decideGrant(pool, {
          userCodeDigest: digest, decision, teamId: teamIds?.[0] ?? null,
        });
        if (!result.ok) throw new Error(`reference fixture could not decide the test grant: ${result.reason}`);
      },
      async revokeDevice({ deviceId }) {
        await pool.query("UPDATE devices SET revoked_at = clock_timestamp() WHERE device_id = $1", [deviceId]);
      },
      async expireDevice({ deviceId }) {
        await pool.query(
          `UPDATE devices SET last_token_at = clock_timestamp() - interval '91 days',
                              activated_at = clock_timestamp() - interval '91 days'
            WHERE device_id = $1`,
          [deviceId],
        );
      },
      async expireAccessToken(token) {
        const hash = (await import("node:crypto")).createHash("sha256").update(token).digest();
        await pool.query(
          "UPDATE access_tokens SET expires_at = clock_timestamp() - interval '1 second' WHERE token_hash = $1",
          [hash],
        );
      },
      async dispose() { await pool.end(); },
    };
  } catch (error) {
    await pool.end();
    // The parent integration test owns and drops this whole disposable schema.
    throw new Error(`reference fixture setup failed: ${error instanceof Error ? error.message : String(error)}`);
  }
}
