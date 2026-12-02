import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { canonicalJson } from "../../../scripts/internal/remote-sync.mjs";
import { expect, it } from "vitest";
import { epochBytes, grantBytes, normaliseAudience, privateKeyFromSeed, publicKeyB64url, signBytes, tokenBytes, verifyBytes } from "./authz.bytes.mjs";

const v = JSON.parse(readFileSync(new URL("./authz-vectors.json", import.meta.url), "utf8"));
const key = privateKeyFromSeed(Buffer.from(v.seed_hex, "hex"));

it("the pinned vectors match the byte builders and verify under the pinned key", () => {
  expect(publicKeyB64url(key)).toBe(v.sign_key);
  const cases = [
    [tokenBytes(v.token), v.token],
    [epochBytes({ ...v.epoch, snapshotBytes: Buffer.from(v.epoch.snapshot) }), v.epoch],
    [grantBytes(v.grant_add), v.grant_add],
  ];
  for (const [bytes, vector] of cases) {
    expect(bytes.toString()).toBe(vector.bytes);
    expect(signBytes(key, bytes)).toBe(vector.sig);
    expect(verifyBytes(v.sign_key, bytes, vector.sig)).toBe(true);
    expect(verifyBytes(v.sign_key, Buffer.from(`${vector.bytes}x`), vector.sig)).toBe(false);
  }
});
it("audience normalisation follows the pinned cases", () => {
  for (const c of v.audience_cases) expect(normaliseAudience(c.input)).toBe(c.normalised);
});
it("the epoch signature covers the snapshot bytes exactly as sent", () => {
  const c = v.epoch_as_sent;
  const sent = Buffer.from(c.snapshot_text, "utf8");
  expect(sent.toString("base64")).toBe(c.snapshot_b64);
  expect(createHash("sha256").update(sent).digest("hex")).toBe(c.snapshot_sha256);
  const bytes = epochBytes({ teamId: c.teamId, epoch: c.epoch, keyId: c.keyId, snapshotBytes: sent });
  expect(bytes.toString()).toBe(c.bytes);
  expect(signBytes(key, bytes)).toBe(c.sig);
  expect(verifyBytes(v.sign_key, bytes, c.sig)).toBe(true);
  // The same content re-serialised (here: the repository's canonical JSON) is other bytes, so the
  // signature over the sent bytes does not verify for it, and it needs its own signature.
  const canon = Buffer.from(canonicalJson(JSON.parse(c.snapshot_text)), "utf8");
  expect(canon.toString("utf8")).toBe(c.canonical_text);
  expect(canon.equals(sent)).toBe(false);
  const canonBytes = epochBytes({ teamId: c.teamId, epoch: c.epoch, keyId: c.keyId, snapshotBytes: canon });
  expect(verifyBytes(v.sign_key, canonBytes, c.sig)).toBe(false);
  expect(signBytes(key, canonBytes)).toBe(c.canonical_sig);
});
it("the plain epoch vector carries its snapshot as base64", () => {
  expect(Buffer.from(v.epoch.snapshot_b64, "base64").toString()).toBe(v.epoch.snapshot);
});
