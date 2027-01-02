// Polls the existing message stores and nudges registered Codex seats through
// the local Codex queue. It never writes message data or read cursors.

import { assertPollActive, pollSignal, SEAT_DEADLINE_MS } from '../poll-deadline.mjs';
import { createSeatPoller } from '../seat-poll.mjs';
import { createHash } from "node:crypto";
import { homedir, hostname } from "node:os";
import { delimiter, dirname, isAbsolute, join, resolve, sep } from "node:path";
import { accessSync, constants, lstatSync, readFileSync, readdirSync, statSync } from "node:fs";
import { logLine } from "../log.mjs";
import { optedOutOfAgmsgd } from "./delivery-choice.mjs";
import { createSeatBook } from "../seat-book.mjs";
import { withImmediateTransaction } from "../db.mjs";
import {
  listCodexRegistrations,
  messageStorePath,
  openMessageStore,
  readRoleSession,
  readStorageDriver,
  readUnreadSnapshot,
} from "./codex-queue-store.mjs";
import {
  QUEUE_KILL_GRACE_MS,
  classifyCodexSeat,
  inboxNudge,
  newNonce,
  runCodexQueue,
} from "./codex-queue-io.mjs";
import { captureProcessGroup, observeProcessGroup, processStartWitness } from "./process-group.mjs";
import { checkWindowsCodexQueueGate } from "./windows-codex-queue.mjs";
import { downNoticeClear, downNoticeKey, downNoticeSet } from "../down-notice.mjs";

const QUEUE_TIMEOUT_MS = 10_000;
// Cap the delay when a client never acknowledges. This is independent of the
// time allowed for the queue writer to exit.
const NOTICE_HOLD_MS = 60_000;
// How long a seat stays blocked before it gets a down record: the same wait the
// Claude Code channel uses for an unreachable seat.
const DOWN_AFTER_MS = 10 * 60 * 1000;

export function seatKey(team, agent) {
  return JSON.stringify([team, agent]);
}

function normalizeProject(value) {
  let candidate = value;
  if (process.platform === "win32") {
    candidate = candidate.replace(/\\/g, "/");
    const gitBash = candidate.match(/^\/([A-Za-z])(?:\/(.*))?$/);
    if (gitBash) candidate = `${gitBash[1]}:/${gitBash[2] ?? ""}`;
    candidate = candidate.replace(/^([a-z]):/, (_, drive) => `${drive.toUpperCase()}:`);
  }
  let result = resolve(candidate).split(sep).join("/");
  if (process.platform === "win32") result = result.toLowerCase();
  return result;
}

export function sameProject(left, right) {
  if (typeof left !== "string" || !left || typeof right !== "string" || !right) return false;
  if (!isAbsolute(left) || !isAbsolute(right)) return false;
  return normalizeProject(left) === normalizeProject(right);
}

// The session's recorded project belongs to a registration when it is that
// project or a directory inside it: a session started in a subdirectory is the
// same project, the way agmsg_resolve_project's ancestor walk already treats it
// (scripts/lib/resolve-project.sh). A registration at the filesystem root or at
// the home directory never contains anything else: nearly every directory is
// under them, so they match only themselves (the same exclusion as
// agmsg_find_registered_project_variant). A record ABOVE the registration (a
// session whose cwd is the home directory) is not the project and stays blocked.
export function projectContains(registered, recorded, home = homedir()) {
  if (sameProject(registered, recorded)) return true;
  if (typeof registered !== "string" || !registered || typeof recorded !== "string" || !recorded) return false;
  if (!isAbsolute(registered) || !isAbsolute(recorded)) return false;
  const base = normalizeProject(registered).replace(/\/+$/, "");
  if (base === "" || /^[a-z]:$/i.test(base)) return false;
  if (typeof home === "string" && home && isAbsolute(home) && normalizeProject(home).replace(/\/+$/, "") === base) return false;
  return normalizeProject(recorded).startsWith(`${base}/`);
}

// What the user runs to get a blocked seat delivering again. A record that
// names another seat, type or project is corrected by claiming the seat from
// its own session (actas resolves and rewrites the record); anything about the
// store or its configuration is doctor's to explain. Doctor is named by its
// script path: the agmsg CLI does not take "doctor" yet.
export function blockedRecovery(agent, reason, installRoot = "") {
  if (/^(role_session_(identity|type|project)_mismatch|thread_archived|codex_home_mismatch)$/.test(String(reason))) {
    return `run /agmsg actas ${agent} in that session`;
  }
  return installRoot ? `run: bash "${join(installRoot, "scripts", "doctor.sh")}"` : "run the doctor.sh script of this agmsg install";
}

function registrationProjects(teamConfig, agent) {
  const registrations = teamConfig?.agents?.[agent]?.registrations;
  return Array.isArray(registrations)
    ? registrations.filter((item) => item?.type === "codex").map((item) => item.project).filter((value) => typeof value === "string" && value)
    : [];
}

function readPending(db, seat) {
  return db.prepare(`
    SELECT id, codex_home, thread, up_to, nonce, queue_item_id, state, children, created_at
    FROM beta_codex_queue WHERE seat = ? AND state = 'pending' ORDER BY id DESC LIMIT 1
  `).get(seat);
}

function pendingSeats(db) {
  const rows = db.prepare("SELECT DISTINCT seat FROM beta_codex_queue WHERE state = 'pending'").all();
  const seats = [];
  for (const row of rows) {
    try {
      const pair = JSON.parse(row.seat);
      if (!Array.isArray(pair) || pair.length !== 2) continue;
      const [team, agent] = pair;
      const validSegment = (value) => typeof value === "string" && value.length > 0 && value !== "." && value !== ".." &&
        !value.startsWith("-") && !/[\\/\u0000-\u001f\u007f]/.test(value);
      if (validSegment(team) && validSegment(agent)) seats.push({ team, agent });
    } catch { /* malformed historical key cannot safely identify a seat */ }
  }
  return seats;
}

function latestNotifiedCursor(db, seat) {
  const row = db.prepare(`
    SELECT up_to FROM beta_codex_queue WHERE seat = ? AND (state = 'confirmed' OR queue_item_id IS NOT NULL OR CASE WHEN json_valid(children) THEN json_extract(children, '$.result') END = 'queued')
    ORDER BY id DESC LIMIT 1
  `).get(seat);
  return row?.up_to ?? "";
}

function saveSeat(book, { seat, thread = null, codexHome = null, state, reason = "" }) {
  assertPollActive();
  book.set(seat, { thread, codexHome, state, reason });
}

function setQueueState(db, id, state, reason = undefined) {
  assertPollActive();
  withImmediateTransaction(db, () => {
    if (state === "expired" && reason) {
      const row = db.prepare("SELECT children FROM beta_codex_queue WHERE id = ? AND state = 'pending'").get(id);
      if (!row) return;
      let children;
      try { children = JSON.parse(row.children); } catch { /* preserve a damaged record below */ }
      if (!children || typeof children !== "object" || Array.isArray(children)) children = { state: "unreadable", record: row.children };
      children.expiration_reason = reason;
      db.prepare("UPDATE beta_codex_queue SET state = ?, children = ? WHERE id = ? AND state = 'pending'")
        .run(state, JSON.stringify(children), id);
    } else {
      db.prepare("UPDATE beta_codex_queue SET state = ? WHERE id = ? AND state = 'pending'").run(state, id);
    }
  });
}

function recordChildStart(db, id, pid, captureGroup, log = () => {}) {
  assertPollActive();
  let group;
  try {
    group = captureGroup(pid, (detail) => log(`codex queue: child start witness unavailable for pid ${pid}: ${detail}`));
  } catch {
    group = { state: "unreadable", reason: "child_start_witness_unavailable" };
  }
  withImmediateTransaction(db, () => {
    db.prepare("UPDATE beta_codex_queue SET children = ? WHERE id = ? AND state = 'pending'")
      .run(JSON.stringify(group), id);
  });
}

function recordChildResult(db, id, result, noticeExpiresAt) {
  assertPollActive();
  withImmediateTransaction(db, () => {
    const row = db.prepare("SELECT children FROM beta_codex_queue WHERE id = ? AND state = 'pending'").get(id);
    if (!row) return;
    let children;
    try { children = JSON.parse(row.children); } catch { children = null; }
    if (!children || typeof children !== "object" || Array.isArray(children)) children = { state: "unreadable", reason: "child_group_record_malformed" };
    const failedBeforeStart = result.kind === "failed" && result.started === false;
    if (failedBeforeStart) {
      children = { state: "absent", result: result.kind, reason: result.reason };
    } else {
      children.result = result.kind;
      children.result_reason = result.reason ?? "";
    }
    db.prepare("UPDATE beta_codex_queue SET children = ?, state = ?, queue_item_id = COALESCE(?, queue_item_id) WHERE id = ? AND state = 'pending'")
      .run(JSON.stringify(children), failedBeforeStart ? "expired" : "pending", result.kind === "queued" ? result.queueItemId : null, id);
    if (failedBeforeStart || result.kind === "archived" || result.kind === "no_rollout") {
      // The CLI never started or explicitly rejected the destination.
      db.prepare("DELETE FROM beta_codex_notice WHERE queue_id = ?").run(id);
    } else {
      // A started writer may have queued the notice before timing out or
      // returning unusable output. Keep the hold without advancing the cursor.
      // An early acknowledgement can already have removed it; do not recreate it.
      db.prepare("UPDATE beta_codex_notice SET expires_at = ? WHERE queue_id = ?").run(noticeExpiresAt, id);
    }
  });
}

function createPending(db, { seat, codexHome, thread, upTo, nonce, expectedOpGen, writerDeadlineMs }, now) {
  assertPollActive();
  let rowId;
  withImmediateTransaction(db, () => {
    const intent = db.prepare("SELECT desired, op_gen FROM daemon_intent").get();
    if (intent?.desired !== "on" || intent.op_gen !== expectedOpGen) {
      throw new Error("daemon_intent_changed");
    }
    const current = db.prepare("SELECT id FROM beta_codex_queue WHERE seat = ? AND state = 'pending'").get(seat);
    if (current) throw new Error("seat_already_pending");
    const startedAt = now();
    const held = db.prepare(`
      SELECT 1 FROM beta_codex_notice n JOIN beta_codex_queue q ON q.id = n.queue_id
      WHERE n.seat = ? AND q.codex_home = ? AND q.thread = ? AND n.expires_at > ?
    `).get(seat, codexHome, thread, startedAt);
    if (held) return;
    const result = db.prepare(`
      INSERT INTO beta_codex_queue (seat, codex_home, thread, up_to, nonce, queue_item_id, state, children, created_at)
      VALUES (?, ?, ?, ?, ?, NULL, 'pending', 'incomplete', ?)
    `).run(seat, codexHome, thread, upTo, nonce, new Date(startedAt).toISOString());
    rowId = Number(result.lastInsertRowid);
    db.prepare(`
      INSERT INTO beta_codex_notice (seat, queue_id, expires_at) VALUES (?, ?, ?)
      ON CONFLICT(seat) DO UPDATE SET queue_id = excluded.queue_id, expires_at = excluded.expires_at
    `).run(seat, rowId, startedAt + writerDeadlineMs);
  });
  return rowId;
}

function storagePaths(installRoot, env) {
  return {
    storageDir: env.AGMSG_STORAGE_PATH || join(installRoot, "db"),
    configPath: env.AGMSG_CONFIG || join(homedir(), ".agents", "agmsg", "config.json"),
  };
}

function bridgeState(runDir, team, agent, projects) {
  let files;
  try {
    files = readdirSync(runDir).filter((name) => name.startsWith("codex-bridge.") && name.endsWith(".pid"));
  } catch (error) {
    if (error?.code === "ENOENT") return { state: "stopped", reason: "" };
    return { state: "unknown", reason: `bridge_state_unknown:${runDir}:directory_read_failed` };
  }
  const identity = `${team}/${agent}`;
  let stoppedReason = "";
  for (const pidName of files) {
    const pidPath = join(runDir, pidName);
    const metaPath = `${pidPath.slice(0, -4)}.meta`;
    const unknown = (file, reason) => ({ state: "unknown", reason: `bridge_state_unknown:${file}:${reason}` });
    const ownFile = pidName === `codex-bridge.${team}.${agent}.pid`;
    let pidText;
    let metaText;
    try {
      const metaStat = lstatSync(metaPath);
      if (!metaStat.isFile() || metaStat.isSymbolicLink()) {
        if (ownFile) return unknown(metaPath, "not_regular_file");
        continue;
      }
      metaText = readFileSync(metaPath, "utf8");
    } catch (error) {
      if (ownFile) return unknown(metaPath, `read_failed:${error?.code ?? "unknown"}`);
      continue;
    }
    const fields = Object.create(null);
    for (const line of metaText.split(/\r?\n/)) {
      const at = line.indexOf("=");
      if (at > 0 && !(line.slice(0, at) in fields)) fields[line.slice(0, at)] = line.slice(at + 1);
    }
    if (!fields.identities) {
      if (ownFile) return unknown(metaPath, "identities_missing");
      continue;
    }
    if (!fields.identities.split(",").includes(identity)) continue;
    if (fields.type !== "codex") return unknown(metaPath, "type_missing_or_invalid");
    try {
      const pidStat = lstatSync(pidPath);
      if (!pidStat.isFile() || pidStat.isSymbolicLink()) return unknown(pidPath, "not_regular_file");
      pidText = readFileSync(pidPath, "utf8").trim();
    } catch (error) { return unknown(pidPath, `read_failed:${error?.code ?? "unknown"}`); }
    if (!/^\d+$/.test(pidText) || !Number.isSafeInteger(Number(pidText)) || Number(pidText) < 2 || fields.pid !== pidText) return unknown(metaPath, "pid_missing_or_mismatch");
    // A dead bridge's stale files cannot retain ownership. Probe before any
    // lease or start-witness comparison, which necessarily fails for dead PIDs.
    try { process.kill(Number(pidText), 0); } catch (error) {
      if (error?.code === "ESRCH") { stoppedReason = `bridge_stopped:${pidPath}:pid_absent`; continue; }
      // EPERM does not prove another owner (an elevated bridge of this user
      // can also refuse the probe), so the lease decides below.
      if (error?.code !== "EPERM") return unknown(pidPath, `pid_probe_failed:${error?.code ?? "unknown"}`);
    }
    if (!projects.some((project) => sameProject(project, fields.project))) return unknown(metaPath, "project_missing_or_mismatch");
    // A live PID alone can be a recycled process. Require the bridge's own
    // per-PID lease, matching its recorded pair/project set and start token.
    const leasePath = join(runDir, `codex-bridge-lease.${pidText}`);
    let leaseText;
    try {
      const leaseStat = lstatSync(leasePath);
      if (!leaseStat.isFile() || leaseStat.isSymbolicLink()) return unknown(leasePath, "not_regular_file");
      leaseText = readFileSync(leasePath, "utf8");
    } catch (error) {
      return unknown(leasePath, `read_failed:${error?.code ?? "unknown"}`);
    }
    const lease = Object.create(null);
    for (const line of leaseText.split(/\r?\n/)) {
      const at = line.indexOf("=");
      if (at > 0 && !(line.slice(0, at) in lease)) lease[line.slice(0, at)] = line.slice(at + 1);
      else if (at > 0) return unknown(leasePath, "duplicate_field");
    }
    const leaseKeys = Object.keys(lease).sort().join(",");
    if (leaseKeys !== "host,pairs,pid,project,start,startsrc,v") return unknown(leasePath, "fields_missing_or_invalid");
    const pairHashes = fields.identities.split(",").map((pair) => createHash("sha1").update(pair.replace("/", "\t")).digest("hex")).sort();
    const expectedPairs = createHash("sha1").update(pairHashes.join("\n")).digest("hex");
    const expectedProject = createHash("sha1").update(fields.project).digest("hex");
    // A readable, well-formed lease that names a different bridge says the
    // live PID was reused by another process: this pair has no bridge. Only a
    // lease or witness that cannot be read stays unknown.
    const sha1 = /^[0-9a-f]{40}$/;
    const startPrefix = lease.startsrc === "proc" ? "linux" : lease.startsrc === "ps" ? "darwin" : lease.startsrc === "pwsh" ? "windows" : "";
    if (lease.v !== "1" || lease.pid !== pidText || !lease.start || !sha1.test(lease.project) || !sha1.test(lease.pairs) || !lease.host || !startPrefix) return unknown(leasePath, "fields_missing_or_invalid");
    if (lease.project !== expectedProject || lease.pairs !== expectedPairs || lease.host !== hostname()) {
      stoppedReason = `bridge_stopped:${pidPath}:pid_reused`;
      continue;
    }
    const witness = processStartWitness(Number(pidText));
    if (!witness) return unknown(leasePath, "start_witness_unavailable");
    if (witness !== `${startPrefix}:${lease.start}`) {
      stoppedReason = `bridge_stopped:${pidPath}:pid_reused`;
      continue;
    }
    try {
      process.kill(Number(pidText), 0);
      return { state: "running", reason: "bridge_running" };
    } catch (error) {
      if (error?.code === "ESRCH") { stoppedReason = `bridge_stopped:${pidPath}:pid_absent`; continue; }
      if (error?.code === "EPERM") return { state: "running", reason: "bridge_running" };
      return unknown(pidPath, `pid_probe_failed:${error?.code ?? "unknown"}`);
    }
  }
  return { state: "stopped", reason: stoppedReason };
}

// Pending rows reserve a writer, never wait for Codex to consume a nudge.
// Old 1.6.0 receipts are delivery evidence too. Every unresolved reservation,
// including a crash before child registration, has the same maximum lifetime.
function pendingObservation(pending, now, observeGroup, timeoutMs, ages) {
  let children;
  try { children = JSON.parse(pending.children); } catch { /* incomplete or damaged record */ }
  let reason = "child_group_record_unreadable";
  if (children?.state === "absent") return {
    state: pending.queue_item_id || children.result === "queued" ? "confirmed" : "expired",
    reason: children.result_reason || children.reason || "queue_result_unavailable",
  };
  if (children?.state === "complete" || (children?.state === "unreadable" && children.pgid !== undefined)) {
    let group;
    try { group = observeGroup(children); } catch { group = { state: "unreadable", reason: "child_group_observation_failed" }; }
    if (group?.state === "absent") return {
      state: pending.queue_item_id || children.result === "queued" ? "confirmed" : "expired",
      reason: children.result_reason || "queue_result_unavailable",
    };
    reason = group?.reason ?? "queue_child_still_running";
  } else if (pending.children === "incomplete" || children?.state === "incomplete") {
    reason = "queue_child_state_incomplete";
  } else if (children?.reason) reason = children.reason;
  const clock = now();
  // A corrupt/future timestamp must not become a permanent reservation. The
  // first observation supplies a bounded fallback age for that row.
  if (!ages.has(pending.id)) {
    const created = Date.parse(pending.created_at);
    ages.set(pending.id, Number.isFinite(created) && created <= clock ? created : clock);
  }
  const start = ages.get(pending.id);
  if (clock - start >= timeoutMs + QUEUE_KILL_GRACE_MS) {
    return { state: "expired", reason: `queue_child_timeout:${reason}` };
  }
  return { state: "pending", reason, childrenUnresolved: true };
}

export function createCodexQueueChannel({
  db,
  installRoot,
  expectedOpGen,
  env = process.env,
  executable,
  seatDeadlineMs = SEAT_DEADLINE_MS,
  timeoutMs = QUEUE_TIMEOUT_MS,
  now = Date.now,
  log = (message) => logLine(installRoot, message),
  listSeats = listCodexRegistrations,
  readSession = readRoleSession,
  readDriver = readStorageDriver,
  openStore = openMessageStore,
  readSnapshot = readUnreadSnapshot,
  queue = runCodexQueue,
  captureGroup = captureProcessGroup,
  observeGroup = observeProcessGroup,
  hostPlatform = process.platform,
  windowsGate = checkWindowsCodexQueueGate,
  downAfterMs = DOWN_AFTER_MS,
  downSet = (key, state, reason, recovery) => downNoticeSet(installRoot, key, state, reason, recovery, now),
  downClear = (key) => downNoticeClear(installRoot, key),
}) {
  let stopped = false;
  const book = createSeatBook(now);
  // A seat agmsgd will not deliver to (state "blocked"): after downAfterMs it
  // gets the down record doctor, session start and senders read, with the
  // recovery; any other state clears it. Saved to the seat book only, a
  // project mismatch was visible nowhere but daemon status --all.
  const blockedSince = new Map();
  const downKept = new Set();
  const clearedOnce = new Set();
  const downKeyOf = (team, agent) => downNoticeKey("agmsgd.seat", `${team}/${agent}`);
  function seatBlocked(team, agent, reason) {
    const seat = seatKey(team, agent);
    const first = blockedSince.get(seat) ?? now();
    blockedSince.set(seat, first);
    if (now() - first < downAfterMs) return;
    if (downSet(downKeyOf(team, agent), "down", `agmsgd cannot reach ${agent}@${team} (${reason}); messages are stored but not delivered`, blockedRecovery(agent, reason, installRoot))) downKept.add(seat);
  }
  function seatNotBlocked(team, agent) {
    const seat = seatKey(team, agent);
    blockedSince.delete(seat);
    // Once per daemon life even when this process wrote none: a record left by
    // an earlier agmsgd must go once the seat is no longer blocked.
    if (downKept.has(seat) || !clearedOnce.has(seat)) {
      if (downClear(downKeyOf(team, agent)) !== false) {
        downKept.delete(seat);
        clearedOnce.add(seat);
      }
    }
  }
  // The seat left the roster: no record, and no clock left running for it.
  function seatGone(team, agent) {
    const seat = seatKey(team, agent);
    blockedSince.delete(seat);
    downKept.delete(seat);
    downClear(downKeyOf(team, agent));
  }
  let rosterReasons = new Map();
  let activeController = null;
  let activePoll = null;
  let activePollSignal;
  let resumeAfter;
  const seatPoller = createSeatPoller({
    db, book, installRoot, channel: 'codex', log, timeoutMs: seatDeadlineMs,
    saveTimeout: (seat, reason) => saveSeat(book, { seat, state: 'blocked', reason }),
  });
  const pendingAges = new Map();
  const homeKey = (home) => hostPlatform === "win32" ? resolve(home).toLowerCase() : resolve(home);

  function acknowledgeNotice({ team, agent, nonce }) {
    if (stopped || typeof team !== "string" || !team || typeof agent !== "string" || !agent ||
        typeof nonce !== "string" || !/^[A-Za-z0-9-]{1,80}$/.test(nonce)) return false;
    const session = readSession(join(installRoot, "run"), team, agent);
    if (session.state !== "present") return false;
    const record = session.record;
    if (record.type !== "codex" || record.team !== team || record.agent !== agent) return false;
    const seat = seatKey(team, agent);
    return db.prepare(`
      DELETE FROM beta_codex_notice WHERE seat = ? AND queue_id IN (
        SELECT id FROM beta_codex_queue WHERE seat = ? AND codex_home = ? AND thread = ? AND nonce = ?
      )
    `).run(seat, seat, record.codex_home, record.thread, nonce).changes === 1;
  }

  async function pollSeat(registration, paths, blockedCodexHomes) {
    const { team, agent, teamConfig, registered = true } = registration;
    const seat = seatKey(team, agent);
    const saveOwnSeat = (fields) => {
      saveSeat(book, fields);
      if (!registered) return;
      if (fields.state === "blocked") seatBlocked(team, agent, fields.reason);
      else seatNotBlocked(team, agent);
    };
    const registeredProjects = registrationProjects(teamConfig, agent);
    const bridge = bridgeState(join(installRoot, "run"), team, agent, registeredProjects);
    let pending = readPending(db, seat);
    if (pending && registered) {
      // A reservation made for another thread than the one this seat's record
      // names now is about a conversation that is gone. It is dropped and the
      // current thread gets the nudge, but only once its child is shown to be
      // finished: an old writer that may still be running keeps the Codex home
      // blocked exactly as before.
      const current = readSession(join(installRoot, "run"), team, agent);
      if (current.state === "present" && current.record.thread && current.record.thread !== pending.thread) {
        const old = pendingObservation(pending, now, observeGroup, timeoutMs, pendingAges);
        if (!old.childrenUnresolved) {
          setQueueState(db, pending.id, "expired", old.state === "expired" ? old.reason : undefined);
          pending = null;
        }
      }
    }
    if (pending) {
      const observation = pendingObservation(pending, now, observeGroup, timeoutMs, pendingAges);
      if (observation.childrenUnresolved && pending.codex_home) blockedCodexHomes.add(homeKey(pending.codex_home));
      if (observation.state !== "pending") {
        setQueueState(db, pending.id, observation.state, observation.reason);
        pendingAges.delete(pending.id);
      }
      if (!registered) {
        saveOwnSeat({ seat, thread: pending.thread, codexHome: pending.codex_home, state: "unaddressable", reason: "seat_registration_missing" });
        return;
      }
      // Keep an expiration visible for this poll; retry on the next one.
      if (observation.state !== "confirmed") {
        saveOwnSeat({ seat, thread: pending.thread, codexHome: pending.codex_home,
          state: bridge.state === "running" ? "bridged" : bridge.state === "unknown" ? "blocked" : "addressable",
          reason: bridge.state === "unknown" ? `${bridge.reason};pending:${observation.reason}` : observation.reason });
        return;
      }
    }
    if (!registered) return;
    if (bridge.state !== "stopped" && bridge.state !== "running") {
      saveOwnSeat({ seat, state: "blocked", reason: bridge.reason });
      return;
    }
    if (bridge.state === "running") {
      saveOwnSeat({ seat, state: "bridged", reason: "bridge_running" });
      return;
    }
    const session = readSession(join(installRoot, "run"), team, agent);
    if (session.state !== "present") {
      saveOwnSeat({ seat, state: "unaddressable", reason: session.reason ?? "role_session_missing" });
      return;
    }
    const record = session.record;
    if (record.team !== team || record.agent !== agent) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: "role_session_identity_mismatch" });
      return;
    }
    if (record.type !== "codex") {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: "role_session_type_mismatch" });
      return;
    }
    const runtime = db.prepare('SELECT codex_path, node_path FROM meta').get();
    let queueExecutable = executable ?? runtime?.codex_path;
    const queueEnv = { ...env, PATH: [runtime?.node_path ? dirname(runtime.node_path) : '', queueExecutable && isAbsolute(queueExecutable) ? dirname(queueExecutable) : '', env.PATH ?? ''].filter(Boolean).join(delimiter) };
    if (hostPlatform === "win32") {
      const gate = windowsGate({ executable: queueExecutable, env: queueEnv });
      if (gate.state !== "ok") {
        saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: gate.reason });
        return;
      }
      queueExecutable = gate.executable;
    }
    try {
      if (!isAbsolute(queueExecutable ?? '')) throw new Error('not_absolute');
      if (!statSync(queueExecutable).isFile()) throw new Error('not_file');
      accessSync(queueExecutable, constants.X_OK);
    } catch {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: 'blocked', reason: 'codex_executable_unavailable:run_agmsg_daemon_enable' });
      return;
    }
    let driver;
    try {
      driver = readDriver(paths.configPath);
    } catch (error) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: `storage_config_unreadable:${error.message}` });
      return;
    }
    if (driver.state !== "ok") {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: driver.reason });
      return;
    }
    if (driver.driver !== "sqlite") {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: "storage_driver_unsupported" });
      return;
    }
    const projects = registeredProjects;
    if (projects.length === 0 || !projects.some((project) => projectContains(project, record.project))) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: "role_session_project_mismatch" });
      return;
    }
    // A project that chose something other than agmsgd gets no new notices.
    const optedOut = optedOutOfAgmsgd(installRoot, "codex", record.project);
    if (optedOut) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "unaddressable", reason: `delivery_chosen_${optedOut}` });
      return;
    }
    let storePath;
    try {
      storePath = messageStorePath({ storageDir: paths.storageDir, team, teamConfig });
    } catch (error) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: `message_store_path_unreadable:${error.message}` });
      return;
    }
    let store;
    try {
      store = openStore(storePath);
    } catch (error) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: `message_store_unreadable:${error.message}` });
      return;
    }

    let snapshot;
    try {
      snapshot = readSnapshot(store, team, agent, latestNotifiedCursor(db, seat));
    } catch (error) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason: `message_store_unreadable:${error.message}` });
      return;
    } finally {
      try { store.close(); } catch { /* keep the read result */ }
    }

    const nonce = newNonce();
    // The queue CLI owns thread classification; no rollout/queue DB read gates
    // acceptance or the next unread snapshot.
    const classification = classifyCodexSeat({ roleSession: record, bridgeState: "stopped" });
    if (classification.state !== "addressable") {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: classification.state, reason: classification.reason });
      return;
    }
    if (blockedCodexHomes.has(homeKey(record.codex_home))) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "addressable", reason: "shared_codex_home_queue_pending" });
      return;
    }
    if (!snapshot.unread || stopped) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "addressable", reason: bridge.reason });
      return;
    }

    let id;
    try {
      id = createPending(db, { seat, codexHome: record.codex_home, thread: record.thread,
        upTo: snapshot.upTo, nonce, expectedOpGen, writerDeadlineMs: timeoutMs + QUEUE_KILL_GRACE_MS }, now);
    } catch (error) {
      if (error.message !== "daemon_intent_changed" && error.message !== "seat_already_pending") throw error;
      return;
    }

    if (id === undefined) {
      saveSeat(book, { seat, thread: record.thread, codexHome: record.codex_home, state: "addressable", reason: bridge.reason });
      return;
    }

    const controller = new AbortController();
    activeController = controller;
    let result;
    try {
      result = await queue({
        executable: queueExecutable,
        env: queueEnv,
        codexHome: record.codex_home,
        thread: record.thread,
        message: inboxNudge(nonce),
        timeoutMs,
        signal: pollSignal() ?? activeController.signal,
        onChildStart: (pid) => recordChildStart(db, id, pid, captureGroup, log),
      });
    } finally {
      if (activeController === controller) activeController = null;
    }
    recordChildResult(db, id, result, now() + NOTICE_HOLD_MS);
    if (result.kind === "failed" && result.started === false) {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "addressable", reason: result.reason });
      return;
    }
    // recordChildResult persisted the receipt atomically with the result. A
    // pending writer reserves CODEX_HOME, but its snapshot is already notified.
    const child = pendingObservation(readPending(db, seat), now, observeGroup, timeoutMs, pendingAges);
    if (child.state !== "pending") setQueueState(db, id, child.state, child.reason);
    if (child.childrenUnresolved) blockedCodexHomes.add(homeKey(record.codex_home));
    if (result.kind === "archived" || result.kind === "no_rollout") {
      const reason = result.kind === "archived" ? "thread_archived" : "codex_home_mismatch";
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "blocked", reason });
      return;
    }

    if (result.kind === "queued") {
      saveOwnSeat({ seat, thread: record.thread, codexHome: record.codex_home, state: "addressable", reason: child.state === "expired" || child.childrenUnresolved ? child.reason : bridge.reason });
      return;
    }
    saveOwnSeat({
      seat,
      thread: record.thread,
      codexHome: record.codex_home,
      state: "addressable",
      reason: `queue_${result.kind}:${result.reason ?? "unknown"}`,
    });
  }

  // A team whose roster entry is unusable is skipped alone. Its reason is kept
  // as a team-level row (agent "") so `agmsg daemon status` shows it, and logged
  // only when it first appears or changes.
  function recordSkippedTeams(skipped) {
    const current = new Map(skipped.map(({ team, reason }) => [team, reason]));
    for (const [team, reason] of current) {
      if (rosterReasons.get(team) === reason) continue;
      log(`channel: Codex roster for team ${team} skipped (${reason})`);
      saveSeat(book, { seat: seatKey(team, ""), state: "blocked", reason });
    }
    // A team-level row goes once its team is readable again.
    for (const seat of book.keys()) {
      let parsed;
      try { parsed = JSON.parse(seat); } catch { continue; }
      if (Array.isArray(parsed) && parsed[1] === "" && !current.has(parsed[0])) {
        assertPollActive();
        book.delete(seat);
      }
    }
    rosterReasons = current;
  }

  async function pollOnce({ signal } = {}) {
    if (stopped) return;
    if (activePoll && !activePollSignal?.aborted) return activePoll;
    activePollSignal = pollSignal() ?? signal;
    const operation = (async () => {
      const roster = listSeats(join(installRoot, "teams"));
      if (roster.state !== "ok") {
        log(`channel: Codex roster unavailable (${roster.reason})`);
        return;
      }
      const paths = storagePaths(installRoot, env);
      const blockedCodexHomes = new Set();
      const pendingRows = db.prepare("SELECT id, codex_home, queue_item_id, children, created_at FROM beta_codex_queue WHERE state='pending'").all();
      const activeIds = new Set(pendingRows.map(row => row.id));
      for (const id of pendingAges.keys()) if (!activeIds.has(id)) pendingAges.delete(id);
      for (const row of pendingRows) {
        if (pendingObservation(row, now, observeGroup, timeoutMs, pendingAges).childrenUnresolved && row.codex_home) blockedCodexHomes.add(homeKey(row.codex_home));
      }
      recordSkippedTeams(roster.skipped ?? []);
      const seats = [...roster.seats];
      const registeredKeys = new Set(seats.map(({ team, agent }) => seatKey(team, agent)));
      for (const { team } of roster.skipped ?? []) registeredKeys.add(seatKey(team, ""));
      const unsettledSeats = pendingSeats(db);
      const pendingKeys = new Set(unsettledSeats.map(({ team, agent }) => seatKey(team, agent)));
      for (const { team, agent } of unsettledSeats) {
        const key = seatKey(team, agent);
        if (!registeredKeys.has(key)) seats.push({ team, agent, teamConfig: null, registered: false });
      }
      const knownKeys = new Set([...registeredKeys, ...pendingKeys]);
      const skippedTeams = new Set((roster.skipped ?? []).map(({ team }) => team));
      for (const key of book.keys()) {
        if (!knownKeys.has(key)) {
          // Logged once, then dropped: a renamed or departed seat is not kept as a
          // stale row under its old name until agmsgd restarts (#2050).
          seatPoller.changeState(key, () => saveSeat(book, { seat: key, state: "unaddressable", reason: "seat_registration_missing" }));
          book.delete(key);
          // Its down record goes too, or doctor keeps naming a seat that no
          // longer exists. A team whose roster could not be read keeps its
          // seats' records: they may well still be there.
          const [team, agent] = JSON.parse(key);
          if (agent && !skippedTeams.has(team)) seatGone(team, agent);
        }
      }
      // Sequential processing also serializes codex queue writes that share a
      // CODEX_HOME, avoiding Codex's measured concurrent-write loss.
      // Continue after an interrupted seat so repeated cycle deadlines cannot
      // starve the tail of a large roster.
      const start = seats.findIndex(seat => seatKey(seat.team, seat.agent) === resumeAfter) + 1;
      const ordered = [...seats.slice(start), ...seats.slice(0, start)];
      for (const seat of ordered) {
        if (stopped || pollSignal()?.aborted || signal?.aborted) break;
        resumeAfter = seatKey(seat.team, seat.agent);
        try {
          await seatPoller.poll(seat, () => pollSeat(seat, paths, blockedCodexHomes));
        } catch (error) {
          if (pollSignal()?.aborted || signal?.aborted) break;
          log(`channel: Codex seat ${seat.team}/${seat.agent} could not be checked (${error.message})`);
        }
      }
      book.pollFinished();
    })().finally(() => { if (activePoll === operation) activePoll = null; });
    activePoll = operation;
    return operation;
  }

  return {
    name: 'codex',
    seatKind: 'codex',
    acknowledgeNotice,
    seats: () => book.snapshot(),
    reportTimeout: seatPoller.reportTimeout,
    pollOnce,
    async stop() {
      stopped = true;
      seatPoller.cancel();
      activeController?.abort();
      await activePoll;
    },
  };
}
