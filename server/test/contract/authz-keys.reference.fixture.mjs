// Reference-server state adapter for the shared Bearer key contract (authz-keys.contract.mjs).
// All protocol assertions stay in the shared file; this only owns database setup, the approved
// devices (each with its own Ed25519 signing key and age recipient bound at approval), real age
// key handling, and the controlled epoch fence.
import { generateKeyPairSync } from "node:crypto";
import { Decrypter, Encrypter, generateX25519Identity, identityToRecipient } from "age-encryption";
import { Pool } from "pg";
import { v7 as uuidv7 } from "uuid";
import { publicKeyB64url } from "./authz.bytes.mjs";
import { normalizeAudience } from "../../src/accounts/token.ts";
import { snapshotDigest } from "../../src/canonical.ts";
import { inTransaction } from "../../src/db.ts";
import { fenceEpoch } from "../../src/fence.ts";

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
    const teams = ["018f3f7e-0000-7000-8000-0000000000a1", "018f3f7e-0000-7000-8000-0000000000b2"];
    for (const [index, teamId] of teams.entries()) {
      await pool.query("INSERT INTO teams (team_id, team_name) VALUES ($1, $2)", [teamId, `keys-${index}`]);
      await pool.query(
        `INSERT INTO team_policy_history (team_id, policy_revision, effective_from_seq,
           accepted_envelope_versions, write_allowed_ciphers)
         VALUES ($1, 0, 1, ARRAY[1], ARRAY['none', 'age-v1']::TEXT[])`, [teamId],
      );
    }
    const { rows: [meta] } = await pool.query("SELECT server_instance_id FROM server_metadata");
    // An approved device, as the approval flow leaves it: both keys bound, live, no secret.
    async function device(teamId, label) {
      const { privateKey } = generateKeyPairSync("ed25519");
      const deviceIdentity = await generateX25519Identity();
      const devicePubkey = await identityToRecipient(deviceIdentity);
      const deviceId = uuidv7();
      await pool.query(
        `INSERT INTO devices (device_id, team_id, name, device_type, device_pubkey, device_sign_key, activated_at)
         VALUES ($1, $2, $3, 'test', $4, $5, clock_timestamp())`,
        [deviceId, teamId, label, devicePubkey, publicKeyB64url(privateKey)],
      );
      return { deviceId, teamId, signPrivateKey: privateKey, devicePubkey, deviceIdentity, label };
    }
    const primary = await device(teams[0], "keys-primary");
    const second = await device(teams[0], "keys-second");
    const doomed = await device(teams[0], "keys-doomed");
    const foreign = await device(teams[1], "keys-foreign");
    return {
      audience: normalizeAudience(baseUrl),
      primary, second, doomed, foreign,
      async newEpoch({ epoch, teamId, previous }) {
        const identity = await generateX25519Identity();
        const recipient = await identityToRecipient(identity);
        const key_id = `key-${epoch}-${Math.random().toString(36).slice(2, 10)}`;
        const entry = {
          epoch_revision: String(epoch - 1), effective_from_seq: String(epoch * 10 - 9),
          cipher: "age-v1", key_id, recipients: [recipient],
        };
        const snapshot = {
          profile: "age-v1", server_instance_id: meta.server_instance_id, team_id: teamId,
          epoch_revision: String(epoch - 1), writer_generation: String(epoch - 1),
          authorized_writers: [key_id],
          previous_snapshot_sha256: previous ? snapshotDigest(previous.snapshot) : null,
          history: [...(previous ? previous.snapshot.history : []), entry],
        };
        return { key_id, identity, recipient, snapshot };
      },
      async openSealed(base64, deviceIdentity) {
        const decrypter = new Decrypter();
        decrypter.addIdentity(deviceIdentity);
        return decrypter.decrypt(Buffer.from(base64, "base64"), "text");
      },
      async sealMessage(plaintext, recipient) {
        const encrypter = new Encrypter();
        encrypter.addRecipient(recipient);
        return Buffer.from(await encrypter.encrypt(plaintext)).toString("base64");
      },
      async revokeDevice({ deviceId }) {
        await pool.query("UPDATE devices SET revoked_at = clock_timestamp() WHERE device_id = $1", [deviceId]);
      },
      async fenceEpoch({ teamId, keyId }) {
        // A controlled pause: owner removal and its optional automatic rotation are tested
        // separately, not raced by this HTTP contract.
        try {
          if (teamId !== teams[0]) throw new Error();
          await inTransaction(pool, client => fenceEpoch(client, teamId, keyId));
        } catch { throw new Error("reference fixture could not establish the test epoch fence"); }
      },
      async dispose() { await pool.end(); },
    };
  } catch {
    await pool.end();
    throw new Error("reference keys fixture setup failed");
  }
}
