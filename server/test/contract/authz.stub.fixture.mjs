// A throwaway in-process server that implements the accounts credential contract,
// used only to prove the shared suite can pass and that it fails when a rule is
// broken (AUTHZ_STUB_MUTATE=<name>). It is not a product server and keeps no state
// beyond the process.
import { createServer } from "node:http";
import { randomBytes, randomUUID } from "node:crypto";
import { Decrypter, Encrypter, generateX25519Identity, identityToRecipient } from "age-encryption";
import { grantBytes, normaliseAudience, tokenBytes, verifyBytes } from "./authz.bytes.mjs";

const MUTATE = process.env.AUTHZ_STUB_MUTATE ?? "";
const PRIMARY = "018f3f7e-0000-7000-8000-0000000000a1";
const FOREIGN = "018f3f7e-0000-7000-8000-0000000000b2";
const SECOND = "018f3f7e-0000-7000-8000-0000000000c3";
const rid = n => randomBytes(n).toString("base64url");

export async function createFixture({ baseUrl }) {
  const url = new URL(baseUrl);
  const audience = normaliseAudience(baseUrl);
  let clock = 0;
  const now = () => Date.now() + clock * 1000;
  const grants = new Map(); // device_code -> grant
  const byUser = new Map();
  const devices = new Map();
  const nonces = new Map(); // nonce -> {deviceId, at}
  const tokens = new Map(); // token -> {deviceId, at, forced}
  const send = (res, status, body, extra = {}) => {
    res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store", pragma: "no-cache", "agmsg-protocol-version": "1", ...extra });
    res.end(JSON.stringify(body));
  };
  const flat = (res, status, error, more = {}) => send(res, status, { error, ...more });
  const nested = (res, status, code, details) => send(res, status, { error: { code, ...(details ? { details } : {}) }, protocol_version: 1 });
  const issueNonce = deviceId => { const nonce = rid(24); nonces.set(nonce, { deviceId, at: now() }); return nonce; };
  const KEY = /^[A-Za-z0-9_-]{43}$/;

  const server = createServer(async (req, res) => {
    const chunks = []; for await (const c of req) chunks.push(c);
    let body; try { body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString()) : {}; } catch { return flat(res, 400, "bad_request"); }
    const path = new URL(req.url, baseUrl).pathname;
    if (req.method === "POST" && path === "/v1/device/code") {
      const known = ["client_id", "machine_name", "device_recipient", "device_sign_key", "team_ids", "env_markers", "device_id", "nonce", "audience", "sig"];
      if (Object.keys(body).some(k => !known.includes(k)) || body.client_id !== "agmsg-cli") return flat(res, 400, "bad_request");
      if (body.team_ids !== undefined && !Array.isArray(body.team_ids)) return flat(res, 400, "bad_request");
      let deviceId = null;
      if (body.device_id) { // grant add
        const d = devices.get(body.device_id); const n = nonces.get(body.nonce);
        const ok = d && n && n.deviceId === d.id && body.audience === audience && verifyBytes(d.signKey, grantBytes({ audience, deviceId: d.id, nonce: body.nonce, teamIds: body.team_ids ?? [] }), String(body.sig));
        if (!ok) return flat(res, 401, "unauthenticated");
        nonces.delete(body.nonce); deviceId = d.id;
      } else {
        if (MUTATE !== "keys_optional" && (!body.device_recipient || !body.device_sign_key)) return flat(res, 400, "device_keys_required", { message: "update agmsg: this server needs device keys" });
        if (!/^age1[0-9a-z]{58}$/.test(String(body.device_recipient)) || !KEY.test(String(body.device_sign_key))) return flat(res, 400, "bad_request");
        if (typeof body.machine_name !== "string" || !body.machine_name) return flat(res, 400, "bad_request");
      }
      const g = { device_code: rid(32), user_code: `${rid(3).replace(/[^0-9A-HJKMNP-TV-Z]/gi, "K").toUpperCase().slice(0, 4).padEnd(4, "K")}-${randomBytes(2).toString("hex").toUpperCase().replace(/[ILOU]/g, "K").slice(0, 4)}`, body, deviceId, polled: 0, status: "pending" };
      grants.set(g.device_code, g); byUser.set(g.user_code, g);
      return send(res, 200, { device_code: g.device_code, user_code: g.user_code, verification_uri: `${audience}/approve`, ...(MUTATE === "complete_link" ? { verification_uri_complete: `${audience}/approve?c=${g.user_code}` } : {}), expires_in: 900, interval: 5 });
    }
    if (req.method === "POST" && path === "/v1/device/token") {
      const g = grants.get(body.device_code);
      if (!g || body.client_id !== "agmsg-cli" || Object.keys(body).length !== 2) return flat(res, 400, Object.keys(body).length === 2 ? "expired_token" : "bad_request");
      if (g.status === "denied") return flat(res, 400, "access_denied");
      if (g.status === "pending") { g.polled++; return g.polled > 1 ? flat(res, 400, "slow_down", { interval: 10 }) : flat(res, 400, "authorization_pending"); }
      if (g.status === "delivered") return flat(res, 400, "expired_token");
      g.status = "delivered";
      const id = g.deviceId ?? randomUUID();
      if (!devices.has(id)) devices.set(id, { id, recipient: g.body.device_recipient, signKey: g.body.device_sign_key, teams: g.teams, revoked: false, expired: false, label: g.body.machine_name });
      return send(res, 200, { device_id: id, nonce: issueNonce(id), ...(MUTATE === "poll_credential" ? { access_token: "x" } : {}) });
    }
    if (req.method === "POST" && path === "/v1/token/nonce") {
      if (typeof body.device_id !== "string") return flat(res, 400, "bad_request");
      return send(res, 200, { nonce: issueNonce(body.device_id), expires_in: 60 });
    }
    if (req.method === "POST" && path === "/v1/token") {
      const { device_id: id, nonce, sig } = body;
      if (body.audience !== audience && MUTATE !== "no_audience_check") return flat(res, 401, "audience_mismatch", { expected_audience: audience });
      const d = devices.get(id); const n = nonces.get(nonce);
      const fresh = n && n.deviceId === id && now() - n.at <= 60_000;
      const sigOk = d && fresh && verifyBytes(d.signKey, tokenBytes({ audience: body.audience, deviceId: id, nonce }), String(sig));
      if (MUTATE !== "nonce_reuse" && nonce) { if (sigOk) nonces.delete(nonce); }
      if (!sigOk) return flat(res, 401, MUTATE === "oracle" && !d ? "unknown_device" : "unauthenticated");
      if (d.revoked) return flat(res, 401, "device_revoked");
      if (d.expired) return flat(res, 401, "device_expired");
      if (d.teams.length === 0) return flat(res, 401, "grant_missing");
      if (MUTATE === "revoke_others") for (const [t, v] of tokens) if (v.deviceId === id) tokens.delete(t);
      const access = rid(32); tokens.set(access, { deviceId: id, at: now() });
      return send(res, 200, { access_token: access, expires_in: 900, expires_at: new Date(now() + 900_000).toISOString() });
    }
    if (path.startsWith("/v1/")) {
      if (req.method === "POST" && (path === "/v1/devices" || path === "/v1/device/activate") && MUTATE !== "old_routes") return flat(res, 404, "not_found");
      const auth = req.headers.authorization ?? ""; const m = /^Bearer (\S+)$/.exec(auth);
      const t = m ? tokens.get(m[1]) : undefined;
      const unauth = () => nested(res, 401, "unauthenticated");
      if (!t) return unauth();
      const d = devices.get(t.deviceId);
      if (!d || (d.revoked && MUTATE !== "revoked_cached")) return unauth();
      if (now() - t.at > 900_000) return nested(res, 401, "token_expired", { nonce: MUTATE === "expired_no_nonce" ? undefined : issueNonce(d.id) });
      const team = req.headers["agmsg-team-id"];
      const pathTeam = /^\/v1\/teams\/([^/]+)/.exec(path)?.[1];
      if (pathTeam && !d.teams.includes(pathTeam)) return nested(res, 404, "team-not-found");
      const granted = d.teams.includes(team) || (MUTATE === "all_teams" && [PRIMARY, FOREIGN].includes(team));
      if (path === "/v1/devices") return send(res, 200, { devices: [...devices.values()].filter(x => !x.revoked).map(x => ({ id: x.id, devicePubkey: x.recipient, label: x.label, createdAt: new Date().toISOString(), thisMachine: x.id === d.id })) });
      if (!granted) return nested(res, 404, MUTATE === "team_oracle" && [PRIMARY, FOREIGN].includes(team) ? "not_found" : "team-not-found");
      if (path === "/v1/capabilities") return send(res, 200, { protocol_version: 1, team_id: team, features: ["devices"] });
      return send(res, 200, { members: [] });
    }
    return flat(res, 404, "not_found");
  });
  await new Promise(r => server.listen(Number(url.port), url.hostname, r));

  return {
    audience,
    teams: { primary: { teamId: PRIMARY }, foreign: { teamId: FOREIGN }, secondary: { teamId: SECOND } },
    async newRecipient() { return identityToRecipient(await generateX25519Identity()); },
    async approveGrant({ userCode, decision, teamIds }) {
      const g = byUser.get(userCode); g.status = decision === "approve" ? "approved" : "denied"; g.teams = decision === "approve" ? [...teamIds] : []; g.polled = 0;
    },
    async revokeDevice({ deviceId }) { devices.get(deviceId).revoked = true; },
    async expireDevice({ deviceId }) { devices.get(deviceId).expired = true; },
    async removeGrant({ deviceId, teamId }) { const d = devices.get(deviceId); d.teams = d.teams.filter(t => t !== teamId); },
    async advanceClock(seconds) { clock += seconds; },
    async dispose() { await new Promise(r => server.close(r)); },
  };
}
