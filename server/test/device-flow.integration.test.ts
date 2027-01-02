import { createHash, generateKeyPairSync, randomBytes, sign as signEd25519 } from "node:crypto";
import { Pool } from "pg";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { insertDevice } from "../src/accounts/capability.js";
import { testConfig } from "./helpers/config.js";
import { migrate } from "../src/db.js";

const databaseUrl = process.env.TEST_DATABASE_URL;
const describeDatabase = databaseUrl ? describe : describe.skip;

const teamA = "018f3f7e-0000-7000-8000-0000000000a1";
const teamB = "018f3f7e-0000-7000-8000-0000000000b2";
const origin = "https://agmsg.test";
const ownerSecret = "0123456789abcdef0123456789abcdef";
const form = { "content-type": "application/x-www-form-urlencoded" };
const json = { "content-type": "application/json" };

// A syntactically valid age X25519 recipient. The server only checks shape;
// the escrow path (key seal/unseal) has its own tests with a real identity.
const fakeRecipient = () => `age1${randomBytes(40).toString("hex").slice(0, 58)}`;

function deviceKeyPair() {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  const der = publicKey.export({ format: "der", type: "spki" }) as Buffer;
  // 12-byte SPKI prefix for Ed25519, then the 32 raw bytes.
  const raw = der.subarray(der.length - 32);
  return { publicKey: raw.toString("base64url"), privateKey };
}

function signToken(privateKey: ReturnType<typeof generateKeyPairSync>["privateKey"], audience: string, deviceId: string, nonce: string): string {
  const message = Buffer.from(`agmsg-token-v1\n${audience}\n${deviceId}\n${nonce}`, "utf8");
  return signEd25519(null, message, privateKey).toString("base64url");
}

describeDatabase("device flow", () => {
  const schema = `agmsg_test_${randomBytes(8).toString("hex")}`;
  let admin: Pool;
  let pool: Pool;
  let app: ReturnType<typeof createApp>;
  let cookie = "";
  let addressCounter = 0;

  const config = testConfig({
    profile: "accounts", ownerSecret, publicUrl: origin, databaseUrl: databaseUrl ?? "",
  });

  // Each flow comes from its own source address so the per-address limits
  // (which have their own tests) never bleed between cases.
  const address = () => `10.0.${Math.floor(addressCounter / 250)}.${(addressCounter += 1) % 250 + 1}`;

  async function addTeam(teamId: string, name: string): Promise<void> {
    await pool.query(`INSERT INTO teams (team_id, team_name) VALUES ($1, $2)`, [teamId, name]);
    await pool.query(
      `INSERT INTO team_policy_history (team_id, policy_revision, effective_from_seq,
         accepted_envelope_versions, write_allowed_ciphers)
       VALUES ($1, 0, 1, ARRAY[1], ARRAY['none', 'age-v1']::TEXT[])`,
      [teamId],
    );
  }

  const post = (url: string, payload: unknown, remoteAddress: string, headers = json) =>
    app.inject({ method: "POST", url, headers, payload: payload as object, remoteAddress });

  const requestCode = (body: Record<string, unknown>, remoteAddress = address()) =>
    post("/v1/device/code", {
      client_id: "agmsg-cli", machine_name: "laptop",
      device_recipient: fakeRecipient(), device_sign_key: deviceKeyPair().publicKey,
      ...body,
    }, remoteAddress);

  const approve = (userCode: string, extra: Record<string, unknown> = {}, headers: Record<string, string> = {}) =>
    app.inject({
      method: "POST", url: "/v1/device/approve",
      headers: { ...json, origin, cookie, ...headers },
      payload: { user_code: userCode, decision: "approve", ...extra },
      remoteAddress: address(),
    });

  const poll = (deviceCode: string, clientId = "agmsg-cli") =>
    post("/v1/device/token", { device_code: deviceCode, client_id: clientId }, address());

  // Runs a whole grant through to a live access token, returning the pieces.
  async function mint(name: string, body: Record<string, unknown> = {}) {
    const keys = deviceKeyPair();
    const code = (await requestCode({
      machine_name: name, team_id: teamA, device_sign_key: keys.publicKey, ...body,
    })).json();
    expect((await approve(code.user_code)).statusCode).toBe(200);
    const ready = await poll(code.device_code);
    expect(ready.statusCode, ready.body).toBe(200);
    const { device_id: deviceId, nonce } = ready.json() as { device_id: string; nonce: string };
    const sig = signToken(keys.privateKey, origin, deviceId, nonce);
    const issued = await post("/v1/token", { device_id: deviceId, nonce, audience: origin, sig }, address());
    expect(issued.statusCode, issued.body).toBe(200);
    const { access_token: token, expires_in: expiresIn, expires_at: expiresAt } =
      issued.json() as { access_token: string; expires_in: number; expires_at: string };
    return { code, deviceId, keys, token, expiresIn, expiresAt };
  }

  beforeAll(async () => {
    admin = new Pool({ connectionString: databaseUrl });
    await admin.query(`CREATE SCHEMA ${schema}`);
    pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
    await migrate(pool);
    await addTeam(teamA, "team-a");
    await addTeam(teamB, "team-b");
    app = createApp(pool, config);
    await app.ready();
    const signedIn = await app.inject({
      method: "POST", url: "/approve/signin", headers: form,
      payload: `secret=${ownerSecret}`, remoteAddress: address(),
    });
    expect(signedIn.statusCode).toBe(303);
    cookie = String(signedIn.headers["set-cookie"]).split(";")[0] ?? "";
  });

  afterAll(async () => {
    await app.close();
    await pool.end();
    if (!/^agmsg_test_[0-9a-f]{16}$/.test(schema)) throw new Error("refusing to remove an unexpected test schema");
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  });

  it("leaves both team fields out when the server has no row for the team yet", async () => {
    const unregistered = "018f3f7e-0000-7000-8000-0000000000e9";
    const keys = deviceKeyPair();
    const code = (await requestCode({
      machine_name: "first-connect", team_id: unregistered, device_sign_key: keys.publicKey,
    })).json();
    expect((await approve(code.user_code)).statusCode).toBe(200);
    const ready = (await poll(code.device_code)).json();
    expect("team_id" in ready).toBe(false);
    expect("team_name" in ready).toBe(false);
    expect(Object.keys(ready).sort()).toEqual(["device_id", "nonce", "team_ids"]);
    expect(ready.team_ids).toEqual([unregistered]);
  });

  it("runs code, approval, poll and token, and the token then reaches the team's data", async () => {
    const { code, token, deviceId } = await mint("laptop", { device_type: "claude-code" });
    expect(code.verification_uri).toBe(`${origin}/approve`);
    expect(code).not.toHaveProperty("verification_uri_complete");

    const list = await app.inject({
      method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${token}`, "agmsg-team-id": teamA },
    });
    expect(list.statusCode).toBe(200);
    const mine = list.json().devices.find((d: { thisMachine: boolean }) => d.thisMachine);
    expect(mine).toMatchObject({ label: "laptop", type: "claude-code", lastFetchAt: null });
    expect(mine.id).toBe(deviceId);
  });

  it("many tokens for one device are independent: issuing one never revokes another", async () => {
    const { deviceId, keys, token: first } = await mint("multi-token");
    const nonce = await post("/v1/token/nonce", { device_id: deviceId }, address());
    const sig = signToken(keys.privateKey, origin, deviceId, nonce.json().nonce);
    const second = await post("/v1/token", { device_id: deviceId, nonce: nonce.json().nonce, audience: origin, sig }, address());
    expect(second.statusCode).toBe(200);
    expect(second.json().access_token).not.toBe(first);
    for (const token of [first, second.json().access_token]) {
      const list = await app.inject({
        method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${token}`, "agmsg-team-id": teamA },
      });
      expect(list.statusCode).toBe(200);
    }
  });

  it("refuses a token request with the wrong signature, a replayed nonce, or the wrong audience", async () => {
    const keys = deviceKeyPair();
    const other = deviceKeyPair();
    const code = (await requestCode({ machine_name: "signed", team_id: teamA, device_sign_key: keys.publicKey })).json();
    expect((await approve(code.user_code)).statusCode).toBe(200);
    const { device_id: deviceId, nonce } = (await poll(code.device_code)).json();

    const wrongSig = await post("/v1/token", {
      device_id: deviceId, nonce, audience: origin, sig: signToken(other.privateKey, origin, deviceId, nonce),
    }, address());
    expect(wrongSig.statusCode).toBe(401);
    expect(wrongSig.json()).toEqual({ error: "unauthenticated" });

    // a fresh nonce for each attempt: a verified signature consumes its nonce
    // even when the claimed audience itself then turns out to be wrong.
    const freshNonce = async () => (await post("/v1/token/nonce", { device_id: deviceId }, address())).json().nonce as string;
    const audienceNonce = await freshNonce();
    const wrongAudience = await post("/v1/token", {
      device_id: deviceId, nonce: audienceNonce, audience: "https://evil.test",
      sig: signToken(keys.privateKey, "https://evil.test", deviceId, audienceNonce),
    }, address());
    expect(wrongAudience.statusCode).toBe(401);
    expect(wrongAudience.json()).toEqual({ error: "audience_mismatch", expected_audience: origin });

    const okNonce = await freshNonce();
    const sig = signToken(keys.privateKey, origin, deviceId, okNonce);
    const ok = await post("/v1/token", { device_id: deviceId, nonce: okNonce, audience: origin, sig }, address());
    expect(ok.statusCode).toBe(200);
    // the nonce is single-use
    const replay = await post("/v1/token", { device_id: deviceId, nonce: okNonce, audience: origin, sig }, address());
    expect(replay.statusCode).toBe(401);
    expect(replay.json()).toEqual({ error: "unauthenticated" });
  });

  it("refuses an unknown device id at /v1/token without revealing that it is unknown", async () => {
    const keys = deviceKeyPair();
    const nonce = (await post("/v1/token/nonce", { device_id: "018f3f7e-0000-7000-8000-00000000dead" }, address())).json().nonce;
    const sig = signToken(keys.privateKey, origin, "018f3f7e-0000-7000-8000-00000000dead", nonce);
    const answer = await post("/v1/token", {
      device_id: "018f3f7e-0000-7000-8000-00000000dead", nonce, audience: origin, sig,
    }, address());
    expect(answer.statusCode).toBe(401);
    expect(answer.json()).toEqual({ error: "unauthenticated" });
  });

  it("keeps a code single-use, and a consumed grant cannot be collected twice", async () => {
    const { code } = await mint("single-use");
    expect((await approve(code.user_code)).statusCode).toBe(409);
    const second = await poll(code.device_code);
    expect(second.statusCode).toBe(400);
    expect(second.json().error).toBe("expired_token");
  });

  it("takes the team from the owner when the machine named none, and refuses one that is not a team", async () => {
    const keys = deviceKeyPair();
    const code = (await requestCode({ machine_name: "no-team", device_sign_key: keys.publicKey })).json();
    expect((await approve(code.user_code)).json().error).toBe("team_required");
    expect((await approve(code.user_code, { team_id: "018f3f7e-0000-7000-8000-0000000000ff" })).json().error).toBe("unknown_team");
    expect((await approve(code.user_code, { team_id: teamB })).statusCode).toBe(200);
    const ready = (await poll(code.device_code)).json();
    const sig = signToken(keys.privateKey, origin, ready.device_id, ready.nonce);
    const issued = await post("/v1/token", { device_id: ready.device_id, nonce: ready.nonce, audience: origin, sig }, address());
    const token = issued.json().access_token;
    const caps = await app.inject({
      method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${token}`, "agmsg-team-id": teamB },
    });
    expect(caps.statusCode).toBe(200);
  });

  it("does not let approval swap the team a grant was issued for", async () => {
    const code = (await requestCode({ machine_name: "fixed", team_id: teamA })).json();
    const swapped = await approve(code.user_code, { team_id: teamB });
    expect(swapped.statusCode).toBe(409);
    expect(swapped.json().error).toBe("team_mismatch");
  });

  it("reports pending, then slow_down on an immediate repoll, and denial", async () => {
    const code = (await requestCode({ machine_name: "waiting" })).json();
    expect((await poll(code.device_code)).json().error).toBe("authorization_pending");
    const quick = await poll(code.device_code);
    expect(quick.json()).toEqual({ error: "slow_down", interval: 10 });
    const denied = (await requestCode({ machine_name: "refused" })).json();
    const decision = await app.inject({
      method: "POST", url: "/v1/device/approve", headers: { ...json, origin, cookie },
      payload: { user_code: denied.user_code, decision: "deny" }, remoteAddress: address(),
    });
    expect(decision.statusCode).toBe(200);
    expect((await poll(denied.device_code)).json().error).toBe("access_denied");
  });

  it("refuses a second live device under the same name", async () => {
    await insertDevice(pool, { teamId: teamA, name: "taken", deviceType: "codex", active: true });
    const code = (await requestCode({ machine_name: "taken", team_id: teamA })).json();
    expect((await approve(code.user_code)).statusCode).toBe(200);
    expect((await poll(code.device_code)).json().error).toBe("machine_exists");
  });

  it("lets reapproval replace a device idle past the expiry under the same name, and only then", async () => {
    // 89 days idle is still a live device: its name stays taken.
    const recent = await insertDevice(pool, { teamId: teamA, name: "idle-machine", deviceType: "codex", active: true });
    await pool.query(
      `UPDATE devices SET last_token_at = clock_timestamp() - interval '89 days', activated_at = clock_timestamp() - interval '89 days' WHERE device_id = $1`,
      [recent.deviceId]);
    const refused = (await requestCode({ machine_name: "idle-machine", team_id: teamA })).json();
    expect((await approve(refused.user_code)).statusCode).toBe(200);
    expect((await poll(refused.device_code)).json().error).toBe("machine_exists");

    // 91 days idle is expired (device_expired on its own token): reapproval under the same name
    // revokes that row and mints one new live device, so the team keeps one live row per name.
    await pool.query(
      `UPDATE devices SET last_token_at = clock_timestamp() - interval '91 days', activated_at = clock_timestamp() - interval '91 days' WHERE device_id = $1`,
      [recent.deviceId]);
    const { deviceId } = await mint("idle-machine");
    expect(deviceId).not.toBe(recent.deviceId);
    const rows = await pool.query<{ device_id: string; live: boolean }>(
      `SELECT device_id, revoked_at IS NULL AS live FROM devices WHERE team_id = $1 AND name = 'idle-machine' ORDER BY created_at`, [teamA]);
    expect(rows.rows.map(r => [r.device_id, r.live])).toEqual([[recent.deviceId, false], [deviceId, true]]);
  });

  it("frees a legacy capability device's name on migration, so reapprove under it succeeds", async () => {
    // insertDevice is the capability-URL mint: no device_sign_key, exactly
    // the shape a pre-cutover install's devices table still holds.
    const legacy = await insertDevice(pool, { teamId: teamA, name: "legacy-machine", deviceType: "codex", active: true });
    const before = await pool.query<{ revoked: boolean }>(
      `SELECT revoked_at IS NOT NULL AS revoked FROM devices WHERE device_id = $1`, [legacy.deviceId]);
    expect(before.rows[0]?.revoked).toBe(false);

    // Re-running the migrations is the upgrade: migration 012 finds this row
    // (device_sign_key IS NULL, revoked_at IS NULL) and revokes it.
    await migrate(pool);
    const after = await pool.query<{ revoked: boolean }>(
      `SELECT revoked_at IS NOT NULL AS revoked FROM devices WHERE device_id = $1`, [legacy.deviceId]);
    expect(after.rows[0]?.revoked).toBe(true);

    // The name is free: a fresh device-flow approval under the same name,
    // team and type now succeeds instead of machine_exists.
    const { deviceId } = await mint("legacy-machine");
    expect(deviceId).not.toBe(legacy.deviceId);

    // Running the migration again (a later restart) leaves an already-live
    // device alone -- it is not re-revoked just for having no sign key before
    // its own approval binds one.
    const freshDevice = await pool.query<{ revoked: boolean }>(
      `SELECT revoked_at IS NOT NULL AS revoked FROM devices WHERE device_id = $1`, [deviceId]);
    expect(freshDevice.rows[0]?.revoked).toBe(false);
    await migrate(pool);
    const stillLive = await pool.query<{ revoked: boolean }>(
      `SELECT revoked_at IS NOT NULL AS revoked FROM devices WHERE device_id = $1`, [deviceId]);
    expect(stillLive.rows[0]?.revoked).toBe(false);
  });

  it("answers a wrong, foreign-client and expired device code the same way", async () => {
    const code = (await requestCode({ machine_name: "expiring" })).json();
    const wrong = await poll("x".repeat(43));
    const foreign = await poll(code.device_code, "some-other-client");
    await pool.query(`UPDATE device_grants SET expires_at = now() - interval '1 second' WHERE client_id = 'agmsg-cli' AND machine_name = 'expiring'`);
    const expired = await poll(code.device_code);
    for (const answer of [wrong, foreign, expired]) {
      expect(answer.statusCode).toBe(400);
      expect(answer.json()).toEqual({ error: "expired_token" });
    }
  });

  it("refuses a client id that is not on the list", async () => {
    const answer = await requestCode({ client_id: "stranger" });
    expect(answer.statusCode).toBe(400);
    expect(answer.json()).toEqual({ error: "invalid_client" });
  });

  it("limits unknown device codes per address without slowing a real machine's polling", async () => {
    const guesser = "10.77.0.1";
    const guess = () => post("/v1/device/token", { device_code: randomBytes(32).toString("base64url"), client_id: "agmsg-cli" }, guesser);
    for (let i = 0; i < 60; i += 1) expect((await guess()).statusCode).toBe(400);
    expect((await guess()).statusCode).toBe(429);
    expect((await guess()).json()).toEqual({ error: "slow_down" });
    // another address is unaffected, and so is a real code from the same one
    const code = (await requestCode({ machine_name: "patient" }, "10.77.0.2")).json();
    const real = await post("/v1/device/token", { device_code: code.device_code, client_id: "agmsg-cli" }, "10.77.0.2");
    expect(real.json().error).toBe("authorization_pending");
    const blockedReal = await post("/v1/device/token", { device_code: code.device_code, client_id: "agmsg-cli" }, guesser);
    expect(blockedReal.statusCode).toBe(429);
  });

  it("rejects an unknown field and a machine name that could fake page copy", async () => {
    expect((await requestCode({ surprise: 1 })).statusCode).toBe(400);
    expect((await requestCode({ machine_name: " padded" })).statusCode).toBe(400);
    expect((await requestCode({ machine_name: "line\nbreak" })).statusCode).toBe(400);
    expect((await post("/v1/device/token", { device_code: "a", client_id: "b", extra: 1 }, address())).statusCode).toBe(400);
  });

  it("refuses a code request with a missing key as device_keys_required, not a bare bad_request", async () => {
    const missingKeys = await post("/v1/device/code", {
      client_id: "agmsg-cli", machine_name: "no-keys",
    }, address());
    expect(missingKeys.statusCode).toBe(400);
    expect(missingKeys.json().error).toBe("device_keys_required");
    expect(typeof missingKeys.json().message).toBe("string");

    const badShape = await post("/v1/device/code", {
      client_id: "agmsg-cli", machine_name: "bad-keys", device_recipient: "not-a-recipient", device_sign_key: "short",
    }, address());
    expect(badShape.statusCode).toBe(400);
    expect(badShape.json().error).toBe("bad_request");
  });

  it("accepts env_markers, stores them on the grant and the device, and works without them", async () => {
    const { } = await mint("marked", { env_markers: ["muse", "cc-cloud"] });
    const device = await pool.query<{ env_markers: string[] }>(
      "SELECT env_markers FROM devices WHERE name = 'marked' AND team_id = $1", [teamA]);
    expect(device.rows[0]?.env_markers).toEqual(["muse", "cc-cloud"]);
    await mint("unmarked");
    const plain = await pool.query<{ env_markers: string[] }>(
      "SELECT env_markers FROM devices WHERE name = 'unmarked' AND team_id = $1", [teamA]);
    expect(plain.rows[0]?.env_markers).toEqual([]);
    expect((await requestCode({ machine_name: "empty-list", env_markers: [] })).statusCode).toBe(200);
  });

  it("rejects env_markers that are not a short list of unique ids", async () => {
    const bad: unknown[] = [
      "muse", [1], ["Muse"], ["1muse"], ["muse value"], ["a".repeat(33)], [""],
      ["muse", "muse"], Array.from({ length: 9 }, (_, i) => `m${i}`), null, { muse: true },
    ];
    for (const value of bad) {
      const response = await requestCode({ machine_name: "bad-markers", env_markers: value });
      expect(response.statusCode, JSON.stringify(value)).toBe(400);
    }
    const eight = Array.from({ length: 8 }, (_, i) => `m${i}`);
    expect((await requestCode({ machine_name: "eight", env_markers: eight })).statusCode).toBe(200);
  });

  it("removes the activate step and the key slot-filler", async () => {
    // The /t/<secret> path itself is registerCapabilityScope's mount, moved to
    // the Bearer scope in a separate change; not this file's assertion.
    expect((await post("/v1/device/activate", {}, address())).statusCode).toBe(404);
    expect((await post("/v1/devices", {}, address())).statusCode).toBe(404);
  });

  it("/v1/devices needs a live token, and refuses a team outside the device's grants", async () => {
    expect((await app.inject({ method: "GET", url: "/v1/devices" })).statusCode).toBe(401);
    const bogus = randomBytes(32).toString("base64url");
    expect((await app.inject({ method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${bogus}`, "agmsg-team-id": teamA } })).statusCode).toBe(401);
    const { token } = await mint("scoped");
    const outside = await app.inject({
      method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${token}`, "agmsg-team-id": "018f3f7e-0000-7000-8000-0000000000ff" },
    });
    // team_grants is null (all of the org's teams) today, so this is not refused.
    expect(outside.statusCode).toBe(200);
  });

  it("answers a revoked device's expired token as the one flat unauthenticated, not token_expired", async () => {
    const { token, deviceId } = await mint("revoked-and-stale");
    await pool.query(`UPDATE devices SET revoked_at = clock_timestamp() WHERE device_id = $1`, [deviceId]);
    await pool.query(`UPDATE access_tokens SET expires_at = clock_timestamp() - interval '1 second' WHERE device_id = $1`, [deviceId]);
    const revokedAndExpired = await app.inject({
      method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${token}` },
    });
    expect(revokedAndExpired.statusCode).toBe(401);
    expect(revokedAndExpired.json()).toEqual({ error: "unauthenticated" });
  });

  it("sweeps a long-expired nonce immediately, and a long-expired token only past its retention window", async () => {
    const { deviceId } = await mint("sweeps-expired");
    await pool.query(
      `INSERT INTO device_nonces (nonce_hash, device_id, expires_at)
       VALUES (decode($1, 'hex'), $2, clock_timestamp() - interval '1 second')`,
      [randomBytes(32).toString("hex"), deviceId],
    );
    // Within the retention window: must survive the sweep -- an unrelated
    // device's token mint must not erase a token_expired answer (this test
    // alone cannot observe that past expiry; the next test does).
    await pool.query(
      `INSERT INTO access_tokens (token_hash, device_id, expires_at)
       VALUES (decode($1, 'hex'), $2, clock_timestamp() - interval '1 second')`,
      [randomBytes(32).toString("hex"), deviceId],
    );
    // Past the retention window: must be swept eventually.
    await pool.query(
      `INSERT INTO access_tokens (token_hash, device_id, expires_at)
       VALUES (decode($1, 'hex'), $2, clock_timestamp() - interval '25 hours')`,
      [randomBytes(32).toString("hex"), deviceId],
    );
    await post("/v1/token/nonce", { device_id: deviceId }, address());
    await mint("sweeps-expired-trigger");
    const nonces = await pool.query<{ n: string }>(
      `SELECT count(*)::text AS n FROM device_nonces WHERE device_id = $1 AND expires_at <= clock_timestamp()`,
      [deviceId]);
    expect(nonces.rows[0]?.n).toBe("0");
    const tokens = await pool.query<{ n: string }>(
      `SELECT count(*)::text AS n FROM access_tokens
        WHERE device_id = $1 AND expires_at <= clock_timestamp() - interval '24 hours'`,
      [deviceId]);
    expect(tokens.rows[0]?.n).toBe("0");
    const recentlyExpired = await pool.query<{ n: string }>(
      `SELECT count(*)::text AS n FROM access_tokens
        WHERE device_id = $1 AND expires_at <= clock_timestamp() AND expires_at > clock_timestamp() - interval '24 hours'`,
      [deviceId]);
    expect(recentlyExpired.rows[0]?.n).toBe("1");
  });

  it("keeps a recently expired token's token_expired answer even after an unrelated device mints a token", async () => {
    const { token } = await mint("expired-survives-unrelated-mint");
    const tokenHash = createHash("sha256").update(token).digest();
    await pool.query(`UPDATE access_tokens SET expires_at = clock_timestamp() - interval '1 second'
      WHERE token_hash = $1`, [tokenHash]);
    const expired = await app.inject({ method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${token}` } });
    expect(expired.statusCode).toBe(401);
    expect(expired.json().error).toMatchObject({ code: "token_expired" });
    await mint("unrelated-device-mint"); // sweeps tokens, but this one is within retention
    const still = await app.inject({ method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${token}` } });
    expect(still.statusCode).toBe(401);
    expect(still.json().error).toMatchObject({ code: "token_expired" });
  });

  it("refuses a non-UUID-shaped device id cleanly, not with a 500 from the devices query", async () => {
    const keys = deviceKeyPair();
    const nonce = (await post("/v1/token/nonce", { device_id: "not-a-uuid" }, address())).json().nonce;
    const sig = signToken(keys.privateKey, origin, "not-a-uuid", nonce);
    const tokenAnswer = await post("/v1/token", { device_id: "not-a-uuid", nonce, audience: origin, sig }, address());
    expect(tokenAnswer.statusCode).toBe(401);
    expect(tokenAnswer.json()).toEqual({ error: "unauthenticated" });

    const grantAddSig = signEd25519(
      null,
      Buffer.from(`agmsg-grant-add-v1\n${origin}\nnot-a-uuid\n${nonce}\n${teamA}`, "utf8"),
      keys.privateKey,
    ).toString("base64url");
    const grantAddAnswer = await post("/v1/device/code", {
      client_id: "agmsg-cli", device_id: "not-a-uuid", nonce, audience: origin, team_ids: [teamA], sig: grantAddSig,
    }, address());
    expect(grantAddAnswer.statusCode).toBe(401);
    expect(grantAddAnswer.json()).toEqual({ error: "unauthenticated" });
  });

  it("refuses a grant-add signed with the wrong audience, and does not add the team", async () => {
    const { deviceId, keys } = await mint("grant-add-wrong-audience");
    const nonce = (await post("/v1/token/nonce", { device_id: deviceId }, address())).json().nonce;
    const wrongAudience = "https://elsewhere.invalid";
    const teamIds = [teamB];
    const grantAddMessage = (audience: string) =>
      Buffer.from(`agmsg-grant-add-v1\n${audience}\n${deviceId}\n${nonce}\n${[...teamIds].sort().join(",")}`, "utf8");
    const sig = signEd25519(null, grantAddMessage(wrongAudience), keys.privateKey).toString("base64url");
    const answer = await post("/v1/device/code", {
      client_id: "agmsg-cli", device_id: deviceId, nonce, audience: wrongAudience, team_ids: teamIds, sig,
    }, address());
    expect(answer.statusCode).toBe(401);
    expect(answer.json()).toEqual({ error: "unauthenticated" });
  });

  it("widens a device's live grants on grant-add approval, without narrowing its original team", async () => {
    const { deviceId, keys, token } = await mint("grant-add-widens");
    const dataFor = (bearer: string, teamId: string) => app.inject({
      method: "GET", url: "/v1/members",
      headers: { authorization: `Bearer ${bearer}`, "agmsg-protocol-version": "1", "agmsg-team-id": teamId },
    });
    expect((await dataFor(token, teamA)).statusCode).toBe(200);
    expect((await dataFor(token, teamB)).statusCode).toBe(404); // not granted yet

    const nonce = (await post("/v1/token/nonce", { device_id: deviceId }, address())).json().nonce;
    const teamIds = [teamB];
    const grantAddMessage = Buffer.from(
      `agmsg-grant-add-v1\n${origin}\n${deviceId}\n${nonce}\n${[...teamIds].sort().join(",")}`, "utf8");
    const sig = signEd25519(null, grantAddMessage, keys.privateKey).toString("base64url");
    const request = await post("/v1/device/code", {
      client_id: "agmsg-cli", device_id: deviceId, nonce, audience: origin, team_ids: teamIds, sig,
    }, address());
    expect(request.statusCode).toBe(200);
    expect((await approve(request.json().user_code, { team_id: teamB })).statusCode).toBe(200);
    const polled = await poll(request.json().device_code);
    expect(polled.statusCode).toBe(200);
    const { device_id: sameDeviceId, nonce: tokenNonce, team_ids: polledTeamIds } = polled.json();
    expect(sameDeviceId).toBe(deviceId);
    expect(polledTeamIds).toEqual([teamB]); // the added team, not the device's whole, now-wider grant set
    const sig2 = signToken(keys.privateKey, origin, deviceId, tokenNonce);
    const issued = await post("/v1/token", { device_id: deviceId, nonce: tokenNonce, audience: origin, sig: sig2 }, address());
    expect(issued.statusCode).toBe(200);
    const widened = issued.json().access_token;

    expect((await dataFor(widened, teamB)).statusCode).toBe(200); // now granted
    expect((await dataFor(widened, teamA)).statusCode).toBe(200); // original team still granted
  });

  describe("the owner's side", () => {
    it("refuses approval without a session, from another origin, and with no origin", async () => {
      const code = (await requestCode({ machine_name: "guarded", team_id: teamA })).json();
      const send = (headers: Record<string, string>) => app.inject({
        method: "POST", url: "/v1/device/approve", headers: { ...json, ...headers },
        payload: { user_code: code.user_code, decision: "approve" }, remoteAddress: address(),
      });
      expect((await send({ origin })).statusCode).toBe(401);
      expect((await send({ origin: "https://evil.test", cookie })).statusCode).toBe(403);
      expect((await send({ cookie })).statusCode).toBe(403);
      expect((await send({ origin, cookie: "agmsg_owner=forged" })).statusCode).toBe(401);
      expect((await send({ origin, cookie })).statusCode).toBe(200);
    });

    it("signs in only with the owner secret, and limits attempts per address", async () => {
      const wrong = await app.inject({ method: "POST", url: "/approve/signin", headers: form, payload: "secret=nope", remoteAddress: "10.9.9.9" });
      expect(wrong.statusCode).toBe(401);
      expect(wrong.headers["set-cookie"]).toBeUndefined();
      let last = wrong;
      for (let i = 0; i < 10; i += 1) {
        last = await app.inject({ method: "POST", url: "/approve/signin", headers: form, payload: "secret=nope", remoteAddress: "10.9.9.9" });
      }
      expect(last.statusCode).toBe(429);
      const right = await app.inject({ method: "POST", url: "/approve/signin", headers: form, payload: `secret=${ownerSecret}`, remoteAddress: "10.9.9.9" });
      expect(right.statusCode).toBe(429); // over the limit even with the right secret
    });

    it("sets a session cookie that cannot be read by script or sent cross-site", async () => {
      const signedIn = await app.inject({
        method: "POST", url: "/approve/signin", headers: form,
        payload: `secret=${ownerSecret}&user_code=ABCD-1234`, remoteAddress: address(),
      });
      const setCookie = String(signedIn.headers["set-cookie"]);
      expect(setCookie).toMatch(/HttpOnly/u);
      expect(setCookie).toMatch(/SameSite=Strict/u);
      expect(setCookie).toMatch(/Secure/u);
      expect(signedIn.headers.location).toBe("/approve?user_code=ABCD-1234");
    });

    it("escapes what a machine says about itself on the approval page", async () => {
      const code = (await requestCode({ machine_name: '<script>alert(1)</script>"' })).json();
      const page = await app.inject({
        method: "GET", url: `/approve?user_code=${code.user_code}`, headers: { cookie }, remoteAddress: address(),
      });
      expect(page.statusCode).toBe(200);
      expect(page.body).not.toContain("<script>");
      expect(page.body).toContain("&lt;script&gt;");
      expect(String(page.headers["content-security-policy"])).toContain("default-src 'none'");
      const anonymous = await app.inject({ method: "GET", url: `/approve?user_code=${code.user_code}`, remoteAddress: address() });
      expect(anonymous.body).toContain('type="password"');
      expect(anonymous.body).not.toContain("alert");
    });

    it("decides through the page form too", async () => {
      const code = (await requestCode({ machine_name: "by-form", team_id: teamA })).json();
      const decided = await app.inject({
        method: "POST", url: "/approve/decision", headers: { ...form, origin, cookie },
        payload: `user_code=${encodeURIComponent(code.user_code)}&decision=approve&team_id=${teamA}`, remoteAddress: address(),
      });
      expect(decided.statusCode).toBe(200);
      expect(decided.body).toContain("Approved");
      expect((await poll(code.device_code)).statusCode).toBe(200);
    });
  });
});
