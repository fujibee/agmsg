// new-lock orchestration against a local stub of the server's routes (an in-memory object
// standing in for the HTTP layer, since runNewLock takes its transport as plain async
// functions). Covers: the happy path, a binding that does not match (nothing signed), a version
// the server offers that is not old+1 (nothing signed), and a declined short code (nothing
// signed) -- the four ways this sequence must stop rather than commit.

import assert from "node:assert/strict";
import { createPrivateKey, createPublicKey, createHash, randomBytes } from "node:crypto";
import test from "node:test";
import { NewLockRefused, accountKeyShortCode, runNewLock } from "../scripts/internal/account-key-new-lock.mjs";
import { rekeyBindHmac, verifyChangeCommit, verifyResetRequest } from "../scripts/internal/account-key-rekey.mjs";

const PKCS8_ED25519_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
function devicePemFromSeed(seedHex) {
  const privateKey = createPrivateKey({ key: Buffer.concat([PKCS8_ED25519_PREFIX, Buffer.from(seedHex, "hex")]), format: "der", type: "pkcs8" });
  return {
    privatePem: privateKey.export({ format: "pem", type: "pkcs8" }),
    publicPem: createPublicKey(privateKey).export({ format: "pem", type: "spki" }),
  };
}

const device = devicePemFromSeed("31".repeat(32));
const orgId = "0f3c5e7a-1b2d-4c6e-8f90-a1b2c3d4e5f6";
const deviceId = "dev_abc123";

// A minimal stand-in for the server: records the reset request, and answers the poll with a
// scripted "pending" body once told to, with the binding computed from the SAME nonce the CLI
// sent (a real server would learn the nonce from nonce_sha256 only after the browser step; here
// the test supplies the nonce the CLI used, to build a correctly-bound or deliberately wrong
// answer on purpose).
function makeStub({ nonce, newVersion, newPub, wrongBinding = false, wrongNonceForBinding = null }) {
  const commits = [];
  let resetSeen = null;
  let pollsBeforeReady = 1;
  return {
    commits,
    async postJson(path, body) {
      if (path === "/v1/account-key/rekey") { resetSeen = body; return { ok: true }; }
      if (path.endsWith("/commit")) { commits.push(body); return { ok: true }; }
      throw new Error(`stub: unexpected POST ${path}`);
    },
    async getJson(path) {
      if (pollsBeforeReady > 0) { pollsBeforeReady--; return { status: "waiting" }; }
      const bindNonce = wrongNonceForBinding ?? nonce;
      const requestId = path.split("/").pop();
      const binding = wrongBinding
        ? "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        : rekeyBindHmac(bindNonce, { orgId, requestId, newVersion, newPub });
      return { status: "pending", version: newVersion, new_pub: newPub, binding };
    },
    resetSeen: () => resetSeen,
  };
}

test("runNewLock: happy path signs the reset request, waits for the real binding, confirms, and commits", async () => {
  const nonce = randomBytes(32);
  const stub = makeStub({ nonce, newVersion: 4, newPub: "age1newkey" });
  let openedLink = null;
  let shownCode = null;
  const result = await runNewLock({
    orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
    postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {},
    openLink: async (link) => { openedLink = link; },
    confirmShortCode: async (code) => { shownCode = code; return true; },
    nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
  });
  assert.equal(result.version, 4);
  assert.equal(result.pub, "age1newkey");
  assert.equal(result.shortCode, accountKeyShortCode("age1newkey"));
  assert.equal(shownCode, result.shortCode);
  assert.equal(openedLink.requestId, "req_fixed");
  assert.equal(openedLink.nonceHex, nonce.toString("hex"));

  const reset = stub.resetSeen();
  assert.ok(verifyResetRequest(device.publicPem, {
    orgId, deviceId, requestId: "req_fixed", nonceSha256Hex: createHash("sha256").update(nonce).digest("hex"), expiresAt: 1700000600,
  }, reset.sig));

  assert.equal(stub.commits.length, 1);
  assert.ok(verifyChangeCommit(device.publicPem, { orgId, oldVersion: 3, newVersion: 4, newPub: "age1newkey", deviceId }, stub.commits[0].sig));
});

test("runNewLock: a binding that does not match the nonce this device holds refuses, and nothing is committed", async () => {
  const nonce = randomBytes(32);
  const stub = makeStub({ nonce, newVersion: 4, newPub: "age1newkey", wrongBinding: true });
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmShortCode: async () => true, nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "binding_mismatch",
  );
  assert.equal(stub.commits.length, 0);
});

test("runNewLock: a server-offered version that is not old_version + 1 refuses, after the binding is checked, before anything is signed", async () => {
  const nonce = randomBytes(32);
  // version 6 instead of the expected 4 -- but bound correctly, so this is the version check,
  // not the binding check, that must catch it.
  const stub = makeStub({ nonce, newVersion: 6, newPub: "age1newkey" });
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmShortCode: async () => true, nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "unexpected_version",
  );
  assert.equal(stub.commits.length, 0);
});

test("runNewLock: a declined short code refuses, and nothing is committed", async () => {
  const nonce = randomBytes(32);
  const stub = makeStub({ nonce, newVersion: 4, newPub: "age1newkey" });
  let shown = null;
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmShortCode: async (code) => { shown = code; return false; },
      nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "not_confirmed",
  );
  assert.ok(shown);
  assert.equal(stub.commits.length, 0);
});

test("accountKeyShortCode matches C2's format: sha256 hex of account_pub, first 16 hex, grouped by four", () => {
  const pub = "age1exampleaccountpub";
  const fingerprint = createHash("sha256").update(Buffer.from(pub, "utf8")).digest("hex").slice(0, 16);
  const grouped = fingerprint.match(/.{4}/gu).join("-");
  assert.equal(accountKeyShortCode(pub), grouped);
});
