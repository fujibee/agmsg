import { randomBytes } from "node:crypto";
import { Pool } from "pg";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { migrate, reunionReadRanges } from "../src/db.js";
import { retainThrough } from "../src/storage.js";
import { testConfig } from "./helpers/config.js";

const databaseUrl = process.env.TEST_DATABASE_URL;
const describeDatabase = databaseUrl ? describe : describe.skip;

// Read state as covered ranges: POST /v1/read-state/ranges, and
// /v1/read-state/sync answered from the same state for older clients.
describeDatabase("read state as covered ranges", () => {
  const schema = `agmsg_test_${randomBytes(8).toString("hex")}`;
  const teamId = "018f3f7e-0000-7000-8000-0000000000c1";
  const alice = "018f3f7e-0000-7000-8000-0000000000c2";
  const bob = "018f3f7e-0000-7000-8000-0000000000c3";
  const carol = "018f3f7e-0000-7000-8000-0000000000c4";
  const late = "018f3f7e-0000-7000-8000-0000000000c9";
  const headers = { "agmsg-protocol-version": "1", "agmsg-team-id": teamId };
  const wire = (seq: number) => `550e8400-e29b-4000-8000-${String(seq).padStart(12, "0")}`;
  let admin: Pool;
  let pool: Pool;
  let app: ReturnType<typeof createApp>;

  const ranges = (payload: Record<string, unknown>) =>
    app.inject({
      method: "POST",
      url: "/v1/read-state/ranges",
      headers,
      payload: { page_after: null, page_limit: 1000, ...payload },
    });
  const sync = (payload: Record<string, unknown>) =>
    app.inject({
      method: "POST",
      url: "/v1/read-state/sync",
      headers,
      payload: { updates: [], page_after: null, page_limit: 1000, ...payload },
    });
  const stored = async (member: string) =>
    (await pool.query<{ lo: string; hi: string }>(
      "SELECT lo::text, hi::text FROM read_ranges WHERE team_id=$1 AND member_id=$2 ORDER BY read_ranges.lo",
      [teamId, member],
    )).rows.map((row) => [row.lo, row.hi]);
  // Every v1 page from the start, following next_page_after.
  const v1All = async (pageLimit: number, extra: Record<string, unknown> = {}) => {
    const items: Array<Record<string, string>> = [];
    let after: unknown = null;
    for (let pages = 0; pages < 5000; pages += 1) {
      const response = await sync({ page_after: after, page_limit: pageLimit, ...extra });
      expect(response.statusCode).toBe(200);
      const body = response.json();
      items.push(...body.items);
      if (!body.has_more) return items;
      after = body.next_page_after;
    }
    throw new Error("v1 paging did not end");
  };

  beforeAll(async () => {
    admin = new Pool({ connectionString: databaseUrl });
    await admin.query(`CREATE SCHEMA ${schema}`);
    pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
    await migrate(pool);
    await pool.query("INSERT INTO teams (team_id, team_name, current_seq) VALUES ($1, 'ranges-team', 3000)", [teamId]);
    await pool.query(
      "INSERT INTO members (team_id, member_id, name) VALUES ($1,$2,'alice'),($1,$3,'bob'),($1,$4,'carol')",
      [teamId, alice, bob, carol],
    );
    // 3,000 sequences, each a permanent tombstone so exact wire IDs resolve.
    await pool.query(
      `INSERT INTO message_tombstones(team_id, id, original_team_seq, envelope_digest)
       SELECT $1, ('550e8400-e29b-4000-8000-' || lpad(value::text, 12, '0'))::uuid, value,
              decode(repeat('00', 32), 'hex')
         FROM generate_series(1, 3000) AS value`,
      [teamId],
    );
    app = createApp(pool, testConfig({ databaseUrl: databaseUrl ?? "" }));
    await app.ready();
  });

  afterAll(async () => {
    await app.close();
    await pool.end();
    if (!/^agmsg_test_[0-9a-f]{16}$/.test(schema)) throw new Error("refusing to remove an unexpected test schema");
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  });

  beforeEach(async () => {
    await pool.query("DELETE FROM read_ranges WHERE team_id=$1", [teamId]);
    await pool.query("DELETE FROM read_frontiers WHERE team_id=$1", [teamId]);
    await pool.query("DELETE FROM read_exact WHERE team_id=$1", [teamId]);
    await pool.query("UPDATE teams SET min_available_seq=0 WHERE team_id=$1", [teamId]);
  });

  it("unions and coalesces, and sending the same ranges again changes nothing", async () => {
    const first = await ranges({ updates: [{ member_id: alice, ranges: [["0", "5"], ["8", "9"]] }] });
    expect(first.statusCode).toBe(200);
    expect(first.headers["cache-control"]).toBe("no-store");
    const second = await ranges({ updates: [{ member_id: alice, ranges: [["6", "6"], ["12", "14"]] }] });
    expect(second.statusCode).toBe(200);
    expect(await stored(alice)).toEqual([["0", "6"], ["8", "9"], ["12", "14"]]);
    // A range touching another joins it.
    await ranges({ updates: [{ member_id: alice, ranges: [["7", "7"]] }] });
    expect(await stored(alice)).toEqual([["0", "9"], ["12", "14"]]);
    const again = await ranges({ updates: [{ member_id: alice, ranges: [["0", "9"], ["12", "14"]] }] });
    expect(again.json().deferred).toEqual([]);
    expect(await stored(alice)).toEqual([["0", "9"], ["12", "14"]]);
    expect(again.json().items).toEqual([
      { member_id: alice, lo: "0", hi: "9" },
      { member_id: alice, lo: "12", hi: "14" },
    ]);
  });

  it("refuses ranges that are unsorted, overlapping, touching, reversed or past the current sequence", async () => {
    for (const bad of [
      [["5", "9"], ["0", "2"]],
      [["0", "5"], ["5", "9"]],
      [["0", "5"], ["6", "9"]],
      [["9", "5"]],
    ]) {
      const response = await ranges({ updates: [{ member_id: alice, ranges: bad }] });
      expect(response.statusCode).toBe(400);
    }
    const future = await ranges({ updates: [{ member_id: alice, ranges: [["0", "3001"]] }] });
    expect(future.statusCode).toBe(400);
    expect(await stored(alice)).toEqual([]);
  });

  it("folds everything at or below the floor into the range from 0", async () => {
    await pool.query("UPDATE teams SET min_available_seq=20 WHERE team_id=$1", [teamId]);
    await ranges({ updates: [{ member_id: alice, ranges: [["3", "4"], ["21", "25"], ["40", "41"]] }] });
    expect(await stored(alice)).toEqual([["0", "25"], ["40", "41"]]);
  });

  it("retention joins ranges at the new floor into the range from 0", async () => {
    await ranges({ updates: [{ member_id: bob, ranges: [["0", "2"], ["10", "12"], ["14", "20"], ["50", "51"]] }] });
    await retainThrough(pool, teamId, 13n);
    expect(await stored(bob)).toEqual([["0", "20"], ["50", "51"]]);
    // retainThrough removed sequences 1..13; put them back for later tests.
    await pool.query(
      `INSERT INTO message_tombstones(team_id, id, original_team_seq, envelope_digest)
       SELECT $1, ('550e8400-e29b-4000-8000-' || lpad(value::text, 12, '0'))::uuid, value,
              decode(repeat('00', 32), 'hex')
         FROM generate_series(1, 13) AS value
       ON CONFLICT DO NOTHING`,
      [teamId],
    );
  });

  it("keeps a member over the limit as it is, reports it, and updates the others", async () => {
    // 4,096 single-sequence ranges above the floor range, at even sequences
    // 2..8192, seeded directly.
    await pool.query("UPDATE teams SET current_seq=10000 WHERE team_id=$1", [teamId]);
    try {
      await pool.query(
        `INSERT INTO read_ranges(team_id, member_id, lo, hi)
         SELECT $1::uuid, $2::uuid, 0, 0
         UNION ALL
         SELECT $1::uuid, $2::uuid, value * 2, value * 2 FROM generate_series(1, 4096) AS value`,
        [teamId, carol],
      );
      const before = await stored(carol);
      const response = await ranges({
        updates: [
          { member_id: carol, ranges: [["9001", "9001"]] },
          { member_id: alice, ranges: [["0", "4"]] },
        ],
        page_limit: 1,
      });
      expect(response.statusCode).toBe(200);
      expect(response.json().deferred).toEqual([
        { member_id: carol, reason: "read-state-limit-exceeded", ranges: 4097, limit: 4096 },
      ]);
      expect(await stored(carol)).toEqual(before);
      expect(await stored(alice)).toEqual([["0", "4"]]);
      // A read that joins two ranges is accepted even over the limit.
      const bridge = await ranges({ updates: [{ member_id: carol, ranges: [["3", "3"]] }] });
      expect(bridge.json().deferred).toEqual([]);
      expect((await stored(carol)).slice(0, 2)).toEqual([["0", "0"], ["2", "4"]]);
      // An empty update list reports nothing as deferred.
      expect((await ranges({ updates: [] })).json().deferred).toEqual([]);

      // Back at the limit (4,095 after the bridge, plus one), then the same
      // member over v1: today's 409 with the details a 1.10 client reads.
      expect((await ranges({ updates: [{ member_id: carol, ranges: [["9001", "9001"]] }] })).json().deferred).toEqual([]);
      const v1 = await sync({ updates: [{ member_id: carol, server_seq: "0", exact_wire_ids: [] }] });
      expect(v1.statusCode).toBe(200);
      await pool.query(
        `INSERT INTO message_tombstones(team_id, id, original_team_seq, envelope_digest)
         VALUES ($1, $2, 9500, decode(repeat('00', 32), 'hex'))`,
        [teamId, wire(9500)],
      );
      const over = await sync({
        updates: [{ member_id: carol, server_seq: "0", exact_wire_ids: [wire(9500)] }],
      });
      expect(over.statusCode).toBe(409);
      expect(over.json().error).toMatchObject({
        code: "read-state-limit-exceeded",
        details: { member_id: carol, max_exact_per_member: 4096 },
      });
      expect((await stored(carol)).length).toBe(4097);
    } finally {
      await pool.query("DELETE FROM message_tombstones WHERE team_id=$1 AND original_team_seq > 3000", [teamId]);
      await pool.query("UPDATE teams SET current_seq=3000 WHERE team_id=$1", [teamId]);
    }
  });

  it("pages by member and numeric lo, with an exclusive key", async () => {
    await ranges({
      updates: [
        { member_id: alice, ranges: [["0", "1"], ["9", "9"], ["100", "100"]] },
        { member_id: bob, ranges: [["0", "3"]] },
      ],
    });
    const seen: Array<Record<string, string>> = [];
    let after: unknown = null;
    for (;;) {
      const page = (await ranges({ updates: [], page_after: after, page_limit: 1 })).json();
      expect(page.items.length).toBeLessThanOrEqual(1);
      seen.push(...page.items);
      if (!page.has_more) {
        expect(page.next_page_after).toBeNull();
        break;
      }
      expect(page.next_page_after).toEqual({ member_id: page.items[0].member_id, lo: page.items[0].lo });
      after = page.next_page_after;
    }
    // "100" sorts after "9" as a number.
    expect(seen).toEqual([
      { member_id: alice, lo: "0", hi: "1" },
      { member_id: alice, lo: "9", hi: "9" },
      { member_id: alice, lo: "100", hi: "100" },
      { member_id: bob, lo: "0", hi: "3" },
    ]);
  });

  it("answers for a member without a members row only when asked", async () => {
    await ranges({ updates: [{ member_id: late, ranges: [["0", "7"]] }], include_unlisted_members: true });
    expect(await stored(late)).toEqual([["0", "7"]]);
    const plain = (await ranges({ updates: [] })).json().items as Array<{ member_id: string }>;
    expect(plain.some((item) => item.member_id === late)).toBe(false);
    const asked = (await ranges({ updates: [], include_unlisted_members: true })).json().items;
    expect(asked).toContainEqual({ member_id: late, lo: "0", hi: "7" });
  });

  it("v1 writes land in the same ranges, and v1 reads give the floor-contiguous frontier and exacts above it", async () => {
    const written = await sync({
      updates: [{ member_id: alice, server_seq: "0", exact_wire_ids: [wire(2), wire(3), wire(9)] }],
    });
    expect(written.statusCode).toBe(200);
    expect(await stored(alice)).toEqual([["0", "0"], ["2", "3"], ["9", "9"]]);
    const items = await v1All(1000);
    expect(items).toContainEqual({ kind: "frontier", member_id: alice, server_seq: "0" });
    expect(items.filter((i) => i.member_id === alice && i.kind === "exact").map((i) => i.wire_id).sort())
      .toEqual([wire(2), wire(3), wire(9)].sort());
    // A v2 client closes the hole at 1: the v1 frontier moves to 3.
    await ranges({ updates: [{ member_id: alice, ranges: [["0", "1"]] }] });
    const after = await v1All(1000);
    expect(after).toContainEqual({ kind: "frontier", member_id: alice, server_seq: "3" });
    expect(after.filter((i) => i.member_id === alice && i.kind === "exact").map((i) => i.wire_id))
      .toEqual([wire(9)]);
  });

  it("v1 gives every member one frontier, also with no stored range", async () => {
    await pool.query("UPDATE teams SET min_available_seq=5 WHERE team_id=$1", [teamId]);
    const items = await v1All(1000);
    const frontiers = items.filter((i) => i.kind === "frontier");
    expect(frontiers).toEqual([
      { kind: "frontier", member_id: alice, server_seq: "5" },
      { kind: "frontier", member_id: bob, server_seq: "5" },
      { kind: "frontier", member_id: carol, server_seq: "5" },
    ]);
  });

  it("v1 caps exact items at 1,000 newest across all members and pages, and still reaches every frontier", async () => {
    // Each member has a hole at 1 and covers 2..1500 above it: 4,497 candidates.
    await ranges({
      updates: [alice, bob, carol].map((member) => ({ member_id: member, ranges: [["0", "0"], ["2", "1500"]] })),
    });
    for (const pageLimit of [1, 1000]) {
      const items = await v1All(pageLimit);
      const frontiers = items.filter((i) => i.kind === "frontier");
      expect(frontiers.map((i) => i.member_id)).toEqual([alice, bob, carol]);
      expect(frontiers.every((i) => i.server_seq === "0")).toBe(true);
      const exacts = items.filter((i) => i.kind === "exact");
      expect(exacts).toHaveLength(1000);
      // Newest first, ties by member ID: 1168..1500 for all three members
      // (333 x 3 = 999), then 1167 for the lowest member ID only.
      const kept = (member: string) => exacts.filter((i) => i.member_id === member)
        .map((i) => Number(i.wire_id!.slice(-12)));
      expect(Math.min(...kept(alice))).toBe(1167);
      expect(Math.min(...kept(bob))).toBe(1168);
      expect(Math.min(...kept(carol))).toBe(1168);
      expect(Math.max(...kept(carol))).toBe(1500);
      expect(new Set(exacts.map((i) => `${i.member_id}:${i.wire_id}`)).size).toBe(1000);
    }
  }, 300_000);

  it("refuses a member without a members row unless the client asked for unlisted members, and stores nothing", async () => {
    for (const extra of [{}, { include_unlisted_members: false }]) {
      const response = await ranges({ updates: [{ member_id: late, ranges: [["0", "3"]] }, { member_id: alice, ranges: [["0", "2"]] }], ...extra });
      expect(response.statusCode).toBe(400);
    }
    expect(await stored(late)).toEqual([]);
    expect(await stored(alice)).toEqual([]);
    expect((await ranges({ updates: [{ member_id: late, ranges: [["0", "3"]] }], include_unlisted_members: true })).statusCode).toBe(200);
    expect(await stored(late)).toEqual([["0", "3"]]);
  });

  it("refuses a malformed sequence with a 400, not a crash", async () => {
    for (const bad of [[["0x1", "2"]], [["1", "02"]], [["-1", "2"]], [["1.5", "2"]]]) {
      const response = await ranges({ updates: [{ member_id: alice, ranges: bad }] });
      expect(response.statusCode).toBe(400);
    }
  });

  it("answers canonical ranges after an older image raised the floor, and the union folds it in", async () => {
    await ranges({ updates: [{ member_id: alice, ranges: [["0", "1"], ["3", "4"], ["6", "8"]] }] });
    // An older image's retention raises the floor without touching read_ranges.
    await pool.query("UPDATE teams SET min_available_seq=5 WHERE team_id=$1", [teamId]);
    // That retention also raised the old table's frontier for alice.
    await pool.query("INSERT INTO read_frontiers(team_id, member_id, server_seq) VALUES ($1, $2, 5)", [teamId, alice]);
    const answer = (await ranges({ updates: [] })).json().items.filter((i: { member_id: string }) => i.member_id === alice);
    expect(answer).toEqual([{ member_id: alice, lo: "0", hi: "8" }]);
    await migrate(pool);
    expect(await stored(alice)).toEqual([["0", "8"]]);
  });

  for (const path of ["start", "later"] as const) {
    it(`a writer that has already read its ranges is not undone by a union beside it (${path} run)`, async () => {
      await pool.query("INSERT INTO read_frontiers(team_id, member_id, server_seq) VALUES ($1, $2, 9)", [teamId, carol]);
      await ranges({ updates: [{ member_id: carol, ranges: [["0", "2"]] }] });
      // A writer paused between its read and its rewrite, taking the same
      // locks in the same order as storage.ts.
      const writer = await pool.connect();
      try {
        await writer.query("BEGIN");
        await writer.query("SELECT 1 FROM teams WHERE team_id=$1 FOR UPDATE", [teamId]);
        await writer.query("SELECT * FROM read_ranges WHERE team_id=$1 AND member_id=$2 FOR UPDATE", [teamId, carol]);
        let done = false;
        const union = (path === "start" ? migrate(pool) : reunionReadRanges(pool)).then(() => { done = true; });
        await new Promise((resolve) => setTimeout(resolve, 500));
        expect(done).toBe(false);
        // The writer rewrites carol from what it read, then commits.
        await writer.query("DELETE FROM read_ranges WHERE team_id=$1 AND member_id=$2", [teamId, carol]);
        await writer.query("INSERT INTO read_ranges(team_id, member_id, lo, hi) VALUES ($1,$2,0,2),($1,$2,20,21)", [teamId, carol]);
        await writer.query("COMMIT");
        await union;
      } finally {
        writer.release();
      }
      // Both the old-table frontier and the writer's own range survive.
      expect(await stored(carol)).toEqual([["0", "9"], ["20", "21"]]);
    });
  }

  it("a start and a later run beside each other neither deadlock nor lose a fact", async () => {
    await pool.query("INSERT INTO read_frontiers(team_id, member_id, server_seq) VALUES ($1, $2, 6)", [teamId, bob]);
    await Promise.all([migrate(pool), reunionReadRanges(pool), migrate(pool), reunionReadRanges(pool)]);
    expect(await stored(bob)).toEqual([["0", "6"]]);
  });

  it("takes no lock and writes nothing when the old tables are empty, and still logs its line", async () => {
    await ranges({ updates: [{ member_id: bob, ranges: [["0", "3"]] }] });
    const blocker = await pool.connect();
    try {
      await blocker.query("BEGIN");
      await blocker.query("SELECT 1 FROM teams WHERE team_id=$1 FOR UPDATE", [teamId]);
      // A union that wanted the teams lock would wait for this transaction.
      const lines: string[] = [];
      const original = process.stderr.write.bind(process.stderr);
      process.stderr.write = ((chunk: string | Uint8Array) => { lines.push(String(chunk)); return true; }) as typeof process.stderr.write;
      try {
        await reunionReadRanges(pool);
      } finally {
        process.stderr.write = original;
      }
      expect(lines.some((line) => line.includes('"members_rewritten":0'))).toBe(true);
      await blocker.query("COMMIT");
    } finally {
      blocker.release();
    }
  });

  it("logs one line with counts for each union run", async () => {
    const lines: string[] = [];
    const original = process.stderr.write.bind(process.stderr);
    process.stderr.write = ((chunk: string | Uint8Array) => {
      lines.push(String(chunk));
      return true;
    }) as typeof process.stderr.write;
    try {
      await pool.query("INSERT INTO read_frontiers(team_id, member_id, server_seq) VALUES ($1, $2, 4)", [teamId, alice]);
      await migrate(pool);
      await reunionReadRanges(pool);
    } finally {
      process.stderr.write = original;
    }
    const unions = lines.filter((line) => line.includes('"read-ranges.union"')).map((line) => JSON.parse(line));
    expect(unions).toHaveLength(2);
    expect(unions[0]).toMatchObject({ when: "start", members_rewritten: 1 });
    expect(unions[1]).toMatchObject({ event: "read-ranges.union", when: "later", members_rewritten: 0, ranges_written: 0 });
    for (const union of unions) expect(Number.isSafeInteger(union.duration_ms)).toBe(true);
    expect(lines.join("\n")).not.toContain(alice);
  });

  it("the start-time union carries old-table reads into ranges, and running it again changes nothing", async () => {
    await pool.query("INSERT INTO read_frontiers(team_id, member_id, server_seq) VALUES ($1, $2, 4)", [teamId, bob]);
    await pool.query(
      "INSERT INTO read_exact(team_id, member_id, wire_id) VALUES ($1,$2,$3),($1,$2,$4),($1,$2,$5)",
      [teamId, bob, wire(6), wire(7), "550e8400-e29b-4000-8000-999999999999"],
    );
    await ranges({ updates: [{ member_id: bob, ranges: [["20", "21"]] }] });
    await migrate(pool);
    expect(await stored(bob)).toEqual([["0", "4"], ["6", "7"], ["20", "21"]]);
    const before = await pool.query<{ xmin: string }>(
      "SELECT xmin::text FROM read_ranges WHERE team_id=$1 AND member_id=$2 ORDER BY read_ranges.lo", [teamId, bob],
    );
    await migrate(pool);
    const afterRun = await pool.query<{ xmin: string }>(
      "SELECT xmin::text FROM read_ranges WHERE team_id=$1 AND member_id=$2 ORDER BY read_ranges.lo", [teamId, bob],
    );
    // Nothing new in the old tables: no row rewritten.
    expect(afterRun.rows).toEqual(before.rows);
    // The exact read whose message is gone stays in read_exact.
    expect((await pool.query("SELECT 1 FROM read_exact WHERE team_id=$1", [teamId])).rowCount).toBe(3);
  });
});
