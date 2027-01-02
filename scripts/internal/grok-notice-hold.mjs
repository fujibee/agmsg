// Grok-only bounded tool-to-Stop hold. Expired records remain until release:
// a later tool in the same turn must not restart the deadline.
import { existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmdirSync, unlinkSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { dirname } from "node:path";
import { logLine } from "../daemon/log.mjs";
import { fileURLToPath } from "node:url";

export const GROK_NOTICE_HOLD_MS = 240_000;
const generationKeys = ["session_id", "pid", "pid_start", "leader_socket", "cwd"];
export function sameGeneration(left, right) {
  return generationKeys.every((key) => left?.[key] !== undefined
    && String(left[key]) === String(right?.[key]))
    && Boolean(left?.session_id && left?.leader_socket);
}
function read(path) {
  try { return JSON.parse(readFileSync(path, "utf8")); } catch { return null; }
}
export function holdPath(witnessPath) {
  return witnessPath.replace(/grok-seat\./, "grok-notice-hold.");
}
export function readHold(witnessPath, witness, now = Date.now()) {
  const hold = read(holdPath(witnessPath));
  if (!sameGeneration(hold?.witness, witness) || typeof hold?.token !== "string"
      || !Number.isSafeInteger(hold.started) || hold.started > now
      || hold.deadline !== hold.started + GROK_NOTICE_HOLD_MS || now >= hold.deadline) return null;
  return hold;
}
export function updateHold(
  action, witnessPath, session, token = "", now = Date.now(),
  expectedWitness, report = () => {},
) {
  const path = holdPath(witnessPath);
  const lock = path + ".lock";
  let locked = false;
  let temporary;
  try {
    // Contention or an orphaned lock never blocks a hook or extends a hold.
    mkdirSync(lock);
    locked = true;
    const witness = read(witnessPath);
    if (!witness || witness.session_id !== session || !sameGeneration(witness, witness)
        || (expectedWitness && !sameGeneration(expectedWitness, witness))) {
      report("hold_refused", "witness_generation_changed");
      return "";
    }
    const old = read(path);
    const matches = sameGeneration(old?.witness, witness);
    if (action === "finish") token = matches ? old?.token : "";
    if (action === "release" || action === "finish") {
      if (matches && token && old?.token === token) unlinkSync(path);
      return "";
    }
    if (action === "capture") return matches && typeof old?.token === "string" ? old.token : "";
    if (action !== "begin") return "";
    if (matches) {
      report("hold_retained", "fixed_deadline"); // Also retain expired periods.
      return "";
    }
    const next = { witness: Object.fromEntries(generationKeys.map((k) => [k, witness[k]])),
      token: randomUUID(), started: now, deadline: now + GROK_NOTICE_HOLD_MS };
    temporary = path + "." + randomUUID() + ".tmp";
    writeFileSync(temporary, JSON.stringify(next) + "\n", { mode: 0o600, flag: "wx" });
    // A witness replaced while we acquired the lock cannot inherit this hold.
    if (!sameGeneration(read(witnessPath), witness)) {
      report("hold_refused", "witness_generation_changed");
      return "";
    }
    renameSync(temporary, path);
    report("hold_started", "destination_verified");
    return "";
  } catch {
    report("hold_refused", locked ? "hold_update_failed" : "hold_lock_unavailable");
    return "";
  }
  finally {
    if (temporary) { try { unlinkSync(temporary); } catch { /* already renamed */ } }
    if (locked) { try { rmdirSync(lock); } catch { /* fail open */ } }
  }
}
// Validate the active-session record before carrying this generation into
// the locked writer. A destination recovered by the shell is never sufficient
// on its own, and a changed witness must not inherit a prior verification.
export function verifyHoldStart(witness, session, socket, resolvedSocket, active) {
  if (!sameGeneration(witness, witness) || witness.session_id !== session) return "witness_session_mismatch";
  if (socket) return socket === witness.leader_socket ? "" : "socket_mismatch";
  const keys = ["session_id", "pid", "pid_start", "cwd"];
  if (!active || keys.some((k) => active[k] === undefined
      || String(active[k]) !== String(witness[k]))) return "active_session_mismatch";
  if (!resolvedSocket) return "socket_unresolved";
  return resolvedSocket === witness.leader_socket ? "" : "socket_mismatch";
}
if (existsSync(process.argv[1] ?? "") && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const [, , action, path, session, token, resolvedSocket] = process.argv;
  if (path && session) {
    const report = (event, reason) => logLine(dirname(dirname(path)),
      JSON.stringify({ event, channel: "grok_queue_hold", reason }));
    let expected;
    if (action === "begin") {
      expected = read(path);
      let active;
      if (!process.env.GROK_LEADER_SOCKET) {
        try { active = JSON.parse(readFileSync(0, "utf8")); } catch { /* unresolved */ }
      }
      const reason = verifyHoldStart(expected, session, process.env.GROK_LEADER_SOCKET,
        resolvedSocket, active);
      if (reason) {
        report("hold_refused", reason);
        process.exit(0);
      }
    }
    const result = updateHold(action, path, session, token, Date.now(), expected, report);
    if (result) process.stdout.write(result);
  }
}
