import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createCheckHandler, createCheckRequestHandler } from "../scripts/daemon/agent-check.mjs";

function freshStorageDir() {
  const dir = mkdtempSync(join(tmpdir(), "agmsgd-agent-check-test-"));
  return dir;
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

function insertEventMessage(storageDir, { team, from, to, body, at }) {
  const db = new DatabaseSync(join(storageDir, "messages.db"));
  db.prepare("INSERT INTO events (type, id, team, from_agent, to_agent, body, at) VALUES ('message_sent', ?, ?, ?, ?, ?, ?)")
    .run(`${team}:${to}:${at}`, team, from, to, body, at);
  db.close();
}

function sqliteDriverConfig(team, configPath) {
  writeFileSync(configPath, JSON.stringify({ storage: "sqlite" }));
}

function handlerFor(storageDir, team) {
  return createCheckHandler({
    storageDir,
    readTeamConfig: (t) => {
      assert.equal(t, team);
      return { teamConfig: {}, configPath: join(storageDir, "config.json") };
    },
  });
}

test("check: no message store at all is reported as nothing, not an error", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    const check = handlerFor(storageDir, "agmsg");
    const result = await check("agmsg", "cc2", {});
    assert.equal(result.type, "nothing");
    assert.equal(typeof result.checked_at, "string");
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("check: an unread message for this member comes back as messages, with its body untouched", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    makeMessageStore(storageDir);
    insertEventMessage(storageDir, { team: "agmsg", from: "tl", to: "cc2", body: "hello", at: "2026-12-24T00:00:00Z" });
    const check = handlerFor(storageDir, "agmsg");
    const result = await check("agmsg", "cc2", {});
    assert.equal(result.type, "messages");
    assert.equal(result.messages.length, 1);
    assert.equal(result.messages[0].from, "tl");
    assert.equal(result.messages[0].body, "hello");
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("check: an unread message addressed to someone else is invisible to this member", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    makeMessageStore(storageDir);
    insertEventMessage(storageDir, { team: "agmsg", from: "tl", to: "co1", body: "not for cc2", at: "2026-12-24T00:00:00Z" });
    const check = handlerFor(storageDir, "agmsg");
    const result = await check("agmsg", "cc2", {});
    assert.equal(result.type, "nothing");
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("check: a message already marked read (message_read event) is excluded", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "sqlite" }));
    makeMessageStore(storageDir);
    const db = new DatabaseSync(join(storageDir, "messages.db"));
    db.prepare("INSERT INTO events (type, id, team, from_agent, to_agent, body, at) VALUES ('message_sent', 'm1', 'agmsg', 'tl', 'cc2', 'hello', '2026-12-24T00:00:00Z')").run();
    db.prepare("INSERT INTO events (type, id, team, agent, msg_id, at) VALUES ('message_read', 'r1', 'agmsg', 'cc2', 'm1', '2026-12-24T00:01:00Z')").run();
    db.close();
    const check = handlerFor(storageDir, "agmsg");
    const result = await check("agmsg", "cc2", {});
    assert.equal(result.type, "nothing");
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("check: a jsonl-configured team is refused by name, as could_not_check, never as nothing", async () => {
  const storageDir = freshStorageDir();
  try {
    writeFileSync(join(storageDir, "config.json"), JSON.stringify({ storage: "jsonl" }));
    const check = handlerFor(storageDir, "agmsg");
    const result = await check("agmsg", "cc2", {});
    assert.equal(result.type, "could_not_check");
    assert.match(result.reason, /jsonl/);
    assert.notEqual(result.type, "nothing");
  } finally {
    rmSync(storageDir, { recursive: true, force: true });
  }
});

test("createCheckRequestHandler: a check without a session while a wait is open answers busy and never calls check", async () => {
  let checkCalled = false;
  const handler = createCheckRequestHandler({
    check: async () => { checkCalled = true; return { type: "nothing", checked_at: "now" }; },
    waits: { isWaiting: () => true, supersede: () => { throw new Error("must not be called"); } },
  });
  const result = await handler({ type: "check", team: "agmsg", member: "cc2" });
  assert.deepEqual(result, { type: "busy" });
  assert.equal(checkCalled, false);
});

test("createCheckRequestHandler: a check WITH a session supersedes an open wait, then still runs", async () => {
  let supersededWith;
  const handler = createCheckRequestHandler({
    check: async (team, member) => ({ type: "nothing", checked_at: "now", team, member }),
    waits: {
      isWaiting: () => true,
      supersede: (team, member, opts) => { supersededWith = { team, member, ...opts }; },
    },
  });
  const result = await handler({ type: "check", team: "agmsg", member: "cc2", session: "s1" });
  assert.deepEqual(supersededWith, { team: "agmsg", member: "cc2", session: "s1" });
  assert.equal(result.type, "nothing");
});

test("createCheckRequestHandler: rejects a request missing team or member", async () => {
  const handler = createCheckRequestHandler({ check: async () => ({ type: "nothing" }), waits: { isWaiting: () => false, supersede: () => {} } });
  const result = await handler({ type: "check", member: "cc2" });
  assert.equal(result.type, "error");
});
