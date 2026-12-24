// Shared path/driver resolution for the agent `check` and `shown` requests:
// both need the same answer to "is this team's message store something we
// can touch at all, and if so, where is it" before doing their own (very
// different) read or write against it. Sqlite only, for now -- the same
// boundary codex-queue.mjs already draws for its own, unrelated read of this
// same store. A jsonl-configured team gets a reason that names the storage
// kind; neither caller is allowed to read that as "there was nothing there".
import { readStorageDriver, messageStorePath } from "./channels/codex-queue-store.mjs";

// Returns {ok: true, path} or {ok: false, reason} -- never throws. `reason`
// already reads as a full sentence naming the team, ready to drop into
// either caller's own typed response as-is.
export function resolveSqliteMessageStorePath({ team, storageDir, readTeamConfig, readDriver = readStorageDriver }) {
  let teamConfig, configPath;
  try {
    ({ teamConfig, configPath } = readTeamConfig(team));
  } catch (error) {
    return { ok: false, reason: `could not read ${team}'s config: ${error.message}` };
  }
  let driver;
  try {
    driver = readDriver(configPath);
  } catch (error) {
    return { ok: false, reason: `could not read ${team}'s storage config: ${error.message}` };
  }
  if (driver.state !== "ok") {
    return { ok: false, reason: `could not read ${team}'s storage config: ${driver.reason}` };
  }
  if (driver.driver !== "sqlite") {
    return { ok: false, reason: `${team}'s storage is ${driver.driver}, not yet supported` };
  }
  try {
    return { ok: true, path: messageStorePath({ storageDir, team, teamConfig }) };
  } catch (error) {
    return { ok: false, reason: `could not place ${team}'s message store: ${error.message}` };
  }
}
