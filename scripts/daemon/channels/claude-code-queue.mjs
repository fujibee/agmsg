// Polls the existing message stores and nudges registered Claude Code seats
// through their own cross-session-messaging socket. It never writes message
// data or read cursors. Mirrors codex-queue.mjs's shape; see
// memory/design/2026-09-22-agmsgd-arch-8-delivery-driver.md §12/§12.1 and
// memory/design/2026-10-05-cross-session-messaging-socket-measurement.md for
// the measurements this channel's gates come from.
//
// No CLI child process or transcript confirmation is needed: a completed
// socket write advances this seat's notification cursor.

import { createSeatBook } from "../seat-book.mjs";
import { assertPollActive, pollSignal, SEAT_DEADLINE_MS } from '../poll-deadline.mjs';
import { createSeatPoller } from '../seat-poll.mjs';
import { homedir } from "node:os";
import { join } from "node:path";
import { logLine } from "../log.mjs";
import { optedOutOfAgmsgd } from "./delivery-choice.mjs";
import { withImmediateTransaction } from "../db.mjs";
import { createNoticeHolds, validNoticeAck } from "./notice-hold.mjs";
import {
  messageStorePath,
  openMessageStore,
  readStorageDriver,
  readUnreadSnapshot,
} from "./codex-queue-store.mjs";
import { blockedRecovery, projectContains, seatKey } from "./codex-queue.mjs";
import { findSessionSocket, pidAlive } from "./claude-code-sessions.mjs";
import { downNoticeClear, downNoticeKey, downNoticeSet } from "../down-notice.mjs";
import {
  listClaudeCodeRegistrations,
  readClaudeRoleSession,
} from "./claude-code-queue-store.mjs";
import {
  checkSocketOwnership,
  inboxNudge,
  newNonce,
  resolveTranscriptPath,
  sendClaudeCodeMessage,
  latestPermissionMode,
  nativePath,
} from "./claude-code-queue-io.mjs";

const SEND_TIMEOUT_MS = 5_000;
const NOTICE_HOLD_MS = 180_000;
// A live seat that stays unaddressable this long gets a down record (#1910).
const DOWN_AFTER_MS = 10 * 60 * 1000;
// A seat whose socket is gone is looked up again at most this often.
const LOOKUP_EVERY_MS = 60 * 1000;

function registrationProjects(teamConfig, agent) {
  const registrations = teamConfig?.agents?.[agent]?.registrations;
  return Array.isArray(registrations)
    ? registrations.filter((item) => item?.type === "claude-code").map((item) => item.project).filter((value) => typeof value === "string" && value)
    : [];
}

// Keep the existing schema enum: confirmed now means the socket write completed.
function latestNotifiedCursor(db, seat) {
  const row = db.prepare(`
    SELECT up_to FROM beta_claude_queue WHERE seat = ? AND state = 'confirmed'
    ORDER BY id DESC LIMIT 1
  `).get(seat);
  return row?.up_to ?? "";
}

function saveSeat(book, { seat, messagingSocket = null, state, reason = "" }) {
  assertPollActive();
  book.set(seat, { messagingSocket, state, reason });
}

function setQueueState(db, id, state, finishNotice) {
  assertPollActive();
  withImmediateTransaction(db, () => {
    const updated = db.prepare("UPDATE beta_claude_queue SET state = ? WHERE id = ? AND state = 'pending'").run(state, id);
    if (updated.changes === 1) finishNotice();
  });
}

function createSendAttempt(db, { seat, messagingSocket, transcriptPath, transcriptPos, upTo, nonce, triedModes, expectedOpGen }, now, reserveNotice) {
  assertPollActive();
  let rowId;
  withImmediateTransaction(db, () => {
    const intent = db.prepare("SELECT desired, op_gen FROM daemon_intent").get();
    if (intent?.desired !== "on" || intent.op_gen !== expectedOpGen) {
      throw new Error("daemon_intent_changed");
    }
    const startedAt = now();
    if (!reserveNotice(startedAt)) return;
    // Old confirmation-gated rows never block a new attempt after upgrade.
    db.prepare("UPDATE beta_claude_queue SET state = 'expired' WHERE seat = ? AND state = 'pending'").run(seat);
    const result = db.prepare(`
      INSERT INTO beta_claude_queue (seat, messaging_socket, transcript_path, transcript_pos, up_to, nonce, state, created_at, tried_modes)
      VALUES (?, ?, ?, ?, ?, ?, 'pending', ?, ?)
    `).run(seat, messagingSocket, transcriptPath, transcriptPos, upTo, nonce, new Date(startedAt).toISOString(), triedModes.join(","));
    rowId = Number(result.lastInsertRowid);
  });
  return rowId;
}

function noticeDestination(record) {
  // A discovered pipe can change while the recorded session stays the same.
  return JSON.stringify([record.session, record.claude_config_dir, record.messaging_socket]);
}

function storagePaths(installRoot, env) {
  return {
    storageDir: env.AGMSG_STORAGE_PATH || join(installRoot, "db"),
    configPath: env.AGMSG_CONFIG || join(homedir(), ".agents", "agmsg", "config.json"),
  };
}

export function createClaudeCodeQueueChannel({
  db,
  installRoot,
  expectedOpGen,
  env = process.env,
  seatDeadlineMs = SEAT_DEADLINE_MS,
  timeoutMs = SEND_TIMEOUT_MS,
  now = Date.now,
  log = (message) => logLine(installRoot, message),
  listSeats = listClaudeCodeRegistrations,
  readSession = readClaudeRoleSession,
  readDriver = readStorageDriver,
  openStore = openMessageStore,
  readSnapshot = readUnreadSnapshot,
  send = sendClaudeCodeMessage,
  socketAlive = checkSocketOwnership,
  hostPlatform = process.platform,
  readMode = latestPermissionMode,
  transcriptPathOf = resolveTranscriptPath,
  lookupSession = findSessionSocket,
  alive = pidAlive,
  downAfterMs = DOWN_AFTER_MS,
  downSet = (key, state, reason, recovery) => downNoticeSet(installRoot, key, state, reason, recovery, now),
  downClear = (key) => downNoticeClear(installRoot, key),
}) {
  let stopped = false;
  const book = createSeatBook(now);
  let rosterReasons = new Map();
  let activePoll = null;
  let activePollSignal;
  let resumeAfter;
  // Per seat: the socket found in Claude Code's sessions file, when the record's
  // own path is gone; and since when the seat could not be reached.
  const found = new Map();
  const lastLookup = new Map();
  // Windows only: named pipes whose connect returned ENOENT, per seat, and
  // when. The preflight cannot see a pipe without connecting to it, so without
  // this a gone pipe looked present on every poll: a send attempt was created
  // and failed every few seconds, and the sessions-file lookup below never
  // ran. The mark lasts LOOKUP_EVERY_MS, the lookup's own interval, so the
  // same pipe is dialed again at most once a minute and a pipe that comes back
  // under the same name is used again within a minute even when the sessions
  // file cannot be read. A new record path, or the sessions file listing the
  // name, clears it at once.
  const gonePipes = new Map();
  const checkSocket = (seat, path) => {
    const at = hostPlatform === "win32" ? gonePipes.get(seat)?.paths.get(path) : undefined;
    if (at !== undefined && now() - at < LOOKUP_EVERY_MS) {
      return { state: "unreadable", reason: "messaging_socket_missing" };
    }
    return socketAlive(path);
  };
  const markPipeGone = (seat, recordPath, path) => {
    if (hostPlatform !== "win32" || !path) return;
    let entry = gonePipes.get(seat);
    if (!entry || entry.recordPath !== recordPath) {
      entry = { recordPath, paths: new Map() };
      gonePipes.set(seat, entry);
    }
    entry.paths.set(path, now());
  };
  const unreachable = new Map();
  const downKept = new Set();
  const clearedOnce = new Set();

  const downKeyOf = (team, agent) => downNoticeKey("agmsgd.seat", `${team}/${agent}`);

  // Reached again, or never was a live seat: no record, and the clock restarts.
  function seatReachable(team, agent) {
    const seat = seatKey(team, agent);
    unreachable.delete(seat);
    // Once per daemon life even when this process wrote none: a record left by
    // an earlier agmsgd must go once the seat answers.
    // A clear that failed keeps its retry state for the next healthy poll.
    if (downKept.has(seat) || !clearedOnce.has(seat)) {
      if (downClear(downKeyOf(team, agent)) !== false) {
        downKept.delete(seat);
        clearedOnce.add(seat);
      }
    }
  }

  // A live session whose socket cannot be reached: after downAfterMs a record
  // that doctor and session start show. `degraded` when the sessions source
  // could not even say whether the session is alive.
  function seatUnreachable(team, agent, state, reason, recovery = `run /agmsg actas ${agent} in that session`) {
    const seat = seatKey(team, agent);
    const first = unreachable.get(seat) ?? now();
    unreachable.set(seat, first);
    if (now() - first < downAfterMs) return;
    if (downSet(downKeyOf(team, agent), state, `agmsgd cannot reach ${agent}@${team} (${reason}); messages are stored but not delivered`, recovery)) downKept.add(seat);
  }

  // The session is over (or was never live): not down, and no stale record.
  function seatEnded(team, agent) {
    const seat = seatKey(team, agent);
    unreachable.delete(seat);
    downKept.delete(seat);
    downClear(downKeyOf(team, agent));
  }
  const seatPoller = createSeatPoller({
    db, book, installRoot, channel: 'claude-code', log, timeoutMs: seatDeadlineMs,
    saveTimeout: (seat, reason) => saveSeat(book, { seat, state: 'blocked', reason }),
  });

  const notices = createNoticeHolds(db, "claude-code");

  function acknowledgeNotice({ team, agent, nonce }) {
    if (stopped || !validNoticeAck({ team, agent, nonce })) return false;
    const session = readSession(join(installRoot, "run"), team, agent);
    if (session.state !== "present") return false;
    const record = session.record;
    if (record.type !== "claude-code" || record.team !== team || record.agent !== agent) return false;
    return notices.acknowledge(seatKey(team, agent), noticeDestination(record), nonce);
  }

  async function pollSeat(registration, paths) {
    const { team, agent, teamConfig } = registration;
    const seat = seatKey(team, agent);
    // A seat agmsgd will not deliver to: saved for daemon status, and after
    // downAfterMs the same down record a missing destination gets (#2095), so
    // doctor, the seat's session start and every sender say so with the
    // recovery. Saved only, a project mismatch left a seat silent for 17 days.
    const blockSeat = (fields) => {
      saveSeat(book, { seat, ...fields, state: "blocked" });
      seatUnreachable(team, agent, "down", fields.reason, blockedRecovery(agent, fields.reason, installRoot));
    };
    // A project that chose something other than agmsgd gets no nudges.
    const chosen = readSession(join(installRoot, "run"), team, agent);
    const optedOut = chosen.state === "present" && chosen.record.type === "claude-code"
      ? optedOutOfAgmsgd(installRoot, "claude-code", chosen.record.project)
      : "";
    if (optedOut) {
      // Not agmsgd's to deliver: a down record an earlier poll wrote goes.
      seatReachable(team, agent);
      saveSeat(book, { seat, messagingSocket: chosen.record.messaging_socket, state: "unaddressable", reason: `delivery_chosen_${optedOut}` });
      return;
    }
    const session = readSession(join(installRoot, "run"), team, agent);
    if (session.state !== "present") {
      // No session: nothing is blocked any more, so a down record an earlier
      // poll wrote (a mismatch, say) goes with it.
      seatReachable(team, agent);
      saveSeat(book, { seat, state: "unaddressable", reason: session.reason ?? "role_session_missing" });
      return;
    }
    const record = session.record;
    if (record.team !== team || record.agent !== agent) {
      blockSeat({ reason: "role_session_identity_mismatch" });
      return;
    }
    if (record.type !== "claude-code") {
      blockSeat({ reason: "role_session_type_mismatch" });
      return;
    }
    if (record.messaging_blocked) {
      saveSeat(book, { seat, state: "unaddressable", reason: record.messaging_blocked });
      return;
    }
    if (!record.messaging_socket) {
      saveSeat(book, { seat, state: "unaddressable", reason: "messaging_destination_missing" });
      // The seat was joined or named, but no session ever recorded where to
      // reach it. Logged only, this stayed silent for days (#2095): after
      // downAfterMs it gets the same down record as a seat whose socket went
      // away, so doctor, session start and senders see it with the recovery.
      seatUnreachable(team, agent, "down", "messaging_destination_missing");
      return;
    }
    const registeredProjects = registrationProjects(teamConfig, agent);
    if (registeredProjects.length === 0 || !registeredProjects.some((project) => projectContains(project, record.project))) {
      blockSeat({ messagingSocket: record.messaging_socket, reason: "role_session_project_mismatch" });
      return;
    }
    let driver;
    try {
      driver = readDriver(paths.configPath);
    } catch (error) {
      blockSeat({ messagingSocket: record.messaging_socket, reason: `storage_config_unreadable:${error.message}` });
      return;
    }
    if (driver.state !== "ok") {
      blockSeat({ messagingSocket: record.messaging_socket, reason: driver.reason });
      return;
    }
    if (driver.driver !== "sqlite") {
      blockSeat({ messagingSocket: record.messaging_socket, reason: "storage_driver_unsupported" });
      return;
    }
    let storePath;
    try {
      storePath = messageStorePath({ storageDir: paths.storageDir, team, teamConfig });
    } catch (error) {
      blockSeat({ messagingSocket: record.messaging_socket, reason: `message_store_path_unreadable:${error.message}` });
      return;
    }
    let store;
    try {
      store = openStore(storePath);
    } catch (error) {
      blockSeat({ messagingSocket: record.messaging_socket, reason: `message_store_unreadable:${error.message}` });
      return;
    }
    let snapshot;
    try {
      snapshot = readSnapshot(store, team, agent, latestNotifiedCursor(db, seat));
    } catch (error) {
      blockSeat({ messagingSocket: record.messaging_socket, reason: `message_store_unreadable:${error.message}` });
      return;
    } finally {
      try { store.close(); } catch { /* keep the read result */ }
    }
    // Check every poll, including idle seats. A socket recreated at the same
    // path is eligible immediately; there is no persistent absence cache. On
    // Windows a pipe that answered ENOENT waits out one lookup interval first
    // (gonePipes above).
    // The record's path is primary. When it is gone, the socket of the session's
    // live process in Claude Code's own sessions file is the second source (#1910);
    // it is used only when the process and its start time match, and it is never
    // written into the record.
    let socketPath = record.messaging_socket;
    let source = "";
    if (gonePipes.has(seat) && gonePipes.get(seat).recordPath !== record.messaging_socket) gonePipes.delete(seat);
    let socketCheck = checkSocket(seat, socketPath);
    let lookupState = "";
    let lookupReason = "";
    if (socketCheck.reason === "messaging_socket_missing") {
      // Both caches belong to the destination the record names now: a new
      // session or config dir starts from a fresh lookup.
      const identity = `${record.claude_config_dir ?? ""}\u0000${record.session ?? ""}`;
      if (found.get(seat)?.identity !== identity) found.delete(seat);
      if (lastLookup.get(seat)?.identity !== identity) lastLookup.delete(seat);
      const cached = found.get(seat);
      const cachedAlive = cached ? alive(cached.pid) : false;
      if (cached && cachedAlive === true && checkSocket(seat, cached.socket).state === "ok") {
        socketPath = cached.socket; source = "socket_from_sessions_file"; socketCheck = { state: "ok" };
      } else if (cached && cachedAlive === null) {
        // The pid check failed: keep the cache, and do not call the session ended or down.
        lookupState = "unknown"; lookupReason = "session_pid_unreadable";
      } else {
        found.delete(seat);
        const before = lastLookup.get(seat);
        if (!before || now() - before.at >= LOOKUP_EVERY_MS) {
          let result;
          try {
            result = await lookupSession({ configDir: nativePath(record.claude_config_dir, hostPlatform), sessionId: record.session, platform: hostPlatform });
          } catch (error) {
            result = { state: "unknown", reason: `sessions_lookup_failed:${error?.code ?? error?.message ?? error}` };
          }
          lookupState = result.state;
          lookupReason = result.reason ?? "";
          lastLookup.set(seat, { at: now(), state: lookupState, reason: lookupReason, identity });
          // The sessions file names the pipe the live process has now: that
          // outranks an earlier ENOENT on the same name.
          if (result.state === "found") gonePipes.get(seat)?.paths.delete(result.socket);
          if (result.state === "found" && checkSocket(seat, result.socket).state === "ok") {
            found.set(seat, { socket: result.socket, pid: result.pid, identity });
            socketPath = result.socket; source = "socket_from_sessions_file"; socketCheck = { state: "ok" };
          } else if (result.state === "found") {
            lookupState = "unreachable"; lookupReason = "sessions_file_socket_missing";
            lastLookup.set(seat, { at: now(), state: lookupState, reason: lookupReason, identity });
          }
        } else {
          // A socket found earlier that no longer answers: reachable by nobody.
          lookupState = before.state === "found" ? "unreachable" : before.state;
          lookupReason = before.state === "found" ? "sessions_file_socket_missing" : before.reason;
        }
      }
    }
    if (socketCheck.reason === "messaging_socket_missing") {
      if (lookupState === "ended") {
        seatEnded(team, agent);
        saveSeat(book, { seat, messagingSocket: record.messaging_socket, state: "unaddressable", reason: "session_ended" });
        return;
      }
      if (lookupState === "unreachable") seatUnreachable(team, agent, "down", lookupReason);
      else if (lookupState === "unknown") seatUnreachable(team, agent, "degraded", lookupReason || "sessions_source_unknown");
      saveSeat(book, { seat, messagingSocket: record.messaging_socket, state: "unaddressable", reason: "messaging_socket_missing" });
      return;
    }
    if (socketCheck.state !== "ok") {
      blockSeat({ messagingSocket: record.messaging_socket, reason: socketCheck.reason ?? "messaging_socket_unreadable" });
      return;
    }
    seatReachable(team, agent);
    if (!snapshot.unread || stopped) {
      saveSeat(book, { seat, messagingSocket: socketPath, state: "addressable", reason: source });
      return;
    }

    // Preserve the existing wire-mode hint, but never wait for or require a
    // transcript. This bounded best-effort read is not delivery confirmation.
    let mode = "plain";
    let transcriptPath = "";
    try {
      if (record.claude_config_dir && record.session) {
        transcriptPath = transcriptPathOf(record.claude_config_dir, record.project, record.session, hostPlatform) || "";
        if (transcriptPath && readMode(transcriptPath) === "bypassPermissions") mode = "bypass";
      }
    } catch { /* unavailable mode metadata must not prevent a socket send */ }
    const nonce = newNonce();
    let id;
    try {
      id = createSendAttempt(db, { seat, messagingSocket: socketPath, transcriptPath, transcriptPos: null, upTo: snapshot.upTo, nonce, triedModes: [mode], expectedOpGen }, now,
        startedAt => notices.reserve(seat, noticeDestination(record), nonce, startedAt, timeoutMs));
    } catch (error) {
      if (error.message !== "daemon_intent_changed") throw error;
      return;
    }

    if (id === undefined) {
      saveSeat(book, { seat, messagingSocket: socketPath, state: "addressable", reason: source });
      return;
    }

    let result;
    try {
      result = await send({ socketPath, nonce, body: inboxNudge(nonce), token: record.messaging_token, fromMode: mode === "bypass" ? "bypass" : "", timeoutMs });
    } catch (error) {
      result = { state: "failed", reason: `send_error:${error?.code ?? error?.message ?? String(error)}` };
    }
    if (result.state !== "sent") {
      // Explicit pre-write failures can retry. A timeout or failed write may
      // have reached the receiver, so keep a bounded hold in those cases.
      const refused = result.reason === "connect_failed" || result.reason === "socket_error:ENOENT" ||
        result.reason === "socket_error:ECONNREFUSED" || result.reason?.startsWith("messaging_socket_");
      setQueueState(db, id, "expired", () => notices.finish(seat, nonce, refused ? null : now() + NOTICE_HOLD_MS));
      if (result.reason === "socket_error:ENOENT" || result.reason === "messaging_socket_missing") {
        markPipeGone(seat, record.messaging_socket, socketPath);
        if (socketPath !== record.messaging_socket) found.delete(seat);
        saveSeat(book, { seat, messagingSocket: record.messaging_socket, state: "unaddressable", reason: "messaging_socket_missing" });
      } else {
        saveSeat(book, { seat, messagingSocket: record.messaging_socket, state: "blocked", reason: `send_failed:${result.reason}` });
      }
      return;
    }
    // Keep the successful socket write as the notified cursor. The separate
    // hold ends on acknowledgement or expiry, without watching transcripts.
    setQueueState(db, id, "confirmed", () => notices.finish(seat, nonce, now() + NOTICE_HOLD_MS));
    saveSeat(book, { seat, messagingSocket: socketPath, state: "addressable", reason: source });
  }

  // A team whose roster entry is unusable is skipped alone. Its reason is kept
  // as a team-level row (agent "") so `agmsg daemon status` shows it, and logged
  // only when it first appears or changes.
  function recordSkippedTeams(skipped) {
    const current = new Map(skipped.map(({ team, reason }) => [team, reason]));
    for (const [team, reason] of current) {
      if (rosterReasons.get(team) === reason) continue;
      log(`channel: Claude Code roster for team ${team} skipped (${reason})`);
      saveSeat(book, { seat: seatKey(team, ""), state: "unaddressable", reason });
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
        log(`channel: Claude Code roster unavailable (${roster.reason})`);
        return;
      }
      const paths = storagePaths(installRoot, env);
      recordSkippedTeams(roster.skipped ?? []);
      const seats = [...roster.seats];
      const registeredKeys = new Set(seats.map(({ team, agent }) => seatKey(team, agent)));
      for (const { team } of roster.skipped ?? []) registeredKeys.add(seatKey(team, ""));
      const skippedTeams = new Set((roster.skipped ?? []).map(({ team }) => team));
      for (const key of book.keys()) {
        if (!registeredKeys.has(key)) {
          // Logged once, then dropped: a renamed or departed seat is not kept as a
          // stale row under its old name until agmsgd restarts (#2050).
          seatPoller.changeState(key, () => saveSeat(book, { seat: key, state: "unaddressable", reason: "seat_registration_missing" }));
          book.delete(key);
          // Its down record goes too, or doctor keeps naming a seat that no
          // longer exists. A team whose roster could not be read keeps its
          // seats' records: they may well still be there.
          const [team, agent] = JSON.parse(key);
          if (agent && !skippedTeams.has(team)) seatEnded(team, agent);
        }
      }
      // Continue after an interrupted seat so repeated cycle deadlines cannot
      // starve the tail of a large roster.
      const start = seats.findIndex(seat => seatKey(seat.team, seat.agent) === resumeAfter) + 1;
      const ordered = [...seats.slice(start), ...seats.slice(0, start)];
      for (const seat of ordered) {
        if (stopped || pollSignal()?.aborted || signal?.aborted) break;
        resumeAfter = seatKey(seat.team, seat.agent);
        try {
          await seatPoller.poll(seat, () => pollSeat(seat, paths));
        } catch (error) {
          if (pollSignal()?.aborted || signal?.aborted) break;
          log(`channel: Claude Code seat ${seat.team}/${seat.agent} could not be checked (${error.message})`);
        }
      }
      book.pollFinished();
    })().finally(() => { if (activePoll === operation) activePoll = null; });
    activePoll = operation;
    return operation;
  }

  return {
    name: 'claude-code',
    reportTimeout: seatPoller.reportTimeout,
    seatKind: 'claude_code',
    acknowledgeNotice,
    seats: () => book.snapshot(),
    pollOnce,
    async stop() {
      stopped = true;
      seatPoller.cancel();
      await activePoll;
    },
  };
}
