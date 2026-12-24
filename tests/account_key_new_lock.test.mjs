// new-lock orchestration against a local stub of the server's routes (an in-memory object
// standing in for the HTTP layer, since runNewLock takes its transport as plain async
// functions). Covers the happy path; the ways this sequence must stop rather than commit (a
// binding that does not match, a version that is not old+1, a version sent with the wrong type,
// a declined confirmation, a final poll answer, a timeout); and that a transient poll failure is
// retried rather than treated as one of those stops.

import assert from "node:assert/strict";
import { createPrivateKey, createPublicKey, createHash, randomBytes } from "node:crypto";
import test from "node:test";
import { NewLockRefused, runNewLock } from "../scripts/internal/account-key-new-lock.mjs";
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
// scripted "ready" body once told to, with the binding computed from the SAME nonce the CLI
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
      if (path === "/v1/account-key/rekey") { resetSeen = body; return { ok: true, page_url: "https://app.example/reset" }; }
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
      return { status: "ready", version: newVersion, new_pub: newPub, binding };
    },
    resetSeen: () => resetSeen,
  };
}

test("runNewLock: happy path signs the reset request, waits for the real binding, confirms, and commits", async () => {
  const nonce = randomBytes(32);
  const stub = makeStub({ nonce, newVersion: 4, newPub: "age1newkey" });
  let openedLink = null;
  const result = await runNewLock({
    orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
    postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {},
    openLink: async (link) => { openedLink = link; },
    confirmNewLock: async () => true,
    nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
  });
  assert.equal(result.version, 4);
  assert.equal(result.pub, "age1newkey");
  assert.equal(openedLink.requestId, "req_fixed");
  assert.equal(openedLink.nonceB64url, nonce.toString("base64url"));
  assert.equal(openedLink.pageUrl, "https://app.example/reset");

  const reset = stub.resetSeen();
  assert.ok(verifyResetRequest(device.publicPem, {
    orgId, deviceId, requestId: "req_fixed", nonceSha256Hex: createHash("sha256").update(nonce).digest("hex"), expiresAt: 1700000600,
  }, reset.sig));

  assert.equal(stub.commits.length, 1);
  assert.equal(stub.commits[0].version, 4);
  assert.equal(stub.commits[0].new_pub, "age1newkey");
  assert.ok(verifyChangeCommit(device.publicPem, { orgId, oldVersion: 3, newVersion: 4, newPub: "age1newkey", deviceId }, stub.commits[0].sig));
});

test("runNewLock: a binding that does not match the nonce this device holds refuses, and nothing is committed", async () => {
  const nonce = randomBytes(32);
  const stub = makeStub({ nonce, newVersion: 4, newPub: "age1newkey", wrongBinding: true });
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => true, nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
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
      confirmNewLock: async () => true, nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "unexpected_version",
  );
  assert.equal(stub.commits.length, 0);
});

test("runNewLock: a declined confirmation refuses, and nothing is committed", async () => {
  const nonce = randomBytes(32);
  const stub = makeStub({ nonce, newVersion: 4, newPub: "age1newkey" });
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => false,
      nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "not_confirmed",
  );
  assert.equal(stub.commits.length, 0);
});

test("runNewLock: the default request id is 16 random bytes, hex-encoded (32 hex characters)", async () => {
  const nonce = randomBytes(32);
  const seenRequestIds = [];
  const stub = {
    async postJson(path, body) {
      if (path === "/v1/account-key/rekey") seenRequestIds.push(body.request_id);
      if (path.endsWith("/commit")) return { ok: true };
      return { ok: true };
    },
    async getJson() { return { status: "ready", version: 4, new_pub: "age1newkey", binding: "x" }; },
  };
  // Binding will not match (we didn't compute a real one), so this stops at binding_mismatch --
  // that's fine, the request id is captured before that point.
  await assert.rejects(runNewLock({
    orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
    postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
    confirmNewLock: async () => true, nonce, expiresAt: 1700000600, now: () => 1700000000,
  }));
  assert.equal(seenRequestIds.length, 1);
  assert.match(seenRequestIds[0], /^[0-9a-f]{32}$/u);
});

test("runNewLock: expires_at is the same decimal-string bytes in the request body and in the signed text", async () => {
  const nonce = randomBytes(32);
  const stub = makeStub({ nonce, newVersion: 4, newPub: "age1newkey" });
  const result = await runNewLock({
    orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
    postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
    confirmNewLock: async () => true, nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
  });
  assert.equal(result.version, 4);
  const reset = stub.resetSeen();
  assert.equal(typeof reset.expires_at, "string");
  assert.equal(reset.expires_at, "1700000600");
  assert.ok(verifyResetRequest(device.publicPem, {
    orgId, deviceId, requestId: "req_fixed", nonceSha256Hex: createHash("sha256").update(nonce).digest("hex"), expiresAt: Number(reset.expires_at),
  }, reset.sig));
});

test("runNewLock: a final poll answer (expired, replaced, refused) stops at once, never waiting out the full timeout", async () => {
  for (const status of ["expired", "replaced", "refused"]) {
    const commits = [];
    const stub = {
      async postJson(path, body) {
        if (path.endsWith("/commit")) commits.push(body);
        return { ok: true };
      },
      async getJson() { return { status }; },
    };
    let waited = 0;
    await assert.rejects(
      runNewLock({
        orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
        postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => { waited++; }, openLink: async () => {},
        confirmNewLock: async () => true, nonce: randomBytes(32), requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
      }),
      (err) => err instanceof NewLockRefused && err.code === status,
      `status ${status} should refuse with that exact code`,
    );
    assert.equal(waited, 0, `status ${status} must not wait for the next poll round`);
    assert.equal(commits.length, 0);
  }
});

test("runNewLock: a transient poll failure (a dropped connection) is retried, not treated as a final refusal", async () => {
  const nonce = randomBytes(32);
  let calls = 0;
  const requestId = "req_fixed";
  const newVersion = 4, newPub = "age1newkey";
  const stub = {
    commits: [],
    async postJson(path, body) { if (path.endsWith("/commit")) this.commits.push(body); return { ok: true }; },
    async getJson() {
      calls++;
      if (calls === 1) throw new Error("ECONNRESET");
      const binding = rekeyBindHmac(nonce, { orgId, requestId, newVersion, newPub });
      return { status: "ready", version: newVersion, new_pub: newPub, binding };
    },
  };
  let waits = 0;
  const result = await runNewLock({
    orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
    postJson: stub.postJson.bind(stub), getJson: stub.getJson, waitMs: async () => { waits++; }, openLink: async () => {},
    confirmNewLock: async () => true, nonce, requestId, expiresAt: 1700000600, now: () => 1700000000,
  });
  assert.equal(result.version, 4);
  assert.equal(calls, 2);
  assert.equal(waits, 1);
  assert.equal(stub.commits.length, 1);
});

test("runNewLock: never finding a pending answer within pollTimeoutMs times out, with an advancing clock", async () => {
  const stub = {
    async postJson() { return { ok: true }; },
    async getJson() { return { status: "waiting" }; },
  };
  let clock = 1700000000;
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson,
      waitMs: async () => { clock += 2; }, openLink: async () => {},
      confirmNewLock: async () => true, nonce: randomBytes(32), requestId: "req_fixed", expiresAt: 1700000600,
      now: () => clock, pollIntervalMs: 2000, pollTimeoutMs: 10_000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "timed_out",
  );
});

test("runNewLock: a version sent with the wrong type (a numeric string) is refused as a binding mismatch, never coerced", async () => {
  const nonce = randomBytes(32);
  const requestId = "req_fixed";
  const newPub = "age1newkey";
  // The real binding is computed over the NUMBER 4; the server then claims version: "4" (a
  // string). checkRekeyBind must refuse this rather than Number("4") === 4 silently agreeing.
  const binding = rekeyBindHmac(nonce, { orgId, requestId, newVersion: 4, newPub });
  const stub = {
    commits: [],
    async postJson(path, body) { if (path.endsWith("/commit")) this.commits.push(body); return { ok: true }; },
    async getJson() { return { status: "ready", version: "4", new_pub: newPub, binding }; },
  };
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson.bind(stub), getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => true, nonce, requestId, expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "binding_mismatch",
  );
  assert.equal(stub.commits.length, 0);
});

// A lost commit response is settled with one re-read of GET /v1/account/key, not a guess. These
// three cases cover what that read can show.
function makeLostCommitStub({ nonce, newVersion, newPub, rereadAnswer, rereadFails = false }) {
  const requestId = "req_fixed";
  const binding = rekeyBindHmac(nonce, { orgId, requestId, newVersion, newPub });
  return {
    requestId,
    async postJson(path) {
      if (path.endsWith("/commit")) throw new Error("ETIMEDOUT");
      return { ok: true };
    },
    async getJson(path) {
      if (path === "/v1/account/key") {
        if (rereadFails) throw new Error("ECONNRESET");
        return rereadAnswer;
      }
      return { status: "ready", version: newVersion, new_pub: newPub, binding };
    },
  };
}

test("runNewLock: a lost commit response, re-read as the NEW key, succeeds -- the commit had reached the server after all", async () => {
  const nonce = randomBytes(32);
  const newVersion = 4, newPub = "age1newkey";
  const stub = makeLostCommitStub({ nonce, newVersion, newPub, rereadAnswer: { account_key_version: newVersion, account_pub: newPub } });
  const result = await runNewLock({
    orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
    postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
    confirmNewLock: async () => true, nonce, requestId: stub.requestId, expiresAt: 1700000600, now: () => 1700000000,
  });
  assert.equal(result.version, newVersion);
  assert.equal(result.pub, newPub);
});

test("runNewLock: a lost commit response, re-read as the OLD key, stays commit_unknown -- the commit can still land after this read", async () => {
  // Not "unchanged": a lost answer (as opposed to a 4xx) can mean the request is still sitting
  // with the server, applied moments after this very read. Seeing the old version here proves
  // nothing about what happens next, so it must not be read as "nothing changed" -- an earlier
  // draft of this function got exactly this case wrong.
  const nonce = randomBytes(32);
  const newVersion = 4, newPub = "age1newkey";
  const stub = makeLostCommitStub({ nonce, newVersion, newPub, rereadAnswer: { account_key_version: 3, account_pub: "age1oldkey" } });
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => true, nonce, requestId: stub.requestId, expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "commit_unknown",
  );
});

test("runNewLock: a lost commit response whose re-read also fails, or shows neither key, refuses with commit_unknown", async () => {
  const nonce = randomBytes(32);
  const newVersion = 4, newPub = "age1newkey";

  const rereadFailsStub = makeLostCommitStub({ nonce, newVersion, newPub, rereadFails: true });
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: rereadFailsStub.postJson, getJson: rereadFailsStub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => true, nonce, requestId: rereadFailsStub.requestId, expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "commit_unknown",
  );

  const rereadNeitherStub = makeLostCommitStub({ nonce, newVersion, newPub, rereadAnswer: { account_key_version: 7, account_pub: "age1somethingelse" } });
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: rereadNeitherStub.postJson, getJson: rereadNeitherStub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => true, nonce, requestId: rereadNeitherStub.requestId, expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "commit_unknown",
  );
});

test("runNewLock: a definite 4xx answer to the commit refuses with commit_refused at once, without re-reading the account key", async () => {
  const nonce = randomBytes(32);
  const newVersion = 4, newPub = "age1newkey";
  const binding = rekeyBindHmac(nonce, { orgId, requestId: "req_fixed", newVersion, newPub });
  let rereadCalled = false;
  const stub = {
    async postJson(path) {
      if (path.endsWith("/commit")) {
        const error = new Error("not found");
        error.status = 404;
        throw error;
      }
      return { ok: true };
    },
    async getJson(path) {
      if (path === "/v1/account/key") { rereadCalled = true; return {}; }
      return { status: "ready", version: newVersion, new_pub: newPub, binding };
    },
  };
  await assert.rejects(
    runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => true, nonce, requestId: "req_fixed", expiresAt: 1700000600, now: () => 1700000000,
    }),
    (err) => err instanceof NewLockRefused && err.code === "commit_refused",
  );
  assert.equal(rereadCalled, false);
});

test("runNewLock: a commit timeout whose re-read (taken right now) shows the old version never says the passkey can be deleted, even though a LATER read would show the new one", async () => {
  // The commit is still in flight on the
  // server when this function's one re-read runs, so it sees the old version -- and a read taken
  // a moment later, after the server finishes applying it, would see the new one. The function
  // must not have guessed "unchanged" from the first read.
  const nonce = randomBytes(32);
  const requestId = "req_fixed";
  const newVersion = 4, newPub = "age1newkey";
  const binding = rekeyBindHmac(nonce, { orgId, requestId, newVersion, newPub });
  let rereads = 0;
  const stub = {
    async postJson(path) {
      if (path.endsWith("/commit")) throw new Error("ETIMEDOUT");
      return { ok: true };
    },
    async getJson(path) {
      if (path === "/v1/account/key") {
        rereads += 1;
        // First read (the one this function takes): the commit is still in flight, old version.
        // A later read (not taken by this function) would show the new one -- proving the old
        // version alone was never proof that nothing changed.
        return rereads === 1
          ? { account_key_version: 3, account_pub: "age1oldkey" }
          : { account_key_version: newVersion, account_pub: newPub };
      }
      return { status: "ready", version: newVersion, new_pub: newPub, binding };
    },
  };
  let caught;
  try {
    await runNewLock({
      orgId, deviceId, oldVersion: 3, signPem: device.privatePem,
      postJson: stub.postJson, getJson: stub.getJson, waitMs: async () => {}, openLink: async () => {},
      confirmNewLock: async () => true, nonce, requestId, expiresAt: 1700000600, now: () => 1700000000,
    });
  } catch (error) {
    caught = error;
  }
  assert.ok(caught instanceof NewLockRefused);
  assert.equal(caught.code, "commit_unknown");
  assert.doesNotMatch(caught.message, /can be deleted/u);
  assert.equal(rereads, 1);
});
