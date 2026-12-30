// The engine's data requests carry the device's access token, retry once on an
// expired one, and never go out unauthenticated when the device's own key is
// unusable.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import http from "node:http";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { adopt, ensureDevice } from "../scripts/internal/device-token.mjs";
import { confirmTeamWithCredential, health, request } from "../scripts/internal/remote-sync.mjs";

const SERVER_ID = "srv-1";
const TEAM_ID = "team-1";

async function withServer(handler, run) {
  const seen = [];
  const server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (d) => { body += d; });
    req.on("end", () => handler(req, body, res, seen));
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const origin = `http://127.0.0.1:${server.address().port}`;
  try { await run(origin, seen); } finally { server.close(); }
}

function json(res, status, body) {
  res.writeHead(status, { "content-type": "application/json", "agmsg-protocol-version": "1" });
  res.end(JSON.stringify(body));
}

function config(origin) {
  return { server_url: origin, remote_team_id: TEAM_ID, server_instance_id: SERVER_ID };
}

function approved(origin) {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-engine-bearer-"));
  process.env.AGMSG_SYNC_CONNECTION_DIR = dir;
  ensureDevice(dir);
  return dir;
}

function tokenReply(n) {
  return { access_token: `tok${n}`, expires_in: 900, expires_at: new Date(Date.now() + 900_000).toISOString() };
}

test("a data request carries Bearer and the team header, and an expired token is replaced once", async () => {
  let issued = 0;
  let dir;
  await withServer((req, body, res, seen) => {
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: `n${issued}` });
    if (req.url === "/v1/token") { issued += 1; return json(res, 200, tokenReply(issued)); }
    seen.push({ auth: req.headers.authorization, team: req.headers["agmsg-team-id"] });
    if (seen.length === 1) {
      return json(res, 401, { error: { code: "token_expired", details: {} } });
    }
    return json(res, 200, { protocol_version: 1, server_instance_id: SERVER_ID, team_id: TEAM_ID, ok: true });
  }, async (origin, seen) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0");
    const answer = await request(config(origin), "/v1/members");
    assert.equal(answer.ok, true);
    assert.equal(seen.length, 2, "one retry, no more");
    assert.match(seen[0].auth, /^Bearer tok1$/u);
    assert.match(seen[1].auth, /^Bearer tok2$/u, "the retry carries a new token");
    assert.equal(seen[1].team, TEAM_ID);
  });
  rmSync(dir, { recursive: true, force: true });
});

test("a message push: 401, a fresh token, the first connection with it cut, then stored once on the server", async () => {
  // The whole point of a shared try budget across the 401 refresh: the connection cut on the
  // fresh-token attempt still gets a retry, not just the bare single try a naive "budget 1"
  // would have left it.
  let issued = 0;
  let deliveries = 0;
  const stored = new Set();
  let dir;
  await withServer((req, body, res, seen) => {
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: `n${issued}` });
    if (req.url === "/v1/token") { issued += 1; return json(res, 200, tokenReply(issued)); }
    seen.push({ auth: req.headers.authorization });
    if (seen.length === 1) return json(res, 401, { error: { code: "token_expired", details: {} } });
    deliveries += 1;
    const { messages } = JSON.parse(body);
    const isRepeat = messages.every((message) => stored.has(message.id));
    for (const message of messages) stored.add(message.id);
    if (!isRepeat && deliveries === 1) { req.socket.destroy(); return; } // the first attempt with the fresh token is cut, before any answer
    return json(res, 200, { protocol_version: 1, server_instance_id: SERVER_ID, team_id: TEAM_ID, disposition: isRepeat ? "duplicate" : "stored" });
  }, async (origin, seen) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0");
    const body = JSON.stringify({ messages: [{ id: "msg-1", envelope: { v: 1 } }] });
    const answer = await request(config(origin), "/v1/messages", {
      method: "POST", safeToRepeat: true, body, headers: { "content-type": "application/json" },
    });
    assert.equal(answer.disposition, "duplicate", "the retry's own answer says the server already has it");
    assert.equal(stored.size, 1, "the message exists once on the server, not twice");
    assert.equal(seen.length, 3, "the 401, the cut fresh-token attempt, and its retry");
  });
  rmSync(dir, { recursive: true, force: true });
});

test("a corrupt signing key stops the request: nothing is sent to the data route", async () => {
  let dir;
  await withServer((req, body, res, seen) => {
    seen.push(req.url);
    json(res, 401, { error: { code: "unauthenticated" } });
  }, async (origin, seen) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0", { fetch: async () => ({ status: 401, json: async () => ({ error: "device_revoked" }) }) });
    // an unusable key file; the device is still the approved one for this server
    writeFileSync(join(dir, "run", "device", "sign.key"), "not a key\n", { mode: 0o600 });
    writeFileSync(join(dir, "run", "device", "device.json"),
      JSON.stringify({ devices: { [origin]: "dev-1" } }), { mode: 0o600 });
    await assert.rejects(() => request(config(origin), "/v1/members"), (error) => {
      assert.equal(error.code, "device_key_unusable");
      assert.equal(error.retryable, false);
      assert.doesNotMatch(error.message, /not a key/u);
      return true;
    });
    assert.deepEqual(seen, [], "no request reached the server");
  });
  rmSync(dir, { recursive: true, force: true });
});

test("an install with no device for the server sends no credential", async () => {
  let dir;
  await withServer((req, body, res, seen) => {
    seen.push(req.headers.authorization ?? null);
    json(res, 200, { protocol_version: 1, server_instance_id: SERVER_ID, team_id: TEAM_ID, ok: true });
  }, async (origin, seen) => {
    dir = approved(origin);
    await request(config(origin), "/v1/members");
    assert.deepEqual(seen, [null]);
  });
  rmSync(dir, { recursive: true, force: true });
});

test("a replaced device is a non-retryable stop: nothing is sent to the data route", async () => {
  let dir;
  await withServer((req, body, res, seen) => {
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: "n0" });
    if (req.url === "/v1/token") return json(res, 401, { error: { code: "device_replaced" } });
    seen.push(req.url);
    json(res, 200, { protocol_version: 1, server_instance_id: SERVER_ID, team_id: TEAM_ID, ok: true });
  }, async (origin, seen) => {
    dir = approved(origin);
    // A device already on record for this origin, with no cached token: the
    // first /v1/members read must buy one, so the refusal is hit directly.
    writeFileSync(join(dir, "run", "device", "device.json"),
      JSON.stringify({ devices: { [origin]: "dev-1" } }), { mode: 0o600 });
    await assert.rejects(() => request(config(origin), "/v1/members"), (error) => {
      assert.equal(error.code, "device_replaced");
      assert.equal(error.authStop, true);
      assert.equal(error.retryable, false);
      assert.match(error.message, /signed in again elsewhere or reinstalled/u);
      return true;
    });
    assert.deepEqual(seen, [], "no request reached the data route");
  });
  rmSync(dir, { recursive: true, force: true });
});

test("broken device metadata stops the request: nothing is sent to the data route", async () => {
  let dir;
  await withServer((req, body, res, seen) => {
    seen.push(req.url);
    json(res, 401, { error: { code: "unauthenticated" } });
  }, async (origin, seen) => {
    dir = approved(origin);
    writeFileSync(join(dir, "run", "device", "device.json"), "{broken-metadata", { mode: 0o600 });
    await assert.rejects(() => request(config(origin), "/v1/members"), (error) => {
      assert.equal(error.code, "device_key_unusable");
      assert.doesNotMatch(error.message, /broken-metadata/u);
      return true;
    });
    assert.deepEqual(seen, []);
  });
  rmSync(dir, { recursive: true, force: true });
});

const HEALTH = { status: "ok", database: "ok", server_instance_id: SERVER_ID };

test("a silent health answer is confirmed by an authenticated team read, and only for this machine's device", async () => {
  let dir;
  await withServer((req, body, res, seen) => {
    seen.push({ url: req.url, auth: req.headers.authorization ?? null });
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: "n" });
    if (req.url === "/v1/token") return json(res, 200, tokenReply(1));
    return json(res, 200, { protocol_version: 1, server_instance_id: SERVER_ID, team_id: TEAM_ID });
  }, async (origin, seen) => {
    // no device for this server: nothing is confirmed, and no read is made
    dir = approved(origin);
    const without = await confirmTeamWithCredential(origin, TEAM_ID, { ...HEALTH });
    assert.equal(without.team_id, undefined);
    assert.deepEqual(seen, []);
    // with a device: confirmed by /v1/capabilities carrying Bearer, then remembered
    await adopt(origin, dir, "dev-1", "n0");
    seen.length = 0;
    const confirmed = await confirmTeamWithCredential(origin, TEAM_ID, { ...HEALTH });
    assert.equal(confirmed.team_id, TEAM_ID);
    assert.equal(seen.filter((r) => r.url === "/v1/capabilities").length, 1);
    assert.match(seen.find((r) => r.url === "/v1/capabilities").auth, /^Bearer /u);
    await confirmTeamWithCredential(origin, TEAM_ID, { ...HEALTH });
    assert.equal(seen.filter((r) => r.url === "/v1/capabilities").length, 1, "the second ask is served from memory");
    // a body that already names the team is passed through untouched
    assert.equal((await confirmTeamWithCredential(origin, "other", { ...HEALTH, team_id: "x" })).team_id, "x");
  });
  rmSync(dir, { recursive: true, force: true });
});

test("a team read that names another team does not confirm the team", async () => {
  let dir;
  await withServer((req, body, res) => {
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: "n" });
    if (req.url === "/v1/token") return json(res, 200, tokenReply(1));
    return json(res, 200, { protocol_version: 1, server_instance_id: SERVER_ID, team_id: TEAM_ID });
  }, async (origin) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0");
    await assert.rejects(() => confirmTeamWithCredential(origin, "some-other-team", { ...HEALTH }),
      /binding mismatch/u);
  });
  rmSync(dir, { recursive: true, force: true });
});

test("health: a 401 on a still-cached token is exchanged once, and a removed machine says it was removed", async () => {
  let issued = 0;
  let dir;
  await withServer((req, body, res, seen) => {
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: `n${issued}` });
    if (req.url === "/v1/token") {
      issued += 1;
      // the first exchange (adopt) buys tok1; after the reset the exchange says why
      return issued === 1 ? json(res, 200, tokenReply(1)) : json(res, 401, { error: { code: "device_revoked" } });
    }
    seen.push({ url: req.url, auth: req.headers.authorization ?? null });
    // a hosted gateway answers a revoked token with a bare "unauthenticated"
    return json(res, 401, { error: { code: "unauthenticated" } });
  }, async (origin, seen) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0");
    await assert.rejects(() => health(origin, TEAM_ID), (error) => {
      assert.equal(error.code, "device_revoked");
      assert.equal(error.authStop, true);
      assert.equal(error.retryable, false);
      assert.match(error.message, /this machine was removed from the account/u);
      assert.doesNotMatch(error.message, /unavailable or unbound/u);
      return true;
    });
    assert.equal(seen.length, 1, "the refused exchange sends nothing more to health");
    assert.equal(issued, 2, "one forced exchange, no loop");
  });
  rmSync(dir, { recursive: true, force: true });
});

test("health: Agmsg-Team-Mode rides with Agmsg-Team-ID when the caller has one, and is absent when it does not", async () => {
  let dir;
  let lastHeaders;
  await withServer((req, body, res) => {
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: "n0" });
    if (req.url === "/v1/token") return json(res, 200, tokenReply(1));
    lastHeaders = req.headers;
    return json(res, 200, { ...HEALTH, server_instance_id: "0190f0c8-7a2b-7c3d-8e4f-0123456789ab", team_id: TEAM_ID });
  }, async (origin) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0");
    await health(origin, TEAM_ID, "own");
    assert.equal(lastHeaders["agmsg-team-id"], TEAM_ID);
    assert.equal(lastHeaders["agmsg-team-mode"], "own");
    await health(origin, TEAM_ID);
    assert.equal(lastHeaders["agmsg-team-id"], TEAM_ID);
    assert.equal("agmsg-team-mode" in lastHeaders, false);
  });
  rmSync(dir, { recursive: true, force: true });
});

test("health: an expired token is replaced once with the nonce the refusal carries", async () => {
  let issued = 0;
  let dir;
  await withServer((req, body, res, seen) => {
    if (req.url === "/v1/token/nonce") { seen.push({ url: req.url }); return json(res, 200, { nonce: `n${issued}` }); }
    if (req.url === "/v1/token") { issued += 1; return json(res, 200, tokenReply(issued)); }
    seen.push({ url: req.url, auth: req.headers.authorization ?? null });
    if (seen.filter((r) => r.url === "/v1/health").length === 1) {
      return json(res, 401, { error: { code: "token_expired", details: { nonce: "fresh-nonce", expires_in: 60 } } });
    }
    return json(res, 200, { ...HEALTH, server_instance_id: "0190f0c8-7a2b-7c3d-8e4f-0123456789ab", team_id: TEAM_ID });
  }, async (origin, seen) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0");
    seen.length = 0;
    const answer = await health(origin, TEAM_ID);
    assert.equal(answer.team_id, TEAM_ID);
    const asks = seen.filter((r) => r.url === "/v1/health");
    assert.equal(asks.length, 2, "one retry, no more");
    assert.match(asks[0].auth, /^Bearer tok1$/u);
    assert.match(asks[1].auth, /^Bearer tok2$/u);
    assert.equal(seen.filter((r) => r.url === "/v1/token/nonce").length, 0, "the refusal's nonce is used, no nonce round trip");
  });
  rmSync(dir, { recursive: true, force: true });
});

test("the final try count after a 401 is the total across both halves, not just the fresh-token phase's own count", async () => {
  let issued = 0;
  const seen = [];
  let dir;
  await withServer((req, body, res, _seen) => {
    if (req.url === "/v1/token/nonce") return json(res, 200, { nonce: `n${issued}` });
    if (req.url === "/v1/token") { issued += 1; return json(res, 200, tokenReply(issued)); }
    seen.push(req.headers.authorization);
    if (seen.length === 1) { req.socket.destroy(); return; } // connection-level cut, before the 401
    if (seen.length === 2) return json(res, 401, { error: { code: "token_expired", details: {} } });
    req.socket.destroy(); // every attempt with the fresh token is cut too, until the budget runs out
  }, async (origin) => {
    dir = approved(origin);
    await adopt(origin, dir, "dev-1", "n0");
    await assert.rejects(request(config(origin), "/v1/members"), (error) => {
      assert.equal(error.tries, 3, "1 cut before the 401, plus 2 cuts spent on the fresh-token phase's own budget of 2");
      return true;
    });
  });
  rmSync(dir, { recursive: true, force: true });
});
