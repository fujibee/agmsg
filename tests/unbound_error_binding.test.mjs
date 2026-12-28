// An error answer to an unbound request (the account key, a team's device list) is not checked
// against the team binding unless it claims an identity; when a binding check fails on an error
// answer, the error names the server's status and code; and on agmsg cloud an account with no key
// yet is a stop for a new registration, with nothing sent.

import assert from "node:assert/strict";
import http from "node:http";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { escrowEpochBodyV2, readAccountKey, readTeamDevices, request, requestUnbound } from "../scripts/internal/remote-sync.mjs";
import { ensureDevice, recordDataPlane } from "../scripts/internal/device-token.mjs";

const SERVER_ID = "018f3f7e-0000-7000-8000-000000000000";
const TEAM_ID = "018f3f7e-0000-7000-8000-000000000001";
const OTHER_SERVER_ID = "018f3f7e-0000-7000-8000-000000000099";
const RECIPIENT = `age1${"q".repeat(58)}`;

// A stub that answers by route and records what it was sent.
async function stub(t, answers) {
  const seen = [];
  const server = http.createServer((req, res) => {
    seen.push(`${req.method} ${req.url}`);
    const [status, body] = answers[req.url] ?? [404, { protocol_version: 1, error: { code: "not_found" } }];
    res.writeHead(status, { "Content-Type": "application/json", "Agmsg-Protocol-Version": "1" });
    res.end(JSON.stringify(body));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(async () => { server.closeAllConnections(); await new Promise((resolve) => server.close(resolve)); });
  return { url: `http://127.0.0.1:${server.address().port}`, seen };
}

const bindingFor = (url) => ({
  local_team: "fixture", server_url: url, remote_team_id: TEAM_ID, server_instance_id: SERVER_ID, protocol_version: 1,
});

// The real no-key answer: this team's id, no server_instance_id.
const NO_KEY = [404, { protocol_version: 1, team_id: TEAM_ID, e2ee_team: false, error: { code: "no_account_key", message: "this account has no key" } }];
// The older shape (no team named at all) is still not a mismatch.
const NO_KEY_BARE = [404, { protocol_version: 1, error: { code: "no_account_key" } }];

test("an unbound 404 no_account_key with a protocol_version and no identity reaches readAccountKey and is null", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": NO_KEY });
  assert.equal(await readAccountKey(bindingFor(url), undefined, { splitHost: true }), null);
  assert.equal(await readAccountKey(bindingFor(url)), null);
});

test("a bound request with the same 404 body still refuses, and the error names the status and the code", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": NO_KEY });
  await assert.rejects(request(bindingFor(url), "/v1/account/key"), (error) => {
    assert.match(error.message, /^HTTP 404 no_account_key, and the reply does not name this team's server$/u);
    assert.equal(error.replyStatus, 404);
    assert.equal(error.replyCode, "no_account_key");
    assert.equal(error.code, "binding-mismatch", "callers act on `code`; the server's own code must not steer them");
    assert.equal(error.body, undefined);
    assert.equal(error.status, undefined, "not `status`: that decides a retry");
    assert.equal(error.httpStatus, undefined, "not `httpStatus`: a caller reads that as a refused address");
    return true;
  });
});

test("an unbound error that claims another server_instance_id is still refused, with its status and code named", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": [404, { protocol_version: 1, server_instance_id: OTHER_SERVER_ID, error: { code: "no_account_key" } }] });
  await assert.rejects(requestUnbound(bindingFor(url), "/v1/account/key"), /^Error: HTTP 404 no_account_key, and the reply does not name this team's server$/u);
  await assert.rejects(readAccountKey(bindingFor(url), undefined, { splitHost: true }), /HTTP 404 no_account_key/u);
});

test("an unbound error that claims another team_id is still refused", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": [403, { protocol_version: 1, team_id: "018f3f7e-0000-7000-8000-0000000000aa", error: { code: "forbidden" } }] });
  await assert.rejects(requestUnbound(bindingFor(url), "/v1/account/key"), /HTTP 403 forbidden, and the reply does not name this team's server/u);
});

test("an OK answer that fails the binding keeps the existing message", async (t) => {
  const { url } = await stub(t, { "/v1/messages": [200, { protocol_version: 1, server_instance_id: OTHER_SERVER_ID, team_id: TEAM_ID }] });
  await assert.rejects(request(bindingFor(url), "/v1/messages"), /^Error: server\/team binding mismatch$/u);
});

test("an unbound 404 for the device list reaches its caller with status and body (it is no longer a binding mismatch)", async (t) => {
  const { url } = await stub(t, { [`/v1/teams/${TEAM_ID}/devices`]: [404, { protocol_version: 1, error: { code: "not_found" } }] });
  await assert.rejects(readTeamDevices(bindingFor(url)), (error) => {
    assert.match(error.message, /^HTTP 404 not_found/u);
    assert.equal(error.status, 404);
    return true;
  });
});

// A connected team in a throwaway install, its endpoint the stub; `cloud` records the api/data pair
// that makes the server a split host (what an agmsg cloud host is).
function install(url, { cloud }) {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-no-key-"));
  mkdirSync(join(dir, "teams", "fixture"), { recursive: true });
  writeFileSync(join(dir, "teams", "fixture", "config.json"), JSON.stringify({
    name: "fixture",
    remote_binding: {
      endpoint: url, server_instance_id: SERVER_ID, remote_team_id: TEAM_ID, protocol_version: 1,
      connected_at: "2026-12-28T00:00:00.000Z", disconnected_at: null, capabilities: { write_allowed_ciphers: ["none"] },
    },
  }));
  ensureDevice(dir);
  if (cloud) recordDataPlane(dir, url, url);
  return dir;
}

// What the registration builds for this connected team: the body text, "v1"/"v2" for a probe, or
// the error that stopped it. The key read is the first thing it does.
async function body(dir, { probe = false, requireKey = false } = {}) {
  const previous = { dir: process.env.AGMSG_SYNC_CONNECTION_DIR, storage: process.env.AGMSG_SYNC_STORAGE_DIR };
  process.env.AGMSG_SYNC_CONNECTION_DIR = dir;
  process.env.AGMSG_SYNC_STORAGE_DIR = join(dir, "storage");
  try {
    const value = await escrowEpochBodyV2({ "team-id": TEAM_ID }, "fixture", 1, { probe, requireKey });
    return { out: value === null ? "v1" : value };
  } catch (error) { return { error };
  } finally {
    if (previous.dir === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR; else process.env.AGMSG_SYNC_CONNECTION_DIR = previous.dir;
    if (previous.storage === undefined) delete process.env.AGMSG_SYNC_STORAGE_DIR; else process.env.AGMSG_SYNC_STORAGE_DIR = previous.storage;
  }
}

test("agmsg cloud, an account with no key: the registration body is a stop and nothing is posted", async (t) => {
  const { url, seen } = await stub(t, { "/v1/account/key": NO_KEY });
  const dir = install(url, { cloud: true });
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const result = await body(dir, { requireKey: true });
  assert.equal(result.error?.code, "no_account_key_cloud");
  assert.equal(result.out, undefined, "no body was built");
  assert.deepEqual(seen, ["GET /v1/account/key"], "only the key was asked; no registration body was built or sent");
});

test("agmsg cloud, an account with no key, for a team the server already holds a key for: today's v1 repeat check, not a stop", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": NO_KEY });
  const dir = install(url, { cloud: true });
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const result = await body(dir);
  assert.equal(result.error, undefined);
  assert.equal(result.out, "v1");
});

test("agmsg cloud, an account with no key: a probe still just says which body applies", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": NO_KEY });
  const dir = install(url, { cloud: true });
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const result = await body(dir, { probe: true });
  assert.equal(result.error, undefined);
  assert.equal(result.out, "v1");
});

test("agmsg cloud, an account that has a key: the same connect proceeds with the v2 form", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": [200, { protocol_version: 1, account_key_version: 3, account_pub: RECIPIENT }] });
  const dir = install(url, { cloud: true });
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const result = await body(dir, { probe: true });
  assert.equal(result.error, undefined);
  assert.equal(result.out, "v2");
});

test("a self-hosted server whose account has no key keeps today's path (the v1 body), not a stop", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": NO_KEY });
  const dir = install(url, { cloud: false });
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const result = await body(dir, { probe: true });
  assert.equal(result.error, undefined);
  assert.equal(result.out, "v1");
  const real = await body(dir);
  assert.equal(real.out, "v1", "the registration goes on with the v1 body, not the cloud stop");
});

test("a self-hosted server with no /v1/account/key route at all keeps today's path", async (t) => {
  const { url } = await stub(t, {});
  const dir = install(url, { cloud: false });
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const result = await body(dir, { probe: true });
  assert.equal(result.error, undefined);
  assert.equal(result.out, "v1");
});

test("a bound read-state 413 read-state-limit-exceeded that claims another server is refused without a `code` a caller could act on", async (t) => {
  const { url } = await stub(t, { "/v1/read-state": [413, { protocol_version: 1, server_instance_id: OTHER_SERVER_ID, team_id: TEAM_ID, error: { code: "read-state-limit-exceeded" } }] });
  await assert.rejects(request(bindingFor(url), "/v1/read-state", { method: "POST", body: "{}" }), (error) => {
    assert.equal(error.code, "binding-mismatch");
    assert.equal(error.status, undefined);
    assert.equal(error.replyCode, "read-state-limit-exceeded");
    return true;
  });
});

test("an unbound 404 no_account_key with no identity at all is also null", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": NO_KEY_BARE });
  assert.equal(await readAccountKey(bindingFor(url), undefined, { splitHost: true }), null);
});

test("an unbound 404 no_account_key naming another team is refused", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": [404, { ...NO_KEY[1], team_id: "018f3f7e-0000-7000-8000-0000000000aa" }] });
  await assert.rejects(readAccountKey(bindingFor(url), undefined, { splitHost: true }), /binding mismatch|does not name this team/);
});
