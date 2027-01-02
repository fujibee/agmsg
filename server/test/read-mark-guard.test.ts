import { randomBytes } from "node:crypto";
import { Pool } from "pg";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { migrate } from "../src/db.js";
import { assertGuardFunction } from "../src/read-mark-guard.js";
import { testConfig } from "./helpers/config.js";

const databaseUrl = process.env.TEST_DATABASE_URL;
const describeDatabase = databaseUrl ? describe : describe.skip;

describeDatabase("read-mark guard on the read-state commit", () => {
  const schema = `agmsg_test_${randomBytes(8).toString("hex")}`;
  const teamId = "018f3f7e-0000-7000-8000-0000000000a1";
  const fresh = "018f3f7e-0000-7000-8000-0000000000a2";
  const stale = "018f3f7e-0000-7000-8000-0000000000a3";
  const device = "018f3f7e-0000-7000-8000-0000000000d1";
  const unknownWire = "750e8400-e29b-41d4-a716-446655440099";
  let admin: Pool;
  let pool: Pool;
  const headers = { "agmsg-protocol-version": "1", "agmsg-team-id": teamId };
  const guarded = (extra: Record<string, string> = {}) => ({ ...headers, "agmsg-read-device": device, ...extra });
  let guardedApp: ReturnType<typeof createApp>;
  let plainApp: ReturnType<typeof createApp>;

  const sync = (app: ReturnType<typeof createApp>, h: Record<string, string>, updates: unknown[]) =>
    app.inject({
      method: "POST",
      url: "/v1/read-state/sync",
      headers: h,
      payload: { updates, page_after: null, page_limit: 100 },
    });
  const frontier = async (member: string) =>
    (await pool.query<{ server_seq: string }>(
      "SELECT hi::text AS server_seq FROM read_ranges WHERE team_id=$1 AND member_id=$2 AND lo=0", [teamId, member],
    )).rows[0]?.server_seq ?? null;

  beforeAll(async () => {
    admin = new Pool({ connectionString: databaseUrl });
    await admin.query(`CREATE SCHEMA ${schema}`);
    pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
    await migrate(pool);
    await pool.query("INSERT INTO teams (team_id, team_name, current_seq) VALUES ($1, 'guard-team', 50)", [teamId]);
    await pool.query("INSERT INTO members (team_id, member_id, name) VALUES ($1, $2, 'fresh'), ($1, $3, 'stale')", [teamId, fresh, stale]);
    // A guard that treats a mark as stale when its counter is below the member's floor. It also counts its calls.
    await pool.query(`
      CREATE TABLE guard_floor (team_id uuid NOT NULL, member_id uuid NOT NULL, floor bigint NOT NULL, PRIMARY KEY (team_id, member_id));
      CREATE TABLE guard_calls (team uuid NOT NULL, device uuid NOT NULL, members uuid[] NOT NULL);
      CREATE FUNCTION guard_stale(t uuid, d uuid, members uuid[], counters bigint[]) RETURNS SETOF uuid
      LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO guard_calls VALUES (t, d, members);
        RETURN QUERY SELECT m FROM unnest(members, counters) AS x(m, c)
          JOIN guard_floor f ON f.member_id = m AND f.team_id = t WHERE c IS NULL OR c < f.floor;
      END $$;
    `);
    await pool.query("INSERT INTO guard_floor VALUES ($1, $2, 5)", [teamId, stale]);
    guardedApp = createApp(pool, testConfig({ databaseUrl: databaseUrl ?? "", readMarkGuardFn: "guard_stale" }));
    plainApp = createApp(pool, testConfig({ databaseUrl: databaseUrl ?? "" }));
    await guardedApp.ready();
    await plainApp.ready();
  });

  afterAll(async () => {
    await guardedApp.close();
    await plainApp.close();
    await pool.end();
    if (!/^agmsg_test_[0-9a-f]{16}$/.test(schema)) throw new Error("refusing to remove an unexpected test schema");
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  });

  beforeEach(async () => {
    await pool.query("DELETE FROM read_frontiers WHERE team_id=$1", [teamId]);
    await pool.query("DELETE FROM read_exact WHERE team_id=$1", [teamId]);
    await pool.query("DELETE FROM read_ranges WHERE team_id=$1", [teamId]);
    await pool.query("DELETE FROM guard_calls");
  });

  const marks = (stampStale: number | undefined) => [
    { member_id: fresh, server_seq: "10", exact_wire_ids: [], holder_counter: 9 },
    { member_id: stale, server_seq: "20", exact_wire_ids: [], ...(stampStale === undefined ? {} : { holder_counter: stampStale }) },
  ];

  it("drops only the stale member's mark, keeps every member in the answer, and calls the function once", async () => {
    const response = await sync(guardedApp, guarded(), marks(3));
    expect(response.statusCode).toBe(200);
    expect(await frontier(fresh)).toBe("10");
    expect(await frontier(stale)).toBeNull();
    const items = response.json().items as Array<{ member_id: string }>;
    expect(items.map((i) => i.member_id).sort()).toEqual([fresh, stale].sort());
    const calls = await pool.query<{ team: string; device: string; members: string[] }>("SELECT team::text, device::text, members::text[] FROM guard_calls");
    expect(calls.rows).toHaveLength(1);
    expect(calls.rows[0]!.team).toBe(teamId);
    expect(calls.rows[0]!.device).toBe(device);
    expect(calls.rows[0]!.members).toEqual([fresh, stale].sort());
  });

  it("applies a mark whose counter is current, and treats a missing counter as the function decides", async () => {
    expect((await sync(guardedApp, guarded(), marks(5))).statusCode).toBe(200);
    expect(await frontier(stale)).toBe("20");
    await pool.query("DELETE FROM read_ranges WHERE team_id=$1", [teamId]);
    await sync(guardedApp, guarded(), marks(undefined));
    expect(await frontier(stale)).toBeNull();
  });

  it("a stale mark does not fail validation and writes no exact id", async () => {
    const response = await sync(guardedApp, guarded(), [
      { member_id: stale, server_seq: "999", exact_wire_ids: [unknownWire], holder_counter: 1 },
      { member_id: fresh, server_seq: "10", exact_wire_ids: [], holder_counter: 9 },
    ]);
    expect(response.statusCode).toBe(200);
    expect((await pool.query("SELECT 1 FROM read_ranges WHERE team_id=$1 AND member_id=$2", [teamId, stale])).rowCount).toBe(0);
    expect(await frontier(fresh)).toBe("10");
    // The same marks from a fresh holder still fail as they always did.
    const plain = await sync(plainApp, headers, [{ member_id: stale, server_seq: "999", exact_wire_ids: [], holder_counter: 1 }]);
    expect(plain.statusCode).toBe(400);
  });

  it("on /v1/read-state/ranges drops the stale member's update whole and does not list it as deferred", async () => {
    const response = await guardedApp.inject({
      method: "POST",
      url: "/v1/read-state/ranges",
      headers: guarded(),
      payload: {
        updates: [
          { member_id: fresh, ranges: [["0", "10"]], holder_counter: 9 },
          { member_id: stale, ranges: [["0", "20"], ["999", "999"]], holder_counter: 3 },
        ],
        page_after: null,
        page_limit: 100,
      },
    });
    expect(response.statusCode).toBe(200);
    expect(response.json().deferred).toEqual([]);
    expect(await frontier(fresh)).toBe("10");
    expect(await frontier(stale)).toBeNull();
    const calls = await pool.query<{ members: string[] }>("SELECT members::text[] FROM guard_calls");
    expect(calls.rows).toHaveLength(1);
    expect(calls.rows[0]!.members).toEqual([fresh, stale].sort());
  });

  it("a member named twice is refused by the protocol before the guard is asked", async () => {
    const response = await sync(guardedApp, guarded(), [
      { member_id: stale, server_seq: "20", exact_wire_ids: [], holder_counter: 9 },
      { member_id: stale, server_seq: "21", exact_wire_ids: [], holder_counter: 2 },
    ]);
    expect(response.statusCode).toBe(400);
    expect((await pool.query("SELECT 1 FROM guard_calls")).rowCount).toBe(0);
  });

  it("judges the same member id and device separately in two teams", async () => {
    const other = "018f3f7e-0000-7000-8000-0000000000b1";
    await pool.query("INSERT INTO teams (team_id, team_name, current_seq) VALUES ($1, 'other-team', 50)", [other]);
    await pool.query("INSERT INTO members (team_id, member_id, name) VALUES ($1, $2, 'stale')", [other, stale]);
    // The floor of `stale` is 5 in the first team and none in the second.
    const second = await sync(guardedApp, { ...guarded(), "agmsg-team-id": other }, [
      { member_id: stale, server_seq: "20", exact_wire_ids: [], holder_counter: 1 },
    ]);
    expect(second.statusCode).toBe(200);
    expect((await pool.query("SELECT hi::text AS server_seq FROM read_ranges WHERE team_id=$1 AND member_id=$2 AND lo=0", [other, stale])).rows[0]?.server_seq).toBe("20");
    await sync(guardedApp, guarded(), [{ member_id: stale, server_seq: "20", exact_wire_ids: [], holder_counter: 1 }]);
    expect(await frontier(stale)).toBeNull();
    await pool.query("DELETE FROM read_frontiers WHERE team_id=$1", [other]);
    await pool.query("DELETE FROM read_ranges WHERE team_id=$1", [other]);
  });

  it("refuses at boot a configured function that does not exist, and accepts the real one", async () => {
    await expect(assertGuardFunction(pool, "no_such_guard")).rejects.toThrow(/READ_MARK_GUARD_FN/);
    await expect(assertGuardFunction(pool, "guard_stale")).resolves.toBeUndefined();
    await expect(assertGuardFunction(pool, null)).resolves.toBeUndefined();
    // Right arguments, wrong answer shape: a single value, and a set of another type.
    await pool.query("CREATE FUNCTION guard_scalar(t uuid, d uuid, m uuid[], c bigint[]) RETURNS uuid LANGUAGE sql AS 'SELECT NULL::uuid'");
    await pool.query("CREATE FUNCTION guard_text_set(t uuid, d uuid, m uuid[], c bigint[]) RETURNS SETOF text LANGUAGE sql AS 'SELECT NULL::text WHERE false'");
    // A role that may not execute it: a separate role without EXECUTE sees the refusal.
    const role = "guard_no_exec_" + schema.slice(-8);
    await pool.query(`CREATE ROLE ${role} NOLOGIN`);
    try {
      await pool.query("REVOKE EXECUTE ON FUNCTION guard_stale(uuid, uuid, uuid[], bigint[]) FROM PUBLIC");
      await pool.query(`GRANT USAGE ON SCHEMA ${schema} TO ${role}`);
      const limited = { query: async (text: string, values?: unknown[]) => {
        const client = await pool.connect();
        try { await client.query(`SET ROLE ${role}`); return await client.query(text, values as unknown[]); }
        finally { await client.query("RESET ROLE"); client.release(); }
      } };
      await expect(assertGuardFunction(limited as never, "guard_stale")).rejects.toThrow(/may not execute/);
    } finally {
      await pool.query("GRANT EXECUTE ON FUNCTION guard_stale(uuid, uuid, uuid[], bigint[]) TO PUBLIC");
      await pool.query(`REVOKE USAGE ON SCHEMA ${schema} FROM ${role}`);
      await pool.query(`DROP ROLE ${role}`);
    }
    await expect(assertGuardFunction(pool, "guard_scalar")).rejects.toThrow(/set of uuid/);
    await expect(assertGuardFunction(pool, "guard_text_set")).rejects.toThrow(/set of uuid/);
  });

  it("changes nothing without the device header, without the function, or with an empty list", async () => {
    await sync(guardedApp, headers, marks(1));
    expect(await frontier(stale)).toBe("20");
    expect((await pool.query("SELECT 1 FROM guard_calls")).rowCount).toBe(0);
    await pool.query("DELETE FROM read_ranges WHERE team_id=$1", [teamId]);
    await sync(plainApp, guarded(), marks(1));
    expect(await frontier(stale)).toBe("20");
    expect((await pool.query("SELECT 1 FROM guard_calls")).rowCount).toBe(0);
    await sync(guardedApp, guarded(), []);
    expect((await pool.query("SELECT 1 FROM guard_calls")).rowCount).toBe(0);
  });

  it("refuses a malformed device header before doing anything", async () => {
    const response = await sync(guardedApp, guarded({ "agmsg-read-device": "not-a-uuid" }), marks(1));
    expect(response.statusCode).toBe(400);
    expect(await frontier(fresh)).toBeNull();
  });
});
