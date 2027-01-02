import { createApp } from "./app.js";
import { loadConfig } from "./config.js";
import { createPool, migrate, reunionReadRanges } from "./db.js";
import { assertGuardFunction } from "./read-mark-guard.js";
import { EscrowConfigError, type EscrowBackend, loadEscrowBackend } from "./escrow.js";

const config = loadConfig();
// Escrow is checked before anything else starts: a keyfile backend that cannot
// be read is a stated startup error, never a server running without escrow.
let escrow: EscrowBackend | null = null;
try {
  escrow = await loadEscrowBackend({ backend: config.escrowBackend, keyfilePath: config.escrowKeyfile });
} catch (error) {
  if (!(error instanceof EscrowConfigError)) throw error;
  console.error(`agmsg server: ${error.message}`);
  process.exit(1);
}
const pool = createPool(config.databaseUrl);
await migrate(pool);
try {
  await assertGuardFunction(pool, config.readMarkGuardFn);
} catch (error) {
  console.error(`agmsg server: ${(error as Error).message}`);
  process.exit(1);
}

const app = createApp(pool, config, { escrow });
// An older server process may still serve this database while it drains after
// a rolling start; what it writes to the old read tables meanwhile is folded
// in by these later runs of the start-time union. A failed run is logged and
// the next start runs it again.
const reunionTimers = [2, 10].map((minutes) => setTimeout(() => {
  reunionReadRanges(pool).catch((error: unknown) => {
    app.log.error({ event: "read-ranges.reunion-failed", err: error },
      "read-state union of the old tables failed; it runs again on the next start");
  });
}, minutes * 60_000));
for (const timer of reunionTimers) timer.unref();
const shutdown = async () => {
  for (const timer of reunionTimers) clearTimeout(timer);
  await app.close();
  await pool.end();
};
process.once("SIGINT", () => void shutdown());
process.once("SIGTERM", () => void shutdown());

await app.listen({ host: config.host, port: config.port });
