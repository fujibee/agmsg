import { execFile } from "node:child_process";
import { randomBytes } from "node:crypto";
import { createServer } from "node:net";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { Pool } from "pg";
import { expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { loadConfig } from "../src/config.js";
import { migrate } from "../src/db.js";
import { testConfig } from "./helpers/config.js";

const execFileAsync = promisify(execFile);

// Runs the shared token contract (test/contract/authz.contract.mjs, the
// AUTHZ.md) against this server over real HTTP, the same suite the stub
// self-checks against. Replaces the old accounts-contract.integration.test.ts,
// which ran the capability-URL contract this server no longer speaks.
const databaseUrl = process.env.TEST_DATABASE_URL;

async function unusedPort(): Promise<number> {
  const server = createServer();
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("no loopback port assigned");
  await new Promise<void>((resolve, reject) => server.close((error) => (error ? reject(error) : resolve())));
  return address.port;
}

it.skipIf(!databaseUrl)("runs the shared token contract against the reference HTTP server", async () => {
  const schema = `agmsg_contract_${randomBytes(8).toString("hex")}`;
  const admin = new Pool({ connectionString: databaseUrl });
  const pool = new Pool({ connectionString: databaseUrl, options: `-c search_path=${schema}` });
  let app: ReturnType<typeof createApp> | undefined;
  let schemaCreated = false;
  try {
    await admin.query(`CREATE SCHEMA ${schema}`);
    schemaCreated = true;
    await migrate(pool);
    const port = await unusedPort();
    const baseUrl = `http://127.0.0.1:${port}`;
    const config = testConfig(loadConfig({
      DATABASE_URL: databaseUrl,
      AGMSG_PROFILE: "accounts",
      AGMSG_OWNER_SECRET: randomBytes(32).toString("hex"),
      AGMSG_PUBLIC_URL: baseUrl,
      LOG_LEVEL: "silent",
      PORT: String(port),
    }));
    app = createApp(pool, config);
    await app.listen({ host: "127.0.0.1", port });
    const directory = fileURLToPath(new URL("../", import.meta.url));
    // The suite covers both halves of the token contract (#604 Part 2): the
    // device-code/approval/token side done here, and the Bearer data/key
    // routes + /t/<secret> removal, which land in a separate PR on top of
    // this one. Until that lands, 8 cases are expected red (the data-route
    // reads, the key-route listing's own data check, and the /t/<secret>
    // removal) -- pinned here, not silenced, so a regression on either half
    // still fails CI. Update these counts (and drop this comment) once that
    // PR lands and the full contract is green.
    const EXPECTED_FAIL = 8;
    let stdout = "";
    try {
      const result = await execFileAsync(process.execPath, [
        "--test-reporter=tap", "--import", "tsx", "test/contract/authz.run.mjs", "--base-url", baseUrl,
        "--fixture-module", "test/contract/authz.reference.fixture.mjs",
      ], {
        cwd: directory,
        env: { ...process.env, CONTRACT_TEST_DATABASE_URL: databaseUrl, CONTRACT_TEST_SCHEMA: schema },
        timeout: 30_000,
        maxBuffer: 1024 * 1024,
      });
      stdout = result.stdout;
    } catch (error) {
      // node:test exits non-zero on any subtest failure, which execFile
      // reports as a rejection; the TAP report is still on stdout there.
      const output = error as { stdout?: string; stderr?: string };
      stdout = output.stdout ?? "";
      if (!stdout) {
        throw new Error(`Shared token contract failed to run:\n${output.stderr ?? ""}`);
      }
    }
    const failMatch = /^# fail (\d+)$/mu.exec(stdout);
    const failCount = failMatch ? Number(failMatch[1]) : NaN;
    if (failCount !== EXPECTED_FAIL) {
      throw new Error(
        `Shared token contract: expected exactly ${EXPECTED_FAIL} known-red cases, got ${Number.isNaN(failCount) ? "no parseable count" : failCount}:\n${stdout}`,
      );
    }
    expect(stdout).toMatch(/# pass [1-9][0-9]*\b/);
  } finally {
    await app?.close();
    await pool.end();
    if (schemaCreated) {
      if (!/^agmsg_contract_[a-f0-9]{16}$/.test(schema)) throw new Error("unexpected contract schema");
      await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    }
    await admin.end();
  }
}, 45_000);
