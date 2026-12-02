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
it("the canonical snapshot form and the epoch signature over it are pinned", () => {
  const c = v.epoch_canonical;
  const canon = canonicalJson(JSON.parse(c.snapshot_input));
  expect(canon).toBe(c.snapshot_canonical);
  expect(createHash("sha256").update(canon, "utf8").digest("hex")).toBe(c.snapshot_sha256);
  const bytes = epochBytes({ teamId: c.teamId, epoch: c.epoch, keyId: c.keyId, snapshotBytes: Buffer.from(canon, "utf8") });
  expect(bytes.toString()).toBe(c.bytes);
  expect(signBytes(key, bytes)).toBe(c.sig);
});
