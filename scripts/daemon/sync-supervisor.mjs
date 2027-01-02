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
//   removed                  the server removed this device: a 401 or 410 from agmsg cloud,
//                            or a signed-in-again-elsewhere answer from any server. The
//                            engine is ended and NOT started again (decision 2026-11-30:
//                            a device the server removed stops for good); status says
//                            so, with the command that connects it again. A 401 or 410
//                            from a self-hosted server is `refused` instead: the engine
//                            keeps running and status names the answer
//   over_limit               the server answered with a limit (402/413), or rate limited this
//                            machine (429: the engine waits the server's Retry-After and
//                            asks again on its own; the reason carries the time)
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

import { execFileSync, spawn as nodeSpawn } from "node:child_process";
import { closeSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, renameSync, rmdirSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { hostname } from "node:os";
import { join } from "node:path";
import { logLine } from "./log.mjs";
import { defaultCmdline, defaultProcessFacts, EXIT_SYNC_HELD, isEngineCommand, readEngineLock, releaseEngineLock, splitCommandLine } from "../internal/engine-lock.mjs";

// Same value as EXIT_SYNC_CONFIG_MISSING in internal/remote-sync.mjs (the engine is
// not imported here: it is a program, not a module of the daemon).
export const EXIT_SYNC_CONFIG_MISSING = 12;
export const BACKOFF_BASE_MS = 5_000;
export const BACKOFF_CAP_MS = 5 * 60_000;
export const HEALTHY_RESET_MS = 60_000;
export const STALL_MS = 15 * 60_000;
export const KILL_GRACE_MS = 5_000;
export const HELD_RETRY_MS = 30_000;
export const LOCK_RETRY_MS = 5_000;
export const UNLOCK_RETRY_MS = 5 * 60_000;
export const SAY_AGAIN_MS = 30 * 60_000;
// After the last open wait for a fetch-mode team ends, its engine runs this much longer, so a wait
// that opens right after reuses the running child instead of starting a second one.
export const DEMAND_GRACE_MS = 30_000;
export const WAIT_ENGINE_INTERVAL_S = 15;
// A team that syncs on demand gets one round trip per tick, and one when agmsgd
// starts. Not the 5 s poll: a round trip is a whole `once` child (no idle skip,
// about fifty processes when it prepares a push), where the resident engine
// skips an idle cycle. A message waiting for the next tick is a message that
// send and inbox would have fetched themselves anyway.
export const FETCH_TICK_MS = 60_000;
// The operator's own interval: `config.sh set sync.fetch_interval_seconds <seconds>`
// (10 to 3600), read again at every tick so a change needs no restart. Anything
// else is the default above. `remote.sh status <team>` shows when the last round
// trip succeeded.
export function fetchIntervalMs(installRoot) {
  let text = "";
  try { text = readFileSync(join(installRoot, "db", "config.yaml"), "utf8"); } catch { return FETCH_TICK_MS; }
  let inSection = false;
  for (const line of text.split("\n")) {
    if (/^[^ #\t]/u.test(line)) inSection = /^sync:\s*(#.*)?$/u.test(line);
    const match = inSection ? /^ {2}fetch_interval_seconds:\s*([0-9]{1,4})\s*(#.*)?$/u.exec(line.replace(/\r$/u, "")) : null;
    if (match) {
      const seconds = Number(match[1]);
      return seconds >= 10 && seconds <= 3600 ? seconds * 1000 : FETCH_TICK_MS;
    }
  }
  return FETCH_TICK_MS;
}
// The round trip ends itself at --bound; this is the supervisor's own backstop.
export const FETCH_BOUND_S = 120;
export const FETCH_KILL_MS = 150_000;
// How long agmsgd, when it starts, leaves a team to the user's own enabled systemd unit before it
// takes the team itself: long enough for a unit started at login to bring its engine up.
export const UNIT_WAIT_MS = 60_000;
export const UNIT_POLL_MS = 5_000;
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

// An operator's request is a file next to the state file: `<team>.hold` (stay stopped)
// and `<team>.restart` (end the engine and start a fresh one). No other channel.
export function supervisorHoldPath(installRoot, team) { return supervisorStatePath(installRoot, team).replace(/\.json$/u, ".hold"); }
export function supervisorRestartPath(installRoot, team) { return supervisorStatePath(installRoot, team).replace(/\.json$/u, ".restart"); }

export function supervisorStatePath(installRoot, team) {
  return join(connectionRoot(installRoot), "run", "sync-supervisor", `${team}.json`);
}

// A team whose mode record says `fetch` syncs on demand: no engine child is
// started for it (`remote.sh sync-mode <team> fetch|engine` writes the record).
export function syncsOnDemand(installRoot, team) {
  try {
    return readFileSync(join(connectionRoot(installRoot), "run", `remote-sync.${team}.mode`), "utf8")
      .split("\n")[0].trim() === "fetch";
  } catch { return false; }
}

// agmsgd is "up and serving" a team when the state file it keeps for that team was written
// lately by a live supervisor. A stopped, crashed or turned-off agmsgd leaves no such file
// that stays fresh, so nothing here depends on how it was turned off.
const SERVING_FRESH_MS = 150_000;   // the supervisor rewrites a state file at least every 60 s
export function supervisorServesTeam(installRoot, team, now = Date.now()) {
  let state;
  try { state = JSON.parse(readFileSync(supervisorStatePath(installRoot, team), "utf8")); } catch { return false; }
  if (!state || !Number.isInteger(state.supervisor_pid)) return false;
  try { process.kill(state.supervisor_pid, 0); } catch (error) { if (error?.code !== "EPERM") return false; }
  // A team agmsgd holds back (stopped on request) or leaves to an engine the user started is not
  // being served: an engine started by hand for it is the user's, and runs.
  if (state.state === "held" || state.state === "held_elsewhere" || state.state === "waiting_for_unit") return false;
  const at = Date.parse(state.updated_at);
  return Number.isFinite(at) && now - at <= SERVING_FRESH_MS;
}

// The teams that are connected: a team config with a binding that has an endpoint
// and was not disconnected. The engine validates the binding itself; this only
// decides which teams to start one for.
export function listConnectedTeams(installRoot, mode = "engine") {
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
          binding.disconnected_at === null && typeof binding.connected_at === "string" &&
          syncsOnDemand(installRoot, name) === (mode === "fetch")) teams.push(name);
    } catch { /* not a team, or not connected */ }
  }
  return teams.sort();
}

// Whether a command line (arguments joined by single spaces) runs the engine of the install at
// one of `roots` for exactly `team`. The engine entry point (scripts/internal/remote-sync.mjs or
// scripts/remote-sync.sh, as a whole word) must be what runs: the first word, or the word after a
// node/bash/sh launcher (optionally through env). Its next word must be `run`, and `--team <team>`
// (or `--team=<team>`) must follow as whole words. A path that is only an argument of another
// program does not count. Text only, so the entry point may contain a space.
export function commandRunsEngineOf(command, roots, team) {
  const padded = ` ${command} `;
  for (const root of roots) {
    for (const script of [join(root, "scripts", "internal", "remote-sync.mjs"), join(root, "scripts", "remote-sync.sh")]) {
      const marker = ` ${script} run `;
      const at = padded.indexOf(marker);
      if (at < 0) continue;
      const words = padded.slice(0, at).split(" ").filter(Boolean).map((word) => word.split("/").pop());
      let launcher = false, ok = true;
      for (const word of words) {
        if (word === "env" && !launcher) continue;
        if (["node", "nodejs", "bash", "sh"].includes(word) && !launcher) { launcher = true; continue; }
        ok = false;
      }
      if (!ok) continue;
      const rest = padded.slice(at + marker.length - " run ".length);
      if (rest.includes(` --team ${team} `) || rest.includes(` --team=${team} `)) return true;
    }
  }
  return false;
}

function installRoots(installRoot) {
  const roots = [installRoot];
  try { const real = realpathSync(installRoot); if (real !== installRoot) roots.push(real); } catch { /* the given path only */ }
  return roots;
}

// On Windows: whether a command line is this install's engine for this team as agmsgd starts it
// there (node.exe, this install's remote-sync.mjs, run, --team <team>). Paths compare without case
// and with either separator, as Windows treats them.
export function windowsRunsEngineOf(command, roots, team) {
  if (command === "" || !isEngineCommand(command, team)) return false;
  const words = splitCommandLine(command);
  if (words.length < 2 || !/(^|[\\/])node(\.exe)?$/iu.test(words[0])) return false;
  const norm = (value) => value.replace(/\//gu, "\\").toLowerCase();
  return roots.some((root) => norm(join(root, "scripts", "internal", "remote-sync.mjs")) === norm(words[1]));
}

// Whether the user enabled their own systemd user unit for this team's engine, and that unit runs
// this install's engine for this team. Files only (the unit directory, its *.wants links, the
// unit file): no process is started. Read from the unit file's own ExecStart= lines (with %h
// expanded); a unit that
// names the engine only through a drop-in, an EnvironmentFile or a wrapper script is not
// recognised, and agmsgd then runs the team as it would without a unit. False wherever there is
// no such directory (macOS, Windows).
export function enabledUserUnitOf(installRoot, team, env = process.env) {
  const base = env.XDG_CONFIG_HOME || (env.HOME ? join(env.HOME, ".config") : "");
  if (!base) return null;
  const dir = join(base, "systemd", "user");
  const unit = `agmsg-remote-sync-${team}.service`;
  let names;
  try { names = readdirSync(dir); } catch { return null; }
  if (!names.some((name) => name.endsWith(".wants") && existsSync(join(dir, name, unit)))) return null;
  let text = "";
  try { text = readFileSync(join(dir, unit), "utf8"); } catch { return null; }
  const roots = installRoots(installRoot);
  // %h (the user's home) is expanded as systemd does for a user unit, and %% is a %; other
  // specifiers are not expanded, so a line that needs them is not recognised.
  const home = env.HOME ?? "";
  const expand = (value) => value.replace(/%[%h]/gu, (spec) => (spec === "%h" ? home : "%"));
  for (const line of text.split(/\r?\n/u)) {
    const match = /^\s*ExecStart\s*=\s*[-@:+!]*(.*)$/u.exec(line);
    if (match && commandRunsEngineOf(expand(match[1].trim()), roots, team)) return unit;
  }
  return null;
}

function readJson(path) {
  try { return JSON.parse(readFileSync(path, "utf8")); } catch { return null; }
}

// What a way back changes: the team config (connect, pull) or the device record
// (reapprove adopts the new approval there).
function rejoinMarks(root, team) {
  return `${mtimeOf(join(root, "teams", team, "config.json"))}|${mtimeOf(join(root, "run", "device", "device.json"))}`;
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


// What the engine last said about itself, from the files it already writes.
function engineFacts(runDir, team) {
  const stamp = readJson(join(runDir, `remote-sync.${team}.cycles.json`));
  const refusal = readJson(join(runDir, `remote-sync.${team}.refusal.json`));
  const lastSuccess = typeof stamp?.last_success_at === "string" ? stamp.last_success_at : null;
  let current = null;
  if (refusal && typeof refusal.at === "string" && (lastSuccess === null || refusal.at > lastSuccess)) current = refusal;
  return { lastSuccess, refusal: current };
}

// What of a refusal record may be shown. The record holds what the server said, and
// a server's words are not trusted to be harmless: the status must be an HTTP
// status number and the code a short token of the plain alphabet. Anything else
// (a URL, a secret-shaped value, free text) is shown as nothing, never copied.
export function safeStatus(value) { return Number.isInteger(value) && value >= 100 && value <= 599 ? value : null; }
export function safeCode(value) {
  return typeof value === "string" && /^[A-Za-z0-9_-]{1,48}$/u.test(value) && !/agsy|secret|token/iu.test(value) ? value : "";
}

// An instant the record may show: an ISO-8601 UTC time as the engine writes it, nothing else.
export function safeInstant(value) {
  return typeof value === "string" && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,3})?Z$/u.test(value) ? value : "";
}

// Whether a team's server is agmsg cloud: the same rule as _remote_is_agmsg_cloud in remote.sh,
// by the server's own host names (agmsg.cloud and its subdomains), or because agmsg cloud's CLI on
// this computer holds a credential for that server. The origin is cut from the endpoint the same
// way (scheme, then the text up to a path, query or fragment, without userinfo).
export function isAgmsgCloudEndpoint(endpoint, env = process.env) {
  if (typeof endpoint !== "string") return false;
  const scheme = endpoint.split("://")[0];
  let rest = endpoint.includes("://") ? endpoint.slice(endpoint.indexOf("://") + 3) : endpoint;
  rest = rest.split(/[/?#]/u)[0];
  rest = rest.slice(rest.lastIndexOf("@") + 1);
  const origin = `${scheme}://${rest}`;
  const host = rest.split(":")[0];
  if (host === "agmsg.cloud" || host.endsWith(".agmsg.cloud")) return true;
  const home = env.AGMSG_CLOUD_HOME || (env.HOME ? join(env.HOME, ".agmsg-cloud") : "");
  if (!home || rest.length === 0) return false;
  try {
    const text = readFileSync(join(home, "credentials.json"), "utf8");
    return text.includes(`"${origin}"`) || text.includes(`"${origin}/`);
  } catch { return false; }
}

// A refusal the engine is waiting on, named. `cloud` says whether the team's server is agmsg
// cloud: only there a 401 or 410 means the device was removed (it stops for good). On a
// self-hosted server it is a refusal like any other: the engine keeps running and status says
// what the server answered.
export function classifyRefusal(refusal, { cloud = true } = {}) {
  if (!refusal) return null;
  const status = safeStatus(refusal.status);
  const code = safeCode(refusal.code);
  const said = `${status ?? ""}${code ? ` ${code}` : ""}`.trim();
  if (code === "key-import-required") return { state: "fenced_awaiting_bundle", reason: "another machine rotated the team key and this one waits for it" };
  if (code === "device_replaced") {
    return { state: "removed", reason: "this machine was signed in again elsewhere or reinstalled; this copy no longer syncs",
      recovery: "If this copy should be the machine, run remote.sh reapprove <team>" };
  }
  if (cloud && (status === 401 || status === 410)) return { state: "removed", reason: `the server answered ${said}: this device is no longer accepted` };
  if (status === 429) {
    // The engine keeps running and asks again at the time it recorded; nothing is dropped.
    const at = safeInstant(refusal.retry_at);
    return { state: "over_limit", reason: at
      ? `rate limited by the server, retrying at ${at}`
      : "rate limited by the server, retrying shortly" };
  }
  if (status === 402 || status === 413 || /limit|quota/iu.test(code)) {
    return { state: "over_limit", reason: `the server answered ${said}` };
  }
  return { state: "refused", reason: `the server answered ${said || "an answer this client does not name"}` };
}

// A whole process tree: a process group on POSIX; on Windows, where a negative pid is
// not a thing, `taskkill /T` (and /F for a kill) takes the tree with it.
export function defaultSignalGroup(pid, signal, { platform = process.platform, run = execFileSync, kill = process.kill } = {}) {
  if (platform === "win32") {
    run("taskkill", ["/PID", String(pid), "/T", ...(signal === "SIGKILL" ? ["/F"] : [])], { stdio: "ignore", timeout: 5000, windowsHide: true });
    return;
  }
  kill(-pid, signal);
}

// The last line an engine said on its own, for a status that would otherwise only read "the engine
// ended". Only plain, short text is taken: a line with a URL, a secret-shaped word or a control
// character is shown as nothing, never copied (the log may hold what a server said).
export function lastEngineSaying(logPath) {
  let text = "";
  try { text = readFileSync(logPath, "utf8").slice(-4096); } catch { return ""; }
  const lines = text.split(/\r?\n/u).map((l) => l.trim()).filter((l) => l && !l.startsWith("{"));
  const line = lines.at(-1) ?? "";
  if (line.length === 0 || line.length > 200) return "";
  if (/[\u0000-\u001f\u007f]|:\/\/|agsy|secret|token|bearer|authorization/iu.test(line)) return "";
  return line;
}

export function createSyncSupervisor({
  installRoot,
  now = Date.now,
  spawnProcess = nodeSpawn,
  isAlive = defaultIsAlive,
  cmdlineOf = defaultCmdline,
  signalProcess = (pid, signal) => process.kill(pid, signal),
  processFactsOf = defaultProcessFacts,
  platform = process.platform,
  log = message => logLine(installRoot, message),
  listTeams = () => listConnectedTeams(installRoot),
  listFetchTeams = () => listConnectedTeams(installRoot, "fetch"),
  // Signals a whole process group: a fetch child runs `remote.sh fetch`, `once`, and the
  // storage and roster drivers under it, and all of them have to hear a stop.
  signalGroup = defaultSignalGroup,
  readMode = () => readSyncMode(installRoot),
  env = process.env,
  limits = {},
} = {}) {
  const L = { FACTS_RETRY_MS: 30_000, DEMAND_GRACE_MS, FETCH_KILL_MS, LOCK_RETRY_MS, BACKOFF_BASE_MS, BACKOFF_CAP_MS, HEALTHY_RESET_MS, STALL_MS, KILL_GRACE_MS, HELD_RETRY_MS, UNLOCK_RETRY_MS, SAY_AGAIN_MS, UNIT_WAIT_MS, UNIT_POLL_MS, ...limits };
  const root = connectionRoot(installRoot);
  const runDir = join(root, "run");
  const scriptsDir = join(installRoot, "scripts");
  const teams = new Map();
  const caSaid = new Map();
  let stopping = false;
  const startedAtMs = now();

  const iso = ms => new Date(ms).toISOString();
  const pidfileOf = team => join(runDir, `remote-sync.${team}.pid`);
  const logfileOf = team => join(runDir, `remote-sync.${team}.log`);
  // Whether the team's server is agmsg cloud, read from its config when a refusal is named (a
  // refusal is rare; this is one file read then, never per tick).
  const cloudTeam = team => isAgmsgCloudEndpoint(readJson(join(root, "teams", team, "config.json"))?.remote_binding?.endpoint, env);

  function record(team) {
    let entry = teams.get(team);
    if (!entry) {
      entry = { team, state: "starting", reason: "", child: null, pid: null, startedAt: null, restarts: 0, failures: 0,
        nextRetryAt: 0, lastProgressAt: null, lastWritten: 0, lastSaid: 0, lastSaidState: "", killAt: null, configMtime: null, stopRequested: false, removed: null };
      // A restart request an earlier agmsgd already served is not new to this one: without
      // this, every daemon start would see the request file's time as unseen and reset the
      // team's failure count (skipping the backoff once).
      const earlier = readJson(supervisorStatePath(installRoot, team));
      if (typeof earlier?.restart_served === "number") entry.restartSeen = earlier.restart_served;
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
        last_progress_at: entry.lastProgressAt, restart_served: entry.restartServed ?? null, updated_at: iso(t), supervisor_pid: process.pid,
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

  // The CA file paths recorded for the team by connect / sync start (paths only). A
  // value the daemon's own environment already has is left alone.
  function recordedCa(team) {
    const value = readJson(join(runDir, `remote-sync.${team}.ca.json`));
    // A native absolute path: /x, C:\x, C:/x or \\host\share. Quotes and backslashes are fine (the record is JSON).
    const plain = text => typeof text === "string" && /^(\/|[A-Za-z]:[\\/]|\\\\)/u.test(text) && !/[\u0000-\u001f]/u.test(text) ? text : null;
    const out = { curl: plain(value?.curl_ca_bundle), node: plain(value?.node_extra_ca_certs) };
    // A record that exists but cannot be used is said, once per change, never ignored.
    const bad = existsSync(join(runDir, `remote-sync.${team}.ca.json`)) &&
      (value === null || (value.curl_ca_bundle && !out.curl) || (value.node_extra_ca_certs && !out.node));
    if (bad && caSaid.get(team) !== true) { caSaid.set(team, true); log(`sync: ${team}: the recorded CA file paths are not usable (run remote.sh sync start ${team} from the shell that trusts the CA)`); }
    if (!bad) caSaid.delete(team);
    return out;
  }

  // On Windows the engine is started as node itself, not through bash remote-sync.sh: there bash's
  // exec starts node as a separate process, so agmsgd's child would not be the engine and a stop
  // could not end it for certain. This gives the engine what remote-sync.sh gives it before its
  // exec (the node it runs on, the storage, trust, driver and cipher paths, the CA bridge); macOS
  // and Linux keep starting it through remote-sync.sh, whose exec replaces the bash.
  function engineCommand(team, childEnvironment, extraArgs = []) {
    const script = join(scriptsDir, "internal", "remote-sync.mjs");
    if (platform !== "win32") return { command: "bash", args: [join(scriptsDir, "remote-sync.sh"), "run", "--team", team, ...extraArgs], env: childEnvironment };
    const nodeBin = env.AGMSG_NODE || env.AGMSG_CODEX_NODE || process.execPath;
    const out = { ...childEnvironment };
    out.SKILL_DIR = installRoot;
    out.AGMSG_SYNC_STORAGE_DIR = env.AGMSG_STORAGE_PATH ? env.AGMSG_STORAGE_PATH.replace(/[\\/]$/u, "") : join(installRoot, "db");
    out.AGMSG_SYNC_TRUST_DIR = env.AGMSG_SYNC_TRUST_DIR || join(env.AGMSG_SYNC_CONNECTION_DIR || installRoot, "run", "remote-trust");
    out.AGMSG_SYNC_DRIVER = join(scriptsDir, "internal", "storage-sync-driver.sh");
    out.AGMSG_SYNC_NODE_BIN = nodeBin;
    out.AGMSG_SYNC_CIPHER_HELPER = join(scriptsDir, "internal", "sync-cipher-cli.mjs");
    if (out.NODE_EXTRA_CA_CERTS === undefined && out.CURL_CA_BUNDLE) out.NODE_EXTRA_CA_CERTS = out.CURL_CA_BUNDLE;
    return { command: nodeBin, args: [script, "run", "--team", team, ...extraArgs], env: out };
  }

  function childEnv(team, engineId = null) {
    const out = {};
    for (const [key, value] of Object.entries(env)) if (!SECRET_ENV.test(key) && value !== undefined) out[key] = value;
    const ca = recordedCa(team);
    if (out.CURL_CA_BUNDLE === undefined && ca.curl) out.CURL_CA_BUNDLE = ca.curl;
    if (out.NODE_EXTRA_CA_CERTS === undefined && ca.node) out.NODE_EXTRA_CA_CERTS = ca.node;
    out.AGMSG_SYNC_SUPERVISED = "agmsgd";
    // Names this one engine process in the stamp it writes, so a round can be told from one written
    // by anything else that shares the stamp file (a direct once or fetch run, an earlier engine).
    delete out.AGMSG_SYNC_ENGINE_ID;
    if (engineId !== null) out.AGMSG_SYNC_ENGINE_ID = engineId;
    // An engine run only because a wait is open on an on-demand team keeps the read-state round to
    // once a minute while idle: the freshness of the fetch tick it replaces, without a driver
    // process every few seconds. An engine-mode team's engine is not asked to.
    if (syncsOnDemand(installRoot, team)) out.AGMSG_SYNC_READ_STATE_IDLE_MS = "1"; // a flag; the one-minute bound is the idle safety net
    // Named in the engine's lifetime lock, so a later agmsgd can tell its own previous child.
    out.AGMSG_SYNC_SUPERVISED_BY = `${process.pid}:${startedAtMs}`;
    return out;
  }

  function ownedPidfileHolder(team) {
    const pid = Number.parseInt(readFileOrEmpty(pidfileOf(team)).trim(), 10);
    return Number.isInteger(pid) && pid > 1 ? pid : null;
  }
  function readFileOrEmpty(path) { try { return readFileSync(path, "utf8"); } catch { return ""; } }

  // The engine a previous agmsgd started: its lifetime lock names a supervisor other than
  // this one that is no longer running, and the engine itself is alive and is this team's.
  function leftEngine(team) {
    const record = readEngineLock(runDir, team);
    const by = record?.supervisor;
    if (!record || !by || !Number.isInteger(by.pid) || by.pid === process.pid) return null;
    if (!Number.isInteger(record.pid) || record.pid <= 1 || record.pid === process.pid) return null;
    if (isAlive(by.pid)) return null;
    if (!isAlive(record.pid)) return null;
    return { pid: record.pid, record };
  }
  // Off Windows: only one whose command line is this team's engine counts; one that cannot be
  // read is not ended.
  function previousChild(team) {
    const left = leftEngine(team);
    return left !== null && besideIdentity(left.pid, team) === "ours" ? left.pid : null;
  }

  // Ends that engine: asked once, killed when the grace has passed, and the team is tried
  // again on the next poll either way.
  function reclaim(entry, pid) {
    const t = now();
    if (entry.reclaim?.pid !== pid) {
      entry.reclaim = { pid, killAt: t + L.KILL_GRACE_MS };
      try { signalProcess(pid, "SIGTERM"); } catch { /* gone */ }
    } else if (t >= entry.reclaim.killAt) {
      try { signalProcess(pid, "SIGKILL"); } catch { /* gone */ }
    }
    entry.nextRetryAt = t + 1_000;
    setState(entry, "starting", `ending the engine (pid ${pid}) that a previous agmsgd started`);
  }

  // On Windows the same, but each signal waits for proof (proveAndSignal below) and is sent when
  // the proof arrives. True when the start stops here for now; false when it goes on: the lock's
  // pid is gone or changed, or it is provably not an agmsg engine, and then its stale lock is
  // removed so it does not hold the team for ever.
  function reclaimOnWindows(entry, team) {
    const left = leftEngine(team);
    if (left === null) return false;
    const { pid, record } = left;
    const t = now();
    const ending = `ending the engine (pid ${pid}) that a previous agmsgd started`;
    const asked = entry.reclaim?.pid === pid ? entry.reclaim : null;
    if (asked && t < asked.killAt) { entry.nextRetryAt = t + 1_000; setState(entry, "starting", ending); return true; }
    const signal = asked ? "SIGKILL" : "SIGTERM";
    const outcome = proveAndSignal(pid, team, record, signal);
    if (outcome === "pending") {
      entry.nextRetryAt = t + 1_000;
      setState(entry, "starting", `checking whether pid ${pid}, which the team's lock names, is the engine a previous agmsgd started`);
      return true;
    }
    if (outcome === "proven") {
      entry.reclaim = { pid, killAt: t + L.KILL_GRACE_MS };
      entry.nextRetryAt = t + 1_000;
      setState(entry, "starting", ending);
      return true;
    }
    if (outcome === "unknown") {
      entry.nextRetryAt = t + L.FACTS_RETRY_MS;
      setState(entry, "starting", `the team's lock names pid ${pid}, which a previous agmsgd started, and it could not be checked; it is not ended and no second engine is started; checked again in ${Math.round(L.FACTS_RETRY_MS / 1000)}s. If it is an agmsg engine, end it with: taskkill /PID ${pid} /F`);
      return true;
    }
    if (outcome === "other") {
      releaseEngineLock({ runDir, team, token: record.token });
      log(`sync ${team}: the lifetime lock named pid ${pid}, which is no longer an agmsg engine; the stale lock was removed and nothing was signalled`);
    }
    return false;
  }

  // An engine that holds the team's lifetime lock without naming a supervisor (a user's unit,
  // which writes no pidfile): alive and this team's engine. One file read and, only when a record
  // names a live pid, one command-line read.
  function unitEngine(team) {
    const record = readEngineLock(runDir, team);
    if (!record || record.supervisor || !Number.isInteger(record.pid) || record.pid <= 1 || record.pid === process.pid) return null;
    if (!isAlive(record.pid)) return null;
    // This install's engine for this team, not a reused pid or another install's engine.
    const command = cmdlineOf(record.pid);
    return command !== "" && commandRunsEngineOf(command, installRoots(installRoot), team) ? record.pid : null;
  }

  // A live engine for this team that is not ours.
  function heldElsewhere(team, entry) {
    const pid = ownedPidfileHolder(team);
    if (pid === null || pid === entry.pid || !isAlive(pid)) return null;
    const command = cmdlineOf(pid);
    return command !== "" && isEngineCommand(command, team) ? pid : null;
  }

  // The same lock `remote.sh sync start` takes (teams/<team>/.config.lock, its
  // .owner marker and holder record), so that checking for a running engine,
  // starting one and publishing the pidfile cannot interleave with a command
  // starting an engine at the same moment.
  async function withTeamLock(team, fn) {
    const lockDir = join(root, "teams", team, ".config.lock");
    const holderPath = `${lockDir}.holder`;
    // One try, never a wait: teams are polled one after another, so a team whose lock
    // another command holds must not delay the others. It is asked again on the next poll.
    try {
      mkdirSync(lockDir);
      try { closeSync(openSync(join(lockDir, ".owner"), "wx", 0o600)); }
      catch (error) { try { rmdirSync(lockDir); } catch { /* ignore */ } throw error; }
    } catch (error) {
      if (error?.code !== "EEXIST") return { locked: false, why: error.code ?? error.message };
      return { locked: false, busy: true, why: "held by another command" };
    }
    const token = randomBytes(16).toString("hex");
    try { writeFileSync(holderPath, `token ${token}\npid ${process.pid}\ncommand agmsgd\nhost ${hostname()}\n`); } catch { /* the lock is held by the mkdir regardless */ }
    try {
      return { locked: true, value: await fn() };
    } finally {
      let seen;
      try { seen = /^token (.+)$/mu.exec(readFileSync(holderPath, "utf8"))?.[1]; } catch { seen = undefined; }
      if (seen === token) {
        try { unlinkSync(holderPath); } catch { /* gone */ }
        try { unlinkSync(join(lockDir, ".owner")); } catch { /* gone */ }
        try { rmdirSync(lockDir); } catch { /* gone */ }
      }
    }
  }

  function failStart(entry, reason) {
    entry.failures += 1;
    entry.nextRetryAt = now() + backoff(entry.failures);
    setState(entry, "backoff", reason);
  }

  // Everything from "is an engine already running" to "its pidfile is published"
  // happens under the team lock, in this one function.
  function startLocked(entry) {
    const { team } = entry;
    // The wait for the lock can be long: whatever was true when this start began
    // (running, agmsgd mode, the team connected) is asked again now, and once the
    // daemon is stopping nothing is ever started.
    if (stopping || readMode() !== "agmsgd" || !engineWanted(team)) return;
    // An engine the previous agmsgd started and left behind (it was killed, or crashed, with
    // its child running) is that agmsgd's to end, so it is ended here: only when the lifetime
    // lock names a supervisor that is gone, and never an engine that does not name one.
    if (platform === "win32") {
      if (reclaimOnWindows(entry, team)) return;
    } else {
      const previous = previousChild(team);
      if (previous !== null) {
        reclaim(entry, previous);
        return;
      }
    }
    const holder = heldElsewhere(team, entry) ?? unitEngine(team);
    if (holder !== null) {
      entry.nextRetryAt = now() + L.HELD_RETRY_MS;
      setState(entry, "held_elsewhere", `an engine for this team (pid ${holder}) was started outside agmsgd`);
      return;
    }
    // The user's own enabled unit runs this team: right after agmsgd starts (at login both start
    // at once) the unit is given time to bring its engine up, and agmsgd takes the team only if
    // it has not. Taking it is said, so sync is never left down without a word.
    const unit = enabledUserUnitOf(installRoot, team, env);
    if (unit !== null) {
      if (now() - startedAtMs < L.UNIT_WAIT_MS) {
        entry.nextRetryAt = now() + L.UNIT_POLL_MS;
        setState(entry, "waiting_for_unit", `your systemd unit ${unit} is enabled; agmsgd leaves the team to it and takes it only if its engine is not up within ${Math.round(L.UNIT_WAIT_MS / 1000)} s`);
        return;
      }
      if (entry.state === "waiting_for_unit") log(`sync: ${team}: your systemd unit ${unit} did not bring up its engine within ${Math.round(L.UNIT_WAIT_MS / 1000)} s; agmsgd runs the team so messages keep moving (see: systemctl --user status ${unit})`);
    }
    let fd;
    try {
      mkdirSync(runDir, { recursive: true, mode: 0o700 });
      fd = openSync(logfileOf(team), "a", 0o600);
      writeFileSync(logfileOf(team), `${JSON.stringify({ at: iso(now()), event: "engine.start", startup_nonce: "", supervisor: "agmsgd" })}\n`, { flag: "a" });
    } catch (error) {
      if (fd !== undefined) { try { closeSync(fd); } catch { /* ignore */ } }
      failStart(entry, `could not prepare its log (${error.code ?? error.message})`);
      return;
    }
    let child;
    try {
      // An engine run only for a wait on an on-demand team cycles every WAIT_ENGINE_INTERVAL_S: the
      // wait itself looks every 15 s, and a faster idle cycle costs a driver process each time.
      const engineId = randomBytes(8).toString("hex");
      entry.engineId = engineId;
      const extraArgs = syncsOnDemand(installRoot, team) ? ["--interval", String(WAIT_ENGINE_INTERVAL_S)] : [];
      const start = engineCommand(team, childEnv(team, engineId), extraArgs);
      child = spawnProcess(start.command, start.args, { env: start.env, stdio: ["ignore", fd, fd], windowsHide: true });
    } catch (error) {
      try { closeSync(fd); } catch { /* ignore */ }
      failStart(entry, `could not start (${error.code ?? error.message})`);
      return;
    }
    try { closeSync(fd); } catch { /* the child holds its own copy */ }
    // Handlers first, before anything else can fail: spawn reports a program it
    // cannot run as an `error` event on the next tick, not as an exception, and an
    // `error` event nobody listens to ends the whole daemon.
    entry.child = child; entry.pid = Number.isInteger(child.pid) ? child.pid : null; entry.startedAt = now(); entry.killAt = null;
    entry.restarts += 1; entry.stopRequested = false; entry.restartServed = entry.restartSeen ?? null;
    child.on?.("exit", (code, signal) => onExit(entry, child, code, signal));
    child.on?.("error", error => onExit(entry, child, null, `error:${error.code ?? "spawn"}`));
    // The pidfile is what makes this engine this team's one engine. If it cannot be
    // published the child is ended at once: an engine nothing can find is the
    // second writer this exists to prevent.
    try {
      if (entry.pid === null) throw new Error("no pid");
      writeFileSync(pidfileOf(team), `${entry.pid}\n`);
    } catch (error) {
      // Released first: this start is over, so the exit or error that follows is
      // not a second failure to report.
      entry.child = null; entry.pid = null;
      try { child.kill("SIGKILL"); } catch { /* gone */ }
      failStart(entry, `could not record its pidfile (${error.code ?? error.message}); the engine was ended`);
      return;
    }
    setState(entry, "running", "");
  }

  async function start(entry) {
    const result = await withTeamLock(entry.team, () => startLocked(entry));
    if (result.locked) return;
    if (result.busy) { entry.nextRetryAt = now() + L.LOCK_RETRY_MS; return; }
    failStart(entry, `could not take the team lock (${result.why})`);
  }

  function backoff(failures) {
    return Math.min(L.BACKOFF_CAP_MS, L.BACKOFF_BASE_MS * 2 ** Math.max(0, failures - 1));
  }

  function onExit(entry, child, code, signal) {
    if (entry.child !== child) return;
    // A wrapper that ended on its own (not asked to) may leave its engine running too: it is found
    // the same way and ended before the team is restarted or reported.
    if (!entry.childGone) trackBeside(entry, now() + L.KILL_GRACE_MS);
    if (!entry.childGone && besideRunning(entry)) {
      entry.childGone = { child, code, signal };
      // At agmsgd's own stop the reason already says the engine is left and how to end it.
      if (!stopping) setState(entry, "stopping", `waiting for the engine (pid ${entry.beside.pid}) this agmsgd started to end`);
      return;
    }
    entry.childGone = null; entry.beside = null;
    entry.child = null;
    const pid = entry.pid; entry.pid = null;
    if (pid !== null && ownedPidfileHolder(entry.team) === pid) { try { unlinkSync(pidfileOf(entry.team)); } catch { /* gone */ } }
    if (entry.removed) { persist(entry, true); return; }
    if (entry.restartAfterExit && !stopping) { entry.restartAfterExit = false; entry.stopRequested = false; entry.failures = 0; entry.nextRetryAt = 0; setState(entry, "starting", "restart requested"); return; }
    if (entry.stopRequested || stopping) { setState(entry, "stopped", "stopped by agmsgd"); return; }
    const ranMs = now() - (entry.startedAt ?? now());
    const facts = engineFacts(runDir, entry.team);
    if (ranMs >= L.HEALTHY_RESET_MS && facts.lastSuccess !== null && Date.parse(facts.lastSuccess) >= (entry.startedAt ?? 0)) entry.failures = 0;
    if (code === EXIT_SYNC_HELD) {
      entry.nextRetryAt = now() + L.HELD_RETRY_MS;
      setState(entry, "held_elsewhere", "another engine for this team holds its lifetime lock; this one ended instead of writing alongside it");
      return;
    }
    if (code === EXIT_SYNC_CONFIG_MISSING) {
      entry.configMtime = mtimeOf(join(root, "teams", entry.team, "config.json"));
      entry.nextRetryAt = now() + L.UNLOCK_RETRY_MS;
      setState(entry, "awaiting_unlock", "the team has no sync configuration yet; run remote.sh unlock for it");
      return;
    }
    entry.failures += 1;
    const delay = backoff(entry.failures);
    entry.nextRetryAt = now() + delay;
    const said = lastEngineSaying(logfileOf(entry.team));
    setState(entry, "backoff", `the engine ended (${signal ? `signal ${signal}` : `exit ${code}`})${said ? `: ${said}` : ""}; again in ${Math.round(delay / 1000)}s`);
  }

  // The engine this agmsgd started for the team when it is not the child itself: on Windows the
  // child is the bash wrapper and its exec starts node as a separate process, so ending the child
  // alone would leave the engine running. It is tracked when the team's lifetime lock names this
  // agmsgd (its pid and start time) and that pid is alive: one file read and one liveness check.
  function ownedBeside(entry) {
    const record = readEngineLock(runDir, entry.team);
    const by = record?.supervisor;
    if (!by || by.pid !== process.pid || by.started_at !== new Date(startedAtMs).toISOString()) return null;
    const pid = record.pid;
    if (!Number.isInteger(pid) || pid <= 1 || pid === process.pid || pid === entry.pid) return null;
    return isAlive(pid) ? pid : null;
  }

  // On Windows a process agmsgd does not hold as its child is signalled only once it is proven to be
  // the engine the team's lock records: this install's engine command line for this team, and a
  // creation time no later than the record's started_at (a pid reused after that engine ended was
  // created after it). The query is made for each signal, SIGKILL included, and the signal is sent
  // as soon as its answer arrives, after checking again that the pid is alive and the lock still
  // holds the same record; no answer is reused for another signal. Not proven = not signalled.
  // Outcomes: "pending" (query under way), "proven" (signal sent), "other" (no engine of this team: a
  // reused pid), "gone" (the pid ended or the lock changed), "unknown" (it could not be read, its
  // launcher or path does not match this install, or its creation time does not fit). The proof is
  // what the query saw: an engine that ends by itself and whose pid goes to another process within
  // the seconds the query takes is not seen; the recheck before the signal covers the rest. One query at a time for all of agmsgd; one that could not answer is
  // not repeated for that pid for FACTS_RETRY_MS. Callers check liveness first, so a pid that is gone
  // costs no process.
  let factsBusy = false;
  const proofs = new Map();
  function proveAndSignal(pid, team, record, signal) {
    const known = proofs.get(pid);
    if (known?.pending) return "pending";
    if (known && known.token === record?.token) {
      if (known.outcome === "unknown" && now() - known.at < L.FACTS_RETRY_MS) return "unknown";
      if (known.outcome !== "unknown" && (known.outcome !== "proven" || known.signal === signal)) { proofs.delete(pid); return known.outcome; }
    }
    if (factsBusy) return "pending";
    factsBusy = true;
    proofs.set(pid, { pending: true });
    const settle = (outcome) => { factsBusy = false; proofs.set(pid, { outcome, at: now(), token: record?.token, signal }); };
    Promise.resolve().then(() => processFactsOf(pid)).then((facts) => {
      const startedAt = Date.parse(record?.started_at ?? "");
      if (!facts || !Number.isFinite(startedAt)) { settle("unknown"); return; }
      // Only a command line that is no engine of this team at all makes the lock stale. One shaped
      // like it whose launcher or install path does not match (a node binary under another name, a
      // path the install roots do not cover) may still be that engine: unknown, never stale.
      if (!isEngineCommand(facts.command, team)) { settle("other"); return; }
      if (!windowsRunsEngineOf(facts.command, installRoots(installRoot), team) || facts.startMs > startedAt) { settle("unknown"); return; }
      if (!isAlive(pid) || readEngineLock(runDir, team)?.token !== record.token) { settle("gone"); return; }
      try { signalProcess(pid, signal); } catch { /* gone */ }
      settle("proven");
    }, () => settle("unknown"));
    return "pending";
  }

  // Off Windows, whether the pid the lock names is that engine: "ours", "other" or "unknown", from
  // its command line.
  function besideIdentity(pid, team) {
    const command = cmdlineOf(pid);
    if (command === "") return "unknown";
    return isEngineCommand(command, team) ? "ours" : "other";
  }

  // Signalled only after a fresh check that the pid still is that engine (same lock, alive, and the
  // identity above, or on Windows the proof): a reused pid is never signalled. One that cannot be
  // checked stays unconfirmed: not signalled, and the team not reported stopped. One that is
  // provably not the engine is dropped: the engine is gone and its pid was reused.
  function signalBeside(entry, signal) {
    const pid = entry.beside.pid;
    if (!besideRunning(entry)) return;
    if (platform === "win32") {
      const outcome = proveAndSignal(pid, entry.team, readEngineLock(runDir, entry.team), signal);
      if (outcome === "proven") entry.beside.unconfirmed = false;
      else if (outcome === "other") entry.beside = null;
      else if (outcome !== "gone") entry.beside.unconfirmed = true;
      return;
    }
    const identity = besideIdentity(pid, entry.team);
    if (identity === "ours") {
      entry.beside.unconfirmed = false;
      try { signalProcess(pid, signal); } catch { /* gone */ }
    } else if (identity === "unknown") {
      entry.beside.unconfirmed = true;
    } else {
      entry.beside = null;
    }
  }

  // Starts tracking (and asks to end) the engine beside the child, once per child.
  function trackBeside(entry, killAt) {
    if (entry.beside) return;
    const pid = ownedBeside(entry);
    if (pid === null) return;
    entry.beside = { pid, killAt, killed: false, unconfirmed: false };
    signalBeside(entry, "SIGTERM");
  }

  // Asks the engine to end, once: the deadline for a kill is set by the first request
  // and never moved by a later one, so an engine that ignores SIGTERM is killed.
  function terminate(entry) {
    if (!entry.child) return;
    if (entry.stopRequested) return;
    entry.stopRequested = true;
    try { entry.child.kill("SIGTERM"); } catch { /* already gone */ }
    entry.killAt = now() + L.KILL_GRACE_MS;
    trackBeside(entry, entry.killAt);
  }

  // Whether the engine beside the child may still be running: its lock still names it and the
  // pid is alive. Cautious on purpose: while this is true the team is not reported stopped.
  function besideRunning(entry) {
    const pid = entry.beside?.pid;
    if (pid === undefined) return false;
    return readEngineLock(runDir, entry.team)?.pid === pid && isAlive(pid);
  }

  // The child ended while the engine beside it may still run: its exit is taken in only once that
  // engine is gone, so the pidfile, the state and a restart all wait for it.
  function settleBeside(entry) {
    if (!entry.childGone) return;
    if (besideRunning(entry)) {
      if (entry.beside.unconfirmed) setState(entry, "stopping", `the engine (pid ${entry.beside.pid}) this agmsgd started may still run and could not be checked (its command line cannot be read); not signalled and not reported stopped. If that process is not an agmsg engine or should end, end it (on Windows: taskkill /PID ${entry.beside.pid} /F); agmsgd continues by itself once it is gone`);
      return;
    }
    const { child, code, signal } = entry.childGone;
    entry.childGone = null; entry.beside = null;
    onExit(entry, child, code, signal);
  }

  // Runs whatever mode or team list says: an engine that was asked to end and has
  // not is killed when its deadline passes.
  function escalate() {
    const t = now();
    for (const entry of teams.values()) {
      if (entry.child && entry.killAt !== null && t >= entry.killAt) {
        try { entry.child.kill("SIGKILL"); } catch { /* gone */ }
        entry.killAt = null;
      }
      if (entry.beside && !entry.beside.killed && t >= entry.beside.killAt) { entry.beside.killed = true; signalBeside(entry, "SIGKILL"); }
      // One that could not be checked is checked again on each poll, so a stop never waits for ever
      // on a read that failed once.
      else if (entry.beside?.killed && entry.beside.unconfirmed) signalBeside(entry, "SIGKILL");
      settleBeside(entry);
    }
  }

  // ---- a wait on a server-bound fetch-mode team: the engine runs for as long as a wait is open ----
  // While a wait is open for such a team the team's resident engine runs INSTEAD of the per-tick
  // fetch child (never both: the engine starts only after a running fetch child has ended, and a
  // fetch child starts only after the engine child has ended). When the last wait ends the engine
  // keeps running for DEMAND_GRACE_MS, then it is stopped and the plain fetch ticks resume.
  const demand = new Map(); // team -> { count, graceUntil }

  function holdEngine(team) {
    let d = demand.get(team);
    if (!d) { d = { count: 0, graceUntil: null }; demand.set(team, d); }
    d.count += 1; d.graceUntil = null;
    let released = false;
    return function release() {
      if (released) return;
      released = true;
      d.count -= 1;
      if (d.count <= 0) { d.count = 0; d.graceUntil = now() + L.DEMAND_GRACE_MS; }
    };
  }

  function demanded() {
    const out = new Set();
    for (const [team, d] of demand) {
      if (d.count > 0 || (d.graceUntil !== null && now() < d.graceUntil)) out.add(team);
      else demand.delete(team);
    }
    return out;
  }

  // Engine teams to tick: the ones whose mode is engine, plus fetch-mode teams a wait is holding.
  function engineWanted(team) {
    return listTeams().includes(team) || (demanded().has(team) && listFetchTeams().includes(team));
  }

  // Did a pull round that BEGAN at or after sinceMs complete successfully on THIS engine process?
  // The evidence is the stamp the engine already writes after each completed cycle (last_success_at,
  // and last_duration_ms, so the cycle's start is the difference). A running engine, a heartbeat, an
  // empty store, a stamp from an earlier engine process or a round that began before the question do
  // not count. Nothing is started to answer this: one small file read.
  function roundSince(team, sinceMs) {
    const entry = teams.get(team);
    if (!entry || !entry.child || entry.state !== "running") return { ok: false, reason: "the sync engine is not running" };
    const stamp = readJson(join(runDir, `remote-sync.${team}.cycles.json`));
    const completed = Date.parse(stamp?.last_success_at ?? "");
    const duration = stamp?.last_duration_ms;
    if (!Number.isFinite(completed) || !Number.isFinite(duration)) return { ok: false, reason: "no completed sync round on record yet" };
    // The stamp file is shared with every other writer (a direct once or fetch run, an earlier
    // engine): only a round this engine process wrote itself counts.
    if (!entry.engineId || stamp?.engine_id !== entry.engineId) return { ok: false, reason: "the last completed round was not written by this engine process" };
    if (completed < (entry.startedAt ?? 0)) return { ok: false, reason: "the last completed round is from an earlier engine process" };
    // When this engine's last round began: what a cached answer can honestly say it was checked as of.
    const began = iso(completed - duration);
    if (completed - duration < sinceMs) return { ok: false, reason: "the last completed round began before the question", last_began_at: began };
    return { ok: true, completed_at: iso(completed), began_at: began };
  }

  async function tick(team) {
    const entry = record(team);
    const t = now();
    if (existsSync(supervisorHoldPath(installRoot, team))) {
      if (entry.child) { terminate(entry); return; }
      // An engine started outside agmsgd is not ours to end here (handing those over is a
      // separate step): the stop request is answered with that fact, never with "stopped".
      const foreign = heldElsewhere(team, entry);
      if (foreign !== null) {
        entry.foreignPid = foreign;
        setState(entry, "held_elsewhere", `stop requested, but an engine for this team (pid ${foreign}) was started outside agmsgd and is still running; agmsgd does not stop it`);
        return;
      }
      entry.foreignPid = null;
      if (entry.state !== "held") setState(entry, "held", "stopped on request; run remote.sh sync start to run it again");
      else persist(entry);
      return;
    }
    if (entry.state === "held" && !entry.child) { entry.state = "starting"; entry.nextRetryAt = 0; }
    const restartMtime = mtimeOf(supervisorRestartPath(installRoot, team));
    if (restartMtime !== null && entry.restartSeen !== restartMtime) {
      entry.restartSeen = restartMtime;
      if (entry.child) { entry.restartAfterExit = true; terminate(entry); return; }
      entry.nextRetryAt = 0; entry.failures = 0;
    }
    const facts = engineFacts(runDir, team);
    if (facts.lastSuccess !== null) entry.lastProgressAt = facts.lastSuccess;
    if (entry.child) {
      if (entry.stopRequested) return;
      // Only an answer given to THIS engine counts: a record left by an earlier run
      // (a 401 from before a reconnect) is not about this connection.
      const mine = facts.refusal && Date.parse(facts.refusal.at) >= (entry.startedAt ?? 0) ? facts.refusal : null;
      const named = mine ? classifyRefusal(mine, { cloud: cloudTeam(team) }) : null;
      if (named?.state === "removed") {
        // Decision (2026-11-30): a device the server removed stops for good. The
        // engine is ended and no timer starts it again; reconnecting clears this.
        entry.removed = { marks: rejoinMarks(root, team) };
        setState(entry, "removed", `removed by the server: ${named.reason}. ${(named.recovery ?? `Run remote.sh connect or pull to connect this machine again`).replace("<team>", team)}`);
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
      // A reconnect (it rewrites the team config) or a new approval of this
      // device (reapprove rewrites run/device/device.json) puts this team back.
      if (rejoinMarks(root, team) === entry.removed.marks) { persist(entry); return; }
      entry.removed = null; entry.failures = 0;
    }
    if (entry.state === "stopped" && entry.stopRequested) entry.stopRequested = false;
    if (t < entry.nextRetryAt) {
      if (entry.state === "awaiting_unlock") {
        const m = mtimeOf(join(root, "teams", team, "config.json"));
        if (m === entry.configMtime) { persist(entry); return; }
      } else { persist(entry); return; }
    }
    await start(entry);
  }

  async function pollOnce() {
    if (stopping) return;
    escalate();
    serviceFetchKills();
    const mode = readMode();
    if (mode !== "agmsgd") {
      for (const entry of teams.values()) {
        if (entry.child) terminate(entry);
        else if (entry.state !== "standalone") { entry.state = "standalone"; persist(entry, true); }
      }
      for (const entry of fetches.values()) {
        if (entry.child) terminateFetch(entry);
        else if (entry.state !== "standalone") { entry.state = "standalone"; persist(entry, true); }
      }
      return;
    }
    const held = demanded();
    const fetchTeams = listFetchTeams();
    const wanted = new Set([...listTeams(), ...fetchTeams.filter(team => held.has(team))]);
    for (const [team, entry] of teams) {
      if (!wanted.has(team) && entry.child) terminate(entry);
    }
    for (const team of wanted) {
      // A fetch round trip that is still running ends first: never the engine and a fetch child at once.
      if (held.has(team) && fetches.get(team)?.child) { terminateFetch(fetches.get(team)); continue; }
      try { await tick(team); }
      catch (error) { log(`sync: ${team}: supervisor error: ${error.message}`); }
    }
    const fetchWanted = new Set(fetchTeams.filter(team => !wanted.has(team)));
    for (const [team, entry] of fetches) {
      if (!fetchWanted.has(team) && entry.child) terminateFetch(entry);
    }
    for (const team of fetchWanted) {
      // The engine child of a team that just left demand ends first, then the fetch ticks resume.
      if (teams.get(team)?.child) continue;
      try { await fetchTick(team); }
      catch (error) { log(`sync: ${team}: supervisor error: ${error.message}`); }
    }
  }

  // ---- teams that sync on demand: one `remote.sh fetch` child per tick --------
  const fetches = new Map();

  function fetchRecord(team) {
    let entry = fetches.get(team);
    if (!entry) {
      entry = { team, state: "waiting", reason: "", child: null, pid: null, startedAt: null, restarts: 0, failures: 0,
        nextRetryAt: 0, lastProgressAt: null, lastWritten: 0, lastSaid: 0, lastSaidState: "", lastStartAt: null,
        killAt: null, configMtime: null, removed: null };
      fetches.set(team, entry);
    }
    return entry;
  }

  function onFetchExit(entry, child, code, signal) {
    if (entry.child !== child) return;
    entry.child = null; entry.pid = null; entry.killAt = null; entry.killed = false;
    if (entry.terminating || stopping) {
      entry.terminating = false;
      if (!stopping) setState(entry, "stopped", "stopped by agmsgd");
      return;
    }
    // 0: done. 3: done, something is still queued for the next round trip. 13:
    // done, but a roster/read-position gap owed since unlock on an own-key team
    // is still not confirmed closed (scripts/remote.sh cmd_fetch) -- the round
    // trip itself delivered whatever is new, so this advances progress exactly
    // like 0/3, not a failure; only the "nothing queued" claim it would make at
    // 0 is replaced by naming what is still owed. 75: a send or inbox is
    // fetching right now. None of these is a failure.
    if (code === 0 || code === 3 || code === 4 || code === 13 || code === 75) {
      entry.failures = 0;
      if (code !== 75) entry.lastProgressAt = iso(now());
      entry.state = "waiting";
      entry.reason = code === 3 ? "something is still queued for the next round trip"
        : code === 4 ? "still reading older messages of the team (a long backlog, read a page at a time)"
        : code === 13 ? "the roster and read position from before unlock are still owed"
        : "";
      persist(entry, true);
      return;
    }
    if (code === EXIT_SYNC_CONFIG_MISSING) {
      entry.configMtime = mtimeOf(join(root, "teams", entry.team, "config.json"));
      setState(entry, "awaiting_unlock", "the team has no sync configuration yet; run remote.sh unlock for it");
      return;
    }
    const facts = engineFacts(runDir, entry.team);
    const named = facts.refusal ? classifyRefusal(facts.refusal, { cloud: cloudTeam(entry.team) }) : null;
    if (named?.state === "removed") {
      entry.removed = { marks: rejoinMarks(root, entry.team) };
      setState(entry, "removed", `removed by the server: ${named.reason}. ${(named.recovery ?? `Run remote.sh connect or pull to connect this machine again`).replace("<team>", entry.team)}`);
      return;
    }
    if (named) { entry.failures += 1; setState(entry, named.state, `${named.reason}; tried again at the next tick`); return; }
    // Class A: the next tick tries again, and the failure is in the state meanwhile.
    entry.failures += 1;
    setState(entry, "backoff", `the round trip failed (${signal ? `signal ${signal}` : `exit ${code}`}); tried again at the next tick`);
  }

  // The signal goes to the child's process group (the child is started as a group
  // leader), so `once` and the drivers it runs hear it too; a child that cannot be
  // signalled as a group is signalled alone.
  function signalFetch(entry, signal) {
    const child = entry.child;
    if (!child) return;
    try {
      if (Number.isInteger(child.pid) && child.pid > 1) signalGroup(child.pid, signal);
      else child.kill(signal);
    } catch {
      try { child.kill(signal); } catch { /* gone */ }
    }
  }

  // Asks the round trip to end, once; the kill deadline is set by the first request.
  function terminateFetch(entry) {
    if (!entry.child) return;
    entry.terminating = true;
    if (entry.killAt === null) { signalFetch(entry, "SIGTERM"); entry.killAt = now() + L.KILL_GRACE_MS; }
  }

  // Ends, with SIGKILL, every fetch child that was asked to stop and did not. Run on
  // every poll in every mode, so a stop is never answered with TERM alone.
  function serviceFetchKills() {
    const t = now();
    for (const entry of fetches.values()) {
      if (entry.child && entry.killAt !== null && t >= entry.killAt && !entry.killed) {
        entry.killed = true;
        signalFetch(entry, "SIGKILL");
      }
    }
  }

  async function fetchTick(team) {
    const entry = fetchRecord(team);
    const t = now();
    if (entry.child) {
      // Never a second round trip for a team while one runs. One that outlives its
      // own bound is ended.
      if (entry.killAt === null && entry.startedAt !== null && t - entry.startedAt >= L.FETCH_KILL_MS) terminateFetch(entry);
      return;
    }
    if (entry.removed) {
      if (rejoinMarks(root, team) === entry.removed.marks) { persist(entry); return; }
      entry.removed = null; entry.failures = 0;
    }
    let pendingSeen = null;
    if (entry.state === "awaiting_unlock") {
      // A key install records a restart request (as it does for an engine team); a newer one than
      // the last seen ends the wait now instead of at the next timer.
      const requestedAt = mtimeOf(supervisorRestartPath(installRoot, team));
      // Taken as seen only once the retry can run (after the tick throttle below), so a request that
      // arrives inside the throttle is kept for the next poll.
      const requested = requestedAt !== null && entry.restartSeen !== requestedAt;
      if (requested) pendingSeen = requestedAt;
      if (!requested && mtimeOf(join(root, "teams", team, "config.json")) === entry.configMtime && t - (entry.lastStartAt ?? 0) < L.UNLOCK_RETRY_MS) { persist(entry); return; }
    }
    if (entry.lastStartAt !== null && t - entry.lastStartAt < (limits.FETCH_TICK_MS ?? fetchIntervalMs(installRoot))) { persist(entry); return; }
    if (pendingSeen !== null) entry.restartSeen = pendingSeen;
    let fd;
    try {
      mkdirSync(runDir, { recursive: true, mode: 0o700 });
      fd = openSync(logfileOf(team), "a", 0o600);
    } catch (error) {
      entry.lastStartAt = t; entry.failures += 1;
      setState(entry, "backoff", `could not prepare its log (${error.code ?? error.message}); tried again at the next tick`);
      return;
    }
    let child;
    try {
      child = spawnProcess("bash", [join(scriptsDir, "remote.sh"), "fetch", team, "--bound", String(FETCH_BOUND_S)], {
        env: childEnv(team), stdio: ["ignore", fd, fd], windowsHide: true, detached: true,
      });
    } catch (error) {
      try { closeSync(fd); } catch { /* ignore */ }
      entry.lastStartAt = t; entry.failures += 1;
      setState(entry, "backoff", `could not start a round trip (${error.code ?? error.message}); tried again at the next tick`);
      return;
    }
    try { closeSync(fd); } catch { /* the child holds its own copy */ }
    entry.lastStartAt = t; entry.child = child; entry.pid = Number.isInteger(child.pid) ? child.pid : null;
    entry.startedAt = t; entry.killAt = null; entry.killed = false; entry.terminating = false; entry.restarts += 1;
    child.on?.("exit", (code, signal) => onFetchExit(entry, child, code, signal));
    child.on?.("error", error => onFetchExit(entry, child, null, `error:${error.code ?? "spawn"}`));
    entry.state = "fetching"; entry.reason = "";
    persist(entry, true);
  }

  async function stop() {
    for (const entry of fetches.values()) terminateFetch(entry);
    stopping = true;
    for (const entry of teams.values()) terminate(entry);
    const deadline = now() + L.KILL_GRACE_MS;
    while ([...teams.values(), ...fetches.values()].some(entry => { settleBeside(entry); return entry.child; }) && now() < deadline) await new Promise(resolve => setTimeout(resolve, 50));
    for (const entry of teams.values()) {
      if (entry.child) { try { entry.child.kill("SIGKILL"); } catch { /* gone */ } }
      if (entry.beside) signalBeside(entry, "SIGKILL");
      if (entry.childGone) settleBeside(entry);
      if (entry.beside && besideRunning(entry)) {
        // agmsgd ends here and nothing manages that engine until agmsgd starts again: said, never
        // reported stopped. daemon stop and disable print this reason.
        const pid = entry.beside.pid;
        setState(entry, "stopping", `agmsgd stopped, but the engine (pid ${pid}) it started may still run and could not be ended; nothing manages it until agmsgd starts again, which ends it. To end it now: ${platform === "win32" ? `taskkill /PID ${pid} /F` : `kill ${pid}`}`);
      } else if (entry.state !== "stopped") setState(entry, "stopped", "agmsgd stopped");
    }
    for (const entry of fetches.values()) {
      if (entry.child) signalFetch(entry, "SIGKILL");
      if (entry.state !== "stopped") setState(entry, "stopped", "agmsgd stopped");
    }
  }

  return {
    name: "sync",
    pollOnce,
    stop,
    reportTimeout: () => false,
    // For the agent wait (agmsgd main): hold the engine for a server-bound team while a wait is open,
    // and ask whether a round that began after the question has completed.
    holdEngine,
    roundSince,
    // For tests and status: what is known per team right now.
    states: () => [...teams.values(), ...fetches.values()].map(entry => ({ team: entry.team, state: entry.state, reason: entry.reason, pid: entry.pid,
      restarts: entry.restarts, failures: entry.failures, nextRetryAt: entry.nextRetryAt })),
  };
}
