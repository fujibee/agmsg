// The agent `check` request: "is there anything unread for this member,
// right now". Answers the full typed response object a `wait` (agent-wait.mjs)
// also expects back from its injected `check(team, member, {startedAfter, signal})`:
// {type: "messages", messages: [...]} | {type: "nothing", checked_at} |
// {type: "could_not_check", reason, last_checked_at?}.
//
// Sqlite only, for now -- the same boundary codex-queue.mjs already draws for
// its own, unrelated read of this same store (a jsonl-configured team gets
// `storage_driver_unsupported` there). A message's `body` column is read and
// returned as-is, encrypted or not: this file never decrypts anything, so an
// encrypted team's rows come back exactly like a plaintext team's -- opaque
// bytes the daemon passes through, not a value it interprets.
//
// `startedAfter` is NOT a SQL filter here. A wait's repeated `check` calls
// each open a fresh, tip-consistent read transaction (see readUnreadSnapshot's
// own comment) -- every call sees every commit that landed before it started,
// which already satisfies "a check that began after the question covers
// everything since then" without needing to compare timestamps. It is kept in
// the signature because agent-wait.mjs's contract requires it; a future
// backend that cannot take a tip-consistent snapshot this cheaply may need to
// use it as a real filter.
//
// `signal`, also required by that contract, has nothing to abort here: a
// single sqlite read with a 1s busy_timeout does not run long enough to need
// cancellation. Accepted and ignored, not wired to anything that would make
// an aborted read look like "nothing".

import { readStorageDriver, messageStorePath, openMessageStore } from "./channels/codex-queue-store.mjs";

function bad(reason) {
  return { type: "error", reason };
}

function isoNow() {
  return new Date().toISOString();
}

// Selects the actual unread rows for `team`/`member`, mirroring
// readUnreadSnapshot's WHERE clauses (same event-log-vs-legacy union, same
// read-cursor and message_read exclusions) but returning the rows a `check`
// response carries instead of a bare boolean. One read transaction, so the
// event-log and legacy halves never disagree about which tip they are
// comparing against.
function readUnreadMessages(db, team, member) {
  db.exec("BEGIN;");
  try {
    const tables = db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name IN ('events','messages','read_cursors')").all();
    if (tables.length === 0) {
      db.exec("COMMIT;");
      return [];
    }
    const eventRows = db.prepare(`
      SELECT e.id AS id, e.from_agent AS from_agent, e.body AS body, e.at AS at
      FROM events e
      WHERE e.type='message_sent' AND e.team=? AND e.to_agent=?
        AND e.seq>COALESCE((SELECT local_position FROM read_cursors WHERE team=? AND agent=?), 0)
        AND NOT EXISTS (SELECT 1 FROM events r WHERE r.type='message_read' AND r.team=e.team AND r.agent=? AND r.msg_id=e.id)
      ORDER BY e.seq ASC
    `).all(team, member, team, member, member);
    const legacyRows = db.prepare(`
      SELECT CAST(m.id AS TEXT) AS id, m.from_agent AS from_agent, m.body AS body, m.created_at AS at
      FROM messages m
      WHERE m.team=? AND m.to_agent=? AND m.read_at IS NULL
        AND NOT EXISTS (SELECT 1 FROM events r WHERE r.type='message_read' AND r.team=m.team AND r.agent=? AND r.msg_id=CAST(m.id AS TEXT))
        AND NOT EXISTS (SELECT 1 FROM events e2 WHERE e2.legacy_id=m.id AND e2.seq>0)
      ORDER BY m.id ASC
    `).all(team, member, member);
    db.exec("COMMIT;");
    return [...eventRows, ...legacyRows].map((row) => ({
      id: row.id,
      from: row.from_agent,
      body: row.body,
      at: row.at,
    }));
  } catch (error) {
    try { db.exec("ROLLBACK;"); } catch { /* keep the observation error */ }
    throw error;
  }
}

// `storageDir`/`teamConfig`/`configPath` resolution matches codex-queue's own
// (see createCodexQueueChannel): injected here so a test can point this at a
// fixture tree without constructing a real install.
export function createCheckHandler({ storageDir, readTeamConfig, readDriver = readStorageDriver }) {
  return async function check(team, member, _opts = {}) {
    let teamConfig, configPath;
    try {
      ({ teamConfig, configPath } = readTeamConfig(team));
    } catch (error) {
      return { type: "could_not_check", reason: `could not read ${team}'s config: ${error.message}`, last_checked_at: isoNow() };
    }
    let driver;
    try {
      driver = readDriver(configPath);
    } catch (error) {
      return { type: "could_not_check", reason: `could not read ${team}'s storage config: ${error.message}`, last_checked_at: isoNow() };
    }
    if (driver.state !== "ok") {
      return { type: "could_not_check", reason: `could not read ${team}'s storage config: ${driver.reason}`, last_checked_at: isoNow() };
    }
    if (driver.driver !== "sqlite") {
      return { type: "could_not_check", reason: `${team}'s storage is ${driver.driver}, not yet supported by check`, last_checked_at: isoNow() };
    }
    let path;
    try {
      path = messageStorePath({ storageDir, team, teamConfig });
    } catch (error) {
      return { type: "could_not_check", reason: `could not place ${team}'s message store: ${error.message}`, last_checked_at: isoNow() };
    }
    let db;
    try {
      db = openMessageStore(path);
    } catch (error) {
      if (error.code === "ENOENT") return { type: "nothing", checked_at: isoNow() };
      return { type: "could_not_check", reason: `could not open ${team}'s message store: ${error.message}`, last_checked_at: isoNow() };
    }
    try {
      const messages = readUnreadMessages(db, team, member);
      if (messages.length === 0) return { type: "nothing", checked_at: isoNow() };
      return { type: "messages", messages };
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
