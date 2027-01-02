// The byte strings every signature in the accounts credential contract covers.
// Fixed text, never JSON, so both implementations and the shell client compute the
// same bytes. authz-vectors.json pins one worked example of each.
import { createHash, createPrivateKey, createPublicKey, sign, verify } from "node:crypto";

export const TOKEN_PREFIX = "agmsg-token-v1";
export const EPOCH_PREFIX = "agmsg-epoch-v1";
export const GRANT_PREFIX = "agmsg-grant-add-v1";

export const tokenBytes = ({ audience, deviceId, nonce }) =>
  Buffer.from(`${TOKEN_PREFIX}\n${audience}\n${deviceId}\n${nonce}`, "utf8");

// snapshotBytes: the exact bytes of the snapshot field as sent in the request.
export const epochBytes = ({ teamId, epoch, keyId, snapshotBytes }) =>
  Buffer.from(`${EPOCH_PREFIX}\n${teamId}\n${epoch}\n${keyId}\n${createHash("sha256").update(snapshotBytes).digest("hex")}`, "utf8");

// teamIds are sorted and joined with commas, so the order the client lists them in does not matter.
export const grantBytes = ({ audience, deviceId, nonce, teamIds }) =>
  Buffer.from(`${GRANT_PREFIX}\n${audience}\n${deviceId}\n${nonce}\n${[...teamIds].sort().join(",")}`, "utf8");

// Lowercase origin, no default port, no path, no trailing slash.
export function normaliseAudience(url) {
  const u = new URL(url);
  const port = u.port && !((u.protocol === "https:" && u.port === "443") || (u.protocol === "http:" && u.port === "80")) ? `:${u.port}` : "";
  return `${u.protocol}//${u.hostname}${port}`.toLowerCase();
}

export const b64url = buffer => Buffer.from(buffer).toString("base64url");
export const signBytes = (privateKey, bytes) => b64url(sign(null, bytes, privateKey));
export const verifyBytes = (publicKeyB64url, bytes, sigB64url) => {
  const key = createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x: publicKeyB64url }, format: "jwk" });
  return verify(null, bytes, key, Buffer.from(sigB64url, "base64url"));
};
// Ed25519 private key from a 32-byte seed (for the pinned vectors).
export const privateKeyFromSeed = seed => createPrivateKey({
  key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(seed)]), format: "der", type: "pkcs8",
});
export const publicKeyB64url = privateKey => createPublicKey(privateKey).export({ format: "jwk" }).x;
