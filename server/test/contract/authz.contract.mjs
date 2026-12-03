// HTTP-only contract for the accounts credential: device keys bound at approval,
// nonce + Ed25519 signature -> 15-minute access token, Bearer on data routes.
// The same assertions run against either server; fixture creation and every
// owner-side action are injected, never selected by host name.
import assert from "node:assert/strict";
import { generateKeyPairSync, randomBytes } from "node:crypto";
import { after, describe, it } from "node:test";
import { b64url, grantBytes, normaliseAudience, publicKeyB64url, signBytes, tokenBytes } from "./authz.bytes.mjs";

const CLIENT = "agmsg-cli";
const USER_CODE = /^[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}$/;
const CODE_KEYS = ["device_code", "user_code", "verification_uri", "expires_in", "interval"];
const RECIPIENT = /^age1[0-9a-z]{58}$/;
const NONCE = /^[A-Za-z0-9_-]{22,128}$/;

function keys(value, expected, label, optional = []) {
  assert.ok(value && typeof value === "object" && !Array.isArray(value), `${label}: expected an object`);
  assert.ok(expected.every(k => Object.hasOwn(value, k)) && Object.keys(value).every(k => expected.includes(k) || optional.includes(k)), `${label}: response keys differ`);
}
const text = (value, label) => assert.ok(typeof value === "string" && value.length > 0, `${label}: expected a nonempty string`);
function flat(response, status, code) {
  assert.equal(response.status, status, "control-plane error status");
  assert.ok(response.body && response.body.error === code, "control-plane error code differs");
}
function nested(response, status, code) {
  assert.equal(response.status, status, "data-plane error status");
  assert.ok(response.body?.error && typeof response.body.error === "object" && [code].flat().includes(response.body.error.code), "data-plane error code differs");
}
function noStore(response) {
  assert.ok(response.headers.get("cache-control")?.split(/\s*,\s*/).includes("no-store"), "response must be no-store");
}

export function defineAuthzContract({ baseUrl, fixture, requestTimeoutMs = 5000 }) {
  const origin = new URL(baseUrl).href.replace(/\/$/, "");
  text(fixture.audience, "fixture.audience");
  assert.equal(fixture.audience, normaliseAudience(fixture.audience), "fixture.audience must be the normalised origin the server answers to");
  for (const name of ["primary", "foreign"]) text(fixture.teams?.[name]?.teamId, `fixture.teams.${name}.teamId`);
  assert.notEqual(fixture.teams.primary.teamId, fixture.teams.foreign.teamId, "fixtures must contain two separately owned teams");
  for (const name of ["approveGrant", "revokeDevice", "expireDevice", "newRecipient", "dispose"]) assert.equal(typeof fixture[name], "function", `fixture.${name} is required`);
  const primaryTeam = fixture.teams.primary.teamId;
  const foreignTeam = fixture.teams.foreign.teamId;
  const secrets = [];

  async function request(path, { method = "GET", headers = {}, body } = {}) {
    let response, raw;
    try {
      response = await fetch(`${origin}${path}`, {
        method, headers: { ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
        signal: AbortSignal.timeout(requestTimeoutMs), redirect: "error",
      });
      raw = await response.text();
    } catch { throw new Error(`${method} contract request failed or timed out`); }
    let parsed;
    try { parsed = JSON.parse(raw); } catch { throw new Error(`${method} contract response is not JSON (status ${response.status})`); }
    return { status: response.status, headers: response.headers, body: parsed, raw };
  }
  const control = (path, options) => request(path, options);
  const data = (token, path, teamId, options = {}) => request(`/v1${path}`, {
    ...options,
    headers: { "agmsg-protocol-version": "1", "agmsg-team-id": teamId, ...(token ? { authorization: `Bearer ${token}` } : {}), ...options.headers },
  });
  function noEcho(response) {
    assert.ok(secrets.every(s => !response.raw.includes(s)), "response reflected a credential");
  }

  // A machine with its own keys, as the client makes them.
  async function newMachine() {
    const { privateKey } = generateKeyPairSync("ed25519");
    return { privateKey, signKey: publicKeyB64url(privateKey), recipient: await fixture.newRecipient() };
  }
  const label = () => `contract-${randomBytes(8).toString("hex")}`;
  async function issue(machine, extra = {}) {
    const response = await control("/v1/device/code", {
      method: "POST",
      body: { client_id: CLIENT, machine_name: label(), device_recipient: machine.recipient, device_sign_key: machine.signKey, ...extra },
    });
    assert.equal(response.status, 200, "device code must be issued");
    keys(response.body, CODE_KEYS, "device code", ["verification_uri_complete"]);
    assert.ok(USER_CODE.test(response.body.user_code), "user code must use the displayed Crockford form");
    assert.ok(response.body.expires_in === 900 && response.body.interval === 5, "device code timing differs");
    noStore(response);
    return response.body;
  }
  const poll = grant => control("/v1/device/token", { method: "POST", body: { device_code: grant.device_code, client_id: CLIENT } });
  // issue + owner approval + first poll: the device id and its first nonce.
  async function enroll(extra = {}, teamIds = [primaryTeam]) {
    const machine = await newMachine();
    const grant = await issue(machine, extra);
    await fixture.approveGrant({ userCode: grant.user_code, decision: "approve", teamIds });
    const response = await poll(grant);
    assert.equal(response.status, 200, "an approved grant must answer the poll");
    keys(response.body, ["device_id", "nonce"], "approved poll", ["team_ids"]);
    text(response.body.device_id, "device id");
    assert.ok(NONCE.test(response.body.nonce), "nonce shape differs");
    noStore(response);
    return { ...machine, deviceId: response.body.device_id, nonce: response.body.nonce };
  }
  const tokenRequest = (machine, { nonce, audience = fixture.audience, signedAudience = audience, deviceId = machine.deviceId, key = machine.privateKey } = {}) =>
    control("/v1/token", {
      method: "POST",
      body: { device_id: deviceId, nonce, audience, sig: signBytes(key, tokenBytes({ audience: signedAudience, deviceId, nonce })) },
    });
  const freshNonce = async machine => {
    const response = await control("/v1/token/nonce", { method: "POST", body: { device_id: machine.deviceId } });
    assert.equal(response.status, 200);
    keys(response.body, ["nonce", "expires_in"], "nonce");
    assert.ok(NONCE.test(response.body.nonce) && response.body.expires_in === 60, "nonce shape or lifetime differs");
    noStore(response);
    return response.body.nonce;
  };
  async function token(machine, nonce) {
    const response = await tokenRequest(machine, { nonce: nonce ?? await freshNonce(machine) });
    assert.equal(response.status, 200, "token must be issued for a signed live nonce");
    keys(response.body, ["access_token", "expires_in", "expires_at"], "token");
    text(response.body.access_token, "access token");
    secrets.push(response.body.access_token);
    noStore(response);
    return response.body;
  }

  describe("accounts credential HTTP contract", { concurrency: false }, () => {
    after(async () => { await fixture.dispose(); });

    it("requires both device keys at /v1/device/code and rejects malformed keys", async () => {
      const machine = await newMachine();
      const base = { client_id: CLIENT, machine_name: label() };
      for (const body of [base, { ...base, device_recipient: machine.recipient }, { ...base, device_sign_key: machine.signKey }]) {
        const response = await control("/v1/device/code", { method: "POST", body });
        flat(response, 400, "device_keys_required");
        text(response.body.message, "device_keys_required message");
      }
      const good = { ...base, device_recipient: machine.recipient, device_sign_key: machine.signKey };
      for (const bad of [
        { device_recipient: "age1short" }, { device_recipient: machine.signKey },
        { device_sign_key: "not-base64url!" }, { device_sign_key: b64url(randomBytes(31)) }, { device_sign_key: b64url(randomBytes(33)) },
        { team_ids: "not-an-array" }, { unknown_field: true },
      ]) flat(await control("/v1/device/code", { method: "POST", body: { ...good, ...bad } }), 400, "bad_request");
      assert.ok(RECIPIENT.test(machine.recipient), "fixture.newRecipient must return a real age recipient");
    });

    it("issues a code whose optional one-click link, if any, shares the code's own origin and carries the code", async () => {
      const machine = await newMachine();
      const grant = await issue(machine, { team_ids: [primaryTeam] });
      assert.ok(new URL(grant.verification_uri).protocol.startsWith("http"));
      if (Object.hasOwn(grant, "verification_uri_complete")) {
        const complete = new URL(grant.verification_uri_complete);
        assert.ok(complete.protocol.startsWith("http"), "verification_uri_complete must be http(s)");
        assert.equal(complete.origin, new URL(grant.verification_uri).origin, "verification_uri_complete must share verification_uri's origin");
        assert.ok(complete.href.includes(grant.user_code), "verification_uri_complete must carry the user_code");
      }
    });

    it("answers pending, slow_down, denied and unknown polls, and returns the keys-bound device only after approval", async () => {
      const machine = await newMachine();
      const grant = await issue(machine);
      const first = await poll(grant);
      flat(first, 400, "authorization_pending"); noStore(first);
      const fast = await poll(grant);
      assert.equal(fast.status, 400);
      assert.ok(fast.body.error === "slow_down" && fast.body.interval === 10, "rapid polling must report slow_down");
      flat(await control("/v1/device/token", { method: "POST", body: { device_code: "unknown-contract-device-code", client_id: CLIENT } }), 400, "expired_token");
      const denied = await issue(machine);
      await fixture.approveGrant({ userCode: denied.user_code, decision: "deny", teamIds: [primaryTeam] });
      flat(await poll(denied), 400, "access_denied");
    });

    it("returns {device_id, nonce} and no credential after approval, once", async () => {
      const machine = await newMachine();
      const grant = await issue(machine);
      await fixture.approveGrant({ userCode: grant.user_code, decision: "approve", teamIds: [primaryTeam] });
      const response = await poll(grant);
      assert.equal(response.status, 200);
      keys(response.body, ["device_id", "nonce"], "approved poll", ["team_ids"]);
      noEcho(response);
      flat(await poll(grant), 400, "expired_token");
    });

    it("if team_ids is present on an approved poll, it lists exactly the granted teams", async () => {
      const machine = await newMachine();
      const grant = await issue(machine);
      await fixture.approveGrant({ userCode: grant.user_code, decision: "approve", teamIds: [primaryTeam] });
      const response = await poll(grant);
      assert.equal(response.status, 200);
      if (Object.hasOwn(response.body, "team_ids")) {
        assert.ok(Array.isArray(response.body.team_ids), "team_ids must be an array");
        assert.deepEqual([...response.body.team_ids].sort(), [primaryTeam].sort(), "team_ids must list exactly the granted teams");
      }
    });

    it("issues {access_token, expires_in: 900, expires_at} for a nonce signed over the audience, device and nonce", async () => {
      const machine = await enroll(); // the nonce from the poll response is enough, no extra round trip
      const before = Date.now();
      const issued = await token(machine, machine.nonce);
      assert.equal(issued.expires_in, 900);
      assert.ok(typeof issued.expires_at === "string" && issued.expires_at.endsWith("Z") && Number.isFinite(Date.parse(issued.expires_at)), "expires_at must be ISO 8601 UTC text ending in Z");
      const at = Date.parse(issued.expires_at);
      assert.ok(at > before + 800_000 && at < Date.now() + 960_000, "expires_at must be about 900 s ahead");
      assert.ok(issued.access_token.length >= 43, "access token must carry at least 256 bits");
    });

    it("makes every nonce single use", async () => {
      const machine = await enroll();
      const used = await freshNonce(machine);
      await token(machine, used);
      const again = await tokenRequest(machine, { nonce: used });
      flat(again, 401, "unauthenticated");
      flat(await tokenRequest(machine, { nonce: machine.nonce }).then(async first => first.status === 200 ? tokenRequest(machine, { nonce: machine.nonce }) : first), 401, "unauthenticated");
    });

    it("expires a nonce after 60 seconds", async context => {
      if (typeof fixture.advanceClock !== "function") return context.skip("fixture has no clock control");
      const machine = await enroll();
      const nonce = await freshNonce(machine);
      await fixture.advanceClock(61);
      flat(await tokenRequest(machine, { nonce }), 401, "unauthenticated");
    });

    it("refuses every unverified request with one identical 401, whatever the reason", async () => {
      const machine = await enroll();
      const other = await newMachine();
      const nonce = await freshNonce(machine);
      const unknownDevice = "018f3f7e-0000-7000-8000-00000000dead";
      const spent = await freshNonce(machine);
      await token(machine, spent);
      const answers = [
        await tokenRequest(machine, { nonce, key: other.privateKey }),                    // wrong key
        await tokenRequest(machine, { nonce, signedAudience: "http://other.invalid" }),   // signed for another audience
        await tokenRequest(machine, { nonce: `${nonce.slice(0, -1)}${nonce.endsWith("A") ? "B" : "A"}` }), // tampered nonce
        await tokenRequest({ ...machine, deviceId: unknownDevice }, { nonce }),           // unknown device
        await tokenRequest(machine, { nonce: spent }),                                    // spent nonce
        await tokenRequest(machine, { nonce: randomBytes(24).toString("base64url") }),    // nonce never issued
        // An unverified signature gets no say about the audience either: the wrong audience is named
        // only to a request whose signature verifies.
        await tokenRequest(machine, { nonce, key: other.privateKey, audience: "http://other.invalid" }),
        await tokenRequest({ ...machine, deviceId: unknownDevice }, { nonce, audience: "http://other.invalid" }),
      ];
      if (typeof fixture.advanceClock === "function") {
        const old = await freshNonce(machine);
        await fixture.advanceClock(61);
        answers.push(await tokenRequest(machine, { nonce: old }));                         // expired nonce
      }
      for (const answer of answers) { flat(answer, 401, "unauthenticated"); noEcho(answer); noStore(answer); }
      assert.ok(answers.every(a => a.raw === answers[0].raw), "unverified refusals must be indistinguishable, byte for byte");
      // The failed attempts did not spend the genuine nonce (unless the clock was moved past its life).
      if (typeof fixture.advanceClock !== "function") await token(machine, nonce);
    });

    it("names the expected origin when the audience is wrong and the client must normalise", async () => {
      const machine = await enroll();
      const variants = [
        fixture.audience.replace(/^http/, "HTTP"),    // upper-case scheme
        `${fixture.audience}/`,                       // trailing slash
        `${fixture.audience}/v1`,                     // path
        "http://other.invalid",
      ];
      for (const audience of variants) {
        const nonce = await freshNonce(machine);
        const response = await tokenRequest(machine, { nonce, audience });
        flat(response, 401, "audience_mismatch");
        assert.equal(response.body.expected_audience, fixture.audience, "the body must name the origin the server answers to");
      }
      await token(machine); // and the normalised audience works
    });

    it("serves a nonce for any device id without saying whether the device exists", async () => {
      const machine = await enroll();
      const known = await control("/v1/token/nonce", { method: "POST", body: { device_id: machine.deviceId } });
      const unknown = await control("/v1/token/nonce", { method: "POST", body: { device_id: "018f3f7e-0000-7000-8000-00000000dead" } });
      assert.equal(known.status, 200); assert.equal(unknown.status, 200);
      keys(unknown.body, ["nonce", "expires_in"], "nonce for an unknown device");
      flat(await control("/v1/token/nonce", { method: "POST", body: {} }), 400, "bad_request");
    });

    it("keeps every issued token alive until its own expiry: tokens are independent", async () => {
      const machine = await enroll();
      const issued = [await token(machine, machine.nonce), await token(machine), await token(machine)];
      assert.equal(new Set(issued.map(t => t.access_token)).size, 3, "each issue must be a distinct token");
      for (const t of issued) assert.equal((await data(t.access_token, "/capabilities", primaryTeam)).status, 200, "issuing another token must not revoke this one");
    });

    it("reads data with Bearer and the team header, on the origin, with no capability path", async () => {
      const machine = await enroll();
      const { access_token: bearer } = await token(machine);
      const own = await data(bearer, "/members", primaryTeam);
      assert.equal(own.status, 200);
      assert.ok(own.headers.get("agmsg-protocol-version") === "1", "data response protocol header differs");
      const caps = await data(bearer, "/capabilities", primaryTeam);
      assert.equal(caps.status, 200);
      assert.ok(caps.body.team_id === primaryTeam && Array.isArray(caps.body.features), "capabilities must name the team and list features");
      noEcho(own);
    });

    it("answers a missing, malformed or unknown token with one identical 401", async () => {
      const unknown = b64url(randomBytes(32));
      const answers = [
        await data(null, "/members", primaryTeam),
        await data("", "/members", primaryTeam, { headers: { authorization: "Bearer" } }),
        await data(unknown, "/members", primaryTeam),
        await data(unknown, "/members", primaryTeam, { headers: { authorization: `Basic ${unknown}` } }),
      ];
      for (const a of answers) { nested(a, 401, "unauthenticated"); noEcho(a); }
      assert.ok(answers.every(a => a.raw === answers[0].raw), "missing, malformed and unknown credentials must be indistinguishable");
    });

    it("hides a team outside the device's grants exactly as a team that does not exist", async () => {
      const machine = await enroll(); // grants = the device's own team only
      const { access_token: bearer } = await token(machine);
      const absent = "018f3f7e-ffff-7fff-8fff-ffffffffffff";
      for (const [existing, missing, options] of [
        [["/members", foreignTeam], ["/members", absent], {}],
        [[`/teams/${foreignTeam}`, foreignTeam], [`/teams/${absent}`, absent], {}],
        [["/messages", foreignTeam], ["/messages", absent], { method: "POST", body: { messages: [] } }],
        [[`/teams/${foreignTeam}`, primaryTeam], [`/teams/${absent}`, primaryTeam], {}],
      ]) {
        const a = await data(bearer, existing[0], existing[1], options);
        const b = await data(bearer, missing[0], missing[1], options);
        nested(a, 404, ["not_found", "team-not-found"]); nested(b, 404, ["not_found", "team-not-found"]);
        assert.ok(a.raw === b.raw, "a foreign and a nonexistent team must be indistinguishable");
      }
    });

    it("lists the device with the recipient it was approved with, and marks the caller", async () => {
      const machine = await enroll();
      const { access_token: bearer } = await token(machine);
      const response = await control("/v1/devices", { headers: { authorization: `Bearer ${bearer}` } });
      assert.equal(response.status, 200);
      const own = response.body.devices.find(row => row.id === machine.deviceId);
      assert.ok(own?.thisMachine === true && own.devicePubkey === machine.recipient, "the listing must show the recipient bound at approval");
      assert.equal(response.body.devices.filter(row => row.thisMachine).length, 1);
      noStore(response);
    });

    it("answers an expired token with token_expired; a nonce in it, if present, is fresh and single use, and without one the nonce route buys the next token", async context => {
      if (typeof fixture.expireAccessToken !== "function" && typeof fixture.advanceClock !== "function") return context.skip("fixture has no way to age a token");
      const machine = await enroll();
      const { access_token: old } = await token(machine);
      if (typeof fixture.expireAccessToken === "function") await fixture.expireAccessToken(old);
      else await fixture.advanceClock(901);
      const refused = await data(old, "/members", primaryTeam);
      nested(refused, 401, "token_expired");
      noEcho(refused);
      const offered = refused.body.error.details?.nonce;
      let next;
      if (offered !== undefined) {
        // A server MAY offer one; if it does, it must work like any nonce: right shape, signed, spent once.
        assert.ok(NONCE.test(offered), "a nonce in token_expired must have the nonce shape");
        next = await token(machine, offered);
        flat(await tokenRequest(machine, { nonce: offered }), 401, "unauthenticated");
        context.diagnostic("token_expired carried a nonce");
      } else {
        next = await token(machine); // no nonce offered: the cold-start route, then the token
        context.diagnostic("token_expired carried no nonce; used /v1/token/nonce");
      }
      assert.equal((await data(next.access_token, "/members", primaryTeam)).status, 200, "the retry with the new token must succeed");
    });

    it("stops a revoked device at once: old tokens look unknown, and a signed request says why", async () => {
      const machine = await enroll();
      const { access_token: live } = await token(machine);
      const nonce = await freshNonce(machine);
      await fixture.revokeDevice({ deviceId: machine.deviceId });
      const afterRevoke = await data(live, "/members", primaryTeam);
      const unknown = await data(b64url(randomBytes(32)), "/members", primaryTeam);
      nested(afterRevoke, 401, "unauthenticated");
      assert.ok(afterRevoke.raw === unknown.raw, "a revoked device's token must look like an unknown token");
      const refused = await tokenRequest(machine, { nonce });
      flat(refused, 401, "device_revoked");
      noEcho(refused);
    });

    it("tells a device idle past its expiry to be approved again", async () => {
      const machine = await enroll();
      const nonce = await freshNonce(machine);
      await fixture.expireDevice({ deviceId: machine.deviceId });
      flat(await tokenRequest(machine, { nonce }), 401, "device_expired");
    });

    // Profile-specific (reference server only): the OSS reference server narrows a device to the teams its
    // approvals granted; the cloud gives every approved machine all of the org's teams. A fixture says which
    // it is with `perDeviceGrants`; a case that needs narrowing skips, with a stated reason, when it is not true.
    it("says grant_missing, without a retry hint, when the device holds no team", async context => {
      if (fixture.perDeviceGrants !== true) return context.skip("profile-specific: this profile gives every approved device all of the org's teams (no per-device narrowing)");
      if (typeof fixture.removeGrant !== "function") return context.skip("fixture cannot remove a grant (every device holds all of the org's teams)");
      const machine = await enroll();
      const nonce = await freshNonce(machine);
      await fixture.removeGrant({ deviceId: machine.deviceId, teamId: primaryTeam });
      flat(await tokenRequest(machine, { nonce }), 401, "grant_missing");
    });

    it("adds a team to an approved device with the device's own signature and no new keys", async () => {
      const machine = await enroll();
      const request = async (key, teamIds) => {
        const nonce = await freshNonce(machine);
        const body = {
          client_id: CLIENT, device_id: machine.deviceId, nonce, audience: fixture.audience, team_ids: teamIds,
          sig: signBytes(key, grantBytes({ audience: fixture.audience, deviceId: machine.deviceId, nonce, teamIds })),
        };
        return control("/v1/device/code", { method: "POST", body });
      };
      const other = await newMachine();
      flat(await request(other.privateKey, [primaryTeam]), 401, "unauthenticated");
      const response = await request(machine.privateKey, [primaryTeam]);
      assert.equal(response.status, 200, "a signed grant request needs no keys");
      keys(response.body, CODE_KEYS, "grant request code", ["verification_uri_complete"]);
      await fixture.approveGrant({ userCode: response.body.user_code, decision: "approve", teamIds: [primaryTeam] });
      const approved = await poll(response.body);
      assert.equal(approved.status, 200);
      assert.ok(approved.body.device_id === machine.deviceId, "the same device must stay, not a new one");
      if (Object.hasOwn(approved.body, "team_ids")) {
        assert.deepEqual([...approved.body.team_ids].sort(), [primaryTeam].sort(), "a grant-add's team_ids must list the added team");
      }
      // While every grant is the whole org this has no visible effect; the device still works.
      assert.equal((await data((await token(machine, approved.body.nonce)).access_token, "/members", primaryTeam)).status, 200);
    });

    it("lets one device hold grants for several teams", async context => {
      if (fixture.perDeviceGrants !== true) return context.skip("profile-specific: this profile gives every approved device all of the org's teams (no per-device narrowing)");
      if (!fixture.teams.secondary) return context.skip("fixture has no second team for the same owner");
      const machine = await enroll({}, [primaryTeam, fixture.teams.secondary.teamId]);
      const { access_token: bearer } = await token(machine);
      for (const team of [primaryTeam, fixture.teams.secondary.teamId]) assert.equal((await data(bearer, "/members", team)).status, 200);
      assert.equal((await data(bearer, "/members", foreignTeam)).status, 404);
    });

    it("no longer serves capability paths, device registration or provisional activation", async () => {
      const fake = `agsy_${randomBytes(4).toString("hex")}_${randomBytes(32).toString("base64url")}`;
      for (const [path, options] of [
        [`/t/${fake}/v1/capabilities`, { headers: { "agmsg-team-id": primaryTeam } }],
        ["/v1/devices", { method: "POST", body: { team_id: primaryTeam, device_pubkey: "x", label: "x" } }],
        ["/v1/device/activate", { method: "POST" }],
      ]) {
        const response = await control(path, options);
        assert.equal(response.status, 404, "a removed route must answer 404");
      }
    });
  });
}
