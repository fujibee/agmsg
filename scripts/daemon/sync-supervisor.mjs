// agmsgd supervises the sync engine: one child process per connected team.
//
// The child is today's engine, started the way `remote.sh sync start` starts it
// (`bash scripts/remote-sync.sh run --team <team>`), so its environment set-up,
// its storage driver and every rule it already follows stay as they are. What this
// adds is what a detached engine lacks: it is started with the daemon, restarted
// after a failure with a capped backoff, killed when it stops making progress, and
// described in a per-team state file that the CLI can read when agmsgd is down.
//
// Only active when run/sync-mode says `agmsgd`. In `standalone` (the default) this
// hook does nothing but read that file.
//
// One engine per team is kept by the same facts remote.sh uses: the pidfile
// run/remote-sync.<team>.pid and the check that the process it names is this
// team's engine. This writes that pidfile for its child, and does not start a
// second engine when it names a live one it does not own (named `held_elsewhere`).
//
// NAMED STATES. A state that is not a failure has its own retry rule, and the
// supervisor does not treat it as a crash:
//   awaiting_unlock          the team has no sync configuration yet: the engine
//                            ends with exit status 12; started again when the
//                            team config changes, else asked again every
//                            UNLOCK_RETRY_MS
//   fenced_awaiting_bundle   another machine rotated the key and this one waits for it
//   removed                  the server removed this device (401/410). The engine
//                            is ended and NOT started again (koit's decision: a
//                            device the server removed stops for good); status says
//                            so, with the command that connects it again
//   over_limit               the server answered with a limit (402/413/429)
//   refused                  any other answer the server gave and the engine is
//                            waiting on; shown with the server's own words
// In the other three the engine keeps running (it asks at its longest interval
// itself), so they only change what is reported, and the stalled-progress kill is
// not applied to them.
//
// Nothing else stops for good. A failing child is restarted with a backoff capped
// at BACKOFF_CAP_MS, and the state file and agmsgd.log keep saying so.
//
// Only process lifecycle and the engine's existing files are used: spawn, exit
// status and signal, SIGTERM to stop, the pidfile, refusal.json and cycles.json.
// There is no new channel to the child and its output is never parsed.
//
// No secret is on the child's command line, and nothing here reads or logs a
// capability URL: only team names, states, pids and timestamps are written.

import { spawn as nodeSpawn } from "node:child_process";
import { closeSync, mkdirSync, openSync, readdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { execFileSync } from "node:child_process";
import { logLine } from "./log.mjs";

// Same value as EXIT_SYNC_CONFIG_MISSING in internal/remote-sync.mjs (the engine is
// not imported here: it is a program, not a module of the daemon).
export const EXIT_SYNC_CONFIG_MISSING = 12;
export const BACKOFF_BASE_MS = 5_000;
export const BACKOFF_CAP_MS = 5 * 60_000;
export const HEALTHY_RESET_MS = 60_000;
export const STALL_MS = 15 * 60_000;
export const KILL_GRACE_MS = 5_000;
export const HELD_RETRY_MS = 30_000;
export const UNLOCK_RETRY_MS = 5 * 60_000;
export const SAY_AGAIN_MS = 30 * 60_000;
const STATE_REFRESH_MS = 60_000;

const SAFE_TEAM = /^[^/\\\0]{1,128}$/u;
const SECRET_ENV = /^(AGMSG_AGE_IDENTITY|AGMSG_SYNC_AGE_IDENTITY|AGMSG_SYNC_TOKEN)/u;

export function syncModePath(installRoot) { return join(installRoot, "run", "sync-mode"); }

// `agmsgd` or `standalone`. Absent or unreadable is standalone, which is today.
export function readSyncMode(installRoot) {
  try {
    const value = readFileSync(syncModePath(installRoot), "utf8").trim();
    return value === "agmsgd" ? "agmsgd" : "standalone";
  } catch { return "standalone"; }
}

function connectionRoot(installRoot) { return process.env.AGMSG_SYNC_CONNECTION_DIR || installRoot; }

export function supervisorStatePath(installRoot, team) {
  return join(connectionRoot(installRoot), "run", "sync-supervisor", `${team}.json`);
}

// The teams that are connected: a team config with a binding that has an endpoint
// and was not disconnected. The engine validates the binding itself; this only
// decides which teams to start one for.
export function listConnectedTeams(installRoot) {
  const root = join(connectionRoot(installRoot), "teams");
  let names;
  try { names = readdirSync(root); } catch { return []; }
  const teams = [];
  for (const name of names) {
    if (!SAFE_TEAM.test(name) || name === "." || name === ".." || name.startsWith(".")) continue;
    try {
      const config = JSON.parse(readFileSync(join(root, name, "config.json"), "utf8"));
      const binding = config?.remote_binding;
      if (binding && typeof binding.endpoint === "string" && binding.endpoint.length > 0 &&
          binding.disconnected_at === null && typeof binding.connected_at === "string") teams.push(name);
    } catch { /* not a team, or not connected */ }
  }
  return teams.sort();
}

function readJson(path) {
  try { return JSON.parse(readFileSync(path, "utf8")); } catch { return null; }
}

function mtimeOf(path) {
  try { return statSync(path).mtimeMs; } catch { return null; }
}

function writeAtomic(path, value) {
  mkdirSync(join(path, ".."), { recursive: true, mode: 0o700 });
  const temporary = `${path}.${process.pid}.tmp`;
  writeFileSync(temporary, `${JSON.stringify(value)}\n`, { mode: 0o600 });
  renameSync(temporary, path);
}

function defaultIsAlive(pid) {
  try { process.kill(pid, 0); return true; } catch (error) { return error?.code === "EPERM"; }
}

function defaultCmdline(pid) {
  try {
    if (process.platform === "linux") return readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0").join(" ").trim();
    if (process.platform === "win32") return "";
    return execFileSync("ps", ["-o", "command=", "-p", String(pid)], { encoding: "utf8", timeout: 2000 }).trim();
  } catch { return ""; }
}

// What the engine last said about itself, from the files it already writes.
function engineFacts(runDir, team) {
  const stamp = readJson(join(runDir, `remote-sync.${team}.cycles.json`));
  const refusal = readJson(join(runDir, `remote-sync.${team}.refusal.json`));
  const lastSuccess = typeof stamp?.last_success_at === "string" ? stamp.last_success_at : null;
  let current = null;
  if (refusal && typeof refusal.at === "string" && (lastSuccess === null || refusal.at > lastSuccess)) current = refusal;
  return { lastSuccess, refusal: current };
}

// A refusal the engine is waiting on, named. The server's words stay the server's:
// only the status and code are used, never a body.
export function classifyRefusal(refusal) {
  if (!refusal) return null;
  const status = refusal.status ?? null;
  const code = typeof refusal.code === "string" ? refusal.code : "";
  if (code === "key-import-required") return { state: "fenced_awaiting_bundle", reason: "another machine rotated the team key and this one waits for it" };
  if (status === 401 || status === 410) return { state: "removed", reason: `the server answered ${status}${code ? ` ${code}` : ""}: this device is no longer accepted` };
  if (status === 402 || status === 413 || status === 429 || /limit|quota/iu.test(code)) {
    return { state: "over_limit", reason: `the server answered ${status ?? ""}${code ? ` ${code}` : ""}`.trim() };
  }
  return { state: "refused", reason: `the server answered ${status ?? "?"}${code ? ` ${code}` : ""}` };
}

export function createSyncSupervisor({
  installRoot,
  now = Date.now,
  spawnProcess = nodeSpawn,
  isAlive = defaultIsAlive,
  cmdlineOf = defaultCmdline,
  log = message => logLine(installRoot, message),
  listTeams = () => listConnectedTeams(installRoot),
  readMode = () => readSyncMode(installRoot),
  env = process.env,
  limits = {},
} = {}) {
  const L = { BACKOFF_BASE_MS, BACKOFF_CAP_MS, HEALTHY_RESET_MS, STALL_MS, KILL_GRACE_MS, HELD_RETRY_MS, UNLOCK_RETRY_MS, SAY_AGAIN_MS, ...limits };
  const root = connectionRoot(installRoot);
  const runDir = join(root, "run");
  const scriptsDir = join(installRoot, "scripts");
  const teams = new Map();
  let stopping = false;

  const iso = ms => new Date(ms).toISOString();
  const pidfileOf = team => join(runDir, `remote-sync.${team}.pid`);
  const logfileOf = team => join(runDir, `remote-sync.${team}.log`);

  function record(team) {
    let entry = teams.get(team);
    if (!entry) {
      entry = { team, state: "starting", reason: "", child: null, pid: null, startedAt: null, restarts: 0, failures: 0,
        nextRetryAt: 0, lastProgressAt: null, lastWritten: 0, lastSaid: 0, lastSaidState: "", killAt: null, configMtime: null, stopRequested: false, removed: null };
      teams.set(team, entry);
    }
    return entry;
  }

  function persist(entry, force = false) {
    const t = now();
    if (!force && t - entry.lastWritten < STATE_REFRESH_MS) return;
    entry.lastWritten = t;
    try {
      writeAtomic(supervisorStatePath(installRoot, entry.team), {
        type: "sync_supervisor_state", team: entry.team, state: entry.state, reason: entry.reason,
        pid: entry.pid, started_at: entry.startedAt === null ? null : iso(entry.startedAt),
        restarts: entry.restarts, failures: entry.failures,
        next_retry_at: entry.nextRetryAt > t ? iso(entry.nextRetryAt) : null,
        last_progress_at: entry.lastProgressAt, updated_at: iso(t), supervisor_pid: process.pid,
      });
    } catch (error) { log(`sync: could not write the state of ${entry.team}: ${error.message}`); }
  }

  // Says it when the state changes and, while the team is not running well, again
  // every SAY_AGAIN_MS: a failing team is reported, never silently retried.
  function setState(entry, state, reason = "") {
    const changed = entry.state !== state || entry.reason !== reason;
    entry.state = state; entry.reason = reason;
    const t = now();
    if (changed || (state !== "running" && t - entry.lastSaid >= L.SAY_AGAIN_MS)) {
      if (changed || entry.lastSaidState !== "running" || state !== "running") {
        log(`sync: ${entry.team}: ${state}${reason ? ` (${reason})` : ""}`);
        entry.lastSaid = t; entry.lastSaidState = state;
      }
    }
    persist(entry, changed);
  }

  function childEnv() {
    const out = {};
    for (const [key, value] of Object.entries(env)) if (!SECRET_ENV.test(key) && value !== undefined) out[key] = value;
    out.AGMSG_SYNC_SUPERVISED = "agmsgd";
    return out;
  }

  function ownedPidfileHolder(team) {
    const pid = Number.parseInt(readFileOrEmpty(pidfileOf(team)).trim(), 10);
    return Number.isInteger(pid) && pid > 1 ? pid : null;
  }
  function readFileOrEmpty(path) { try { return readFileSync(path, "utf8"); } catch { return ""; } }

  // A live engine for this team that is not ours.
  function heldElsewhere(team, entry) {
    const pid = ownedPidfileHolder(team);
    if (pid === null || pid === entry.pid || !isAlive(pid)) return null;
    const command = cmdlineOf(pid);
    return command.includes("remote-sync.mjs") && command.endsWith(` run --team ${team}`) ? pid : null;
  }

  function start(entry) {
    const { team } = entry;
    let fd;
    try {
      mkdirSync(runDir, { recursive: true, mode: 0o700 });
      fd = openSync(logfileOf(team), "a", 0o600);
      writeFileSync(logfileOf(team), `${JSON.stringify({ at: iso(now()), event: "engine.start", startup_nonce: "", supervisor: "agmsgd" })}\n`, { flag: "a" });
    } catch (error) {
      entry.failures += 1;
      entry.nextRetryAt = now() + backoff(entry.failures);
      setState(entry, "backoff", `could not prepare its log (${error.code ?? error.message})`);
      return;
    }
    let child;
    try {
      child = spawnProcess("bash", [join(scriptsDir, "remote-sync.sh"), "run", "--team", team], {
        env: childEnv(), stdio: ["ignore", fd, fd], windowsHide: true,
      });
    } catch (error) {
      try { closeSync(fd); } catch { /* ignore */ }
      entry.failures += 1;
      entry.nextRetryAt = now() + backoff(entry.failures);
      setState(entry, "backoff", `could not start (${error.code ?? error.message})`);
      return;
    }
    try { closeSync(fd); } catch { /* the child holds its own copy */ }
    entry.child = child; entry.pid = child.pid ?? null; entry.startedAt = now(); entry.killAt = null;
    entry.restarts += 1; entry.stopRequested = false;
    if (entry.pid) { try { writeFileSync(pidfileOf(team), `${entry.pid}\n`); } catch { /* the child still runs; status reads the state file */ } }
    setState(entry, "running", "");
    child.on?.("exit", (code, signal) => onExit(entry, child, code, signal));
    child.on?.("error", error => onExit(entry, child, null, `error:${error.code ?? "spawn"}`));
  }

  function backoff(failures) {
    return Math.min(L.BACKOFF_CAP_MS, L.BACKOFF_BASE_MS * 2 ** Math.max(0, failures - 1));
  }

  function onExit(entry, child, code, signal) {
    if (entry.child !== child) return;
    entry.child = null;
    const pid = entry.pid; entry.pid = null;
    if (pid !== null && ownedPidfileHolder(entry.team) === pid) { try { unlinkSync(pidfileOf(entry.team)); } catch { /* gone */ } }
    if (entry.removed) { persist(entry, true); return; }
    if (entry.stopRequested || stopping) { setState(entry, "stopped", "stopped by agmsgd"); return; }
    const ranMs = now() - (entry.startedAt ?? now());
    const facts = engineFacts(runDir, entry.team);
    if (ranMs >= L.HEALTHY_RESET_MS && facts.lastSuccess !== null && Date.parse(facts.lastSuccess) >= (entry.startedAt ?? 0)) entry.failures = 0;
    if (code === EXIT_SYNC_CONFIG_MISSING) {
      entry.configMtime = mtimeOf(join(root, "teams", entry.team, "config.json"));
      entry.nextRetryAt = now() + L.UNLOCK_RETRY_MS;
      setState(entry, "awaiting_unlock", "the team has no sync configuration yet; run remote.sh unlock for it");
      return;
    }
    entry.failures += 1;
    const delay = backoff(entry.failures);
    entry.nextRetryAt = now() + delay;
    setState(entry, "backoff", `the engine ended (${signal ? `signal ${signal}` : `exit ${code}`}); again in ${Math.round(delay / 1000)}s`);
  }

  function terminate(entry) {
    if (!entry.child) return;
    entry.stopRequested = true;
    try { entry.child.kill("SIGTERM"); } catch { /* already gone */ }
    entry.killAt = now() + L.KILL_GRACE_MS;
  }

  function tick(team) {
    const entry = record(team);
    const t = now();
    const facts = engineFacts(runDir, team);
    if (facts.lastSuccess !== null) entry.lastProgressAt = facts.lastSuccess;
    if (entry.child) {
      if (entry.killAt !== null && t >= entry.killAt) { try { entry.child.kill("SIGKILL"); } catch { /* gone */ } entry.killAt = null; }
      if (entry.stopRequested) return;
      const named = classifyRefusal(facts.refusal);
      if (named?.state === "removed") {
        // Decided by koit: a device the server removed stops for good. The engine is
        // ended and no timer starts it again; reconnecting the team clears this.
        entry.removed = { configMtime: mtimeOf(join(root, "teams", team, "config.json")) };
        setState(entry, "removed", `removed by the server: ${named.reason}. Run remote.sh connect or pull to connect this machine again`);
        terminate(entry);
        return;
      }
      if (named) { setState(entry, named.state, named.reason); return; }
      if (entry.state !== "running") setState(entry, "running", "");
      const progress = Math.max(entry.startedAt ?? 0, facts.lastSuccess ? Date.parse(facts.lastSuccess) || 0 : 0);
      if (t - progress >= L.STALL_MS) {
        setState(entry, "stalled", `no completed cycle for ${Math.round((t - progress) / 60000)} min; restarting it`);
        terminate(entry);
        entry.failures += 1;
        return;
      }
      persist(entry);
      return;
    }
    if (entry.removed) {
      // Only a reconnect (it rewrites the team config) puts this team back.
      if (mtimeOf(join(root, "teams", team, "config.json")) === entry.removed.configMtime) { persist(entry); return; }
      entry.removed = null; entry.failures = 0;
    }
    if (entry.state === "stopped" && entry.stopRequested) entry.stopRequested = false;
    if (t < entry.nextRetryAt) {
      if (entry.state === "awaiting_unlock") {
        const m = mtimeOf(join(root, "teams", team, "config.json"));
        if (m === entry.configMtime) { persist(entry); return; }
      } else { persist(entry); return; }
    }
    const holder = heldElsewhere(team, entry);
    if (holder !== null) {
      entry.nextRetryAt = t + L.HELD_RETRY_MS;
      setState(entry, "held_elsewhere", `an engine for this team (pid ${holder}) was started outside agmsgd`);
      return;
    }
    start(entry);
  }

  async function pollOnce() {
    if (stopping) return;
    const mode = readMode();
    if (mode !== "agmsgd") {
      for (const entry of teams.values()) {
        if (entry.child) terminate(entry);
        else if (entry.state !== "standalone") { entry.state = "standalone"; persist(entry, true); }
      }
      return;
    }
    const wanted = new Set(listTeams());
    for (const [team, entry] of teams) {
      if (!wanted.has(team) && entry.child) terminate(entry);
    }
    for (const team of wanted) {
      try { tick(team); }
      catch (error) { log(`sync: ${team}: supervisor error: ${error.message}`); }
    }
  }

  async function stop() {
    stopping = true;
    for (const entry of teams.values()) terminate(entry);
    const deadline = now() + L.KILL_GRACE_MS;
    while ([...teams.values()].some(entry => entry.child) && now() < deadline) await new Promise(resolve => setTimeout(resolve, 50));
    for (const entry of teams.values()) {
      if (entry.child) { try { entry.child.kill("SIGKILL"); } catch { /* gone */ } }
      if (entry.state !== "stopped") setState(entry, "stopped", "agmsgd stopped");
    }
  }

  return {
    name: "sync",
    pollOnce,
    stop,
    reportTimeout: () => false,
    // For tests and status: what is known per team right now.
    states: () => [...teams.values()].map(entry => ({ team: entry.team, state: entry.state, reason: entry.reason, pid: entry.pid,
      restarts: entry.restarts, failures: entry.failures, nextRetryAt: entry.nextRetryAt })),
  };
}
