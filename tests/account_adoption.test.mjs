import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { adopt, ensureDevice, forgetDevice, infoFor, recordDataPlane, resume } from "../scripts/internal/device-token.mjs";
import { createKeyFile } from "../scripts/internal/key-file.mjs";

const api = "https://api.example.test", sync = "https://sync.example.test";
const json = (body, status = 200) => new Response(JSON.stringify(body), { status });
const token = () => json({ access_token: "opaque-test-token", expires_in: 900 });
const row = (id, org) => ({ device_id: id, org_id: org, data_origin: sync });

function snapshot(root, base = "") {
  const files = {};
  for (const entry of readdirSync(join(root, base), { withFileTypes: true })) {
    const path = join(base, entry.name);
    const mode = statSync(join(root, path)).mode & 0o777;
    if (entry.isDirectory()) {
      files[`${path}/`] = { mode };
      Object.assign(files, snapshot(root, path));
    } else files[path] = { mode, sha256: createHash("sha256").update(readFileSync(join(root, path))).digest("hex") };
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

function server(devices, { failure = null, features = ["machine-anchor"], list = null } = {}) {
  const calls = [], urls = [], tokenIds = [];
  let oldTokens = 0;
  const fetch = async (url, request = {}) => {
    const path = new URL(url).pathname;
    calls.push(path);
    urls.push(url);
    if (path === "/v1/health") return failure === "health" ? json({}, 503) : json({ features });
    if (path === "/v1/devices") {
      assert.equal(new URL(url).origin, api);
      assert.equal(request.headers.authorization, "Bearer opaque-test-token");
      assert.equal(request.redirect, "error");
      if (failure === "list_missing") return json({}, 404);
      if (failure === "list_down") return json({}, 503);
      if (failure === "list_unauthorized") return json({}, 401);
      if (failure === "list_limited") return json({}, 429);
      const oldOrg = devices.find((device) => device.device_id === "old")?.org_id ?? "org-a";
      return json({ devices: list ?? devices.filter((device) => device.org_id === oldOrg).map((device) =>
        ({ id: device.device_id, thisMachine: device.device_id === "old" })) });
    }
    if (path === "/v1/device/resume/nonce") return json({ nonce: "resume-nonce" });
    if (path === "/v1/device/resume") {
      if (failure === "resume") return json({}, 503);
      if (failure === "not_found") return json({}, 404);
      return json({ devices });
    }
    if (path === "/v1/token") {
      const body = JSON.parse(request.body);
      tokenIds.push(body.device_id);
      if (body.device_id === "old" && ["not_found", "old_revoked"].includes(failure)) {
        return json({ error: "device_revoked" }, 401);
      }
      if (body.device_id === "old" && ["old_unauthenticated", "old_unauthenticated_then_down"].includes(failure)) {
        oldTokens++;
        return failure === "old_unauthenticated_then_down" && oldTokens > 1
          ? json({}, 503) : json({ error: "unauthenticated" }, 401);
      }
      return token();
    }
    if (path === "/v1/token/nonce") return json({ nonce: "token-nonce" });
    throw new Error(`unexpected fixture request ${path}`);
  };
  return { fetch, calls, urls, tokenIds };
}

test("another-org adoption changes no file and buys no candidate token", async () => fixture(async (dir) => {
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  const result = await adopt(api, dir, "new", "candidate", mock);
  assert.equal(result.status, "account_mismatch");
  assert.equal(result.unchanged, true);
  assert.match(result.message, /Nothing was changed/);
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.tokenIds, ["old"]);
  assert.equal(mock.calls.includes("/v1/device/resume"), false);
}));

test("an older partial logout cannot bypass the sync-address device", async () => fixture(async (dir) => {
  forgetDevice(dir, api);
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  assert.equal(infoFor(dir, api).device_id, null);
  assert.equal(infoFor(dir, sync).device_id, "old");
  assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "account_mismatch");
  assert.deepEqual(snapshot(dir), before);
}));

test("an API-only held device still obtains the old sync-audience token", async () => fixture(async (dir) => {
  forgetDevice(dir, sync);
  const before = snapshot(dir), mock = server([row("old", "org-a")]);
  assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "account_mismatch");
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.urls.filter((url) => url.endsWith("/v1/token")), [`${sync}/v1/token`]);
}));

for (const [label, devices, options] of [
  ["same org", [row("old", "org-a"), row("new", "org-a")], {}],
  ["old device is explicitly revoked", [row("new", "org-b")], { failure: "old_revoked" }],
  ["server explicitly says no live device", [], { failure: "not_found" }],
  ["OSS 200 thisMachine list without the new id", [row("old", "org-a")], { features: ["device-approval"] }],
  ["older server without device list", [], { failure: "list_missing" }],
]) {
  test(`${label} keeps existing adoption behavior`, async () => fixture(async (dir) => {
    const result = await adopt(api, dir, "new", "candidate", server(devices, options));
    assert.equal(result.status, "ok");
    assert.equal(infoFor(dir, api).device_id, "new");
  }));
}

for (const [label, devices, options] of [
  ["device list unavailable", [], { failure: "list_down" }],
  ["health unavailable", [], { failure: "health" }],
  ["missing feature list", [], { features: null }],
  ["device list unauthorized", [], { failure: "list_unauthorized" }],
  ["device list rate limited", [], { failure: "list_limited" }],
  ["empty device list", [], {}],
  ["malformed row", [], { list: [{ id: "old", thisMachine: true }, {}] }],
  ["row missing caller flag", [], { list: [{ id: "old", thisMachine: true }, { id: "new" }] }],
  ["duplicate device id", [], { list: [{ id: "old", thisMachine: true }, { id: "old", thisMachine: false }] }],
  ["multiple caller rows", [], { list: [{ id: "old", thisMachine: true }, { id: "new", thisMachine: true }] }],
  ["list without authenticated caller", [], { list: [{ id: "new", thisMachine: false }] }],
]) {
  test(`${label} refuses without changing files`, async () => fixture(async (dir) => {
    const before = snapshot(dir), mock = server(devices, options);
    const result = await adopt(api, dir, "new", "candidate", mock);
    assert.equal(result.status, "account_check_unavailable");
    assert.equal(result.unchanged, true);
    assert.deepEqual(snapshot(dir), before);
    assert.deepEqual(mock.tokenIds, options.failure === "health" || options.features === null ? [] : ["old"]);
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
  assert.deepEqual(mock.calls, ["/v1/device/resume/nonce", "/v1/device/resume", "/v1/health", "/v1/token/nonce", "/v1/token", "/v1/devices"]);
}));

test("resume checks a renewed same-org candidate against the old device list", async () => fixture(async (dir) => {
  const mock = server([row("new", "org-a"), row("old", "org-a")]);
  const result = await resume(api, dir, {}, mock);
  assert.equal(result.status, "ok");
  assert.equal(result.device_id, "new");
  assert.deepEqual(mock.calls, ["/v1/device/resume/nonce", "/v1/device/resume", "/v1/health", "/v1/token/nonce", "/v1/token", "/v1/devices", "/v1/token/nonce", "/v1/token"]);
}));

test("an unproven live old device absent from resume still refuses another account", async () => fixture(async (dir) => {
  const before = snapshot(dir), mock = server([row("new", "org-b")], { list: [{ id: "old", thisMachine: true }] });
  const result = await adopt(api, dir, "new", "candidate", mock);
  assert.equal(result.status, "account_mismatch");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
}));

test("an unproven old device permits a same-account candidate before its first token", async () => fixture(async (dir) => {
  const mock = server([row("new", "org-a")], { list: [
    { id: "old", thisMachine: true }, { id: "new", thisMachine: false },
  ] });
  assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "ok");
  assert.deepEqual(mock.tokenIds, ["old", "new"]);
  assert.equal(mock.calls.includes("/v1/device/resume"), false);
}));

test("adopting the already held id makes no account lookup", async () => fixture(async (dir) => {
  const mock = server([], { failure: "health" });
  assert.equal((await adopt(api, dir, "old", "candidate", mock)).status, "ok");
  assert.deepEqual(mock.calls, ["/v1/token"]);
}));

test("a new approval API hint cannot receive the old account bearer", async () => fixture(async (dir) => {
  const before = snapshot(dir), mock = server([row("old", "org-a")]);
  const result = await adopt("https://new-approval.test", dir, "new", "candidate", {
    ...mock, apiOrigin: "https://new-approval.test", dataOrigin: sync,
  });
  assert.equal(result.status, "account_mismatch");
  assert.deepEqual(snapshot(dir), before);
  assert.equal(mock.urls.find((url) => url.endsWith("/v1/devices")), `${api}/v1/devices`);
  assert.deepEqual(mock.tokenIds, ["old"]);
}));

test("a new approval health response cannot reclassify an existing cloud service", async () => fixture(async (dir) => {
  const before = snapshot(dir), mock = server([row("old", "org-a")]);
  const fetch = async (url, request) => {
    if (new URL(url).origin === "https://new-approval.test" && new URL(url).pathname === "/v1/health") {
      return json({ features: [] });
    }
    return mock.fetch(url, request);
  };
  const result = await adopt("https://new-approval.test", dir, "new", "candidate", {
    fetch, apiOrigin: "https://new-approval.test", dataOrigin: sync,
  });
  assert.equal(result.status, "account_mismatch");
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.tokenIds, ["old"]);
  assert.equal(mock.urls.find((url) => url.endsWith("/v1/health")), `${api}/v1/health`);
}));

test("a new cloud health hint cannot reclassify the recorded OSS service", async () => fixture(async (dir) => {
  const mock = server([row("old", "org-a")], { features: [] });
  const fetch = async (url, request) => {
    if (new URL(url).origin === "https://new-approval.test" && new URL(url).pathname === "/v1/health") {
      return json({ features: ["machine-anchor"] });
    }
    return mock.fetch(url, request);
  };
  const result = await adopt("https://new-approval.test", dir, "new", "candidate", {
    fetch, apiOrigin: "https://new-approval.test", dataOrigin: sync,
  });
  assert.equal(result.status, "ok");
  assert.deepEqual(mock.tokenIds, ["new"]);
  assert.equal(mock.urls.find((url) => url.endsWith("/v1/health")), `${api}/v1/health`);
}));

test("an unreadable recorded health never falls back to the new approval health", async () => fixture(async (dir) => {
  const before = snapshot(dir), mock = server([], { failure: "health" });
  const fetch = async (url, request) => {
    if (new URL(url).origin === "https://new-approval.test" && new URL(url).pathname === "/v1/health") {
      return json({ features: [] });
    }
    return mock.fetch(url, request);
  };
  const result = await adopt("https://new-approval.test", dir, "new", "candidate", {
    fetch, apiOrigin: "https://new-approval.test", dataOrigin: sync,
  });
  assert.equal(result.status, "account_check_unavailable");
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.tokenIds, []);
}));

for (const label of ["old device row gone"]) {
  test(`${label}: two fresh unauthenticated exchanges permit replacement`, async () => fixture(async (dir) => {
    const mock = server([row("new", "org-b")], { failure: "old_unauthenticated" });
    assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "ok");
    assert.equal(infoFor(dir, api).device_id, "new");
    assert.equal(mock.calls.filter((path) => path === "/v1/token/nonce").length, 2);
    assert.deepEqual(mock.tokenIds, ["old", "old", "new"]);
    assert.deepEqual(new Set(mock.urls.filter((url) => url.endsWith("/v1/token/nonce")).map((url) => new URL(url).origin)), new Set([sync]));
  }));
}

test("a different key file permits renewal after two fresh unauthenticated checks of the old device", async () => fixture(async (dir) => {
  const before = snapshot(dir), oldPublic = ensureDevice(dir).sign_pub;
  const alternate = join(dir, "alternate-key-file.json");
  createKeyFile(alternate);
  const saved = process.env.AGMSG_KEY_FILE;
  try {
    process.env.AGMSG_KEY_FILE = alternate;
    assert.notEqual(ensureDevice(dir).sign_pub, oldPublic);
    const mock = server([row("new", "org-b")], { failure: "old_unauthenticated" });
    const result = await adopt(api, dir, "new", "candidate", mock);
    assert.equal(result.status, "ok");
    assert.equal(mock.calls.filter((path) => path === "/v1/token/nonce").length, 2);
    const after = snapshot(dir);
    assert.deepEqual(after["run/device/sign.key"], before["run/device/sign.key"]);
    assert.deepEqual(after["run/device/age.key"], before["run/device/age.key"]);
  } finally {
    if (saved === undefined) delete process.env.AGMSG_KEY_FILE;
    else process.env.AGMSG_KEY_FILE = saved;
  }
}));

test("a second old-device check failing during an outage changes nothing", async () => fixture(async (dir) => {
  const before = snapshot(dir);
  const mock = server([row("new", "org-b")], { failure: "old_unauthenticated_then_down" });
  const result = await adopt(api, dir, "new", "candidate", mock);
  assert.equal(result.status, "account_check_unavailable");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
}));

test("a sync-only legacy binding checks only its own origin when its API is unknown", async () => fixture(async (dir, config) => {
  forgetDevice(dir, api);
  const saved = JSON.parse(readFileSync(config, "utf8"));
  delete saved.remote_binding.device_endpoint;
  writeFileSync(config, JSON.stringify(saved));
  const before = snapshot(dir), mock = server([row("old", "org-a")]);
  const result = await adopt(sync, dir, "new", "candidate", mock);
  assert.equal(result.status, "account_check_unavailable");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.calls, ["/v1/health", "/v1/token/nonce", "/v1/token", "/v1/devices"]);
  assert.equal(new URL(mock.urls.at(-1)).origin, sync);
}));

test("an unrelated server with unusable health still adopts using only its token route", async () => fixture(async (dir) => {
  const mock = server([], { failure: "health" });
  const result = await adopt("https://other-service.test", dir, "new", "candidate", mock);
  assert.equal(result.status, "ok");
  assert.deepEqual(mock.calls, ["/v1/token"]);
  assert.equal(infoFor(dir, api).device_id, "old");
}));

test("a damaged unrelated team does not block an independent server", async () => fixture(async (dir, config) => {
  writeFileSync(config, "{");
  const mock = server([], { failure: "health" });
  assert.equal((await adopt("https://other-service.test", dir, "new", "candidate", mock)).status, "ok");
  assert.deepEqual(mock.calls, ["/v1/token"]);
}));

test("a damaged unrelated config does not block the valid connected service", async () => fixture(async (dir) => {
  mkdirSync(join(dir, "teams", "damaged"));
  writeFileSync(join(dir, "teams", "damaged", "config.json"), "{");
  const mock = server([row("old", "org-a"), row("new", "org-a")]);
  assert.equal((await adopt(api, dir, "new", "candidate", mock)).status, "ok");
}));

test("a protected resume never creates a missing age key or changes directory modes", async () => fixture(async (dir) => {
  const deviceDir = join(dir, "run", "device");
  rmSync(join(deviceDir, "age.key"));
  chmodSync(deviceDir, 0o755);
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  const result = await resume(api, dir, { orgId: "org-b" }, mock);
  assert.equal(result.status, "account_check_unavailable");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.calls, []);
}));

test("approval origins protect a legacy binding with no saved API relationship", async () => fixture(async (dir, config) => {
  forgetDevice(dir, api);
  const saved = JSON.parse(readFileSync(config, "utf8"));
  delete saved.remote_binding.device_endpoint;
  writeFileSync(config, JSON.stringify(saved));
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  const result = await adopt(api, dir, "new", "candidate", { ...mock, apiOrigin: api, dataOrigin: sync });
  assert.equal(result.status, "account_check_unavailable");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
}));

test("a legacy binding's saved data-plane mapping still finds the real API", async () => fixture(async (dir, config) => {
  const saved = JSON.parse(readFileSync(config, "utf8"));
  delete saved.remote_binding.device_endpoint;
  writeFileSync(config, JSON.stringify(saved));
  const mock = server([row("old", "org-a"), row("new", "org-b")]);
  assert.equal((await adopt(sync, dir, "new", "candidate", mock)).status, "account_mismatch");
}));

test("resume uses its verified candidate data origin to protect a wholly legacy sync-only binding", async () => fixture(async (dir, config) => {
  forgetDevice(dir, api);
  const saved = JSON.parse(readFileSync(config, "utf8"));
  delete saved.remote_binding.device_endpoint;
  writeFileSync(config, JSON.stringify(saved));
  const before = snapshot(dir), mock = server([row("old", "org-a"), row("new", "org-b")]);
  const result = await resume(api, dir, { orgId: "org-b" }, mock);
  assert.equal(result.status, "account_check_unavailable");
  assert.equal(result.unchanged, true);
  assert.deepEqual(snapshot(dir), before);
  assert.deepEqual(mock.calls, ["/v1/device/resume/nonce", "/v1/device/resume", "/v1/health", "/v1/token/nonce", "/v1/token"]);
}));
