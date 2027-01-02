// Read-only view of the engine's current read-before-send progress. Progress is
// transient: a dead/replaced engine or a stamp older than five minutes shows nothing.
import { readFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { defaultCmdline, isEngineCommand } from "./engine-lock.mjs";

export const READ_PROGRESS_FRESH_MS = 300_000;
const decimal = value => typeof value === "string" && /^(0|[1-9][0-9]*)$/u.test(value);
const readJson = path => { try { return JSON.parse(readFileSync(path, "utf8")); } catch { return null; } };
const alive = pid => { try { process.kill(pid, 0); return true; } catch (e) { return e.code === "EPERM"; } };

export function progressView(stamp, binding, pid, now = Date.now(), aliveCall = alive) {
  const p = stamp?.read_before_send;
  if (binding?.cipher_profile !== "age-v1" || binding.disconnected_at ||
      !p || !Number.isInteger(pid) || pid < 1 || p.pid !== pid || !aliveCall(pid) ||
      p.server_instance_id !== binding.server_instance_id || p.remote_team_id !== binding.remote_team_id ||
      !decimal(p.entries_read) || !(p.entries_total === null || decimal(p.entries_total)) ||
      !Number.isSafeInteger(p.messages_waiting) || p.messages_waiting < 1) return null;
  const age = now - Date.parse(p.at);
  if (!Number.isFinite(age) || age < 0 || age > READ_PROGRESS_FRESH_MS ||
      (p.entries_total !== null && BigInt(p.entries_read) >= BigInt(p.entries_total))) return null;
  return { entries_read: p.entries_read, entries_total: p.entries_total, messages_waiting: p.messages_waiting };
}

export function progressLine(p) {
  if (!p) return "";
  const grouped = n => BigInt(n).toLocaleString("en-US");
  const read = p.entries_total === null ? `${grouped(p.entries_read)} read so far`
    : `${grouped(p.entries_read)} of ${grouped(p.entries_total)} read`;
  return `reading earlier messages before sending: ${read}, ${p.messages_waiting} ${p.messages_waiting === 1 ? "message" : "messages"} waiting to be sent`;
}

export function readProgress(root, team, expectedPid = null, now = Date.now()) {
  const binding = readJson(join(root, "teams", team, "config.json"))?.remote_binding;
  const stamp = readJson(join(root, "run", `remote-sync.${team}.cycles.json`));
  let pid = expectedPid;
  if (pid === null) {
    // send has no engine view yet. Match the existing lifecycle record, rather
    // than trusting a PID found only in an old progress stamp.
    const supervisor = readJson(join(root, "run", "sync-supervisor", `${team}.json`));
    const age = now - Date.parse(supervisor?.updated_at);
    if (Number.isInteger(supervisor?.supervisor_pid) &&
        alive(supervisor.supervisor_pid) && age >= 0 && age <= 150_000) {
      if (supervisor.state !== "running") return null;
      pid = supervisor.pid;
    } else {
      try {
        const text = readFileSync(join(root, "run", `remote-sync.${team}.pid`), "utf8").trim();
        if (/^[1-9][0-9]*$/u.test(text)) pid = Number(text);
      } catch { /* no current engine */ }
    }
  }
  const p = progressView(stamp, binding, pid, now);
  if (p && expectedPid === null) {
    const command = defaultCmdline(pid);
    // A display may under-report when process facts cannot be read; it must not
    // call a reused PID a reading engine. The engine lock has a different rule.
    if (!command || !isEngineCommand(command, team)) return null;
  }
  return p;
}

function isMain() {
  try { return !!process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href; }
  catch { return false; } // stdin/eval imports have no entrypoint file
}
if (isMain()) {
  const [root, team, mode = "text", pid] = process.argv.slice(2);
  if (!root || !/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/u.test(team ?? "")) process.exitCode = 2;
  else {
    const p = readProgress(root, team, pid === undefined ? null : Number(pid));
    process.stdout.write(mode === "json" ? JSON.stringify(p) + "\n" : progressLine(p));
  }
}
