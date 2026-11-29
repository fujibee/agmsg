import { randomBytes } from "node:crypto";
import { Decrypter, generateX25519Identity, identityToRecipient } from "age-encryption";
import { Pool } from "pg";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { insertDevice } from "../src/accounts/capability.js";
import { removeDevice } from "../src/accounts/device-removal.js";
import { snapshotDigest } from "../src/canonical.js";
import { migrate } from "../src/db.js";
import { createKeyfileBackend } from "../src/escrow.js";
import { fencedKeyIds } from "../src/fence.js";
import { testConfig } from "./helpers/config.js";

const databaseUrl = process.env.TEST_DATABASE_URL;
const describeDatabase = databaseUrl ? describe : describe.skip;

const team = "018f3f7e-0000-7000-8000-0000000000c3";
const origin = "https://agmsg.test";
const wire = { "agmsg-protocol-version": "1" };
const json = { ...wire, "content-type": "application/json" };

async function epochOf(epoch: number, previous: { snapshot: Record<string, unknown> } | null) {
  const identity = await generateX25519Identity();
  const recipient = await identityToRecipient(identity);
  const keyId = `k${epoch}-${randomBytes(3).toString("hex")}`;
  const history = [
    ...((previous?.snapshot.history as unknown[]) ?? []),
    { epoch_revision: String(epoch - 1), effective_from_seq: String(epoch * 10 - 9),
      cipher: "age-v1", key_id: keyId, recipients: [recipient] },
  ];
  const snapshot = {
    profile: "age-v1", team_id: team, epoch_revision: String(epoch - 1),
    writer_generation: String(epoch - 1), authorized_writers: [keyId],
    previous_snapshot_sha256: previous ? snapshotDigest(previous.snapshot) : null, history,
  };
  return { epoch, key_id: keyId, identity, recipient, snapshot };
}

describeDatabase("escrowed team keys over a capability URL", () => {
  const schema = `agmsg_test_${randomBytes(8).toString("hex")}`;
  const backend = createKeyfileBackend(randomBytes(32));
  let admin: Pool;
  let pool: Pool;
  let app: ReturnType<typeof createApp>;
  let off: ReturnType<typeof createApp>;
  let device: { secret: string; deviceId: string };
  let deviceIdentity: string;

  const post = (secret: string, url: string, payload: object, target = app) =>
    target.inject({ method: "POST", url: `/t/${secret}/v1/keys/${url}`, headers: json, payload });
  const bundle = (secret: string, target = app) =>
    target.inject({ method: "GET", url: `/t/${secret}/v1/keys/bundle`, headers: wire });

  beforeAll(async () => {
    admin = new Pool({ connectionString: databaseUrl });
    await admin.query(`CREATE SCHEMA ${schema}`);
    pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
    await migrate(pool);
    await pool.query(`INSERT INTO teams (team_id, team_name) VALUES ($1, 'keys-team')`, [team]);
    await pool.query(
      `INSERT INTO team_policy_history (team_id, policy_revision, effective_from_seq,
         accepted_envelope_versions, write_allowed_ciphers)
       VALUES ($1, 0, 1, ARRAY[1], ARRAY['none', 'age-v1']::TEXT[])`, [team]);
    const config = testConfig({
      profile: "accounts", ownerSecret: "0123456789abcdef0123456789abcdef",
      publicUrl: origin, databaseUrl: databaseUrl ?? "",
    });
    app = createApp(pool, config, { escrow: backend });
    off = createApp(pool, config);
    await app.ready();
    await off.ready();
    device = await insertDevice(pool, { teamId: team, name: "d1", deviceType: "test", active: true });
    deviceIdentity = await generateX25519Identity();
    const registered = await app.inject({
      method: "POST", url: "/v1/devices",
      headers: { authorization: `Bearer ${device.secret}`, "content-type": "application/json" },
      payload: { team_id: team, device_pubkey: await identityToRecipient(deviceIdentity), label: "d1" },
    });
    expect(registered.statusCode).toBe(201);
  });

  afterAll(async () => {
    await app.close();
    await off.close();
    await pool.end();
    if (!/^agmsg_test_[0-9a-f]{16}$/.test(schema)) throw new Error("refusing to remove an unexpected test schema");
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  });

  it("stores the identity wrapped, never in the clear, and the recipient shows in the device list", async () => {
    const first = await epochOf(1, null);
    const answer = await post(device.secret, "epochs", first);
    expect(answer.statusCode).toBe(201);
    const { rows } = await pool.query(
      `SELECT wrap_kind, key_ref, wrapped_key FROM team_key_epochs WHERE team_id = $1 AND epoch = 1`, [team]);
    expect(rows[0].wrap_kind).toBe("keyfile");
    expect(rows[0].key_ref).toBe(backend.keyRef);
    expect(Buffer.from(rows[0].wrapped_key).includes(Buffer.from(first.identity))).toBe(false);
    const listed = await app.inject({
      method: "GET", url: "/v1/devices", headers: { authorization: `Bearer ${device.secret}` } });
    expect(listed.json().devices[0].devicePubkey).toMatch(/^age1/u);
  });

  it("opens the bundle with the device's own identity and records the release", async () => {
    const before = await pool.query(`SELECT count(*)::int AS n FROM key_releases WHERE device_id = $1`, [device.deviceId]);
    const answer = await bundle(device.secret);
    expect(answer.statusCode).toBe(200);
    expect(answer.headers["cache-control"]).toContain("no-store");
    const decrypter = new Decrypter();
    decrypter.addIdentity(deviceIdentity);
    const opened = JSON.parse(await decrypter.decrypt(Buffer.from(answer.json().bundle, "base64"), "text"));
    expect(opened.identities).toHaveLength(1);
    expect(opened.identities[0].identity).toMatch(/^AGE-SECRET-KEY-1/u);
    const after = await pool.query(
      `SELECT outcome FROM key_releases WHERE device_id = $1 ORDER BY created_at DESC`, [device.deviceId]);
    expect(after.rowCount).toBe(before.rows[0].n + 1);
    expect(after.rows[0].outcome).toBe("released");
  });

  it("publishing the next epoch leaves the fence a device removal put on the one before", async () => {
    const gone = await insertDevice(pool, { teamId: team, name: "gone", deviceType: "test", active: true });
    const current = (await pool.query(`SELECT key_id, snapshot FROM team_key_epochs WHERE team_id = $1 AND epoch = 1`, [team])).rows[0];
    expect((await removeDevice(pool, gone.deviceId)).ok).toBe(true);
    expect(await fencedKeyIds(pool, team, [current.key_id])).toEqual([current.key_id]);
    const second = await epochOf(2, { snapshot: current.snapshot });
    expect((await post(device.secret, "epochs", second)).statusCode).toBe(201);
    // The removed device could read that key: it stays refused for writes.
    expect(await fencedKeyIds(pool, team, [current.key_id, second.key_id])).toEqual([current.key_id]);
  });

  it("refuses a snapshot that does not extend the previous epoch's digest", async () => {
    const stored = (await pool.query(`SELECT snapshot FROM team_key_epochs WHERE team_id = $1 AND epoch = 2`, [team])).rows[0];
    const third = await epochOf(3, { snapshot: stored.snapshot });
    third.snapshot.previous_snapshot_sha256 = "0".repeat(64);
    const answer = await post(device.secret, "epochs", third);
    expect(answer.statusCode).toBe(422);
    expect(answer.json().error.code).toBe("snapshot_mismatch");
    expect((await pool.query(`SELECT 1 FROM team_key_epochs WHERE team_id = $1 AND epoch = 3`, [team])).rowCount).toBe(0);
  });

  it("records a failed release and returns no key when the wrap cannot be opened", async () => {
    await pool.query(`UPDATE team_key_epochs SET wrapped_key = '\\x00112233445566778899aabbccddeeff00112233' WHERE team_id = $1 AND epoch = 2`, [team]);
    const answer = await bundle(device.secret);
    expect(answer.statusCode).toBe(500);
    expect(answer.body).not.toContain("AGE-SECRET-KEY");
    const last = await pool.query(`SELECT outcome FROM key_releases WHERE device_id = $1 ORDER BY created_at DESC LIMIT 1`, [device.deviceId]);
    expect(last.rows[0].outcome).toBe("failed");
  });

  it("answers 503 on both key routes when no escrow backend is configured", async () => {
    for (const answer of [await bundle(device.secret, off), await post(device.secret, "epochs", {}, off)]) {
      expect(answer.statusCode).toBe(503);
      expect(answer.json().error.code).toBe("escrow_unavailable");
    }
  });

  it("registers a recipient once: the same key again is fine, another key is refused", async () => {
    const other = await insertDevice(pool, { teamId: team, name: "d2", deviceType: "test", active: true });
    const key = await identityToRecipient(await generateX25519Identity());
    const send = (pubkey: string) => app.inject({
      method: "POST", url: "/v1/devices",
      headers: { authorization: `Bearer ${other.secret}`, "content-type": "application/json" },
      payload: { team_id: team, device_pubkey: pubkey, label: "d2" },
    });
    expect((await send(key)).statusCode).toBe(201);
    expect((await send(key)).statusCode).toBe(201);
    const changed = await send(await identityToRecipient(await generateX25519Identity()));
    expect(changed.statusCode).toBe(409);
    expect(changed.json()).toEqual({ error: "device_key_mismatch" });
  });

  describe("against a removal that commits while a key request is in flight", () => {
    const team2 = "018f3f7e-0000-7000-8000-0000000000d4";
    // A gate holds a backend call open. `entered` settles once a request is
    // inside it, so a test starts its race from a known point, not a timer.
    const gate = () => {
      let open!: () => void;
      let enter!: () => void;
      const opened = new Promise<void>((resolve) => { open = resolve; });
      const entered = new Promise<void>((resolve) => { enter = resolve; });
      return { opened, open, entered, enter };
    };
    let racing: ReturnType<typeof createApp>;
    let wrapGate = { opened: Promise.resolve(), enter: () => {} };
    let unwrapGate = { opened: Promise.resolve(), enter: () => {} };
    const slow = {
      ...backend,
      wrap: async (...args: Parameters<typeof backend.wrap>) => {
        wrapGate.enter(); await wrapGate.opened; return backend.wrap(...args);
      },
      unwrap: async (...args: Parameters<typeof backend.unwrap>) => {
        unwrapGate.enter(); await unwrapGate.opened; return backend.unwrap(...args);
      },
    };

    async function enrolled(name: string) {
      const made = await insertDevice(pool, { teamId: team2, name, deviceType: "test", active: true });
      const identity = await generateX25519Identity();
      await pool.query(`UPDATE devices SET device_pubkey = $2 WHERE device_id = $1`,
        [made.deviceId, await identityToRecipient(identity)]);
      return made;
    }

    beforeAll(async () => {
      await pool.query(`INSERT INTO teams (team_id, team_name) VALUES ($1, 'race-team')`, [team2]);
      racing = createApp(pool, testConfig({
        profile: "accounts", ownerSecret: "0123456789abcdef0123456789abcdef",
        publicUrl: origin, databaseUrl: databaseUrl ?? "",
      }), { escrow: slow });
      await racing.ready();
    });
    afterAll(async () => { await racing.close(); });

    it("refuses an epoch from a device removed after it was authenticated, and keeps the fence", async () => {
      const sender = await enrolled("sender");
      const first = await epochOf(1, null);
      first.snapshot.team_id = team2;
      expect((await post(sender.secret, "epochs", first, racing)).statusCode).toBe(201);
      const second = await epochOf(2, { snapshot: first.snapshot });
      const hold = gate();
      wrapGate = hold;
      try {
        const inFlight = post(sender.secret, "epochs", second, racing);
        await hold.entered;
        expect((await removeDevice(pool, sender.deviceId)).ok).toBe(true);
        expect(await fencedKeyIds(pool, team2, [first.key_id])).toEqual([first.key_id]);
        hold.open();
        const answer = await inFlight;
        expect(answer.statusCode).toBe(401);
      } finally {
        hold.open();
        wrapGate = { opened: Promise.resolve(), enter: () => {} };
      }
      expect((await pool.query(`SELECT 1 FROM team_key_epochs WHERE team_id = $1 AND epoch = 2`, [team2])).rowCount).toBe(0);
      expect(await fencedKeyIds(pool, team2, [first.key_id])).toEqual([first.key_id]);
    });

    it("lets a release that began before a removal finish, and refuses the next one", async () => {
      const reader = await enrolled("reader");
      const hold = gate();
      unwrapGate = hold;
      try {
        const inFlight = bundle(reader.secret, racing);
        await hold.entered;
        let removed = false;
        const removal = removeDevice(pool, reader.deviceId).then((result) => { removed = true; return result; });
        // The removal is queued behind the release's device lock. Give it time to
        // (wrongly) finish; a correct server keeps it waiting.
        await new Promise((resolve) => setTimeout(resolve, 150));
        expect(removed).toBe(false);
        hold.open();
        expect((await inFlight).statusCode).toBe(200);
        expect((await removal).ok).toBe(true);
      } finally {
        hold.open();
        unwrapGate = { opened: Promise.resolve(), enter: () => {} };
      }
      expect((await bundle(reader.secret, racing)).statusCode).toBe(401);
    });
  });

  describe("fences against registration order", () => {
    const team3 = "018f3f7e-0000-7000-8000-0000000000e5";

    it("a removal that holds the team lock while reading the key is ordered against a registration", async () => {
      await pool.query(`INSERT INTO teams (team_id, team_name) VALUES ($1, 'order-team')`, [team3]);
      const keeper = await insertDevice(pool, { teamId: team3, name: "keeper", deviceType: "test", active: true });
      await pool.query(`UPDATE devices SET device_pubkey = $2 WHERE device_id = $1`,
        [keeper.deviceId, await identityToRecipient(await generateX25519Identity())]);
      const leaver = await insertDevice(pool, { teamId: team3, name: "leaver", deviceType: "test", active: true });
      const first = await epochOf(1, null);
      first.snapshot.team_id = team3;
      expect((await post(keeper.secret, "epochs", first)).statusCode).toBe(201);
      const second = await epochOf(2, first);
      second.snapshot.team_id = team3;

      // The removal reads the current key only after it holds the team lock, and
      // is held right there: a registration started now has to wait behind it.
      let release!: () => void;
      let reading!: () => void;
      const held = new Promise<void>((resolve) => { release = resolve; });
      const inside = new Promise<void>((resolve) => { reading = resolve; });
      const removal = removeDevice(pool, leaver.deviceId, async (client, teamId) => {
        reading();
        await held;
        return (await client.query(
          `SELECT key_id FROM team_key_epochs WHERE team_id = $1 ORDER BY epoch DESC LIMIT 1`, [teamId])).rows[0].key_id;
      });
      await inside;
      const registering = post(keeper.secret, "epochs", second);
      await new Promise((resolve) => setTimeout(resolve, 150));
      release();
      expect((await removal).ok).toBe(true);
      expect((await registering).statusCode).toBe(201);
      // The fence the removal put on epoch 1 is still there after epoch 2.
      expect(await fencedKeyIds(pool, team3, [first.key_id, second.key_id])).toEqual([first.key_id]);
    });

    it("publishing epoch N leaves every fence on an older epoch in place", async () => {
      const t = "018f3f7e-0000-7000-8000-0000000000e6";
      await pool.query(`INSERT INTO teams (team_id, team_name) VALUES ($1, 'older-team')`, [t]);
      const keeper = await insertDevice(pool, { teamId: t, name: "keeper", deviceType: "test", active: true });
      await pool.query(`UPDATE devices SET device_pubkey = $2 WHERE device_id = $1`,
        [keeper.deviceId, await identityToRecipient(await generateX25519Identity())]);
      const a = await epochOf(1, null); a.snapshot.team_id = t;
      const b = await epochOf(2, a); b.snapshot.team_id = t;
      const c = await epochOf(3, b); c.snapshot.team_id = t;
      expect((await post(keeper.secret, "epochs", a)).statusCode).toBe(201);
      expect((await post(keeper.secret, "epochs", b)).statusCode).toBe(201);
      // A fence left on epoch 1's key while epoch 2 is current.
      await pool.query(`INSERT INTO team_epoch_fences (team_id, key_id) VALUES ($1, $2), ($1, $3)`,
        [t, a.key_id, b.key_id]);
      expect((await post(keeper.secret, "epochs", c)).statusCode).toBe(201);
      expect(await fencedKeyIds(pool, t, [a.key_id, b.key_id, c.key_id]).then((ids) => ids.sort()))
        .toEqual([a.key_id, b.key_id].sort());
    });
  });
});
