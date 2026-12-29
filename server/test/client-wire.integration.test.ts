import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { randomBytes } from "node:crypto";
import { Pool } from "pg";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { createKeyfileBackend } from "../src/escrow.js";
import { migrate } from "../src/db.js";
import { testConfig } from "./helpers/config.js";

// The sync client's own code against this server over real HTTP: the device keys and the
// device/code body it builds, the access token it gets, the Bearer request it sends (through
// the same curl config file the shell side uses), and the epoch body its CLI writes.

const databaseUrl = process.env.TEST_DATABASE_URL;
const describeDatabase = databaseUrl ? describe : describe.skip;

const teamId = "018f3f7e-0000-7000-8000-0000000000c1";
const ownerSecret = "0123456789abcdef0123456789abcdef";
const form = { "content-type": "application/x-www-form-urlencoded" };
const json = { "content-type": "application/json" };
const repo = resolve(__dirname, "..", "..");

async function freePort(): Promise<number> {
  return new Promise((done, fail) => {
    const probe = createServer();
    probe.once("error", fail);
    probe.listen(0, "127.0.0.1", () => {
      const { port } = probe.address() as { port: number };
      probe.close(() => done(port));
    });
  });
}

describeDatabase("sync client against the reference server", () => {
  const schema = `agmsg_test_${randomBytes(8).toString("hex")}`;
  let admin: Pool;
  let pool: Pool;
  let app: ReturnType<typeof createApp>;
  let origin = "";
  let home = "";
  let cookie = "";

  beforeAll(async () => {
    admin = new Pool({ connectionString: databaseUrl });
    await admin.query(`CREATE SCHEMA ${schema}`);
    pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
    await migrate(pool);
    await pool.query(`INSERT INTO teams (team_id, team_name) VALUES ($1, 'client-wire')`, [teamId]);
    await pool.query(
      `INSERT INTO team_policy_history (team_id, policy_revision, effective_from_seq,
         accepted_envelope_versions, write_allowed_ciphers)
       VALUES ($1, 0, 1, ARRAY[1], ARRAY['none', 'age-v1']::TEXT[])`, [teamId]);
    const port = await freePort();
    origin = `http://127.0.0.1:${port}`;
    app = createApp(pool, testConfig({
      profile: "accounts", ownerSecret, publicUrl: origin, databaseUrl: databaseUrl ?? "",
    }), { escrow: createKeyfileBackend(randomBytes(32)) });
    await app.listen({ host: "127.0.0.1", port });
    const signedIn = await app.inject({
      method: "POST", url: "/approve/signin", headers: form,
      payload: `secret=${ownerSecret}`, remoteAddress: "10.9.0.1",
    });
    cookie = String(signedIn.headers["set-cookie"]).split(";")[0] ?? "";
    home = mkdtempSync(join(tmpdir(), "agmsg-client-wire-"));
  });

  afterAll(async () => {
    await app.close();
    await pool.end();
    if (!/^agmsg_test_[0-9a-f]{16}$/.test(schema)) throw new Error("refusing to remove an unexpected test schema");
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
    rmSync(home, { recursive: true, force: true });
  });

  it("approves a device made by the client, issues it a token, and takes its signed epoch", async () => {
    const client = await import(resolve(repo, "scripts/internal/device-token.mjs"));
    const keys = client.ensureDevice(home);
    const body = client.codeBody(home, { teamIds: [teamId], machineName: "client-wire-machine" });

    // device/code, over the wire, with the body the client builds
    const codeRes = await fetch(`${origin}/v1/device/code`, { method: "POST", headers: json, body: JSON.stringify(body) });
    expect(codeRes.status, await codeRes.clone().text()).toBe(200);
    const code = await codeRes.json() as { device_code: string; user_code: string };

    const approved = await app.inject({
      method: "POST", url: "/v1/device/approve", remoteAddress: "10.9.0.2",
      headers: { ...json, origin, cookie }, payload: { user_code: code.user_code, decision: "approve" },
    });
    expect(approved.statusCode, approved.body).toBe(200);

    const pollRes = await fetch(`${origin}/v1/device/token`, {
      method: "POST", headers: json, body: JSON.stringify({ device_code: code.device_code, client_id: "agmsg-cli" }),
    });
    expect(pollRes.status).toBe(200);
    const ready = await pollRes.json() as { device_id: string; nonce: string; team_ids?: string[] };
    expect(Object.keys(ready).sort()).toEqual(["device_id", "nonce", "team_ids"]);

    // the client's own exchange: nonce signed with the device key, audience in the body
    const issued = await client.adopt(origin, home, ready.device_id, ready.nonce);
    expect(issued.status).toBe("ok");
    expect(client.infoFor(home, origin)).toMatchObject({ device_id: ready.device_id, state: "ok" });

    // a data request carrying the token, sent by curl through the config file the shell side writes
    const cfg = join(home, "auth.cfg");
    expect((await client.writeCurlConfig(origin, home, cfg)).status).toBe("ok");
    // async: this process also runs the server, so a blocking spawn would deadlock it
    const curl = await promisify(execFile)("curl", ["-sS", "-o", "/dev/null", "-w", "%{http_code}", "-K", cfg,
      "-H", `Agmsg-Team-ID: ${teamId}`, "-H", "Agmsg-Protocol-Version: 1", `${origin}/v1/devices`]);
    expect(curl.stdout).toBe("200");

    // the epoch body the client's own command writes is accepted as sent
    const current = { key_id: "client-key-1", epoch_revision: 0, writer_generation: 0,
      recipient: keys.recipient, previous_snapshot_sha256: null };
    const config = { name: "client-wire", remote_key: { current, epochs: [current] }, remote_binding: {
      endpoint: origin, server_instance_id: "018f3f7e-1111-7000-8000-000000000001",
      remote_team_id: teamId, protocol_version: 1, cipher_profile: "age-v1", team_mode: "default",
      connected_at: "2026-12-29T00:00:00Z", disconnected_at: null,
      capabilities: { write_allowed_ciphers: ["age-v1"] } } };
    mkdirSync(join(home, "teams", "client-wire"), { recursive: true });
    writeFileSync(join(home, "teams", "client-wire", "config.json"), JSON.stringify(config));
    mkdirSync(join(home, "run", "remote-credentials", "client-wire", "keys"), { recursive: true });
    copyFileSync(keys.age_identity_file, join(home, "run", "remote-credentials", "client-wire", "keys", "client-key-1.key"));
    const sync = await import(resolve(repo, "scripts/internal/remote-sync.mjs"));
    const snapshotFile = join(home, "snapshot.json");
    writeFileSync(snapshotFile, JSON.stringify(sync.initialAgeSnapshot(config, "client-wire")));
    // Body construction may ask this server about account-key support, so keep its event loop running.
    const made = await promisify(execFile)(process.execPath, [
      resolve(repo, "scripts/internal/remote-sync.mjs"), "escrow-epoch-body", "--team", "client-wire",
      "--epoch", "1", "--key-id", "client-key-1", "--recipient", keys.recipient,
      "--identity", keys.age_identity_file, "--snapshot", snapshotFile, "--team-id", teamId,
    ], { encoding: "utf8", env: { ...process.env, AGMSG_SYNC_CONNECTION_DIR: home, AGMSG_SYNC_STORAGE_DIR: home, SKILL_DIR: home } });
    const epochBody = JSON.parse(made.stdout);
    expect(Object.keys(epochBody).sort()).toEqual(["epoch", "identity", "key_id", "recipient", "sig", "snapshot_b64"]);
    const token = JSON.parse((await import("node:fs")).readFileSync(issued.file, "utf8")).access_token as string;
    const send = () => fetch(`${origin}/v1/keys/epochs`, {
      method: "POST",
      headers: { ...json, authorization: `Bearer ${token}`, "agmsg-team-id": teamId, "agmsg-protocol-version": "1" },
      body: made.stdout,
    });
    const first = await send();
    expect(first.status, await first.clone().text()).toBe(201);
    expect(await first.json()).toEqual({ status: "registered", epoch: 1 });
    const again = await send();
    expect(again.status).toBe(200);
  });
});
