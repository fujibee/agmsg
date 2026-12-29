import { readFile, readdir } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { Pool, type PoolClient } from "pg";
import { v7 as uuidv7 } from "uuid";

export function createPool(connectionString: string): Pool {
  return new Pool({ connectionString, max: 10 });
}

export async function migrate(pool: Pool): Promise<void> {
  // Every NNN_*.sql in order. Each file is idempotent (IF NOT EXISTS), so the
  // runner needs no bookkeeping table and is the same in every profile.
  const directory = fileURLToPath(new URL("../migrations/", import.meta.url));
  const files = (await readdir(directory))
    .filter((name) => /^[0-9]{3}_.+\.sql$/u.test(name))
    .sort();
  const scripts = await Promise.all(
    files.map((name) => readFile(`${directory}${name}`, "utf8")),
  );
  const client = await pool.connect();
  const union = collectUnionNotice(client);
  try {
    await client.query("BEGIN");
    for (const sql of scripts) await client.query(sql);
    await client.query(
      `INSERT INTO server_metadata (singleton, server_instance_id)
       VALUES (TRUE, $1)
       ON CONFLICT (singleton) DO NOTHING`,
      [uuidv7()],
    );
    await client.query("COMMIT");
    logUnion("start", union.result());
  } catch (error) {
    await client.query("ROLLBACK");
    throw error;
  } finally {
    union.stop();
    client.release();
  }
}

export type ReadRangesUnion = { members_rewritten: number; ranges_written: number; duration_ms: number };

// The union in migrations/015 reports what it did in one NOTICE.
function collectUnionNotice(client: PoolClient) {
  let found: ReadRangesUnion | null = null;
  const listener = (notice: { message?: string | undefined }) => {
    const match = /^agmsg-read-ranges-union members_rewritten=(\d+) ranges_written=(\d+) duration_ms=(\d+)$/u
      .exec(notice.message ?? "");
    if (match) {
      found = { members_rewritten: Number(match[1]), ranges_written: Number(match[2]), duration_ms: Number(match[3]) };
    }
  };
  client.on("notice", listener);
  return {
    result: () => found,
    stop: () => client.removeListener("notice", listener),
  };
}

// One line per union run, counts only: the evidence a deploy check reads
// without reading any data. On stderr, because the provision and migrate
// commands keep stdout for their own JSON answer.
function logUnion(when: "start" | "later", union: ReadRangesUnion | null): void {
  if (union === null) return;
  process.stderr.write(`${JSON.stringify({ event: "read-ranges.union", when, ...union })}\n`);
}

// Runs the start-time union of the old read tables into read_ranges again
// (migrations/015). Called a few minutes after start, so reads an older
// process wrote to the old tables while it drained are not left out until the
// next start. Writes nothing when nothing changed.
export async function reunionReadRanges(pool: Pool): Promise<void> {
  const directory = fileURLToPath(new URL("../migrations/", import.meta.url));
  const sql = await readFile(`${directory}015_read_ranges_union.sql`, "utf8");
  const client = await pool.connect();
  const union = collectUnionNotice(client);
  try {
    await client.query("BEGIN");
    await client.query(sql);
    await client.query("COMMIT");
    logUnion("later", union.result());
  } catch (error) {
    await client.query("ROLLBACK");
    throw error;
  } finally {
    union.stop();
    client.release();
  }
}

export async function inTransaction<T>(
  pool: Pool,
  operation: (client: PoolClient) => Promise<T>,
  options: { readOnly?: boolean; repeatableRead?: boolean } = {},
): Promise<T> {
  const client = await pool.connect();
  try {
    const clauses = [
      options.repeatableRead ? "ISOLATION LEVEL REPEATABLE READ" : "",
      options.readOnly ? "READ ONLY" : "",
    ].filter(Boolean);
    await client.query(`BEGIN${clauses.length > 0 ? ` ${clauses.join(" ")}` : ""}`);
    const value = await operation(client);
    await client.query("COMMIT");
    return value;
  } catch (error) {
    await client.query("ROLLBACK");
    throw error;
  } finally {
    client.release();
  }
}
