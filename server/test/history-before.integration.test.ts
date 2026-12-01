import { randomBytes } from "node:crypto";
import { execFile } from "node:child_process";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { Pool } from "pg";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { migrate } from "../src/db.js";
import { retainThrough } from "../src/storage.js";
import { testConfig } from "./helpers/config.js";

// `history --before` against the real server: a machine that holds only the
// recent end of a team fetches older pages on request, one at a time, without
// moving its sync cursor, and is told when the server no longer has more.

const databaseUrl = process.env.TEST_DATABASE_URL;
const describeDatabase = databaseUrl ? describe : describe.skip;
const execFileAsync = promisify(execFile);
const repositoryRoot = fileURLToPath(new URL("../../", import.meta.url));

describeDatabase("history --before against the reference server", () => {
  const schema = `agmsg_hist_${randomBytes(8).toString("hex")}`;
  const teamId = "018f3f7e-0000-7000-8000-000000000301";
  const memberA = "018f3f7e-0000-7000-8000-000000000310";
  const memberB = "018f3f7e-0000-7000-8000-000000000320";
  const team = "history-team";
  let admin: Pool;
  let pool: Pool;
  let app: ReturnType<typeof createApp>;
  let serverUrl: string;
  let root: string;
  let storeA: string;
  let storeB: string;
  let connectionA: string;
  let connectionB: string;
  let rosterFile: string;

  const environment = (store: string) => ({
    ...process.env,
    AGMSG_STORAGE_PATH: store,
    AGMSG_STORAGE_DRIVER: "sqlite",
    AGMSG_SYNC_CONNECTION_DIR: store === storeA ? connectionA : connectionB,
    AGMSG_SYNC_LOCAL_ROSTER_FILE: rosterFile,
    AGMSG_NODE: process.execPath,
    HOME: join(store, "home"),
  });
  const run = (store: string, file: string, args: string[]) =>
    execFileAsync("bash", [file, ...args], { cwd: repositoryRoot, env: environment(store), maxBuffer: 4 * 1024 * 1024 });
  const sync = (store: string, ...args: string[]) =>
    run(store, join(repositoryRoot, "scripts/remote-sync.sh"), args);
  const shell = (store: string, script: string, ...args: string[]) =>
    execFileAsync("bash", ["-c", `. "$1/scripts/lib/storage.sh"\nagmsg_storage_load\n${script}`, "hist-test",
      repositoryRoot, ...args], { cwd: repositoryRoot, env: environment(store) });
  const sql = async (store: string, statement: string) =>
    (await execFileAsync("sqlite3", [join(store, "messages.db"), statement])).stdout.trim();
  const bodies = async (store: string) =>
    (await shell(store, 'storage_history "$2"', team)).stdout.trim().split(/\r?\n/u)
      .filter(Boolean).map((line) => JSON.parse(line).body as string);
  const seqOf = (store: string, body: string) =>
    sql(store, `SELECT sm.server_seq FROM sync_messages sm JOIN events e ON e.id=sm.local_id WHERE e.body='${body}';`);
  const cursorOf = (store: string) => sql(store, "SELECT transport_cursor FROM sync_bindings;");
  const history = (store: string, ...extra: string[]) =>
    sync(store, "history", "--team", team, ...extra);

  beforeAll(async () => {
    admin = new Pool({ connectionString: databaseUrl });
    await admin.query(`CREATE SCHEMA ${schema}`);
    pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
    await migrate(pool);
    app = createApp(pool, testConfig({ databaseUrl: databaseUrl ?? "", port: 8787 }));
    serverUrl = await app.listen({ host: "127.0.0.1", port: 0 });
    root = await mkdtemp(join(tmpdir(), "agmsg-history-before-"));
    storeA = join(root, "machine-a");
    storeB = join(root, "machine-b");
    connectionA = join(root, "connection-a");
    connectionB = join(root, "connection-b");
    rosterFile = join(root, "local-roster.json");
    await writeFile(rosterFile, JSON.stringify({ agents: { "machine-a": {}, "machine-b": {} } }));
    const remoteSh = join(repositoryRoot, "scripts/remote.sh");
    await shell(storeA, 'storage_init "$2" >/dev/null', team);
    const teamConfig = join(connectionA, "teams", team, "config.json");
    await mkdir(dirname(teamConfig), { recursive: true });
    await writeFile(teamConfig, JSON.stringify({
      name: team, team_id: teamId,
      agents: { "machine-a": { member_id: memberA }, "machine-b": { member_id: memberB } },
      created_at: new Date().toISOString(),
    }));
    await run(storeA, remoteSh, ["connect", "--endpoint", serverUrl, team]);
    await run(storeB, remoteSh, ["pull", "--endpoint", serverUrl, "--team-id", teamId, team]);
    for (const store of [storeA, storeB]) {
      await execFileAsync("bash", ["-c", `. "$1/scripts/remote.sh"; _remote_sync_engine_stop "$2"`,
        "hist-test", repositoryRoot, team], { cwd: repositoryRoot, env: environment(store) });
    }
    // Twelve messages from A, all of them pulled by B ...
    for (let n = 1; n <= 12; n += 1) {
      await shell(storeA, 'storage_send "$2" "$3" "$4" "$5"', team, "machine-a", "machine-b", `m${n}`);
    }
    await sync(storeA, "once", "--team", team);
    await sync(storeB, "once", "--team", team);
    expect(await bodies(storeB)).toHaveLength(12);
    // ... then B is cut back to the recent end, as a machine that started "from
    // now" would hold it: m7..m12 stay, m1..m6 are not on this machine.
    const cut = await seqOf(storeB, "m6");
    await sql(storeB, `
      CREATE TEMP TABLE gone AS SELECT local_id FROM sync_messages WHERE CAST(server_seq AS INTEGER) <= ${cut};
      DELETE FROM messages WHERE id IN (SELECT legacy_id FROM events WHERE id IN (SELECT local_id FROM gone));
      DELETE FROM sync_messages WHERE local_id IN (SELECT local_id FROM gone);
      DELETE FROM events WHERE id IN (SELECT local_id FROM gone);`);
  }, 120000);

  afterAll(async () => {
    await app.close();
    await pool.end();
    if (!/^agmsg_hist_[0-9a-f]{16}$/.test(schema)) throw new Error("unsafe history test schema");
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
    if (!root.startsWith(join(tmpdir(), "agmsg-history-before-"))) throw new Error("unsafe history test root");
    await rm(root, { recursive: true });
  });

  it("starts with only the recent end held", async () => {
    expect(await bodies(storeB)).toEqual(["m7", "m8", "m9", "m10", "m11", "m12"]);
  });

  it("walks back one page per call, never moves the cursor, and stops at the server's floor", async () => {
    const cursor = await cursorOf(storeB);
    const floorSeq = BigInt(await seqOf(storeA, "m2"));
    await retainThrough(pool, teamId, floorSeq);

    // one page of two messages: m5 and m6 return, and nothing else changes
    const first = await history(storeB, "--limit", "2");
    expect(first.stdout).toContain("fetched=");
    expect(first.stderr).toContain("fetched");
    const afterFirst = await bodies(storeB);
    expect(afterFirst.length).toBeGreaterThan(6);
    expect(afterFirst).toEqual(expect.arrayContaining(["m7", "m12"]));
    expect(await cursorOf(storeB)).toBe(cursor);

    // keep asking: it walks down and ends with the floor stated
    let stderr = first.stderr;
    for (let step = 0; step < 20 && !/no longer on the server/u.test(stderr); step += 1) {
      stderr = (await history(storeB, "--limit", "2")).stderr;
      expect(await cursorOf(storeB)).toBe(cursor);
    }
    expect(stderr).toMatch(/history before .* is no longer on the server/u);
    const walked = await bodies(storeB);
    // m3..m6 came back (above the floor at m2), m1 and m2 did not, and none twice
    expect(walked).toEqual(expect.arrayContaining(["m3", "m4", "m5", "m6", "m7", "m12"]));
    expect(walked).not.toContain("m1");
    expect(walked).not.toContain("m2");
    expect(new Set(walked).size).toBe(walked.length);
    // asking again changes nothing
    const again = await history(storeB, "--limit", "2");
    expect(again.stdout).toContain("fetched=0");
    expect(await bodies(storeB)).toEqual(walked);
    expect(await cursorOf(storeB)).toBe(cursor);
  }, 120000);

  it("says so, and writes nothing, for a team that is not synced", async () => {
    const result = await sync(storeB, "history", "--team", "no-such-team");
    expect(result.stdout).toContain("fetched=0");
    expect(result.stderr).toContain("not synced with a server");
  });
});
