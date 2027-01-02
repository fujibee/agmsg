// The agent `check` request: "is there anything unread for this member,
// right now". Answers the full typed response object a `wait` (agent-wait.mjs)
// also expects back from its injected `check(team, member, {startedAfter, signal})`,
// matching memory/design/2026-12-24-agent-agmsgd-interface.md section 3-4:
// {type: "messages", checked_at, more, delivery, messages: [...]} |
// {type: "nothing", checked_at} |
// {type: "could_not_check", reason, last_checked_at?}.
//
// Sqlite only, for now -- the same boundary codex-queue.mjs already draws for
// its own, unrelated read of this same store (a jsonl-configured team gets
// `storage_driver_unsupported` there). A message's body is read as its raw
// bytes (CAST AS BLOB, not TEXT -- sqlite's TEXT affinity round-trips
// through node:sqlite's UTF-8 decode and silently turns an invalid byte
// into U+FFFD) and sent back untouched when it is valid UTF-8, or as
// body_b64 otherwise: body bytes pass through, never replaced (see
// 2026-11-08-body-bytes-pass-through-workarounds-scoped). Encrypted and
// plaintext teams take the same path -- this file never decrypts anything.
//
// `startedAfter` is NOT a SQL filter here. A wait's repeated `check` calls
// each open a fresh, tip-consistent read transaction (see readUnreadSnapshot's
// own comment) -- every call sees every commit that landed before it started,
// which already satisfies "a check that began after the question covers
// everything since then" for a team with no server. It is kept in the
// signature because agent-wait.mjs's contract requires it; a future backend
// that cannot take a tip-consistent snapshot this cheaply may need to use it
// as a real filter.
//
// NOT YET DONE: design doc section 4 rule 1 requires that for a CONNECTED
// team (one with a remote binding -- see sync-supervisor.mjs's
// listConnectedTeams), the server check must begin after the question and
// cover the current holder generation, every page and decryption of every
// candidate -- a heartbeat or an earlier check finishing mid-wait does not
// count. This file does not yet draw that distinction: every team is
// answered from the local store alone, so an offline/stalled connected team
// with an empty local cache can answer `nothing` when the server actually
// holds something unfetched. Flagged for a product decision rather than
// guessed at here -- it needs the sync engine's own
// on-demand-fetch-and-await-completion path, not a local change to this file.
//
// `signal`, also required by that contract, has nothing to abort here: a
// single sqlite read with a 1s busy_timeout does not run long enough to need
// cancellation. Accepted and ignored, not wired to anything that would make
// an aborted read look like "nothing".

import { randomUUID } from "node:crypto";
import { readStorageDriver, openMessageStore } from "./channels/codex-queue-store.mjs";
import { resolveSqliteMessageStorePath } from "./agent-store.mjs";

function bad(reason) {
  return { type: "error", reason };
}

function isoNow() {
  return new Date().toISOString();
}

// Keeps the response comfortably under control.mjs's 1 MiB MAX_FRAME_BYTES:
// writeLine() silently destroys the socket over that line, which for a wait
// would otherwise repeat on every retry until something else drains the
// backlog. The margin covers the envelope (checked_at/more/delivery/ids'
// own JSON punctuation), not just the messages array.
const RESPONSE_BUDGET_BYTES = 900 * 1024;

function encodeBody(buf) {
  const asString = buf.toString("utf8");
  if (Buffer.from(asString, "utf8").equals(buf)) return { body: asString };
  return { body_b64: buf.toString("base64") };
}

// Selects the actual unread rows for `team`/`member`, mirroring
// readUnreadSnapshot's WHERE clauses (same event-log-vs-legacy union, same
// read-cursor and message_read exclusions) but returning the rows a `check`
// response carries instead of a bare boolean. One read transaction, so the
// event-log and legacy halves never disagree about which tip they are
// comparing against. Ordered by `at` like storage_list_unread's own `ts`
// ordering; on an exact tie this puts event rows before legacy ones, where
// storage_list_unread's src/ord tie-break puts legacy (src 0) first -- the
// two do NOT match on a same-second tie, only on distinct timestamps.
function readUnreadRows(db, team, member) {
  db.exec("BEGIN;");
  try {
    const tables = db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name IN ('events','messages','read_cursors')").all();
    if (tables.length === 0) {
      db.exec("COMMIT;");
      return [];
    }
    const eventRows = db.prepare(`
      SELECT e.id AS id, e.from_agent AS from_agent, CAST(e.body AS BLOB) AS body, e.at AS at
      FROM events e
      WHERE e.type='message_sent' AND e.team=? AND e.to_agent=?
        AND e.seq>COALESCE((SELECT local_position FROM read_cursors WHERE team=? AND agent=?), 0)
        AND NOT EXISTS (SELECT 1 FROM events r WHERE r.type='message_read' AND r.team=e.team AND r.agent=? AND r.msg_id=e.id)
      ORDER BY e.at ASC, e.seq ASC
    `).all(team, member, team, member, member);
    const legacyRows = db.prepare(`
      SELECT CAST(m.id AS TEXT) AS id, m.from_agent AS from_agent, CAST(m.body AS BLOB) AS body, m.created_at AS at
      FROM messages m
      WHERE m.team=? AND m.to_agent=? AND m.read_at IS NULL
        AND NOT EXISTS (SELECT 1 FROM events r WHERE r.type='message_read' AND r.team=m.team AND r.agent=? AND r.msg_id=CAST(m.id AS TEXT))
        AND NOT EXISTS (SELECT 1 FROM events e2 WHERE e2.legacy_id=m.id AND e2.seq>0)
      ORDER BY m.created_at ASC, m.id ASC
    `).all(team, member, member);
    db.exec("COMMIT;");
    return [...eventRows, ...legacyRows]
      .sort((a, b) => (a.at < b.at ? -1 : a.at > b.at ? 1 : 0))
      .map((row) => ({ id: row.id, from: row.from_agent, body: Buffer.from(row.body), at: row.at }));
  } catch (error) {
    try { db.exec("ROLLBACK;"); } catch { /* keep the observation error */ }
    throw error;
  }
}

// Builds the paged `messages` array under RESPONSE_BUDGET_BYTES. A single
// row whose own body alone cannot fit becomes a placeholder naming the
// reason instead of being silently dropped or breaking the frame -- the
// client is told to read it through inbox.sh (which has no such ceiling)
// rather than losing it.
function pageMessages(rows, team, member) {
  const out = [];
  let used = 40; // room for the envelope fields wrapping the array
  let more = false;
  for (const row of rows) {
    const encoded = encodeBody(row.body);
    let entry = { id: row.id, team, from: row.from, to: member, at: row.at, ...encoded };
    let size = Buffer.byteLength(JSON.stringify(entry), "utf8");
    if (size > RESPONSE_BUDGET_BYTES) {
      entry = { id: row.id, team, from: row.from, to: member, at: row.at, too_large: true, reason: "message exceeds the response budget; read it via inbox.sh" };
      size = Buffer.byteLength(JSON.stringify(entry), "utf8");
    }
    if (out.length > 0 && used + size > RESPONSE_BUDGET_BYTES) { more = true; break; }
    out.push(entry);
    used += size;
  }
  return { messages: out, more };
}

// `storageDir`/`teamConfig`/`configPath` resolution matches codex-queue's own
// (see createCodexQueueChannel): injected here so a test can point this at a
// fixture tree without constructing a real install.
export function createCheckHandler({ storageDir, readTeamConfig, readDriver = readStorageDriver }) {
  return async function check(team, member, _opts = {}) {
    const resolved = resolveSqliteMessageStorePath({ team, storageDir, readTeamConfig, readDriver });
    if (!resolved.ok) return { type: "could_not_check", reason: resolved.reason, last_checked_at: isoNow() };
    const path = resolved.path;
    let db;
    try {
      db = openMessageStore(path);
    } catch (error) {
      if (error.code === "ENOENT") return { type: "nothing", checked_at: isoNow() };
      return { type: "could_not_check", reason: `could not open ${team}'s message store: ${error.message}`, last_checked_at: isoNow() };
    }
    try {
      const rows = readUnreadRows(db, team, member);
      if (rows.length === 0) return { type: "nothing", checked_at: isoNow() };
      const { messages, more } = pageMessages(rows, team, member);
      return { type: "messages", checked_at: isoNow(), more, delivery: randomUUID(), messages };
    } catch (error) {
      return { type: "could_not_check", reason: `could not read ${team}'s message store: ${error.message}`, last_checked_at: isoNow() };
    } finally {
      db.close();
    }
  };
}

// The `requests.check` handler itself: validates the request, applies the
// busy/supersede rules agent-wait.mjs's registry owns (a check WITHOUT a
// session while a wait is open for this member gets {"type":"busy"} and
// never runs; a check WITH one ends that wait first, per
// waits.supersede(team, member, {session})), then answers with `check`'s own
// typed result -- the exact same shape a `wait` resolves to, since a `wait`
// is "the same question, asked again until it stops being nothing".
// A plain check answers from the local store only. For a team that syncs from a server its "nothing"
// is therefore NOT covering (no sync round is known to have finished after the question); only a
// wait, through the server-aware check, may say nothing for such a team. A caller that reads this
// answer as "nothing is waiting on the server" would get that gap back.
export function createCheckRequestHandler({ check, waits }) {
  return async function onCheck(msg) {
    const { team, member, session } = msg;
    if (typeof team !== "string" || team === "" || typeof member !== "string" || member === "") {
      return bad("check needs a team and a member");
    }
    if (typeof session === "string" && session !== "") {
      waits.supersede(team, member, { session });
    } else if (waits.isWaiting(team, member)) {
      return { type: "busy" };
    }
    return check(team, member, {});
  };
}
