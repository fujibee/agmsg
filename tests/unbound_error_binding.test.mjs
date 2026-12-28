// An error answer to an unbound request (the account key, a team's device list) is checked against
// the team binding only for what it names (a server_instance_id or team_id it carries must be this
// team's); when a binding check fails on an error answer, the error carries the fixed code
// binding-mismatch and keeps the server's status and code apart, for the message only.

import assert from "node:assert/strict";
import http from "node:http";
import test from "node:test";
import { readAccountKey, readTeamDevices, request, requestUnbound } from "../scripts/internal/remote-sync.mjs";

const SERVER_ID = "018f3f7e-0000-7000-8000-000000000000";
const TEAM_ID = "018f3f7e-0000-7000-8000-000000000001";
const OTHER_SERVER_ID = "018f3f7e-0000-7000-8000-000000000099";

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

test("an unbound 503 with a protocol_version and no identity reaches the caller as the server's own answer, still a stop", async (t) => {
  const { url } = await stub(t, { "/v1/account/key": [503, { protocol_version: 1, error: { code: "unavailable", message: "try again" } }] });
  await assert.rejects(readAccountKey(bindingFor(url), undefined, { splitHost: true }), (error) => {
    assert.equal(error.status, 503);
    assert.equal(error.code, "unavailable");
    return true;
  });
});
