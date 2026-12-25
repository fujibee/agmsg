// The shared account-key vectors (C7): every value in tests/fixtures/account-key-vectors.json is
// rebuilt here from its fixed inputs and opened with the product's own age code, so the file the
// browser and the server copy byte for byte is one the CLI side has already proven.

import assert from "node:assert/strict";
import { createHash, createPublicKey, createPrivateKey, verify } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { jsDecrypt, jsRecipientOf } from "../scripts/internal/age-lib.mjs";
import { canonicalJson, ageSnapshotDigest, escrowOpenBundle } from "../scripts/internal/remote-sync.mjs";
import { ARGON2, argonKey, buildVectors, fingerprintOf, groupedCode, hasArgon2, hkdf, wrapAad } from "./helpers/account-key-vectors-build.mjs";
import { createDecipheriv } from "node:crypto";
import { ageRecipient } from "./helpers/age-vector-lib.mjs";

const FILE = new URL("./fixtures/account-key-vectors.json", import.meta.url);
const vectors = JSON.parse(readFileSync(FILE, "utf8"));
const RECIPIENT = /^age1[0-9a-z]{58}$/u;

test("the vectors file is exactly what the builder makes from the fixed inputs (K is taken from the file on a Node without Argon2)", () => {
  assert.equal(readFileSync(FILE, "utf8"), `${JSON.stringify(buildVectors({ committedK: vectors.V8.digits.k_hex }), null, 2)}\n`);
  assert.equal(vectors.V7, null);
});

test("V1, V2 and the epoch key: the identity and the recipient agree with the product's age code", async () => {
  for (const pair of [vectors.V1, vectors.V2, vectors.epoch_key, vectors.epoch_key_2]) {
    assert.match(pair.recipient, RECIPIENT);
    assert.equal(await jsRecipientOf(pair.identity), pair.recipient);
  }
  assert.notEqual(vectors.V1.recipient, vectors.V2.recipient);
});

test("V3: the short code is the first 16 hex of sha256 of the account_pub string, in groups of four", () => {
  const expected = createHash("sha256").update(vectors.V1.recipient, "utf8").digest("hex").slice(0, 16);
  assert.equal(vectors.V3.account_pub, vectors.V1.recipient);
  assert.equal(vectors.V3.fingerprint, expected);
  assert.equal(vectors.V3.code, groupedCode(expected));
  assert.match(vectors.V3.code, /^[0-9a-f]{4}(-[0-9a-f]{4}){3}$/u);
  assert.equal(fingerprintOf(vectors.V1.recipient), expected);
});

test("V4: the account seal and the device seal each open to the same handoff document, and only for their own key", async () => {
  const plain = Buffer.from(vectors.V4.plaintext, "utf8");
  for (const [seal, owner, other] of [[vectors.V4.to_account, vectors.V1, vectors.V2], [vectors.V4.to_device, vectors.V2, vectors.V1]]) {
    const bytes = Buffer.from(seal.sealed_b64, "base64");
    assert.deepEqual(await jsDecrypt(owner.identity, bytes), plain);
    await assert.rejects(jsDecrypt(other.identity, bytes));
  }
  assert.notEqual(vectors.V4.to_account.sealed_b64, vectors.V4.to_device.sealed_b64);
  // The plaintext is the canonical handoff the product opens.
  const handoff = JSON.parse(vectors.V4.plaintext);
  assert.equal(canonicalJson(handoff), vectors.V4.plaintext);
  assert.equal(ageSnapshotDigest(handoff.snapshots.at(-1)), vectors.V4.snapshot_sha256);
  assert.deepEqual(vectors.V4.epochs, [1, 2]);
  assert.equal(handoff.snapshots.length, 2);
  assert.equal(handoff.identities.length, 2);
  assert.deepEqual(Object.keys(handoff).sort(), ["format_version", "identities", "snapshots", "type"]);
});

test("V4: the device copy goes through escrowOpenBundle, the receive side that already ships", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ak-vectors-"));
  const saved = process.env.AGMSG_AGE_IMPL;
  process.env.AGMSG_AGE_IMPL = "js";
  try {
    const response = join(dir, "bundle.json");
    const identity = join(dir, "device.key");
    const out = join(dir, "handoff.json");
    writeFileSync(response, JSON.stringify({ format: "agmsg_age_v1_handoff", epochs: [1, 2], snapshot_sha256: vectors.V4.snapshot_sha256, bundle: vectors.V4.to_device.sealed_b64 }));
    writeFileSync(identity, `${vectors.V2.identity}\n`);
    await escrowOpenBundle({ response, identity, out });
    assert.equal(readFileSync(out, "utf8"), `${vectors.V4.plaintext}\n`);
  } finally {
    if (saved === undefined) delete process.env.AGMSG_AGE_IMPL; else process.env.AGMSG_AGE_IMPL = saved;
    rmSync(dir, { recursive: true, force: true });
  }
});

test("V5: the v2 body is complete, holds no readable key, and its signature covers the account seal", () => {
  const { body } = vectors.V5;
  assert.equal(vectors.V5.body_canonical, canonicalJson(body));
  assert.deepEqual(Object.keys(body).sort(), ["account", "account_sig", "device_copies", "epoch", "key_id", "recipient", "sig", "snapshot_b64", "v"]);
  assert.equal(body.v, 2);
  assert.equal(body.account_sig, null);
  assert.equal("identity" in body, false);
  assert.equal(vectors.V5.body_canonical.includes("AGE-SECRET-KEY"), false);
  assert.equal(body.account.account_pub, vectors.V1.recipient);
  assert.equal(body.account.account_key_version, vectors.V1.account_key_version);
  // The cumulative epoch list travels in the clear beside each seal (C6).
  assert.deepEqual(body.account.epochs, [1, 2]);
  assert.deepEqual(body.device_copies[0].epochs, [1, 2]);
  assert.equal(body.epoch, 2);
  // The clear list equals the epochs of the snapshots inside the sealed document, 1..N contiguous.
  const inside = JSON.parse(vectors.V4.plaintext).snapshots.map((snap) => Number(snap.epoch_revision) + 1);
  assert.deepEqual(body.account.epochs, inside);
  assert.deepEqual(body.device_copies[0].epochs, inside);
  assert.deepEqual(inside, Array.from({ length: body.epoch }, (_, i) => i + 1));
  assert.equal(body.device_copies.length, 1);
  assert.equal(body.device_copies[0].device_id, vectors.V2.device_id);
  assert.equal(body.device_copies[0].recipient, vectors.V2.recipient);
  const snapshotBytes = Buffer.from(body.snapshot_b64, "base64");
  assert.equal(snapshotBytes.toString("utf8"), canonicalJson(JSON.parse(snapshotBytes.toString("utf8"))));
  assert.equal(createHash("sha256").update(snapshotBytes).digest("hex"), vectors.V5.snapshot_bytes_sha256);
  assert.equal(createHash("sha256").update(Buffer.from(body.account.sealed_b64, "base64")).digest("hex"), vectors.V5.account_seal_sha256);
  // The signed text, exactly as the interface note fixes it (no trailing newline).
  assert.equal(vectors.V5.signed_text,
    ["agmsg-epoch-v2", vectors.V5.team_id, String(vectors.V5.epoch), vectors.V5.key_id, vectors.V5.snapshot_bytes_sha256,
      String(vectors.V1.account_key_version), vectors.V5.account_seal_sha256].join("\n"));
  const privateKey = createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(vectors.V5.device_sign_seed_hex, "hex")]), format: "der", type: "pkcs8" });
  const publicKey = createPublicKey(privateKey);
  assert.equal(verify(null, Buffer.from(vectors.V5.signed_text, "utf8"), publicKey, Buffer.from(body.sig, "base64url")), true);
  // A different account seal or key version does not verify: a stored body cannot be re-paired.
  const other = vectors.V5.signed_text.replace(vectors.V5.account_seal_sha256, "0".repeat(64));
  assert.equal(verify(null, Buffer.from(other, "utf8"), publicKey, Buffer.from(body.sig, "base64url")), false);
  const otherVersion = vectors.V5.signed_text.replace(/\n3\n/u, "\n4\n");
  assert.equal(verify(null, Buffer.from(otherVersion, "utf8"), publicKey, Buffer.from(body.sig, "base64url")), false);
});

test("V6: the same body with an identity field is the one the server must refuse as bad_request", () => {
  const { identity, ...rest } = vectors.V6.body;
  assert.match(identity, /^AGE-SECRET-KEY-1[0-9A-Z]+$/u);
  assert.deepEqual(rest, vectors.V5.body);
  assert.deepEqual(vectors.V6.expected, { status: 400, error: "bad_request" });
});

// V8: the R0b wraps. Opening needs no Argon2 (the vector carries K); deriving K does.
function gcmOpen(key, wrap, aad) {
  const bytes = Buffer.from(wrap, "base64");
  assert.equal(bytes.length, 12 + 32 + 16);
  const decipher = createDecipheriv("aes-256-gcm", key, bytes.subarray(0, 12), { authTagLength: 16 });
  decipher.setAAD(aad);
  decipher.setAuthTag(bytes.subarray(bytes.length - 16));
  return Buffer.concat([decipher.update(bytes.subarray(12, bytes.length - 16)), decipher.final()]);
}
const aadOf = (w, kind) => wrapAad({ orgId: w.org_id, version: w.account_key_version, accountPub: w.account_pub, kind });

test("V8: the passkey wrap opens, with its KEK from HKDF(PRF output, salt, info), back to V1's private scalar", () => {
  const w = vectors.V8.passkey;
  assert.equal(w.plaintext_hex, vectors.V1.private_hex);
  assert.equal(w.account_pub, vectors.V1.recipient);
  assert.equal(w.aad, ["agmsg-account-wrap-v1", w.org_id, String(vectors.V1.account_key_version), vectors.V1.recipient, "passkey"].join("\n"));
  assert.match(w.org_id, /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/u);
  const kek = hkdf(Buffer.from(w.prf_first_output_hex, "hex"), Buffer.from(w.salt_hex, "hex"), "agmsg-account-key-v1");
  assert.equal(kek.toString("hex"), w.kek_hex);
  assert.equal(w.ciphertext_b64.length > 0 && Buffer.from(w.ciphertext_b64, "base64").subarray(0, 12).toString("hex"), w.iv_hex);
  assert.equal(gcmOpen(kek, w.ciphertext_b64, aadOf(w, "passkey")).toString("hex"), vectors.V1.private_hex);
  // A different wrap kind in the AAD, or another key version, does not open it.
  assert.throws(() => gcmOpen(kek, w.ciphertext_b64, aadOf(w, "digits")));
  assert.throws(() => gcmOpen(kek, w.ciphertext_b64, wrapAad({ orgId: w.org_id, version: 4, accountPub: w.account_pub, kind: "passkey" })));
  // The unwrapped scalar is the one behind account_pub.
  assert.equal(ageRecipient(gcmOpen(kek, w.ciphertext_b64, aadOf(w, "passkey")).toString("hex")), w.account_pub);
});

test("V8: the digits wrap opens with PIN_enc from the Argon2id key, back to V1's private scalar", () => {
  const w = vectors.V8.digits;
  assert.equal(w.plaintext_hex, vectors.V1.private_hex);
  assert.deepEqual(w.kdf, ARGON2);
  assert.deepEqual(w.kdf, { alg: "argon2id", m: 65536, t: 3, p: 1 });
  assert.match(w.digits, /^[0-9]{6}$/u);
  const K = Buffer.from(w.k_hex, "hex");
  assert.equal(hkdf(K, Buffer.alloc(0), "pin-enc-v1").toString("hex"), w.pin_enc_hex);
  assert.equal(hkdf(K, Buffer.alloc(0), "pin-auth-v1").toString("hex"), w.pin_auth_hex);
  assert.notEqual(w.pin_enc_hex, w.pin_auth_hex);
  assert.equal(gcmOpen(Buffer.from(w.pin_enc_hex, "hex"), w.enc_wrap_b64, aadOf(w, "digits")).toString("hex"), vectors.V1.private_hex);
  // PIN_auth is not the wrap key: it cannot open the wrap.
  assert.throws(() => gcmOpen(Buffer.from(w.pin_auth_hex, "hex"), w.enc_wrap_b64, aadOf(w, "digits")));
});

test("V8: K is Argon2id(digits, salt) with m=65536, t=3, p=1 (checked only on Node 24.7+)", { skip: !hasArgon2 && "this Node has no crypto.argon2Sync" }, () => {
  const w = vectors.V8.digits;
  assert.equal(argonKey(w.digits, Buffer.from(w.salt_hex, "hex")).toString("hex"), w.k_hex);
});
