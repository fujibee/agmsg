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
    // this one. These specific cases are expected red until that lands --
    // named individually, and every OTHER case is required to pass with no
    // skip, so a regression in either half (including one that happens to
    // turn a different case red while "fixing" one of these, netting the
    // same total) still fails CI. Delete this set (and the branch below)
    // once that PR lands and the full contract is green.
    const KNOWN_RED = new Set([
      "keeps every issued token alive until its own expiry: tokens are independent",
      "reads data with Bearer and the team header, on the origin, with no capability path",
      "answers a missing, malformed or unknown token with one identical 401",
      "hides a team outside the device's grants exactly as a team that does not exist",
      "answers an expired token with token_expired; a nonce in it, if present, is fresh and single use, and without one the nonce route buys the next token",
      "stops a revoked device at once: old tokens look unknown, and a signed request says why",
      "adds a team to an approved device with the device's own signature and no new keys",
      "no longer serves capability paths, device registration or provisional activation",
    ]);
    // Skipped because the reference fixture has no clock control and only one
    // owned team -- a fixture limitation, not a half-the-split gap. Fixed set,
    // same drift protection as KNOWN_RED.
    const KNOWN_SKIP = new Set([
      "expires a nonce after 60 seconds",
      "says grant_missing, without a retry hint, when the device holds no team",
      "lets one device hold grants for several teams",
    ]);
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
    // Only the inner (depth-2-indented) subtest lines, not the outer suite
    // line TAP also prints as "not ok 1 - accounts credential HTTP contract".
    const cases = [...stdout.matchAll(/^ {4}(ok|not ok) \d+ - (.+?)(?: # SKIP\b.*)?$/gmu)]
      .map((match) => {
        const verdict = match[1] ?? "";
        const name = match[2] ?? "";
        const skipped = match[0].includes(" # SKIP");
        return { name, status: (verdict === "ok" ? (skipped ? "skip" : "pass") : "fail") as "pass" | "fail" | "skip" };
      });
    if (cases.length === 0) throw new Error(`Shared token contract: no subtest lines parsed from its TAP output:\n${stdout}`);
    const unexpectedFail = cases.filter((c) => c.status === "fail" && !KNOWN_RED.has(c.name));
    const unexpectedlyFixed = cases.filter((c) => c.status === "pass" && KNOWN_RED.has(c.name));
    const unexpectedSkip = cases.filter((c) => c.status === "skip" && !KNOWN_SKIP.has(c.name));
    const missingKnownRed = [...KNOWN_RED].filter((name) => !cases.some((c) => c.name === name && c.status === "fail"));
    const missingKnownSkip = [...KNOWN_SKIP].filter((name) => !cases.some((c) => c.name === name && c.status === "skip"));
    if (unexpectedFail.length > 0 || unexpectedlyFixed.length > 0 || unexpectedSkip.length > 0 ||
        missingKnownRed.length > 0 || missingKnownSkip.length > 0) {
      throw new Error(
        "Shared token contract: known-red cases drifted.\n" +
        (unexpectedFail.length > 0 ? `newly red (not pinned): ${unexpectedFail.map((c) => c.name).join(" | ")}\n` : "") +
        (unexpectedlyFixed.length > 0 ? `pinned red now passes -- remove from KNOWN_RED: ${unexpectedlyFixed.map((c) => c.name).join(" | ")}\n` : "") +
        (unexpectedSkip.length > 0 ? `newly skipped (not pinned): ${unexpectedSkip.map((c) => c.name).join(" | ")}\n` : "") +
        (missingKnownRed.length > 0 ? `pinned red case no longer present/failing: ${missingKnownRed.join(" | ")}\n` : "") +
        (missingKnownSkip.length > 0 ? `pinned skip case no longer present/skipped: ${missingKnownSkip.join(" | ")}\n` : "") +
        `\n${stdout}`,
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
