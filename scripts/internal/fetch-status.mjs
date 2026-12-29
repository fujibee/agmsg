#!/usr/bin/env node
// What `remote.sh status` and the agmsgd sync view say about a team that syncs on
// demand (mode `fetch`): how it started, when a round trip last succeeded, and how
// many local messages the server does not have yet. One reader for all three, so
// they cannot disagree. A team in engine mode is not described here at all.
//
//   fetch-status.mjs <team>          the lines, one per row, without a team prefix
//   fetch-status.mjs <team> --json   one JSON object
//
// Files read (all under the connection root, the same ones remote.sh uses):
//   run/remote-sync.<team>.mode      line 1 the mode, line 2 how the team started
//   run/remote-sync.<team>.cycles.json   written after each successful round trip
//   teams/<team>/config.json         the binding, to name the server's team
// The unsent count asks the storage driver, read only.
import { resolveBash } from "./git-bash.mjs";
import { execFile } from "node:child_process";
import { realpathSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/u;
const defaultInstallRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");

async function readText(path) {
  try { return await readFile(path, "utf8"); } catch { return null; }
}

export function connectionRoot(env, installRoot) {
  return env.AGMSG_SYNC_CONNECTION_DIR || installRoot;
}

// The mode record: absent or unreadable is `engine`.
export async function readMode(team, root) {
  const text = await readText(join(root, "run", `remote-sync.${team}.mode`));
  const lines = (text ?? "").split("\n").map((line) => line.replace(/\r$/u, ""));
  if (lines[0] !== "fetch") return { mode: "engine", started: null };
  return { mode: "fetch", started: lines[1] ? lines[1] : null };
}

async function lastRoundTrip(team, root) {
  try {
    const stamp = JSON.parse(await readText(join(root, "run", `remote-sync.${team}.cycles.json`)) ?? "null");
    return {
      at: typeof stamp?.last_success_at === "string" ? stamp.last_success_at : null,
      durationMs: Number.isFinite(stamp?.last_duration_ms) ? stamp.last_duration_ms : null,
    };
  } catch { return { at: null, durationMs: null }; }
}

function runAdapter(installRoot, env, args) {
  return new Promise((done, fail) => {
    execFile(resolveBash(), [join(installRoot, "scripts/internal/storage-sync-driver.sh"), ...args],
      { env: { ...env, SKILL_DIR: installRoot }, timeout: 15000, maxBuffer: 1 << 20 },
      (error, stdout, stderr) => error ? fail(Object.assign(error, { stderr })) : done(stdout));
  });
}

// The unsent count: a number, or null with `error` when it could not be read.
// null with no error means nothing has synced yet, so there is no cursor to count from.
async function queuedCount(team, root, installRoot, env, runCall) {
  let binding;
  try {
    binding = JSON.parse(await readText(join(root, "teams", team, "config.json")) ?? "null")?.remote_binding;
  } catch { binding = null; }
  if (!binding?.server_instance_id || !binding?.remote_team_id) return { queued: null, error: "no binding" };
  try {
    const out = await runCall(installRoot, env, ["queued-count", team, binding.server_instance_id,
      binding.remote_team_id, String(binding.protocol_version ?? 1)]);
    const row = JSON.parse(out.trim().split("\n").filter(Boolean).at(-1) ?? "null");
    if (row?.type !== "sync_queued_count") return { queued: null, error: "unexpected answer" };
    return { queued: Number.isInteger(row.queued) ? row.queued : null };
  } catch (error) {
    return { queued: null, error: String(error?.stderr || error?.message || error).split("\n")[0].slice(0, 200) };
  }
}

// How many local messages the server does not have yet, for a caller that has just
// finished a round trip: { queued: number | null, error? }.
export async function unsentCount(team, { installRoot = defaultInstallRoot, env = process.env, runCall = runAdapter } = {}) {
  if (!NAME.test(team ?? "")) throw new Error("not a team name");
  return queuedCount(team, connectionRoot(env, installRoot), installRoot, env, runCall);
}

// null for a team that is not in fetch mode.
export async function fetchStatus(team, { installRoot = defaultInstallRoot, env = process.env, runCall = runAdapter } = {}) {
  if (!NAME.test(team ?? "")) throw new Error("not a team name");
  const root = connectionRoot(env, installRoot);
  const { mode, started } = await readMode(team, root);
  if (mode !== "fetch") return null;
  const queued = await queuedCount(team, root, installRoot, env, runCall);
  const last = await lastRoundTrip(team, root);
  return {
    mode: "fetch",
    started,
    // Set when the pull could not start from now and did a full pull instead.
    full_pull_reason: started?.startsWith("full") ? started.replace(/^full:?\s*/u, "") || "no reason recorded" : null,
    last_success_at: last.at,
    ...(last.durationMs !== null ? { last_duration_ms: last.durationMs } : {}),
    queued: queued.queued,
    ...(queued.error ? { queued_error: queued.error } : {}),
  };
}

export function fetchLines(status) {
  const lines = ["mode: fetch (syncs on demand; no engine runs in the background)"];
  if (status.full_pull_reason !== null) {
    lines.push(`started: with a full pull, not from now (${status.full_pull_reason})`);
  }
  lines.push(status.last_success_at ?
    `last successful round trip: ${status.last_success_at}` :
    "last successful round trip: none recorded yet");
  if (status.last_success_at && Number.isFinite(status.last_duration_ms)) {
    lines.push(`last round trip took ${Math.max(1, Math.round(status.last_duration_ms / 1000))} s`);
  }
  if (status.queued_error) lines.push(`queued here: could not be counted (${status.queued_error})`);
  else if (status.queued === null) lines.push("queued here: not known yet (nothing has synced)");
  else if (status.queued === 0) lines.push("queued here: nothing waiting to be sent");
  else lines.push(`queued here: ${status.queued} message(s) waiting to be sent`);
  return lines;
}

async function main() {
  const [team, flag] = process.argv.slice(2);
  if (!NAME.test(team ?? "") || (flag !== undefined && flag !== "--json")) {
    process.stderr.write("usage: fetch-status.mjs <team> [--json]\n");
    return 2;
  }
  const status = await fetchStatus(team);
  if (status === null) return 3;       // not a fetch team: nothing to say
  process.stdout.write(flag === "--json" ? `${JSON.stringify(status)}\n` : `${fetchLines(status).join("\n")}\n`);
  return 0;
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  main().then((code) => { process.exitCode = code; },
    (error) => { process.stderr.write(`agmsg: ${error.message}\n`); process.exitCode = 1; });
}
