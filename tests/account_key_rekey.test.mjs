// new-lock's signed texts and the rekey HMAC binding. Fixed Ed25519 test keys only (same
// convention as the account-key vectors: a repeated-byte seed, never a real key), built locally
// here since this module takes PEM keys (the device's own sign key is stored and used as PEM
// elsewhere, e.g. scripts/internal/device-token.mjs) rather than raw 32-byte keys.

import assert from "node:assert/strict";
import { createPrivateKey, createPublicKey } from "node:crypto";
import test from "node:test";
import {
  changeCommitText, checkRekeyBind, rekeyBindHmac, rekeyBindText,
  resetRequestText, signChangeCommit, signResetRequest, verifyChangeCommit, verifyResetRequest,
} from "../scripts/internal/account-key-rekey.mjs";

const PKCS8_ED25519_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
function devicePemFromSeed(seedHex) {
  const privateKey = createPrivateKey({ key: Buffer.concat([PKCS8_ED25519_PREFIX, Buffer.from(seedHex, "hex")]), format: "der", type: "pkcs8" });
  return {
    privatePem: privateKey.export({ format: "pem", type: "pkcs8" }),
    publicPem: createPublicKey(privateKey).export({ format: "pem", type: "spki" }),
  };
}

const device = devicePemFromSeed("21".repeat(32));
const otherDevice = devicePemFromSeed("22".repeat(32));
const orgId = "0f3c5e7a-1b2d-4c6e-8f90-a1b2c3d4e5f6";

test("resetRequestText is the exact six-line lock-renewal request text, and sign/verify round-trip", () => {
  const fields = { orgId, deviceId: "dev_abc", requestId: "req_1", nonceSha256Hex: "aa".repeat(32), expiresAt: 1700000000 };
  const text = resetRequestText(fields);
  assert.equal(text, `agmsg-reset-v1\n${orgId}\ndev_abc\nreq_1\n${"aa".repeat(32)}\n1700000000`);
  const sig = signResetRequest(device.privatePem, fields);
  assert.ok(verifyResetRequest(device.publicPem, fields, sig));
  assert.ok(!verifyResetRequest(otherDevice.publicPem, fields, sig));
});

test("rekeyBindText/rekeyBindHmac: the CLI's own recomputation matches the server's binding only for the exact fields and nonce", () => {
  const nonce = Buffer.from("bb".repeat(32), "hex");
  const fields = { orgId, requestId: "req_1", newVersion: 4, newPub: "age1newkey" };
  const text = rekeyBindText(fields);
  assert.equal(text, `agmsg-rekey-bind-v1\n${orgId}\nreq_1\n4\nage1newkey`);
  const serverBinding = rekeyBindHmac(nonce, fields);
  assert.ok(checkRekeyBind(nonce, fields, serverBinding));
  assert.ok(!checkRekeyBind(nonce, { ...fields, newPub: "age1tampered" }, serverBinding));
  assert.ok(!checkRekeyBind(Buffer.from("cc".repeat(32), "hex"), fields, serverBinding));
  assert.ok(!checkRekeyBind(nonce, fields, "not-a-real-binding"));
  assert.ok(!checkRekeyBind(nonce, fields, undefined));
});

test("changeCommitText is the exact six-line commit text (no account sign key), and sign/verify round-trip", () => {
  const fields = { orgId, oldVersion: 3, newVersion: 4, newPub: "age1newkey", deviceId: "dev_abc" };
  const text = changeCommitText(fields);
  assert.equal(text, `agmsg-account-key-change-v1\n${orgId}\n3\n4\nage1newkey\ndev_abc`);
  const sig = signChangeCommit(device.privatePem, fields);
  assert.ok(verifyChangeCommit(device.publicPem, fields, sig));
  assert.ok(!verifyChangeCommit(device.publicPem, { ...fields, newVersion: 5 }, sig));
});

test("verify functions refuse a missing key or a missing signature rather than throwing", () => {
  const fields = { orgId, oldVersion: 1, newVersion: 2, newPub: "age1x", deviceId: "dev_abc" };
  assert.ok(!verifyChangeCommit(null, fields, "anything"));
  assert.ok(!verifyChangeCommit(device.publicPem, fields, null));
  assert.ok(!verifyChangeCommit(device.publicPem, fields, "not-base64url-at-all!!!"));
});

test("the text builders refuse a line break smuggled inside a field, rather than letting two different field sets produce the same bytes", () => {
  const baseline = rekeyBindText({ orgId, requestId: "r", newVersion: 4, newPub: "x" });
  assert.throws(() => rekeyBindText({ orgId, requestId: "r\n4", newVersion: "age1evil", newPub: "x" }));
  assert.throws(() => rekeyBindText({ orgId, requestId: "r", newVersion: "4\nage1evil", newPub: "x" }));
  // The baseline itself still builds, so the throws above are the validation, not a typo.
  assert.equal(baseline, "agmsg-rekey-bind-v1\n" + orgId + "\nr\n4\nx");
});

test("checkRekeyBind refuses a malformed server answer (e.g. a version sent as a string) rather than throwing", () => {
  const nonce = Buffer.from("bb".repeat(32), "hex");
  assert.equal(checkRekeyBind(nonce, { orgId, requestId: "r", newVersion: "not-a-number", newPub: "x" }, "anything"), false);
  assert.equal(checkRekeyBind(nonce, { orgId, requestId: "r\n4", newVersion: 4, newPub: "x" }, "anything"), false);
});

test("the text builders refuse a missing, non-string, or non-integer field rather than signing a placeholder", () => {
  assert.throws(() => changeCommitText({ orgId, oldVersion: undefined, newVersion: null, newPub: undefined, deviceId: "dev_abc" }));
  assert.throws(() => changeCommitText({ orgId, oldVersion: 3, newVersion: 4.5, newPub: "age1x", deviceId: "dev_abc" }));
  assert.throws(() => changeCommitText({ orgId, oldVersion: 3, newVersion: 4, newPub: "", deviceId: "dev_abc" }));
  assert.throws(() => resetRequestText({ orgId, deviceId: "dev_abc", requestId: "req_1", nonceSha256Hex: "aa".repeat(32), expiresAt: "soon" }));
});
