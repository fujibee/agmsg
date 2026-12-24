// The agent `shown` request: the client has displayed these message ids,
// so mark them read -- the Node-side write path for what
// scripts/drivers/storage/sqlite.sh's storage_mark_read_batch does for
// every other caller, limited to the sqlite driver (see agent-store.mjs).
// Only `shown` ever marks anything read; `check` and `wait` never do.
//
// Per id: an INSERT of a message_read event, guarded by NOT EXISTS so a
// repeated shown for an id already marked read is a no-op rather than a
// second event row, and a mirroring UPDATE of the legacy `messages` table's
// read_at through the legacy_id correspondence -- never by guessing an id,
// since nothing else connects an event row to its legacy copy. Same two
// statements per id as storage_read_cursor_consume, run here as one
// transaction so a crash mid-batch marks a prefix of the ids, never a
// scattered subset with gaps.
import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { resolveSqliteMessageStorePath } from "./agent-store.mjs";

function bad(reason) {
  return { type: "error", reason };
}

function isoNow() {
  return new Date().toISOString();
}

function markRead(db, team, member, ids) {
  const at = isoNow();
  const insertEvent = db.prepare(`
    INSERT INTO events(type, id, team, agent, msg_id, at)
    SELECT 'message_read', ?, ?, ?, ?, ?
    WHERE NOT EXISTS (SELECT 1 FROM events r WHERE r.type='message_read' AND r.team=? AND r.agent=? AND r.msg_id=?)
  `);
  const updateLegacy = db.prepare(`
    UPDATE messages SET read_at=?
    WHERE read_at IS NULL
      AND id = (SELECT e.legacy_id FROM events e WHERE e.type='message_sent' AND e.team=? AND e.id=? AND e.legacy_id IS NOT NULL)
  `);
  db.exec("BEGIN;");
  try {
    for (const id of ids) {
      insertEvent.run(randomUUID(), team, member, id, at, team, member, id);
      updateLegacy.run(at, team, id);
    }
    db.exec("COMMIT;");
  } catch (error) {
    try { db.exec("ROLLBACK;"); } catch { /* keep the observation error */ }
    throw error;
  }
}

// `storageDir`/`readTeamConfig`/`readDriver` match createCheckHandler's own
// (agent-check.mjs) -- the two share agent-store.mjs's path resolution so
// they can never disagree about where a given team's store lives.
export function createShownHandler({ storageDir, readTeamConfig, readDriver }) {
  return async function shown(team, member, ids) {
    const resolved = resolveSqliteMessageStorePath({ team, storageDir, readTeamConfig, readDriver });
    if (!resolved.ok) return { type: "error", reason: resolved.reason };
    if (!existsSync(resolved.path)) return { type: "shown_ok" }; // nothing was ever sent; nothing to mark
    let writable;
    try {
      writable = new DatabaseSync(resolved.path);
      writable.exec("PRAGMA busy_timeout = 1000;");
    } catch (error) {
      return { type: "error", reason: `could not open ${team}'s message store for writing: ${error.message}` };
    }
    try {
      markRead(writable, team, member, ids);
      return { type: "shown_ok" };
    } catch (error) {
      return { type: "error", reason: `could not mark ${team}'s message store read: ${error.message}` };
    } finally {
      writable.close();
    }
  };
}

// The `requests.shown` handler: validates the request and calls `shown`.
export function createShownRequestHandler({ shown }) {
  return async function onShown(msg) {
    const { team, member, ids } = msg;
    if (typeof team !== "string" || team === "" || typeof member !== "string" || member === "") {
      return bad("shown needs a team and a member");
    }
    if (!Array.isArray(ids) || ids.length === 0 || ids.some((id) => typeof id !== "string" || id === "")) {
      return bad("shown needs a non-empty array of message ids");
    }
    return shown(team, member, ids);
  };
}
