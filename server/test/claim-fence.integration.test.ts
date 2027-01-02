import { randomBytes, randomUUID } from "node:crypto";
import { Pool } from "pg";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { generateX25519Identity, identityToRecipient } from "age-encryption";
import { recordRelease } from "../src/claim-fence.js";
import { createKeyfileBackend } from "../src/escrow.js";
import { insertBearerDevice, signedEpochBody, withBearer } from "./helpers/bearer.js";
import { migrate } from "../src/db.js";
import { inTransaction } from "../src/db.js";
import { testConfig } from "./helpers/config.js";

// The claim-generation fence: a gateway sends Agmsg-Claim-Generation, the
// connect that creates a team stores it, and every later request that names the
// team is compared with it. Without the header nothing here applies.
const databaseUrl = process.env.TEST_DATABASE_URL;
const describeDatabase = databaseUrl ? describe : describe.skip;

describeDatabase("claim-generation fence", () => {
  const schema = `agmsg_test_${randomBytes(8).toString("hex")}`;
  let admin: Pool;
  let pool: Pool;
  let app: ReturnType<typeof createApp>;

  const GEN_A = "1780000000000001";
  const GEN_B = "1780000000000002";
  const GEN_C = "1780000000000003";
  const base = { "content-type": "application/json", "agmsg-protocol-version": "1" };
  const member = (n: number) => `0198c200-0000-7000-8000-0000000001${String(n).padStart(2, "0")}`;
  const teamIdFor = (n: number) => `0198c200-0000-7000-8000-0000000002${String(n).padStart(2, "0")}`;
  let counter = 0;

  const connectBody = (teamId: string) => ({
    team_id: teamId, team_name: "fence-team", members: [{ member_id: member(++counter), name: `w-${counter}` }],
  });
  const connect = (teamId: string, generation?: string) => app.inject({
    method: "POST", url: "/v1/connect",
    headers: { ...base, ...(generation === undefined ? {} : { "agmsg-claim-generation": generation }) },
    payload: connectBody(teamId),
  });
  const counts = async (teamId: string) => {
    const one = async (sql: string) => Number((await pool.query<{ n: string }>(sql, [teamId])).rows[0]!.n);
    return {
      teams: await one("SELECT count(*)::text AS n FROM teams WHERE team_id = $1"),
      members: await one("SELECT count(*)::text AS n FROM members WHERE team_id = $1"),
      history: await one("SELECT count(*)::text AS n FROM member_identity_history WHERE team_id = $1"),
      policy: await one("SELECT count(*)::text AS n FROM team_policy_history WHERE team_id = $1"),
      messages: await one("SELECT count(*)::text AS n FROM messages WHERE team_id = $1"),
    };
  };
  const storedGeneration = async (teamId: string) =>
    (await pool.query<{ g: string | null }>("SELECT claim_generation::text AS g FROM teams WHERE team_id = $1", [teamId])).rows[0]?.g;

  beforeAll(async () => {
    admin = new Pool({ connectionString: databaseUrl });
    await admin.query(`CREATE SCHEMA ${schema}`);
    pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
    await migrate(pool);
    app = createApp(pool, testConfig({ databaseUrl: databaseUrl ?? "", port: 8789 }));
    await app.ready();
  });

  afterAll(async () => {
    await app?.close();
    await admin?.query(`DROP SCHEMA IF EXISTS ${schema} CASCADE`);
    await pool?.end();
    await admin?.end();
  });

  it("a connect without the header behaves as before and stores no generation", async () => {
    const teamId = teamIdFor(1);
    expect((await connect(teamId)).statusCode).toBe(200);
    expect(await storedGeneration(teamId)).toBeNull();
    const again = await connect(teamId);
    expect(again.statusCode).toBe(409);
    expect(again.json().error.code).toBe("team-already-exists");
  });

  it("a create stores the generation; the same generation again is the ordinary repeat", async () => {
    const teamId = teamIdFor(2);
    expect((await connect(teamId, GEN_A)).statusCode).toBe(200);
    expect(await storedGeneration(teamId)).toBe(GEN_A);
    const again = await connect(teamId, GEN_A);
    expect(again.statusCode).toBe(409);
    expect(again.json().error.code).toBe("team-already-exists");
    // Leading zeros name the same number.
    const zeros = await connect(teamId, `000${GEN_A}`);
    expect(zeros.json().error.code).toBe("team-already-exists");
  });

  it("a connect with another generation on an existing row is 409 claim-generation-mismatch and writes nothing", async () => {
    const teamId = teamIdFor(3);
    expect((await connect(teamId, GEN_B)).statusCode).toBe(200);
    const before = await counts(teamId);
    for (const generation of [GEN_A, GEN_C]) {
      const stale = await connect(teamId, generation);
      expect(stale.statusCode).toBe(409);
      expect(stale.json().error).toMatchObject({ code: "claim-generation-mismatch", details: { reason: "row" } });
    }
    expect(await counts(teamId)).toEqual(before);
    expect(await storedGeneration(teamId)).toBe(GEN_B);
  });

  it("a row made without a generation takes the first generation that arrives on a write, and is held to it", async () => {
    // Every team that exists on the day the fence is deployed is like this.
    const teamId = teamIdFor(4);
    expect((await connect(teamId)).statusCode).toBe(200);
    // A read carries the generation and passes, stamping nothing.
    const read = await app.inject({ method: "GET", url: "/v1/members",
      headers: { ...base, "agmsg-team-id": teamId, "agmsg-claim-generation": GEN_B } });
    expect(read.statusCode).toBe(200);
    expect(await storedGeneration(teamId)).toBeNull();
    // A repeat connect stamps it and is still told the team exists.
    const again = await connect(teamId, GEN_B);
    expect(again.statusCode).toBe(409);
    expect(again.json().error.code).toBe("team-already-exists");
    expect(await storedGeneration(teamId)).toBe(GEN_B);
    const stale = await connect(teamId, GEN_A);
    expect(stale.json().error).toMatchObject({ code: "claim-generation-mismatch", details: { reason: "row" } });
  });

  it("a write on an unstamped row stamps it, and another generation is refused afterwards", async () => {
    const teamId = teamIdFor(6);
    expect((await connect(teamId)).statusCode).toBe(200);
    const write = await app.inject({ method: "POST", url: "/v1/roster-snapshot",
      headers: { ...base, "agmsg-team-id": teamId, "agmsg-claim-generation": GEN_B },
      payload: { sequence: "5", epoch: 0, blob: "c2VhbGVkLXJvc3Rlci12MQ==" } });
    expect(write.statusCode).toBe(200);
    expect(await storedGeneration(teamId)).toBe(GEN_B);
    const other = await app.inject({ method: "POST", url: "/v1/roster-snapshot",
      headers: { ...base, "agmsg-team-id": teamId, "agmsg-claim-generation": GEN_A },
      payload: { sequence: "6", epoch: 0, blob: "c2VhbGVkLXJvc3Rlci12MQ==" } });
    expect(other.statusCode).toBe(409);
  });

  it("a malformed header is 400 and nothing is done", async () => {
    for (const bad of ["", "abc", "12.5", "-1", "1".repeat(21), " 1"]) {
      const teamId = teamIdFor(5);
      const response = await connect(teamId, bad);
      expect(response.statusCode, `header ${JSON.stringify(bad)}`).toBe(400);
      expect(response.json().error.code).toBe("invalid-request");
      expect((await counts(teamId)).teams).toBe(0);
    }
  });

  describe("every route that names a team by id", () => {
    const teamId = teamIdFor(10);
    const messageBody = { messages: [{ id: randomUUID(), envelope: { v: 1, cipher: "none", key_id: null, blob: "aGVsbG8=" } }] };
    const routes: Array<{ name: string; method: "GET" | "POST"; url: string; payload?: unknown }> = [
      { name: "capabilities", method: "GET", url: "/v1/capabilities" },
      { name: "members", method: "GET", url: "/v1/members" },
      { name: "messages get", method: "GET", url: "/v1/messages?after=0" },
      { name: "messages post", method: "POST", url: "/v1/messages", payload: messageBody },
      { name: "read-state sync", method: "POST", url: "/v1/read-state/sync", payload: { updates: [], page_after: null, page_limit: 10 } },
      { name: "roster-snapshot post", method: "POST", url: "/v1/roster-snapshot", payload: { sequence: "5", epoch: 0, blob: "c2VhbGVkLXJvc3Rlci12MQ==" } },
      { name: "roster-snapshot get", method: "GET", url: "/v1/roster-snapshot" },
      { name: "team snapshot", method: "GET", url: `/v1/teams/${teamId}` },
      { name: "team messages", method: "GET", url: `/v1/teams/${teamId}/messages?after=0` },
    ];

    beforeAll(async () => { expect((await connect(teamId, GEN_B)).statusCode).toBe(200); });

    for (const route of routes) {
      it(`${route.name}: the current generation and no generation pass; an older or newer one is 409 and writes nothing`, async () => {
        const send = (generation?: string) => app.inject({
          method: route.method, url: route.url,
          headers: { ...base, "agmsg-team-id": teamId, ...(generation === undefined ? {} : { "agmsg-claim-generation": generation }) },
          ...(route.payload === undefined ? {} : { payload: route.payload as object }),
        });
        const before = await counts(teamId);
        const rosterBefore = (await pool.query("SELECT count(*)::int AS n FROM roster_snapshots WHERE team_id = $1", [teamId])).rows[0]!.n;
        for (const generation of [GEN_A, GEN_C]) {
          const refused = await send(generation);
          expect(refused.statusCode, `${route.name} with ${generation}`).toBe(409);
          expect(refused.json().error).toMatchObject({ code: "claim-generation-mismatch", details: { reason: "row" } });
        }
        expect(await counts(teamId)).toEqual(before);
        expect((await pool.query("SELECT count(*)::int AS n FROM roster_snapshots WHERE team_id = $1", [teamId])).rows[0]!.n).toBe(rosterBefore);
        const ok = await send(GEN_B);
        expect(ok.statusCode, `${route.name} with the current generation`).toBe(200);
        const open = await send();
        expect(open.statusCode, `${route.name} without a generation`).toBe(200);
      });
    }

    it("a request for a team that does not exist is still 404, header or not", async () => {
      const response = await app.inject({ method: "GET", url: "/v1/members",
        headers: { ...base, "agmsg-team-id": teamIdFor(99), "agmsg-claim-generation": GEN_A } });
      expect(response.statusCode).toBe(404);
    });
  });

  describe("release tombstone", () => {
    // What the cloud's purge does in its own code: every row of the team goes.
    // Here that is each table with a team_id, dependents first.
    const purge = async (client: import("pg").PoolClient, teamId: string) => {
      const tables = (await client.query<{ table_name: string }>(
        `SELECT table_name FROM information_schema.columns
          WHERE table_schema = current_schema() AND column_name = 'team_id' AND table_name <> 'teams'
            AND table_name <> 'team_release_tombstones'`)).rows.map((row) => row.table_name);
      for (const table of tables) await client.query(`DELETE FROM "${table}" WHERE team_id = $1`, [teamId]);
      await client.query("DELETE FROM teams WHERE team_id = $1", [teamId]);
    };
    const release = (teamId: string, generation: string) => inTransaction(pool, async (client) => {
      await recordRelease(client, teamId, generation);
      await purge(client, teamId);
    });

    it("a connect at or below the released generation is refused after the purge, and a newer claim creates", async () => {
      const teamId = teamIdFor(20);
      expect((await connect(teamId, GEN_A)).statusCode).toBe(200);
      await release(teamId, GEN_A);
      for (const generation of [GEN_A, "1780000000000000"]) {
        const stale = await connect(teamId, generation);
        expect(stale.statusCode, generation).toBe(409);
        expect(stale.json().error).toMatchObject({ code: "claim-generation-mismatch", details: { reason: "released" } });
      }
      expect((await counts(teamId)).teams).toBe(0);
      expect((await connect(teamId, GEN_B)).statusCode).toBe(200);
      expect(await storedGeneration(teamId)).toBe(GEN_B);
    });

    it("a slow connect that arrives after another claim recreated the row is refused", async () => {
      const teamId = teamIdFor(21);
      expect((await connect(teamId, GEN_A)).statusCode).toBe(200);
      await release(teamId, GEN_A);
      expect((await connect(teamId, GEN_B)).statusCode).toBe(200);
      const before = await counts(teamId);
      const slow = await connect(teamId, GEN_A);
      expect(slow.statusCode).toBe(409);
      // The tombstone covers GEN_A before the row is even looked at.
      expect(slow.json().error.code).toBe("claim-generation-mismatch");
      expect(await counts(teamId)).toEqual(before);
      expect(await storedGeneration(teamId)).toBe(GEN_B);
    });

    it("the tombstone keeps the highest released generation, whatever order releases arrive in", async () => {
      const teamId = teamIdFor(22);
      await inTransaction(pool, (client) => recordRelease(client, teamId, GEN_C));
      await inTransaction(pool, (client) => recordRelease(client, teamId, GEN_A));
      const row = await pool.query<{ g: string }>("SELECT released_generation::text AS g FROM team_release_tombstones WHERE team_id = $1", [teamId]);
      expect(row.rows).toEqual([{ g: GEN_C }]);
      expect((await connect(teamId, GEN_B)).statusCode).toBe(409);
    });

    it("a connect that is blocked behind the release's lock sees the tombstone when it gets the lock", async () => {
      const teamId = teamIdFor(23);
      expect((await connect(teamId, GEN_A)).statusCode).toBe(200);
      const holder = await pool.connect();
      await holder.query("BEGIN");
      await recordRelease(holder, teamId, GEN_A);
      await purge(holder, teamId);
      const slow = connect(teamId, GEN_A);
      await new Promise((resolve) => setTimeout(resolve, 300));
      await holder.query("COMMIT");
      holder.release();
      const response = await slow;
      expect(response.statusCode).toBe(409);
      expect(response.json().error.details.reason).toBe("released");
      expect((await counts(teamId)).teams).toBe(0);
    });

    it("a connect without a generation ignores the tombstone, as before", async () => {
      const teamId = teamIdFor(24);
      await inTransaction(pool, (client) => recordRelease(client, teamId, GEN_C));
      expect((await connect(teamId)).statusCode).toBe(200);
    });

    it("cleanup that does not release leaves a live row whose generation matches", async () => {
      const teamId = teamIdFor(25);
      expect((await connect(teamId, GEN_B)).statusCode).toBe(200);
      await inTransaction(pool, (client) => recordRelease(client, teamId, GEN_A));
      const member = await app.inject({ method: "GET", url: "/v1/members",
        headers: { ...base, "agmsg-team-id": teamId, "agmsg-claim-generation": GEN_B } });
      expect(member.statusCode).toBe(200);
    });
  });

  describe("on a real socket", () => {
    // light-my-request hands the body over differently from a real connection;
    // the fence must hold on the real transport too, or it is off where it matters.
    const teamId = teamIdFor(30);
    let base_url = "";
    beforeAll(async () => {
      expect((await connect(teamId, GEN_B)).statusCode).toBe(200);
      base_url = await app.listen({ host: "127.0.0.1", port: 0 });
    });
    const post = (path: string, body: unknown, generation: string | null) => fetch(`${base_url}${path}`, {
      method: "POST",
      headers: { ...base, "agmsg-team-id": teamId, ...(generation === null ? {} : { "agmsg-claim-generation": generation }) },
      body: JSON.stringify(body),
    });
    const messageBody = { messages: [{ id: randomUUID(), envelope: { v: 1, cipher: "none", key_id: null, blob: "aGVsbG8=" } }] };
    const writes = [
      ["/v1/messages", messageBody],
      ["/v1/read-state/sync", { updates: [], page_after: null, page_limit: 10 }],
      ["/v1/read-state/ranges", { updates: [], page_after: null, page_limit: 10 }],
      ["/v1/roster-snapshot", { sequence: "5", epoch: 0, blob: "c2VhbGVkLXJvc3Rlci12MQ==" }],
    ] as const;
    for (const [path, body] of writes) {
      it(`POST ${path} with another generation is 409 and writes nothing; the current one and none pass`, async () => {
        const before = await counts(teamId);
        const refused = await post(path, body, GEN_A);
        expect(refused.status).toBe(409);
        expect(((await refused.json()) as { error: { code: string } }).error.code).toBe("claim-generation-mismatch");
        expect(await counts(teamId)).toEqual(before);
        expect((await post(path, body, GEN_B)).status).toBe(200);
        expect((await post(path, body, null)).status).toBe(200);
      });
    }
    it("a GET with another generation is 409 on the real socket too", async () => {
      const response = await fetch(`${base_url}/v1/messages?after=0`,
        { headers: { ...base, "agmsg-team-id": teamId, "agmsg-claim-generation": GEN_A } });
      expect(response.status).toBe(409);
    });
  });

  it("a repeat connect that read an unstamped row waits for a write that stamps another generation, then refuses", async () => {
    const teamId = teamIdFor(7);
    expect((await connect(teamId)).statusCode).toBe(200);
    const writer = await pool.connect();
    try {
      await writer.query("BEGIN");
      await writer.query("SELECT 1 FROM teams WHERE team_id = $1 FOR UPDATE", [teamId]);
      await writer.query("UPDATE teams SET claim_generation = $2 WHERE team_id = $1 AND claim_generation IS NULL", [teamId, GEN_A]);
      const repeat = connect(teamId, GEN_B);
      await new Promise((resolve) => setTimeout(resolve, 300));
      await writer.query("COMMIT");
      const response = await repeat;
      expect(response.statusCode).toBe(409);
      expect(response.json().error).toMatchObject({ code: "claim-generation-mismatch", details: { reason: "row" } });
      expect(await storedGeneration(teamId)).toBe(GEN_A);
    } finally { writer.release(); }
  });

  it("both profiles list claim-fence in the origin features of health", async () => {
    const open = await app.inject({ method: "GET", url: "/v1/health", headers: base });
    expect(open.json().features).toEqual(["claim-fence"]);
    const accounts = withBearer(createApp(pool, testConfig({
      profile: "accounts", ownerSecret: "0123456789abcdef0123456789abcdef",
      publicUrl: "https://agmsg.test", databaseUrl: databaseUrl ?? "", port: 8790,
    })));
    await accounts.ready();
    try {
      const response = await accounts.inject({ method: "GET", url: "/v1/health" });
      expect(response.json().features).toContain("claim-fence");
    } finally { await accounts.close(); }
  });

  describe("key routes behind a bearer token", () => {
    const keyTeam = teamIdFor(40);
    const backend = createKeyfileBackend(randomBytes(32));
    let keyApp: ReturnType<typeof createApp>;
    let device: { secret: string };
    const wire = { "agmsg-protocol-version": "1" };

    beforeAll(async () => {
      expect((await connect(keyTeam, GEN_B)).statusCode).toBe(200);
      const deviceIdentity = await generateX25519Identity();
      device = await insertBearerDevice(pool, {
        teamId: keyTeam, name: "key-device", deviceType: "claude-code", active: true,
        devicePubkey: await identityToRecipient(deviceIdentity),
      });
      keyApp = withBearer(createApp(pool, testConfig({
        profile: "accounts", ownerSecret: "0123456789abcdef0123456789abcdef",
        publicUrl: "https://agmsg.test", databaseUrl: databaseUrl ?? "", port: 8791,
      }), { escrow: backend }));
      await keyApp.ready();
    });
    afterAll(async () => { await keyApp?.close(); });

    const epochRows = async () =>
      Number((await pool.query<{ n: string }>("SELECT count(*)::text AS n FROM team_key_epochs WHERE team_id = $1", [keyTeam])).rows[0]!.n);

    it("POST keys/epochs and GET keys/bundle with another generation are 409 and write nothing; the current one passes", async () => {
      const identity = await generateX25519Identity();
      const recipient = await identityToRecipient(identity);
      const keyId = `k1-${randomBytes(3).toString("hex")}`;
      const epoch = { epoch: 1, key_id: keyId, identity, recipient, snapshot: {
        profile: "age-v1", team_id: keyTeam, epoch_revision: "0", writer_generation: "0", authorized_writers: [keyId],
        previous_snapshot_sha256: null,
        history: [{ epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1", key_id: keyId, recipients: [recipient] }],
      } };
      const send = (generation: string | null) => keyApp.inject({
        method: "POST", url: `/t/${device.secret}/v1/keys/epochs`,
        headers: { ...wire, "content-type": "application/json", ...(generation === null ? {} : { "agmsg-claim-generation": generation }) },
        payload: signedEpochBody(device.secret, epoch),
      });
      const refused = await send(GEN_A);
      expect(refused.statusCode).toBe(409);
      expect(refused.json().error).toMatchObject({ code: "claim-generation-mismatch", details: { reason: "row" } });
      expect(await epochRows()).toBe(0);
      const bundle = (generation: string) => keyApp.inject({
        method: "GET", url: `/t/${device.secret}/v1/keys/bundle`,
        headers: { ...wire, "agmsg-claim-generation": generation },
      });
      const staleBundle = await bundle(GEN_A);
      expect(staleBundle.statusCode).toBe(409);
      expect(staleBundle.json().error.code).toBe("claim-generation-mismatch");
      // The current generation reaches the route's own answer, not the fence.
      expect((await send(GEN_B)).statusCode).toBe(201);
      expect(await epochRows()).toBe(1);
      expect((await bundle(GEN_B)).statusCode).toBe(200);
      expect((await bundle(GEN_C)).statusCode).toBe(409);
    });
  });
});
