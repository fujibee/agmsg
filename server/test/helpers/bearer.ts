import { createHash, generateKeyPairSync, randomBytes, sign, type KeyObject } from "node:crypto";
import type { FastifyInstance, InjectOptions } from "fastify";
import type { Pool } from "pg";
import { v7 as uuidv7 } from "uuid";

// A device as the approval flow leaves it (both keys bound, live) with one access token, for the
// integration tests that exercise the data and key routes rather than the token exchange. `secret` is
// the access token, so tests written around "a device's secret" keep their shape.
export async function insertBearerDevice(
  pool: Pool,
  input: { teamId: string; name: string; deviceType: string; active: boolean; devicePubkey?: string | null },
): Promise<{ deviceId: string; secret: string; signPrivateKey: KeyObject }> {
  const { privateKey } = generateKeyPairSync("ed25519");
  const signKey = (privateKey.export({ format: "jwk" }) as { x: string }).x;
  const deviceId = uuidv7();
  await pool.query(
    `INSERT INTO devices (device_id, team_id, name, device_type, device_pubkey, device_sign_key, activated_at)
     VALUES ($1, $2, $3, $4, $5, $6, CASE WHEN $7 THEN clock_timestamp() END)`,
    [deviceId, input.teamId, input.name, input.deviceType, input.devicePubkey ?? null, signKey, input.active],
  );
  const secret = randomBytes(32).toString("base64url");
  await pool.query(
    `INSERT INTO access_tokens (token_hash, device_id, expires_at)
     VALUES ($1, $2, clock_timestamp() + interval '15 minutes')`,
    [createHash("sha256").update(secret).digest(), deviceId],
  );
  signingKeys.set(secret, privateKey);
  deviceTeams.set(secret, input.teamId);
  return { deviceId, secret, signPrivateKey: privateKey };
}

// The signing key behind each access token this helper minted, so a test can sign as that device.
const signingKeys = new Map<string, KeyObject>();
const deviceTeams = new Map<string, string>();

// An epoch registration body as the client sends it: the snapshot as base64 text and the device's
// signature over the bytes as sent. `text` overrides the bytes sent; `signedText` the bytes signed.
export function signedEpochBody(
  secret: string,
  epoch: { epoch: number; key_id: string; identity: string; recipient: string; snapshot: unknown },
  options: { text?: string; signedText?: string } = {},
): Record<string, unknown> {
  const key = signingKeys.get(secret);
  const teamId = deviceTeams.get(secret);
  if (!key || !teamId) throw new Error("no signing key for this token");
  const text = options.text ?? JSON.stringify(epoch.snapshot);
  const signed = Buffer.from(options.signedText ?? text, "utf8");
  const bytes = Buffer.from(
    `agmsg-epoch-v1\n${teamId}\n${epoch.epoch}\n${epoch.key_id}\n${createHash("sha256").update(signed).digest("hex")}`, "utf8");
  const { snapshot: _snapshot, ...rest } = epoch;
  return { ...rest, snapshot_b64: Buffer.from(text, "utf8").toString("base64"), sig: sign(null, bytes, key).toString("base64url") };
}

// `/t/<token>/v1/...` written the way the capability URL used to be, sent as `/v1/...` with the token
// as a Bearer header, so a test reads the same and exercises the real scope.
export function withBearer(app: FastifyInstance): FastifyInstance {
  return new Proxy(app, {
    get(target, property, receiver) {
      if (property !== "inject") return Reflect.get(target, property, receiver);
      return (options: InjectOptions | string) => {
        if (typeof options === "string") return target.inject(options);
        const match = typeof options.url === "string" ? /^\/t\/([^/]+)(\/.*)?$/u.exec(options.url) : null;
        if (!match) return target.inject(options);
        return target.inject({
          ...options, url: match[2] ?? "/",
          headers: { ...(options.headers as Record<string, string> | undefined), authorization: `Bearer ${match[1]}` },
        } as InjectOptions);
      };
    },
  });
}
