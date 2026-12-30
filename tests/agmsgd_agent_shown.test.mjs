import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createShownHandler, createShownRequestHandler } from "../scripts/daemon/agent-shown.mjs";
import { createCheckHandler } from "../scripts/daemon/agent-check.mjs";

function freshStorageDir() {
  return mkdtempSync(join(tmpdir(), "agmsgd-agent-shown-test-"));
}

function makeMessageStore(storageDir) {
  const db = new DatabaseSync(join(storageDir, "messages.db"));
  db.exec(`
    CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT, id TEXT, team TEXT, from_agent TEXT, to_agent TEXT, body TEXT, msg_id TEXT, agent TEXT, at TEXT, legacy_id INTEGER);
    CREATE TABLE messages (id INTEGER PRIMARY KEY, team TEXT, to_agent TEXT, from_agent TEXT, read_at TEXT, created_at TEXT, body TEXT);
    CREATE TABLE read_cursors (team TEXT NOT NULL, agent TEXT NOT NULL, local_position INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(team, agent));
  `);
  db.close();
}

function handlersFor(storageDir, team) {
  const readTeamConfig = (t) => { assert.equal(t, team); return { teamConfig: {}, configPath: join(storageDir, "config.json") }; };
  return {
    check: createCheckHandler({ storageDir, readTeamConfig }),
    shown: createShownHandler({ storageDir, readTeamConfig }),
  };
}

test("shown: marking an event-log message read removes it from check's next unread list", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    makeMessageStore(storageDir);
    const db = new DatabaseSync(join(storageDir, "messages.db"));
    db.prepare("INSERT INTO events (type, id, team, from_agent, to_agent, body, at) VALUES ('message_sent', 'm1', 'agmsg', 'alice', 'bob', 'hello', '2026-12-24T00:00:00Z')").run();
    db.close();

    const { check, shown } = handlersFor(storageDir, "agmsg");
    const before = await check("agmsg", "bob", {});
    assert.equal(before.type, "messages");

    const result = await shown("agmsg", "bob", ["m1"]);
    assert.deepEqual(result, { type: "shown_ok", here: 1, server: 0 });

    const after = await check("agmsg", "bob", {});
    assert.equal(after.type, "nothing");
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("shown: marking the same id twice is a no-op the second time, not a duplicate event row", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    makeMessageStore(storageDir);
    const db = new DatabaseSync(join(storageDir, "messages.db"));
    db.prepare("INSERT INTO events (type, id, team, from_agent, to_agent, body, at) VALUES ('message_sent', 'm1', 'agmsg', 'alice', 'bob', 'hello', '2026-12-24T00:00:00Z')").run();
    db.close();

    const { shown } = handlersFor(storageDir, "agmsg");
    const first = await shown("agmsg", "bob", ["m1"]);
    const second = await shown("agmsg", "bob", ["m1"]);
    assert.equal(first.here, 1);
    assert.equal(second.here, 0);

    const countDb = new DatabaseSync(join(storageDir, "messages.db"), { readOnly: true });
    const count = countDb.prepare("SELECT COUNT(*) AS n FROM events WHERE type='message_read' AND msg_id='m1'").get().n;
    countDb.close();
    assert.equal(count, 1);
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("shown: also mirrors read_at on the legacy row through the legacy_id correspondence", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    makeMessageStore(storageDir);
    const db = new DatabaseSync(join(storageDir, "messages.db"));
    db.prepare("INSERT INTO messages (id, team, to_agent, from_agent, read_at, created_at, body) VALUES (7, 'agmsg', 'bob', 'alice', NULL, '2026-12-24T00:00:00Z', 'legacy')").run();
    db.prepare("INSERT INTO events (type, id, team, from_agent, to_agent, body, at, legacy_id) VALUES ('message_sent', 'ev-7', 'agmsg', 'alice', 'bob', 'legacy', '2026-12-24T00:00:00Z', 7)").run();
    db.close();

    const { shown } = handlersFor(storageDir, "agmsg");
    const result = await shown("agmsg", "bob", ["ev-7"]);
    assert.deepEqual(result, { type: "shown_ok", here: 1, server: 0 });

    const checkDb = new DatabaseSync(join(storageDir, "messages.db"), { readOnly: true });
    const readAt = checkDb.prepare("SELECT read_at FROM messages WHERE id=7").get().read_at;
    checkDb.close();
    assert.notEqual(readAt, null);
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("shown: no message store at all is a no-op success, not an error", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    const { shown } = handlersFor(storageDir, "agmsg");
    const result = await shown("agmsg", "bob", ["m1"]);
    assert.deepEqual(result, { type: "shown_ok", here: 0, server: 0 });
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("shown: a jsonl-configured team is refused by name", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "jsonl" }));
    const { shown } = handlersFor(storageDir, "agmsg");
    const result = await shown("agmsg", "bob", ["m1"]);
    assert.equal(result.type, "error");
    assert.match(result.reason, /jsonl/);
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("createShownRequestHandler: rejects a request with no ids, or a non-string id", async () => {
  const handler = createShownRequestHandler({ shown: async () => { throw new Error("must not be called"); } });
  assert.equal((await handler({ type: "shown", team: "agmsg", member: "bob", ids: [] })).type, "error");
  assert.equal((await handler({ type: "shown", team: "agmsg", member: "bob", ids: [1] })).type, "error");
  assert.equal((await handler({ type: "shown", member: "bob", ids: ["m1"] })).type, "error");
});

test("createShownRequestHandler: a well-formed request calls shown with the team, member and ids", async () => {
  let called;
  const handler = createShownRequestHandler({ shown: async (team, member, ids) => { called = { team, member, ids }; return { type: "shown_ok" }; } });
  const result = await handler({ type: "shown", team: "agmsg", member: "bob", ids: ["m1", "m2"] });
  assert.deepEqual(result, { type: "shown_ok" });
  assert.deepEqual(called, { team: "agmsg", member: "bob", ids: ["m1", "m2"] });
});
