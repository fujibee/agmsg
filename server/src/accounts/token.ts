import { createHash, createPublicKey, randomBytes, verify as verifySignature } from "node:crypto";
import type { Pool, PoolClient } from "pg";
import { inTransaction } from "../db.js";

// Either a pool or a client within a transaction: nonce issuance sometimes
// needs to share the mint transaction (so an approved grant and its first
// nonce commit together), and sometimes stands alone (a later /device/token
// poll, or a 401 token_expired retry).
type Queryable = Pick<Pool | PoolClient, "query">;

// The token contract (#604 Part 2): a device's Ed25519 signing key is the
// long-lived credential. A 15-minute opaque access token is minted only
// against a fresh signature over a server nonce, so a copied token alone
// cannot mint another one, and many tokens can be live for one device at
// once (issuing one never revokes another).

const NONCE_BYTES = 32;
const NONCE_TTL_SECONDS = 60;
const TOKEN_BYTES = 32;
const TOKEN_TTL_SECONDS = 900;
// Idle expiry: 90 days unused, plus manual revoke. No
// absolute expiry -- "by the time an absolute expiry fires it is already too
// late."
export const IDLE_EXPIRY_DAYS = 90;

function sha256(value: Buffer | string): Buffer {
  return createHash("sha256").update(value).digest();
}

// devices.device_id is a UUID column; a non-UUID-shaped id handed to a query
// against it raises Postgres error 22P02 (invalid_text_representation), an
// uncaught exception that would otherwise surface as a 500. Checked up front
// so a malformed id reads exactly like an unknown one, never a crash.
const UUID_SHAPE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu;
function isUuidShaped(value: string): boolean {
  return UUID_SHAPE.test(value);
}

export function normalizeAudience(origin: string): string {
  const url = new URL(origin);
  const defaultPort = url.protocol === "https:" ? "443" : "80";
  const port = url.port === "" || url.port === defaultPort ? "" : `:${url.port}`;
  return `${url.protocol}//${url.hostname.toLowerCase()}${port}`;
}

// The fixed byte string a device signs. Over fixed bytes, not JSON, so the
// server and client never disagree about field order or escaping.
function tokenSigningBytes(audience: string, deviceId: string, nonce: string): Buffer {
  return Buffer.from(`agmsg-token-v1\n${audience}\n${deviceId}\n${nonce}`, "utf8");
}

function grantAddSigningBytes(audience: string, deviceId: string, nonce: string, teamIds: string[]): Buffer {
  return Buffer.from(
    `agmsg-grant-add-v1\n${audience}\n${deviceId}\n${nonce}\n${[...teamIds].sort().join(",")}`, "utf8",
  );
}

// Bounded lifetime for rows nothing else ever revisits: an unconsumed nonce
// or an unused expired token would otherwise accumulate forever (there is no
// worker and no other write path that touches old ones). Both deletes run
// opportunistically on the same request that would otherwise add one more
// row, so each table never grows past "recently live plus one sweep's worth
// of expired stragglers" -- today a sequential scan of whatever that backlog
// is, since neither table indexes expires_at yet (follow-up).
//
// A nonce has no informative state once expired -- authenticateBearer never
// distinguishes "this nonce expired" from "never existed" -- so sweeping it
// the instant it expires loses nothing. A token is different: authenticate-
// Bearer's token_expired answer (with its retry-granting fresh nonce) depends
// on the row still existing a little past its own expires_at, and this sweep
// is triggered by ANY device's token issuance, not the same device's -- an
// unrelated device minting a token must not be able to erase another
// device's still-meaningful "yes, refresh" answer out from under it. A grace
// window keeps the row (and that answer) alive for a while after expiry,
// comfortably past any realistic retry delay, before the row is reclaimed.
const TOKEN_RETENTION_AFTER_EXPIRY_HOURS = 24;
async function sweepExpiredNonces(db: Queryable): Promise<void> {
  await db.query(`DELETE FROM device_nonces WHERE expires_at <= clock_timestamp()`);
}
async function sweepExpiredTokens(db: Queryable): Promise<void> {
  await db.query(
    `DELETE FROM access_tokens
      WHERE expires_at <= clock_timestamp() - make_interval(hours => $1)`,
    [TOKEN_RETENTION_AFTER_EXPIRY_HOURS],
  );
}

export async function issueNonce(db: Queryable, deviceId: string): Promise<{ nonce: string; expiresIn: number }> {
  await sweepExpiredNonces(db);
  const nonce = randomBytes(NONCE_BYTES).toString("base64url");
  await db.query(
    `INSERT INTO device_nonces (nonce_hash, device_id, expires_at)
     VALUES ($1, $2, clock_timestamp() + make_interval(secs => $3))`,
    [sha256(nonce), deviceId, NONCE_TTL_SECONDS],
  );
  return { nonce, expiresIn: NONCE_TTL_SECONDS };
}

// Consumes the nonce (delete-and-check: a nonce used twice, including two
// concurrent requests racing on the same one, finds it gone the second time)
// and reports whether it was live for this device.
async function consumeNonce(client: PoolClient, deviceId: string, nonce: string): Promise<boolean> {
  const { rowCount } = await client.query(
    `DELETE FROM device_nonces
      WHERE nonce_hash = $1 AND device_id = $2 AND expires_at > clock_timestamp()`,
    [sha256(nonce), deviceId],
  );
  return rowCount === 1;
}

export function verifyEd25519(publicKeyBase64url: string, message: Buffer, signatureBase64url: string): boolean {
  let signature: Buffer;
  try {
    signature = Buffer.from(signatureBase64url, "base64url");
    const raw = Buffer.from(publicKeyBase64url, "base64url");
    if (raw.length !== 32) return false;
    const spki = Buffer.concat([
      Buffer.from([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00]),
      raw,
    ]);
    const key = createPublicKey({ key: spki, format: "der", type: "spki" });
    return verifySignature(null, message, key, signature);
  } catch {
    return false;
  }
}

export type IssueResult =
  | { ok: true; token: string; expiresIn: number; expiresAt: string }
  | { ok: false; reason: "device_revoked" | "device_expired" }
  // The client named a different origin than this server answers to: this is
  // about the request, not about any device, so it is named rather than
  // folded into "unauthenticated".
  | { ok: false; reason: "audience_mismatch"; expectedAudience: string }
  // Everything else before the signature verifies collapses into this one
  // reason: unknown device, wrong key, tampered/spent/expired nonce, or a
  // signature that does not match the audience it claims (the contract's own
  // wording: "wrong audience in the signed bytes" is folded in here, since the
  // server only ever reconstructs the signed bytes from the claimed audience).
  | { ok: false; reason: "unauthenticated" };

export async function issueToken(
  pool: Pool,
  input: { deviceId: string; nonce: string; sig: string; audience: string; expectedAudience: string },
): Promise<IssueResult> {
  const expected = normalizeAudience(input.expectedAudience);
  if (!isUuidShaped(input.deviceId)) return { ok: false as const, reason: "unauthenticated" as const };
  return inTransaction(pool, async (client) => {
    const { rows } = await client.query<{
      sign_key: string | null; revoked: boolean; idle_expired: boolean;
    }>(
      `SELECT device_sign_key AS sign_key, revoked_at IS NOT NULL AS revoked,
              coalesce(last_token_at, activated_at) < clock_timestamp() - make_interval(days => $2) AS idle_expired
         FROM devices WHERE device_id = $1 FOR UPDATE`,
      [input.deviceId, IDLE_EXPIRY_DAYS],
    );
    const device = rows[0];
    // Unknown device, or one with no signing key yet: the same unauthenticated
    // answer as a wrong signature, checked below -- an unknown device id must
    // not be distinguishable from a known one with a bad signature. The
    // signed bytes are built from the audience the caller claims, whatever it
    // is: only a verified signature over a WRONG claimed audience may learn
    // that it was wrong (checked next), never an unsigned guess.
    const message = tokenSigningBytes(input.audience, input.deviceId, input.nonce);
    if (!device || !device.sign_key || !verifyEd25519(device.sign_key, message, input.sig)) {
      return { ok: false as const, reason: "unauthenticated" as const };
    }
    // The signature is checked before the nonce is consumed: a bad signature
    // leaves the nonce live for a genuine retry with the right one.
    if (!(await consumeNonce(client, input.deviceId, input.nonce))) {
      return { ok: false as const, reason: "unauthenticated" as const };
    }
    // Only now, with a verified signature by this device's own key, can the
    // answer say more than "unauthenticated" (the contract's own rule). The
    // comparison is exact, not re-normalised: normalising the audience is the
    // CLIENT's job, and a client that sends an
    // upper-case scheme, a trailing slash or a path must be told so, not have
    // it silently accepted.
    if (input.audience !== expected) {
      return { ok: false as const, reason: "audience_mismatch" as const, expectedAudience: expected };
    }
    if (device.revoked) return { ok: false as const, reason: "device_revoked" as const };
    if (device.idle_expired) return { ok: false as const, reason: "device_expired" as const };
    await sweepExpiredTokens(client);
    const token = randomBytes(TOKEN_BYTES).toString("base64url");
    const { rows: issued } = await client.query<{ expires_at: Date }>(
      `INSERT INTO access_tokens (token_hash, device_id, expires_at)
       VALUES ($1, $2, clock_timestamp() + make_interval(secs => $3))
       RETURNING expires_at`,
      [sha256(token), input.deviceId, TOKEN_TTL_SECONDS],
    );
    await client.query(`UPDATE devices SET last_token_at = clock_timestamp() WHERE device_id = $1`, [input.deviceId]);
    const expiresAt = issued[0];
    if (!expiresAt) throw new Error("access token insert returned no row");
    return {
      ok: true as const, token, expiresIn: TOKEN_TTL_SECONDS,
      expiresAt: expiresAt.expires_at.toISOString(),
    };
  });
}

// Grant-add (an approved device asking for more teams; today a no-op since
// every grant is already the whole org): proves itself with its own signature
// instead of sending keys again. Unknown device, wrong key, bad nonce and a
// device with no key yet all collapse into the same false, matching how
// /v1/token treats everything before a signature verifies.
export async function verifyGrantAddSignature(
  pool: Pool,
  input: {
    deviceId: string; nonce: string; sig: string; audience: string; teamIds: string[];
    expectedAudience: string;
  },
): Promise<boolean> {
  if (!isUuidShaped(input.deviceId)) return false;
  return inTransaction(pool, async (client) => {
    const { rows } = await client.query<{ sign_key: string | null }>(
      `SELECT device_sign_key AS sign_key FROM devices WHERE device_id = $1 FOR UPDATE`,
      [input.deviceId],
    );
    const signKey = rows[0]?.sign_key;
    if (!signKey) return false;
    const message = grantAddSigningBytes(input.audience, input.deviceId, input.nonce, input.teamIds);
    if (!verifyEd25519(signKey, message, input.sig)) return false;
    if (!(await consumeNonce(client, input.deviceId, input.nonce))) return false;
    // Only now, with a verified signature, may the claimed audience be
    // checked against this server's own -- same ordering as /v1/token.
    return input.audience === normalizeAudience(input.expectedAudience);
  });
}

export type AuthResult =
  | { ok: true; deviceId: string; teamGrants: string[] | "all" }
  | { ok: false; reason: "unauthenticated" }
  // deviceId is included so a caller can hand back a fresh nonce for THIS
  // device with the 401 (one round trip, not two).
  | { ok: false; reason: "token_expired"; deviceId: string };

// Checked live on every data/key request, no cache (Part 2 design, "live
// authorization on every request, no positive cache"). Unknown and expired
// tokens, and a revoked or idle-expired device, all answer the same way as an
// unknown token on data routes -- a single caller cannot tell "stale" from
// "never existed" or "later revoked", by design (the Part 2 draft's §5).
// `teamGrants` is "all" (the device has never grant-added past its own home
// team -- the Bearer scope reads this as that one team, not every team the
// org claims) or the device's own explicit list once at least one grant-add
// has widened it. Whether the Agmsg-Team-ID header is in it is the
// data-route middleware's own check, not this function's.
export async function authenticateBearer(pool: Pool, token: string): Promise<AuthResult> {
  const { rows } = await pool.query<{
    device_id: string; team_grants: string[] | null; live: boolean; token_live: boolean;
  }>(
    `SELECT d.device_id, d.team_grants,
            d.revoked_at IS NULL
              AND coalesce(d.last_token_at, d.activated_at) > clock_timestamp() - interval '90 days' AS live,
            t.expires_at > clock_timestamp() AS token_live
       FROM access_tokens t JOIN devices d ON d.device_id = t.device_id
      WHERE t.token_hash = $1`,
    [sha256(token)],
  );
  const row = rows[0];
  if (!row) return { ok: false as const, reason: "unauthenticated" as const };
  // Device liveness is checked before the token's own expiry: a revoked or
  // idle-expired device must answer the one flat unauthenticated regardless
  // of how old its token is, never the more informative token_expired (which
  // implies "otherwise fine, just refresh it").
  if (!row.live) return { ok: false as const, reason: "unauthenticated" as const };
  if (!row.token_live) return { ok: false as const, reason: "token_expired" as const, deviceId: row.device_id };
  return { ok: true as const, deviceId: row.device_id, teamGrants: row.team_grants ?? "all" };
}
