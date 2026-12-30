import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createPrivateKey, createPublicKey, verify } from "node:crypto";
import {
  adopt, audienceOf, codeBody, ensureDevice, grantAddBody, infoFor, pickResumeCandidates, resume, signEpoch,
  signGrantAdd, signNonce, tokenFor, writeCurlConfig,
} from "../scripts/internal/device-token.mjs";

const vectors = JSON.parse(readFileSync(new URL("./fixtures/authz-vectors.json", import.meta.url), "utf8"));

function install() {
  return mkdtempSync(join(tmpdir(), "agmsg-device-token-"));
}

function installWithVectorKey() {
  const dir = install();
  ensureDevice(dir);
  const der = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(vectors.seed_hex, "hex")]);
  const pem = createPrivateKey({ key: der, format: "der", type: "pkcs8" }).export({ format: "pem", type: "pkcs8" });
  writeFileSync(join(dir, "run", "device", "sign.key"), pem, { mode: 0o600 });
  return dir;
}

const resp = (status, json) => ({ status, json: async () => json });

test("signatures match the pinned contract vectors", () => {
  const dir = installWithVectorKey();
  try {
    const t = vectors.token;
    assert.equal(signNonce(dir, t.audience, t.deviceId, t.nonce), t.sig);
    const e = vectors.epoch;
    assert.equal(signEpoch(dir, e.teamId, e.epoch, e.keyId, Buffer.from(e.snapshot)), e.sig);
    const g = vectors.grant_add;
    assert.equal(signGrantAdd(dir, g.audience, g.deviceId, g.nonce, g.teamIds), g.sig);
    assert.equal(ensureDevice(dir).sign_pub, vectors.sign_key);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("the audience is the lowercase origin without a default port or path", () => {
  for (const c of vectors.audience_cases) assert.equal(audienceOf(c.input), c.normalised);
});

test("keys are private, stable, and the recipient is an age recipient", () => {
  const dir = install();
  try {
    const a = ensureDevice(dir);
    const b = ensureDevice(dir);
    assert.deepEqual(a, b);
    assert.match(a.recipient, /^age1[0-9a-z]{58}$/u);
    assert.equal(Buffer.from(a.sign_pub, "base64url").length, 32);
    for (const f of ["sign.key", "age.key"]) assert.equal(statSync(join(dir, "run", "device", f)).mode & 0o077, 0);
    const body = codeBody(dir, { teamIds: ["t1"], machineName: "m" });
    assert.equal(body.client_id, "agmsg-cli");
    assert.equal(body.device_recipient, a.recipient);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a token exchange signs the nonce, caches the token 0600, and reuses it", async () => {
  const dir = install();
  try {
    const dev = ensureDevice(dir);
    const seen = [];
    const fetchImpl = async (url, init) => {
      const body = JSON.parse(init.body);
      seen.push(url);
      if (url.endsWith("/v1/token/nonce")) return resp(200, { nonce: "n-1", expires_in: 60 });
      assert.equal(url, "https://sync.example.test/v1/token");
      assert.equal(body.audience, "https://sync.example.test");
      const spki = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(dev.sign_pub, "base64url")]);
      const ok = verify(null, Buffer.from(`agmsg-token-v1\nhttps://sync.example.test\ndev-1\n${body.nonce}`),
        createPublicKey({ key: spki, format: "der", type: "spki" }), Buffer.from(body.sig, "base64url"));
      assert.ok(ok);
      return resp(200, { access_token: "tok_ABC", expires_in: 900, expires_at: new Date(Date.now() + 900_000).toISOString() });
    };
    const first = await adopt("https://Sync.Example.test:443/", dir, "dev-1", "n-0", { fetch: fetchImpl });
    assert.equal(first.status, "ok");
    assert.equal(statSync(first.file).mode & 0o077, 0);
    const again = await tokenFor("https://sync.example.test", dir, { fetch: fetchImpl });
    assert.equal(again.status, "ok");
    assert.equal(seen.filter((u) => u.endsWith("/v1/token")).length, 1, "the second call is served from the cache");
    const cfg = join(dir, "auth.cfg");
    assert.equal((await writeCurlConfig("https://sync.example.test", dir, cfg, { fetch: fetchImpl })).status, "ok");
    assert.equal(readFileSync(cfg, "utf8"), 'header = "Authorization: Bearer tok_ABC"\n');
    assert.equal(statSync(cfg).mode & 0o077, 0);
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, "dev-1");
    assert.equal(JSON.stringify(infoFor(dir, "https://sync.example.test")).includes("tok_ABC"), false);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a refusal after the signature is a stated code, recorded for status, and never retried", async () => {
  const dir = install();
  try {
    let calls = 0;
    const fetchImpl = async (url) => {
      calls += 1;
      if (url.endsWith("/nonce")) return resp(200, { nonce: "n" });
      return resp(401, { error: "device_revoked", message: "removed" });
    };
    ensureDevice(dir);
    const first = await adopt("https://sync.example.test", dir, "dev-1", "n0", { fetch: fetchImpl });
    assert.equal(first.status, "device_revoked");
    assert.equal(calls, 1);
    assert.equal(infoFor(dir, "https://sync.example.test").state, "device_revoked");
    const mismatch = async () => resp(401, { error: "audience_mismatch", expected_audience: "https://other.example.test" });
    await tokenFor("https://sync.example.test", dir, { force: true, nonce: "n", fetch: mismatch });
    const info = infoFor(dir, "https://sync.example.test");
    assert.equal(info.state, "audience_mismatch");
    assert.equal(info.origin, "https://other.example.test");
    assert.equal((await tokenFor("https://sync.example.test", dir, { force: true, nonce: "n", fetch: async () => resp(429, {}) })).status, "rate_limited");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a replaced device is a stated code, not the unexpected-answer fallback", async () => {
  const dir = install();
  try {
    const fetchImpl = async (url) => {
      if (url.endsWith("/nonce")) return resp(200, { nonce: "n" });
      return resp(401, { error: "device_replaced", message: "replaced" });
    };
    ensureDevice(dir);
    const first = await adopt("https://sync.example.test", dir, "dev-1", "n0", { fetch: fetchImpl });
    assert.equal(first.status, "device_replaced");
    assert.equal(infoFor(dir, "https://sync.example.test").state, "device_replaced");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("grant add signs the sorted team list under a fresh nonce and sends no keys", async () => {
  const dir = install();
  try {
    ensureDevice(dir);
    await adopt("https://sync.example.test", dir, "dev-1", "n0", { fetch: async () => resp(401, { error: "device_revoked" }) });
    const r = await grantAddBody("https://sync.example.test", dir, ["b", "a"], { fetch: async () => resp(200, { nonce: "gn" }) });
    assert.equal(r.status, "ok");
    assert.equal(r.body.device_recipient, undefined);
    assert.equal(r.body.sig, signGrantAdd(dir, "https://sync.example.test", "dev-1", "gn", ["a", "b"]));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("the CLI runs when it is reached through a symlinked path", async () => {
  const { spawnSync } = await import("node:child_process");
  const { symlinkSync } = await import("node:fs");
  const { fileURLToPath } = await import("node:url");
  const dir = install();
  const link = join(dir, "link.mjs");
  try {
    symlinkSync(fileURLToPath(new URL("../scripts/internal/device-token.mjs", import.meta.url)), link);
    const done = spawnSync(process.execPath, [link, "keys"], { env: { ...process.env, AGMSG_INSTALL_DIR: dir }, encoding: "utf8" });
    assert.equal(done.status, 0);
    assert.match(JSON.parse(done.stdout).device_recipient, /^age1/u);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a refresh uses the nonce from the refusal when there is one, and asks for a nonce when there is not", async () => {
  const dir = install();
  try {
    ensureDevice(dir);
    const calls = [];
    const fetchImpl = async (url, init) => {
      calls.push(url.replace("https://sync.example.test", ""));
      if (url.endsWith("/v1/token/nonce")) return resp(200, { nonce: "cold" });
      const { nonce } = JSON.parse(init.body);
      return resp(200, { access_token: `tok_${nonce}`, expires_in: 900, expires_at: new Date(Date.now() + 900_000).toISOString() });
    };
    await adopt("https://sync.example.test", dir, "dev-1", "first", { fetch: fetchImpl });
    calls.length = 0;
    await tokenFor("https://sync.example.test", dir, { force: true, nonce: "from-401", fetch: fetchImpl });
    assert.deepEqual(calls, ["/v1/token"]);
    calls.length = 0;
    const r = await tokenFor("https://sync.example.test", dir, { force: true, nonce: null, fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.deepEqual(calls, ["/v1/token/nonce", "/v1/token"]);
    assert.match(readFileSync(r.file, "utf8"), /tok_cold/u);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a connection-level failure on /v1/token is retried once, with a brand new nonce, never the same signed request again", async () => {
  // consumeNonce (token.ts) is delete-and-check: a nonce used twice, including a resend of the
  // exact same signed request, is refused the same as one that never existed. We cannot tell
  // whether the first attempt's bytes reached the server, so the retry must ask for a fresh nonce.
  const dir = install();
  try {
    ensureDevice(dir);
    const calls = [];
    let tokenAttempts = 0;
    const fetchImpl = async (url, init) => {
      calls.push(url.replace("https://sync.example.test", ""));
      if (url.endsWith("/v1/token/nonce")) return resp(200, { nonce: `n${calls.filter((c) => c === "/v1/token/nonce").length}` });
      tokenAttempts += 1;
      const { nonce } = JSON.parse(init.body);
      if (tokenAttempts === 1) return resp(0, null); // the first POST never reaches an answer
      return resp(200, { access_token: `tok_${nonce}`, expires_in: 900, expires_at: new Date(Date.now() + 900_000).toISOString() });
    };
    const r = await adopt("https://sync.example.test", dir, "dev-1", "first", { fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.deepEqual(calls, ["/v1/token", "/v1/token/nonce", "/v1/token"],
      "the given nonce ('first') is tried once, then a fresh one is fetched and used, never 'first' again");
    assert.match(readFileSync(r.file, "utf8"), /tok_n1/u, "the token comes from the SECOND, fresh nonce");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a real refusal of the retry's own fresh-nonce request is read on its own terms, not folded into the first request's 'unreachable'", async () => {
  const dir = install();
  try {
    ensureDevice(dir);
    let tokenAttempted = false;
    const fetchImpl = async (url) => {
      if (url.endsWith("/v1/token/nonce")) return resp(401, { error: "device_revoked" });
      tokenAttempted = true;
      return resp(0, null); // the first POST never reaches an answer
    };
    const r = await adopt("https://sync.example.test", dir, "dev-1", "first", { fetch: fetchImpl });
    assert.equal(tokenAttempted, true, "the first attempt still happened, with the given nonce");
    assert.equal(r.status, "device_revoked", "the fresh-nonce request's own real answer, not 'unreachable'");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a rate limit on the retry's own fresh-nonce request keeps its reason, not folded into 'unreachable'", async () => {
  const dir = install();
  try {
    ensureDevice(dir);
    const fetchImpl = async (url) => {
      if (url.endsWith("/v1/token/nonce")) return resp(429, { retry_after_s: 7 });
      return resp(0, null);
    };
    const r = await adopt("https://sync.example.test", dir, "dev-1", "first", { fetch: fetchImpl });
    assert.equal(r.status, "rate_limited");
    assert.equal(r.retry_after_s, 7);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a refusal of the device at the nonce step is recorded, so info names it; an unreachable server is not", async () => {
  const dir = install();
  const origin = "https://sync.example.test";
  try {
    ensureDevice(dir);
    // An approved device first, so the nonce step is what runs next.
    const ok = async (url, init) => url.endsWith("/nonce") ? resp(200, { nonce: "n" })
      : resp(200, { access_token: "t", expires_in: 900, expires_at: new Date(Date.now() + 900_000).toISOString() });
    await adopt(origin, dir, "dev-1", "first", { fetch: ok });
    for (const code of ["device_replaced", "device_revoked", "device_expired"]) {
      const refused = async () => resp(401, { error: code, message: "no" });
      const r = await tokenFor(origin, dir, { force: true, fetch: refused });
      assert.equal(r.status, code);
      assert.equal(infoFor(dir, origin).state, code);
    }
    // Neither a dead server nor an unreadable answer is a refusal of the device.
    await tokenFor(origin, dir, { force: true, fetch: async () => resp(401, { error: "device_replaced" }) });
    await tokenFor(origin, dir, { force: true, fetch: async () => resp(0, null) });
    assert.equal(infoFor(dir, origin).state, "device_replaced", "unreachable leaves the last refusal as it was");
    await tokenFor(origin, dir, { force: true, fetch: async () => resp(500, {}) });
    assert.equal(infoFor(dir, origin).state, "device_replaced", "an unreadable answer is not recorded as a refusal");
    // A good exchange clears it.
    assert.equal((await tokenFor(origin, dir, { force: true, fetch: ok })).status, "ok");
    assert.equal(infoFor(dir, origin).state, "ok");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("unreadable or malformed device metadata is a local fault, never 'no device'", () => {
  const dir = install();
  try {
    ensureDevice(dir);
    const meta = join(dir, "run", "device", "device.json");
    for (const bad of ["{broken-metadata", "[]", '{"devices":{"x":5}}', '{"devices":[]}', '{"last_refusal":"no"}']) {
      writeFileSync(meta, bad, { mode: 0o600 });
      assert.throws(() => ensureDevice(dir, "https://sync.example.test"), (error) => {
        assert.equal(error.code, "EMETA");
        assert.doesNotMatch(error.message, /broken-metadata/u);
        return true;
      });
    }
    rmSync(meta);
    assert.equal(ensureDevice(dir, "https://sync.example.test").device_id, null, "a missing file is simply no device yet");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("metadata that is a directory or a dangling link is a local fault, not 'no device'", async () => {
  const { mkdirSync, symlinkSync } = await import("node:fs");
  for (const make of [(path) => mkdirSync(path), (path) => symlinkSync(join(path, "..", "missing-target"), path)]) {
    const dir = install();
    try {
      ensureDevice(dir);
      const meta = join(dir, "run", "device", "device.json");
      make(meta);
      assert.throws(() => ensureDevice(dir, "https://sync.example.test"), (error) => {
        assert.equal(typeof error.code, "string");
        assert.doesNotMatch(error.message, new RegExp(dir.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&"), "u"));
        return true;
      });
    } finally { rmSync(dir, { recursive: true, force: true }); }
  }
});

// The answer is used as it is (rc.12): exactly one organization is used
// whatever the hint says; with more than one, a saved org breaks the tie if it is among them,
// else a saved data origin breaks it only when it names exactly one entry; a hint that settles
// nothing is simply ignored, never a refusal and never a fallback -- the remaining organizations
// are named, ambiguous.
test("pickResumeCandidates: a saved org breaks a tie among several if present, else every organization is named", () => {
  const two = [{ device_id: "d1", org_id: "org-a" }, { device_id: "d2", org_id: "org-b" }];
  assert.deepEqual(pickResumeCandidates(two, { orgId: "org-b" }), { status: "ok", candidates: [two[1]] });
  assert.deepEqual(pickResumeCandidates(two, { orgId: "org-z" }), { status: "ambiguous", orgs: ["org-a", "org-b"] });
});

test("pickResumeCandidates: a saved data origin breaks a tie among several only when it names exactly one entry", () => {
  const two = [
    { device_id: "d1", org_id: "org-a", data_origin: "https://sync.example.test" },
    { device_id: "d2", org_id: "org-b", data_origin: "https://sync.example.test" },
  ];
  // Two entries at the same data origin: does not count, falls to "ask".
  assert.deepEqual(pickResumeCandidates(two, { dataOrigin: "https://sync.example.test" }),
    { status: "ambiguous", orgs: ["org-a", "org-b"] });
  const one = [two[0], { device_id: "d3", org_id: "org-c", data_origin: "https://other.example.test" }];
  assert.deepEqual(pickResumeCandidates(one, { dataOrigin: "https://sync.example.test" }),
    { status: "ok", candidates: [one[0]] });
  assert.deepEqual(pickResumeCandidates(one, { dataOrigin: "https://nowhere.example" }),
    { status: "ambiguous", orgs: ["org-a", "org-c"] });
});

test("pickResumeCandidates: exactly one organization is used even when the saved org names a different one", () => {
  const sole = [{ device_id: "d1", org_id: "org-a" }];
  assert.deepEqual(pickResumeCandidates(sole, { orgId: "org-z" }), { status: "ok", candidates: sole });
  assert.deepEqual(pickResumeCandidates(sole, { dataOrigin: "https://nowhere.example" }), { status: "ok", candidates: sole });
});

test("pickResumeCandidates: with no hint, exactly one organization is used; more than one is ambiguous", () => {
  const sole = [{ device_id: "d1", org_id: "org-a" }];
  assert.deepEqual(pickResumeCandidates(sole, {}), { status: "ok", candidates: sole });
  const twoRowsOneOrg = [{ device_id: "dead", org_id: "org-a" }, { device_id: "live", org_id: "org-a" }];
  assert.deepEqual(pickResumeCandidates(twoRowsOneOrg, {}), { status: "ok", candidates: twoRowsOneOrg });
  const twoOrgs = [{ device_id: "d1", org_id: "org-a" }, { device_id: "d2", org_id: "org-b" }];
  assert.deepEqual(pickResumeCandidates(twoOrgs, {}), { status: "ambiguous", orgs: ["org-a", "org-b"] });
  assert.deepEqual(pickResumeCandidates([], {}), { status: "not_found" });
});

test("pickResumeCandidates: one organization with two live rows for the key, once a hint settles the organization", () => {
  const twoRowsOneOrg = [{ device_id: "dead", org_id: "org-a" }, { device_id: "live", org_id: "org-a" }];
  assert.deepEqual(pickResumeCandidates(twoRowsOneOrg, { orgId: "org-a" }), { status: "ok", candidates: twoRowsOneOrg });
});

function resumeFetch({ signKey, devicePub, devicesAnswer, tokenNonce = "tn", tokenFor: okDeviceId, rateLimitFirst = 0, retryAfter = 1 }) {
  let resumePosts = 0;
  return async (url, init) => {
    const body = init?.body ? JSON.parse(init.body) : {};
    if (url.endsWith("/v1/device/resume/nonce")) {
      // Strict schema: sign_key only. device_pubkey belongs in the signed request, never here.
      assert.deepEqual(Object.keys(body).sort(), ["sign_key"]);
      assert.equal(body.sign_key, signKey);
      return resp(200, { nonce: "rn", expires_in: 60 });
    }
    if (url.endsWith("/v1/device/resume")) {
      assert.equal(body.device_pubkey, devicePub);
      assert.equal(body.nonce, "rn");
      resumePosts += 1;
      if (resumePosts <= rateLimitFirst) {
        return { status: 429, json: async () => ({}), headers: { get: (h) => (h.toLowerCase() === "retry-after" ? String(retryAfter) : null) } };
      }
      return devicesAnswer.status === 404 ? resp(404, { error: "not_found" }) : resp(200, devicesAnswer);
    }
    if (url.endsWith("/v1/token/nonce")) return resp(200, { nonce: tokenNonce });
    if (url.endsWith("/v1/token")) {
      if (body.device_id !== okDeviceId) return resp(401, { error: "device_revoked" });
      return resp(200, { access_token: `tok-${body.device_id}`, expires_in: 900 });
    }
    throw new Error(`unexpected URL ${url}`);
  };
}

test("resume adopts the saved organization's device", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "dev-99", org_id: "org-a", data_origin: "https://sync.example.test" }] },
      tokenFor: "dev-99",
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" }, { fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.equal(r.device_id, "dev-99");
    assert.equal(r.data_origin, "https://sync.example.test");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, "dev-99");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: no key pair on the server is not_found, and leaves no device id recorded", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({ signKey: device.sign_pub, devicePub: device.recipient, devicesAnswer: { status: 404 } });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" }, { fetch: fetchImpl });
    assert.equal(r.status, "not_found");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, null);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: every row malformed in a 200 is bad_response (retried like transient), never a new code and never adopted", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ org_id: "org-a" }, { device_id: "", org_id: "org-b" }] },
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" },
      { fetch: fetchImpl, sleep: () => Promise.resolve(), maxWaitMs: 1 });
    assert.equal(r.status, "bad_response");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, null);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: one malformed row mixed with a valid one is still bad_response, never a silent pick of the valid row alone", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "dev-1", org_id: "org-a" }, { device_id: 7, org_id: "org-b" }] },
      tokenFor: "dev-1",
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" },
      { fetch: fetchImpl, sleep: () => Promise.resolve(), maxWaitMs: 1 });
    assert.equal(r.status, "bad_response");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, null);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: a valid, empty devices array is not_found, not bad_response", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({ signKey: device.sign_pub, devicePub: device.recipient, devicesAnswer: { devices: [] } });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" }, { fetch: fetchImpl });
    assert.equal(r.status, "not_found");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, null);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: a saved org missing from a single-organization answer is ignored, and that organization is joined", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "d1", org_id: "org-a" }] },
      tokenFor: "d1",
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-z" }, { fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.equal(r.device_id, "d1");
    assert.equal(r.org_id, "org-a");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, "d1");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: more than one organization with the saved org among them picks it, never a different one", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "d1", org_id: "org-a" }, { device_id: "d2", org_id: "org-b" }] },
      tokenFor: "d2",
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-b" }, { fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.equal(r.device_id, "d2");
    assert.equal(r.org_id, "org-b");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, "d2");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: no hint but exactly one organization is used, with no owner action", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "d1", org_id: "org-a" }] },
      tokenFor: "d1",
    });
    const r = await resume("https://sync.example.test", dir, {}, { fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.equal(r.device_id, "d1");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, "d1");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: no hint and more than one organization is reported, never picked, and adopts nothing", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "d1", org_id: "org-a" }, { device_id: "d2", org_id: "org-b" }] },
    });
    const r = await resume("https://sync.example.test", dir, {}, { fetch: fetchImpl });
    assert.deepEqual(r, { status: "ambiguous", orgs: ["org-a", "org-b"] });
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, null);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: a saved data origin hint picks the right organization among several", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [
        { device_id: "d1", org_id: "org-a", data_origin: "https://other.example.test" },
        { device_id: "d2", org_id: "org-b", data_origin: "https://sync.example.test" },
      ] },
      tokenFor: "d2",
    });
    const r = await resume("https://sync.example.test", dir, { dataOrigin: "https://sync.example.test" }, { fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.equal(r.device_id, "d2");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: one organization with two live rows for the key tries each at the token exchange, once the org is settled", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "dead", org_id: "org-a" }, { device_id: "live", org_id: "org-a" }] },
      tokenFor: "live",
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" }, { fetch: fetchImpl });
    assert.equal(r.status, "ok");
    assert.equal(r.device_id, "live");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, "live");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: every candidate's token exchange fails leaves this install exactly as unapproved as before", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "dead1", org_id: "org-a" }, { device_id: "dead2", org_id: "org-a" }] },
      tokenFor: "nobody",
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" }, { fetch: fetchImpl });
    assert.equal(r.status, "device_revoked");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, null);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: a rate-limited answer is retried, not turned into a new approval", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    const fetchImpl = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "dev-1", org_id: "org-a" }] },
      tokenFor: "dev-1", rateLimitFirst: 2, retryAfter: 0,
    });
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" }, { fetch: fetchImpl, sleep: () => Promise.resolve() });
    assert.equal(r.status, "ok");
    assert.equal(r.device_id, "dev-1");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resume: a rate limit that never clears within the bound is reported as rate_limited, not a new approval, with no second request", async () => {
  const dir = install();
  try {
    const device = ensureDevice(dir);
    let calls = 0;
    const base = resumeFetch({
      signKey: device.sign_pub, devicePub: device.recipient,
      devicesAnswer: { devices: [{ device_id: "dev-1", org_id: "org-a" }] },
      rateLimitFirst: 1000, retryAfter: 100,
    });
    const fetchImpl = async (url, init) => {
      if (url.endsWith("/v1/device/resume")) calls += 1;
      return base(url, init);
    };
    const r = await resume("https://sync.example.test", dir, { orgId: "org-a" },
      { fetch: fetchImpl, sleep: () => Promise.resolve(), maxWaitMs: 10 });
    assert.equal(r.status, "rate_limited");
    assert.equal(infoFor(dir, "https://sync.example.test").device_id, null);
    // The server's own wait (100s) already exceeds the one call's 10ms bound: reported at
    // once, with no second request spent waiting out part of a wait it could never use.
    assert.equal(calls, 1);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a wait the server asked of the old credential does not stop the first token after a new approval", async () => {
  const dir = install();
  const origin = "https://sync.example.test";
  try {
    ensureDevice(dir);
    const ok = async (url) => url.endsWith("/nonce") ? resp(200, { nonce: "n" })
      : resp(200, { access_token: "t", expires_in: 900, expires_at: new Date(Date.now() + 900_000).toISOString() });
    await adopt(origin, dir, "dev-1", "first", { fetch: ok });
    const limited = async () => ({ status: 429, json: async () => ({}), headers: { get: (h) => (h.toLowerCase() === "retry-after" ? "3600" : null) } });
    assert.equal((await tokenFor(origin, dir, { force: true, nonce: "n", fetch: limited })).status, "rate_limited");
    // Inside the wait, the old credential asks nothing.
    assert.equal((await tokenFor(origin, dir, { force: true, fetch: ok })).status, "rate_limited");
    // The owner approves again: the new credential's first token is bought.
    const r = await adopt(origin, dir, "dev-1", "fresh", { fetch: ok });
    assert.equal(r.status, "ok");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
