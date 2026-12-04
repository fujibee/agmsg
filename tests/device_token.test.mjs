import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createPrivateKey, createPublicKey, verify } from "node:crypto";
import {
  adopt, audienceOf, codeBody, ensureDevice, grantAddBody, infoFor, signEpoch, signGrantAdd,
  signNonce, tokenFor, writeCurlConfig,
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
