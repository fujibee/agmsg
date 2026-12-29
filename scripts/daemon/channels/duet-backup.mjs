// Backs up the install's store on a Claude Duet container (terminal
// claude-code-remote), where /root is wiped on a rebuild: read marks and
// cursors change with every message, and only the commands that change the
// machine's identity back up by themselves (scripts/lib/duet-backup.sh).
//
// Cost: while the recorded terminal is not claude-code-remote, one read of
// run/install-terminal per poll and nothing else. On Duet, one readdir and a
// few stats of db/ per poll, in this process. A child process (the backup
// script) runs only when a store file changed since the last backup, and at
// most once every 10 minutes. A failed backup is logged and tried again at the
// next interval; it never stops the daemon.

import { resolveBash } from "../../internal/git-bash.mjs";
import { spawn } from "node:child_process";
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { logLine } from "../log.mjs";

export const BACKUP_MIN_INTERVAL_MS = 10 * 60 * 1000;
const BACKUP_TIMEOUT_MS = 5 * 60 * 1000;
const STORE_FILE = /\.(db|db-wal|sqlite|sqlite3)$/;

export function recordedTerminal(installRoot, read = readFileSync) {
  try {
    return String(read(join(installRoot, "run", "install-terminal"), "utf8")).split(/\r?\n/, 1)[0].trim();
  } catch {
    return "";
  }
}

// The newest modification time among the store files under db/ (one level of
// team folders included); 0 when there are none.
export function newestStoreChange(installRoot, { readdir = readdirSync, stat = statSync } = {}) {
  const dbDir = join(installRoot, "db");
  let newest = 0;
  const visit = (dir, depth) => {
    let entries;
    try { entries = readdir(dir, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      const path = join(dir, entry.name);
      if (entry.isDirectory() && depth < 1) { visit(path, depth + 1); continue; }
      if (!STORE_FILE.test(entry.name)) continue;
      try { newest = Math.max(newest, stat(path).mtimeMs); } catch { /* gone */ }
    }
  };
  visit(dbDir, 0);
  return newest;
}

// The backup script starts tar, sqlite3 and find: a timeout or an abort must stop that
// whole process group, not only the bash at its head.
function killGroup(child, signal) {
  if (process.platform !== "win32" && Number.isInteger(child.pid) && child.pid > 1) {
    try { process.kill(-child.pid, signal); return; } catch { /* fall through */ }
  }
  try { child.kill(signal); } catch { /* close decides */ }
}

export function runBackup({ scriptPath, installRoot, env = process.env, timeoutMs = BACKUP_TIMEOUT_MS, signal, spawnProcess = spawn }) {
  return new Promise((resolve) => {
    let child;
    try {
      child = spawnProcess(resolveBash(), [scriptPath, "backup"], {
        env: { ...env, SKILL_DIR: installRoot },
        stdio: ["ignore", "ignore", "pipe"],
        windowsHide: true,
        detached: process.platform !== "win32",
      });
    } catch (error) {
      resolve({ ok: false, reason: `spawn_failed:${error.code ?? error.message}` });
      return;
    }
    let tail = "";
    let done = false;
    const finish = (value) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      signal?.removeEventListener?.("abort", onAbort);
      resolve(value);
    };
    child.stderr?.on("data", (chunk) => { tail = (tail + chunk.toString("utf8")).slice(-512); });
    const onAbort = () => killGroup(child, "SIGTERM");
    signal?.addEventListener?.("abort", onAbort, { once: true });
    const timer = setTimeout(() => {
      killGroup(child, "SIGKILL");
      finish({ ok: false, reason: `no answer in ${timeoutMs} ms` });
    }, timeoutMs);
    child.once("error", (error) => finish({ ok: false, reason: `spawn_failed:${error.code ?? error.message}` }));
    child.once("close", (code) => finish(code === 0 ? { ok: true } : { ok: false, reason: tail.trim().split("\n").pop() || `exit_${code}` }));
  });
}

export function createDuetBackupChannel({
  installRoot,
  env = process.env,
  now = () => Date.now(),
  terminal = () => recordedTerminal(installRoot),
  newest = () => newestStoreChange(installRoot),
  run = runBackup,
  minIntervalMs = BACKUP_MIN_INTERVAL_MS,
  log = (message) => logLine(installRoot, message),
}) {
  const scriptPath = join(installRoot, "scripts", "drivers", "terminals", "claude-code-remote", "autobackup.sh");
  let stopped = false;
  let lastAttempt = 0;
  let backedUpAt = 0; // the store's newest change that the last good backup covered
  let seeded = false;
  return {
    name: "duet_backup",
    async pollOnce({ signal } = {}) {
      if (stopped) return;
      if (terminal() !== "claude-code-remote") return;
      const changed = newest();
      if (!seeded) {
        // The first look after the daemon starts has nothing to compare with: back up once if there is a store.
        seeded = true;
        backedUpAt = 0;
      }
      if (changed <= backedUpAt) return;
      const t = now();
      if (lastAttempt && t - lastAttempt < minIntervalMs) return;
      lastAttempt = t;
      const result = await run({ scriptPath, installRoot, env, signal });
      if (result.ok) backedUpAt = changed;
      else log(`duet backup: could not back up: ${result.reason}`);
    },
    async stop() { stopped = true; },
  };
}
