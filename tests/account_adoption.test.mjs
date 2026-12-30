import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { adopt, ensureDevice, forgetDevice, infoFor, recordDataPlane, resume } from "../scripts/internal/device-token.mjs";

const api = "https://api.example.test", sync = "https://sync.example.test";
const json = (body, status = 200) => new Response(JSON.stringify(body), { status });
const token = () => json({ access_token: "opaque-test-token", expires_in: 900 });
const row = (id, org) => ({ device_id: id, org_id: org, data_origin: sync });

function snapshot(root, base = "") {
  const files = {};
  for (const entry of readdirSync(join(root, base), { withFileTypes: true })) {
    const path = join(base, entry.name);
    if (entry.isDirectory()) Object.assign(files, snapshot(root, path));
    else files[path] = readFileSync(join(root, path)).toString("base64");
  }
  return files;
}

async function fixture(fn) {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-account-adoption-"));
  try {
    ensureDevice(dir);
    await adopt(api, dir, "old", "initial", { fetch: token });
    await adopt(sync, dir, "old", "initial", { fetch: token });
    recordDataPlane(dir, api, sync);
    mkdirSync(join(dir, "teams", "first"), { recursive: true });
    const config = join(dir, "teams", "first", "config.json");
    writeFileSync(config, JSON.stringify({ remote_binding: {
      endpoint: sync, device_endpoint: api, remote_team_id: "first-team", disconnected_at: null,
    } }));
    writeFileSync(join(dir, "teams", "first", "messages.jsonl"), '{"body":"kept"}\n');
    await fn(dir, config);
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

function server(devices, { failure = null, features = ["device-resume"] } = {}) {
  const calls = [];
  const fetch = async (url, request = {}) => {
    const path = new URL(url).pathname;
    calls.push(path);
    if (path === "/v1/health") return failure === "health" ? json({}, 503) : json({ features });
    if (path === "/v1/device/resume/nonce") return json({ nonce: "resume-nonce" });
    if (path === "/v1/device/resume") {
      if (failure === "resume") return json({}, 503);
      if (failure === "not_found") return json({}, 404);
      return json({ devices });
    }
    if (path === "/v1/token") {
      const body = JSON.parse(request.body);
      if (body.device_id === "old" && ["not_found", "old_revoked"].includes(failure)) {
        return json({ error: "device_revoked" }, 401);
      }
      return token();
    }
    if (path === "/v1/token/nonce") return json({ nonce: "token-nonce" });
    throw new Error(`unexpected fixture request ${path}`);
  };
  return { fetch, calls };
}

test("another-org adoption changes no file and buys no candidate token", async () => fixture(async (dir) => {
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  const result = await adopt(api, dir, "new", "candidate", mock);
  assert.equal(result.status, "account_mismatch");
  assert.equal(result.unchanged, true);
  assert.match(result.message, /Nothing was changed/);
  assert.deepEqual(snapshot(dir), before);
  assert.equal(mock.calls.includes("/v1/token"), false);
}));

test("an older partial logout cannot bypass the sync-address device", async () => fixture(async (dir) => {
  forgetDevice(dir, api);
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  assert.equal(infoFor(dir, api).device_id, null);
  assert.equal(infoFor(dir, sync).device_id, "old");
  assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "account_mismatch");
  assert.deepEqual(snapshot(dir), before);
}));

for (const [label, devices, options] of [
  ["same org", [row("old", "org-a"), row("new", "org-a")], {}],
  ["old device is explicitly revoked", [row("new", "org-b")], { failure: "old_revoked" }],
  ["server explicitly says no live device", [], { failure: "not_found" }],
  ["OSS server without org-resume", [], { features: [] }],
]) {
  test(`${label} keeps existing adoption behavior`, async () => fixture(async (dir) => {
    const result = await adopt(api, dir, "new", "candidate", server(devices, options));
    assert.equal(result.status, "ok");
    assert.equal(infoFor(dir, api).device_id, "new");
  }));
}

for (const [label, devices, options] of [
  ["health unavailable", [], { failure: "health" }],
  ["resume unavailable", [], { failure: "resume" }],
  ["candidate org unknown", [row("old", "org-a")], {}],
  ["malformed row", [row("old", "org-a"), { device_id: "new" }], {}],
]) {
  test(`${label} refuses without changing files`, async () => fixture(async (dir) => {
    const before = snapshot(dir), mock = server(devices, options);
    const result = await adopt(api, dir, "new", "candidate", mock);
    assert.equal(result.status, "account_check_unavailable");
    assert.equal(result.unchanged, true);
    assert.deepEqual(snapshot(dir), before);
    assert.equal(mock.calls.includes("/v1/token"), false);
  }));
}

test("a complete logout permits a new account even while the old team's binding stays connected", async () => fixture(async (dir) => {
  forgetDevice(dir, api); forgetDevice(dir, sync);
  const mock = server([row("new", "org-b")]);
  assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "ok");
  assert.deepEqual(mock.calls, ["/v1/token"]);
}));

test("no connected team permits adoption and does not probe the org", async () => fixture(async (dir, config) => {
  const saved = JSON.parse(readFileSync(config, "utf8"));
  saved.remote_binding.disconnected_at = "2026-12-30T00:00:00Z";
  writeFileSync(config, JSON.stringify(saved));
  const mock = server([row("old", "org-a"), row("new", "org-b")]);
  assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "ok");
  assert.deepEqual(mock.calls, ["/v1/token"]);
}));

test("unreadable binding state refuses before any mutation", async () => fixture(async (dir, config) => {
  writeFileSync(config, "{");
  const before = snapshot(dir);
  const result = await adopt(api, dir, "new", "candidate", server([]));
  assert.equal(result.status, "account_check_unavailable");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
}));

test("explicit resume cannot replace the sync-only held org through a missing API record", async () => fixture(async (dir) => {
  forgetDevice(dir, api);
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  const result = await resume(api, dir, { orgId: "org-b" }, mock);
  assert.equal(result.status, "account_mismatch");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.calls, ["/v1/device/resume/nonce", "/v1/device/resume"]);
}));

test("resume of a renewed same-org device reuses its checked rows without extra network calls", async () => fixture(async (dir) => {
  const mock = server([row("new", "org-a"), row("old", "org-a")]);
  const result = await resume(api, dir, {}, mock);
  assert.equal(result.status, "ok");
  assert.equal(result.device_id, "new");
  assert.deepEqual(mock.calls, ["/v1/device/resume/nonce", "/v1/device/resume", "/v1/token/nonce", "/v1/token"]);
}));

test("absence from this key set's resume list does not mean a still-live old device was revoked", async () => fixture(async (dir) => {
  const before = snapshot(dir), mock = server([row("new", "org-b")]);
  const result = await adopt(api, dir, "new", "candidate", mock);
  assert.equal(result.status, "account_check_unavailable");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
}));
