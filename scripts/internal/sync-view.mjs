#!/usr/bin/env node
// The `remote.sh sync` commands under agmsgd mode. agmsgd runs the engine; these only
// read its state files and leave it a request file, and say plainly when agmsgd is
// not running. No new channel: lifecycle and the files agmsgd already writes.
//
//   sync-view.mjs status|json|start|stop|restart|request-restart <team> [--after-daemon-start]
//   sync-view.mjs all
//   sync-view.mjs is-running <team> [pid]  (internal, verified process only)
//
// Exit 0 when the asked state is reached or shown, 1 when it is not, 2 for a bad call, 3 for a
// stop whose hold is recorded while an engine agmsgd does not own may still run.

import { mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { fetchLines, fetchStatus } from "./fetch-status.mjs";
import { defaultCmdline, isEngineCommand, splitCommandLine } from "./engine-lock.mjs";
import { listConnectedTeams, supervisorHoldPath, supervisorRestartPath, supervisorStatePath } from "../daemon/sync-supervisor.mjs";

const installRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");
const FRESH_MS = 150_000;      // the supervisor rewrites a state file at least every 60 s
const WAIT_MS = 20_000;
const NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/u;

function readJson(path) { try { return JSON.parse(readFileSync(path, "utf8")); } catch { return null; } }
function alive(pid) { try { process.kill(pid, 0); return true; } catch (error) { return error?.code === "EPERM"; } }
const pause = ms => new Promise(done => setTimeout(done, ms));

function fresh(state) {
  if (!state || !Number.isInteger(state.supervisor_pid) || !alive(state.supervisor_pid)) return false;
  const at = Date.parse(state.updated_at);
  return Number.isFinite(at) && Date.now() - at <= FRESH_MS;
}

function liveTeamEngine(pid, team) {
  if (!Number.isInteger(pid) || pid <= 1 || !alive(pid)) return false;
  const command = defaultCmdline(pid);
  if (!isEngineCommand(command, team)) return false;
  let expected;
  try { expected = realpathSync(join(installRoot, "scripts/internal/remote-sync.mjs")); }
  catch { return false; }
  return splitCommandLine(command).some(word => {
    if (!/(^|[\\/])remote-sync\.mjs$/u.test(word)) return false;
    try { return realpathSync(word) === expected; } catch { return false; }
  });
}

function runningTeamEngine(state, team) {
  return state?.state === "running" && fresh(state) && liveTeamEngine(state.pid, team);
}

// agmsgd is running when any team's state file was written lately by a live supervisor.
function agmsgdRunning(team) {
  if (fresh(readJson(supervisorStatePath(installRoot, team)))) return true;
  const dir = dirname(supervisorStatePath(installRoot, team));
  let names = [];
  try { names = readdirSync(dir); } catch { return false; }
  return names.some(name => name.endsWith(".json") && fresh(readJson(join(dir, name))));
}

// The engine writes the time of each completed cycle itself; the supervisor copies it into
// its state file at most once a minute, and not at all while it does not run the engine.
// A status that must follow the engine reads the engine's own stamp and shows the later one.
function lastCycle(state) {
  const stamp = readJson(join(dirname(dirname(supervisorStatePath(installRoot, state.team))), `remote-sync.${state.team}.cycles.json`));
  const own = typeof stamp?.last_success_at === "string" ? stamp.last_success_at : null;
  const copied = state.last_progress_at || null;
  if (own && (!copied || Date.parse(own) > Date.parse(copied))) return own;
  return copied;
}

// A team the supervisor last reported as waiting for its key, whose key was installed since (an
// install records a restart request newer than that report): the report is stale, and the wait is
// over. Shown as "starting" so status never sends the person to a step that is already done.
function effective(state, team) {
  if (!state || state.state !== "awaiting_unlock") return state;
  let requested = null;
  try { requested = statSync(supervisorRestartPath(installRoot, team ?? state.team)).mtimeMs; } catch { return state; }
  const reported = Date.parse(state.updated_at);
  if (Number.isFinite(reported) && requested > reported) {
    return { ...state, state: "starting", reason: "the team key was installed; agmsgd is trying the sync again now" };
  }
  return state;
}

function say(state) {
  const parts = [`state ${state.state}`];
  if (state.pid) parts.push(`pid ${state.pid}`);
  if (state.reason) parts.push(state.reason);
  // A retry time is meaningful only while the supervisor waits to start the engine again. While
  // an engine runs it is a leftover of an earlier wait and would never change as cycles complete.
  if (state.next_retry_at && state.state !== "running") parts.push(`next try ${state.next_retry_at}`);
  const cycle = lastCycle(state);
  if (cycle) parts.push(`last completed cycle ${cycle}`);
  return parts.join("; ");
}

const NOT_RUNNING = team => [
  `agmsg: agmsgd is not running, so agmsgd is not syncing team '${team}'.`,
  "  An engine started another way may still be running: check remote.sh status.",
  "  Start it with: agmsg daemon start",
  "  or run the engine without it with: remote.sh sync mode standalone",
].join("\n");

async function waitFor(team, wanted) {
  const end = Date.now() + WAIT_MS;
  let state = null;
  while (Date.now() < end) {
    state = readJson(supervisorStatePath(installRoot, team));
    if (fresh(state) && wanted(state)) return { ok: true, state };
    if (state && ["removed", "refused", "over_limit", "awaiting_unlock", "fenced_awaiting_bundle", "held_elsewhere"].includes(state.state) && fresh(state)) return { ok: false, state };
    await pause(500);
  }
  return { ok: false, state, timedOut: true };
}

// One process for every team: remote.sh status asks once however many teams there are. Rows are
// `<team>\tjson\t<object>` and `<team>\ttext\t<one line of the status>`.
function allRows() {
  const out = [];
  for (const team of listConnectedTeams(installRoot)) {
    const state = effective(readJson(supervisorStatePath(installRoot, team)), team);
    const current = fresh(state);
    const safe = current && /^[a-z_]{1,32}$/u.test(String(state.state)) ? state.state : "unknown";
    out.push(`${team}\tjson\t${JSON.stringify({ engine_state: current ? safe : "unknown", engine_pid: current && Number.isInteger(state.pid) ? state.pid : null })}`);
    const text = !agmsgdRunning(team) ? NOT_RUNNING(team)
      : current ? `Sync for '${team}' is run by agmsgd: ${say(state)}` : `Sync for '${team}': agmsgd is running and has not reported this team yet.`;
    for (const line of text.split("\n")) out.push(`${team}\ttext\t${line}`);
  }
  return out;
}

async function main() {
  const [action, team, flag] = process.argv.slice(2);
  if (action === "all") { const rows = allRows(); if (rows.length) process.stdout.write(`${rows.join("\n")}\n`); return 0; }
  if (action === "is-running" && NAME.test(team ?? "")) {
    let pid = Number(flag);
    if (!flag) {
      try { pid = Number(readFileSync(join(dirname(dirname(supervisorStatePath(installRoot, team))), `remote-sync.${team}.pid`), "utf8").trim()); }
      catch { return 1; }
    }
    return liveTeamEngine(pid, team) ? 0 : 1;
  }
  if (!["status", "json", "start", "stop", "restart", "request-restart"].includes(action) || !NAME.test(team ?? "")) {
    process.stderr.write("usage: sync-view.mjs status|json|start|stop|restart|request-restart <team>\n");
    return 2;
  }
  const holdPath = supervisorHoldPath(installRoot, team);
  const restartPath = supervisorRestartPath(installRoot, team);
  let running = agmsgdRunning(team);
  // Right after `daemon.sh start` succeeded agmsgd has not published its first state yet: wait
  // for it, a bounded time, instead of reporting it down.
  if (!running && flag === "--after-daemon-start" && (action === "start" || action === "restart")) {
    const end = Date.now() + 15_000;
    while (!running && Date.now() < end) { await pause(500); running = agmsgdRunning(team); }
  }
  const state = effective(readJson(supervisorStatePath(installRoot, team)), team);
  if (action === "json") {
    // The engine fields of `remote.sh status --json` under agmsgd mode, from the same state
    // file `status` reads. A state that is not fresh (agmsgd down, or not reporting this
    // team) is "unknown", never a stale "running".
    const current = fresh(state);
    process.stdout.write(`${JSON.stringify({ engine_state: current ? state.state : "unknown", engine_pid: current && Number.isInteger(state.pid) ? state.pid : null })}\n`);
    return 0;
  }
  if (action === "status") {
    // A team that syncs on demand has no engine for agmsgd to run or for anyone to
    // start: say how it syncs, whether or not agmsgd is up.
    const onDemand = await fetchStatus(team, { installRoot });
    if (onDemand) {
      process.stdout.write(`Team '${team}' syncs on demand; nothing runs in the background.\n${fetchLines(onDemand).map(line => `  ${line}`).join("\n")}\n`);
      return 0;
    }
    const handover = readJson(join(installRoot, "run", "sync-handover", `${team}.json`));
    if (handover?.state === "pending") {
      process.stdout.write(`Hand-over for '${team}' is pending (${handover.reason || "not finished"}); the old engine keeps serving. Finish with: remote.sh sync mode agmsgd\n`);
    }
    if (!running) { process.stdout.write(`${NOT_RUNNING(team)}\n`); return 1; }
    process.stdout.write(state && fresh(state) ? `Sync for '${team}' is run by agmsgd: ${say(state)}\n` : `Sync for '${team}': agmsgd is running and has not reported this team yet.\n`);
    return 0;
  }
  mkdirSync(dirname(holdPath), { recursive: true, mode: 0o700 });
  if (action === "request-restart") {
    // An equal key import must not make the engine's own escrow confirmation
    // replace that engine forever. A stopped/waiting engine still needs a wake,
    // including recovery after an earlier import died before recording one.
    if (flag === "--if-not-running" && runningTeamEngine(state, team)) {
      return 0;
    }
    // Records the request and returns: nothing waits for agmsgd to act on it. For a
    // caller that must not tie its own outcome to the engine (a key install).
    try {
      rmSync(holdPath, { force: true });
      writeFileSync(restartPath, `${new Date().toISOString()}\n`, { mode: 0o600 });
    } catch (error) {
      process.stderr.write(`agmsg: could not record the restart request for '${team}': ${error.message}\n`);
      return 1;
    }
    process.stdout.write(running
      ? `Asked agmsgd to restart the sync engine for '${team}'.\n`
      : `Recorded a restart request for '${team}'; agmsgd is not running, so it acts on it when it next runs.\n`);
    return 0;
  }
  if (action === "stop") {
    writeFileSync(holdPath, `${new Date().toISOString()}\n`, { mode: 0o600 });
    // Exit 3 = "the hold is recorded, and an engine agmsgd does not own may still be running": the
    // caller (remote.sh) stops that engine itself, as 1.9 did. Naming a pid is not stopping.
    if (!running) { process.stdout.write(`Sync for '${team}' is held (agmsgd is not running, so it did not stop anything); stopping any engine started another way.\n`); return 3; }
    const result = await waitFor(team, s => s.state === "held" || s.state === "stopped" || s.state === "held_elsewhere");
    if (result.state?.state === "held_elsewhere" && fresh(result.state)) {
      process.stdout.write(`Sync for '${team}' is held; an engine agmsgd did not start is still running (${result.state.reason}); stopping it.\n`);
      return 3;
    }
    process.stdout.write(result.ok ? `Sync for '${team}' is stopped; it stays stopped until: remote.sh sync start ${team}\n`
      : `agmsg: the request to stop '${team}' is recorded, and agmsgd has not confirmed it yet (${result.state ? say(result.state) : "no state"}).\n`);
    return result.ok ? 0 : 1;
  }
  rmSync(holdPath, { force: true });
  let generation = null;
  if (action === "restart") {
    writeFileSync(restartPath, `${new Date().toISOString()}\n`, { mode: 0o600 });
    generation = statSync(restartPath).mtimeMs;
  }
  if (!running) { process.stderr.write(`${NOT_RUNNING(team)}\n`); return 1; }
  // A restart is done only when the supervisor says it started an engine for THIS request
  // (restart_served is the request file's mtime it acted on), not when an old one still runs.
  const result = await waitFor(team, s => s.state === "running" && s.pid && (generation === null || s.restart_served === generation));
  // "start" says "already running": the restart helper of an update that ran before this wording
  // (a 1.9.x engine's detached script, which cannot be changed) stops on `*already*running*` in the answer
  // and otherwise ends by writing a false down record. A restart really restarts, so it keeps its own words.
  if (result.ok) {
    process.stdout.write(`Sync for '${team}' is ${action === "restart" ? "" : "already "}running under agmsgd (pid ${result.state.pid}).\n`);
    return 0;
  }
  process.stderr.write(`agmsg: agmsgd has not started sync for '${team}': ${result.state ? say(result.state) : "no state yet"}\n`);
  return 1;
}

main().then(code => { process.exitCode = code; }, error => { process.stderr.write(`agmsg: ${error.message}\n`); process.exitCode = 1; });
