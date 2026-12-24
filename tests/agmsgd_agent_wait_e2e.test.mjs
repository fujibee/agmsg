import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { createConnection } from "node:net";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync, readFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { createControlServer, PROTOCOL_VERSION } from "../scripts/daemon/control.mjs";
import { createWaitRegistry } from "../scripts/daemon/agent-wait.mjs";
import { createCheckHandler, createCheckRequestHandler } from "../scripts/daemon/agent-check.mjs";
import { waitViaDaemon, hasServerBinding } from "../scripts/daemon/agent-wait-client.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));

// A real control server on a real socket, a real sqlite store, the real check.
async function rig({ withRequests = true, features = null } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "agmsgd-wait-e2e-"));
  writeFileSync(join(dir, "config.json"), JSON.stringify({ storage: "sqlite" }));
  const db = new DatabaseSync(join(dir, "messages.db"));
  db.exec(`
    CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT, id TEXT, team TEXT, from_agent TEXT, to_agent TEXT, body TEXT, msg_id TEXT, agent TEXT, at TEXT, legacy_id INTEGER);
    CREATE TABLE messages (id INTEGER PRIMARY KEY, team TEXT, to_agent TEXT, from_agent TEXT, read_at TEXT, created_at TEXT, body TEXT);
    CREATE TABLE read_cursors (team TEXT NOT NULL, agent TEXT NOT NULL, local_position INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(team, agent));
  `);
  db.close();
  const check = createCheckHandler({
    storageDir: dir,
    readTeamConfig: () => ({ teamConfig: {}, configPath: join(dir, "config.json") }),
  });
  const waits = createWaitRegistry({ check, pollMs: 50 });
  const handlers = {
    onStop: async () => ({}),
    onStatus: async () => ({}),
    ...(features ? { agentFeatures: features } : {}),
    ...(withRequests ? { requests: { check: createCheckRequestHandler({ check, waits }), wait: waits.onWait } } : {}),
  };
  const socketPath = join(dir, "c.sock");
  const handle = await createControlServer(socketPath, handlers);
  const send = (team, to, body) => {
    const d = new DatabaseSync(join(dir, "messages.db"));
    d.prepare("INSERT INTO events (type, id, team, from_agent, to_agent, body, at) VALUES ('message_sent', ?, ?, 'alice', ?, ?, ?)")
      .run(`${team}:${to}:${Math.random()}`, team, to, body, new Date().toISOString());
    d.close();
  };
  return { dir, socketPath, waits, send, close: async () => { waits.closeAll(); await handle.close(); rmSync(dir, { recursive: true, force: true }); } };
}

// One check on its own connection, like a scheduled run or a host's plain check.
function oneRequest(socketPath, request) {
  return new Promise((resolve) => {
    const s = createConnection(socketPath);
    let buf = "", hello = false;
    s.on("connect", () => s.write(JSON.stringify({ type: "hello", protocol: PROTOCOL_VERSION, role: "agent" }) + "\n"));
    s.on("data", (c) => {
      buf += c;
      let nl;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const msg = JSON.parse(buf.slice(0, nl)); buf = buf.slice(nl + 1);
        if (!hello) { hello = true; s.write(JSON.stringify(request) + "\n"); continue; }
        s.destroy(); resolve(msg);
      }
    });
  });
}

const BODIES = {
  "own-key encrypted": "agmsg-e2ee:v1:own-key:" + "A".repeat(60),
  "account-key encrypted": "agmsg-e2ee:v1:account-key:" + "B".repeat(60),
  plaintext: "plain hello",
};

for (const [kind, body] of Object.entries(BODIES)) {
  test(`wait through the real socket: a message that lands mid-wait comes back untouched (${kind})`, async () => {
    const r = await rig();
    try {
      const pending = waitViaDaemon({ socketPath: r.socketPath, team: "t", member: "me", seconds: 5 });
      setTimeout(() => r.send("t", "me", body), 200);
      const result = await pending;
      assert.equal(result.type, "messages");
      assert.equal(result.messages[0].body, body);
      assert.equal(r.waits.size(), 0);
    } finally { await r.close(); }
  });
}

test("wait through the real socket: nothing for the whole wait ends with nothing", async () => {
  const r = await rig();
  try {
    const result = await waitViaDaemon({ socketPath: r.socketPath, team: "t", member: "me", seconds: 1 });
    assert.equal(result.type, "nothing");
  } finally { await r.close(); }
});

test("a closed wait frees the member: the next check goes through as usual", async () => {
  const r = await rig();
  try {
    const s = createConnection(r.socketPath);
    await new Promise((res) => s.on("connect", res));
    s.write(JSON.stringify({ type: "hello", protocol: PROTOCOL_VERSION, role: "agent" }) + "\n");
    s.write(JSON.stringify({ type: "wait", team: "t", member: "me", timeout_ms: 5000 }) + "\n");
    for (let i = 0; i < 50 && r.waits.size() === 0; i++) await new Promise((res) => setTimeout(res, 20));
    assert.equal(r.waits.size(), 1);
    s.destroy();
    for (let i = 0; i < 50 && r.waits.size() > 0; i++) await new Promise((res) => setTimeout(res, 20));
    assert.equal(r.waits.size(), 0);
    const answer = await oneRequest(r.socketPath, { type: "check", team: "t", member: "me" });
    assert.equal(answer.type, "nothing");
  } finally { await r.close(); }
});

test("a scheduled run (no session) meets an open wait with busy; a check with a session ends it", async () => {
  const r = await rig();
  try {
    const waiting = waitViaDaemon({ socketPath: r.socketPath, team: "t", member: "me", seconds: 5, session: "s1" });
    for (let i = 0; i < 50 && r.waits.size() === 0; i++) await new Promise((res) => setTimeout(res, 20));
    assert.deepEqual(await oneRequest(r.socketPath, { type: "check", team: "t", member: "me" }), { type: "busy" });
    assert.equal(r.waits.size(), 1);
    const withSession = await oneRequest(r.socketPath, { type: "check", team: "t", member: "me", session: "s2" });
    assert.equal(withSession.type, "nothing");
    assert.deepEqual(await waiting, { type: "ended", reason: "superseded" });
    assert.equal(r.waits.size(), 0);
  } finally { await r.close(); }
});

test("the client's check mode: busy while a wait is open, and a session ends that wait", async () => {
  const r = await rig();
  try {
    const waiting = waitViaDaemon({ socketPath: r.socketPath, team: "t", member: "me", seconds: 5, session: "s1" });
    for (let i = 0; i < 50 && r.waits.size() === 0; i++) await new Promise((res) => setTimeout(res, 20));
    assert.deepEqual(await waitViaDaemon({ socketPath: r.socketPath, team: "t", member: "me", seconds: 1, check: true }), { type: "busy" });
    const ended = await waitViaDaemon({ socketPath: r.socketPath, team: "t", member: "me", seconds: 1, session: "s2", check: true });
    assert.equal(ended.type, "nothing");
    assert.deepEqual(await waiting, { type: "ended", reason: "superseded" });
  } finally { await r.close(); }
});

test("an agmsgd without agent requests answers unavailable, so the caller falls back to a plain check", async () => {
  const r = await rig({ withRequests: false });
  try {
    const result = await waitViaDaemon({ socketPath: r.socketPath, team: "t", member: "me", seconds: 1 });
    assert.equal(result.type, "unavailable");
  } finally { await r.close(); }
});

test("an error answer to the wait itself is failed, not unavailable", async () => {
  const r = await rig();
  try {
    const result = await waitViaDaemon({ socketPath: r.socketPath, team: "", member: "me", seconds: 1 });
    assert.equal(result.type, "failed");
  } finally { await r.close(); }
});

test("no socket at all is unavailable, not a hang", async () => {
  const result = await waitViaDaemon({ socketPath: join(tmpdir(), "agmsgd-no-such.sock"), team: "t", member: "me", seconds: 1 });
  assert.equal(result.type, "unavailable");
});

test("PCs unchanged: the hook and monitor paths never use the wait client", () => {
  for (const f of ["check-inbox.sh", "watch.sh"]) {
    const p = join(HERE, "..", "scripts", f);
    if (!existsSync(p)) continue;
    assert.doesNotMatch(readFileSync(p, "utf8"), /agent-wait-client/, `${f} must not wait through agmsgd`);
  }
});

test("a team with a live server binding is gated whatever its sync mode, and a local-only team is not", () => {
  const dir = mkdtempSync(join(tmpdir(), "agmsgd-wait-bound-"));
  try {
    const put = (team, binding) => {
      mkdirSync(join(dir, "teams", team), { recursive: true });
      writeFileSync(join(dir, "teams", team, "config.json"), JSON.stringify(binding === undefined ? {} : { remote_binding: binding }));
    };
    put("local");
    put("bound", { endpoint: "https://example.invalid/x", disconnected_at: null, connected_at: "2026-12-24T00:00:00Z" });
    put("gone", { endpoint: "https://example.invalid/x", disconnected_at: "2026-12-24T01:00:00Z", connected_at: "2026-12-24T00:00:00Z" });
    assert.equal(hasServerBinding(dir, "local", {}), false);
    assert.equal(hasServerBinding(dir, "bound", {}), true);
    assert.equal(hasServerBinding(dir, "gone", {}), false);
    assert.equal(hasServerBinding(dir, "missing", {}), false);
    mkdirSync(join(dir, "teams", "broken"), { recursive: true });
    writeFileSync(join(dir, "teams", "broken", "config.json"), "{ not json");
    assert.equal(hasServerBinding(dir, "broken", {}), true, "an unreadable config is not known to be local-only");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

// A server that says hello and then something a client must not read as an answer.
async function oddServer(reply) {
  const { createServer } = await import("node:net");
  const dir = mkdtempSync(join(tmpdir(), "agmsgd-wait-odd-"));
  const socketPath = join(dir, "o.sock");
  const server = createServer((c) => {
    let first = true;
    c.on("data", () => { if (first) { first = false; c.write(JSON.stringify({ type: "hello_ok" }) + "\n"); } else c.write(reply); });
  });
  await new Promise((res) => server.listen(socketPath, res));
  return { socketPath, close: () => { server.close(); rmSync(dir, { recursive: true, force: true }); } };
}

test("after hello, malformed JSON and an unknown answer are failed, never nothing", async () => {
  for (const reply of ["not json\n", JSON.stringify({ type: "surprise" }) + "\n"]) {
    const s = await oddServer(reply);
    try {
      for (const check of [false, true]) {
        const result = await waitViaDaemon({ socketPath: s.socketPath, team: "t", member: "me", seconds: 1, check });
        assert.equal(result.type, "failed", `reply ${reply.trim()} check=${check}`);
      }
    } finally { s.close(); }
  }
});

test("a check that agmsgd receives and closes on without a reply is failed; a wait in the same case is ended", async () => {
  const { createServer } = await import("node:net");
  const dir = mkdtempSync(join(tmpdir(), "agmsgd-wait-eof-"));
  const socketPath = join(dir, "e.sock");
  const server = createServer((c) => {
    let first = true;
    c.on("data", () => { if (first) { first = false; c.write(JSON.stringify({ type: "hello_ok" }) + "\n"); } else c.end(); });
  });
  await new Promise((res) => server.listen(socketPath, res));
  try {
    assert.equal((await waitViaDaemon({ socketPath, team: "t", member: "me", seconds: 1, check: true })).type, "failed");
    assert.equal((await waitViaDaemon({ socketPath, team: "t", member: "me", seconds: 1 })).type, "ended");
  } finally { server.close(); rmSync(dir, { recursive: true, force: true }); }
});

test("a server-bound team waits only on an agmsgd that says it answers from sync rounds (hello_ok.wait_server)", async () => {
  const old = await rig();
  try {
    const result = await waitViaDaemon({ socketPath: old.socketPath, team: "t", member: "me", seconds: 1, serverBound: true });
    assert.deepEqual(result, { type: "server_synced" });
  } finally { await old.close(); }
  const current = await rig({ features: { wait_server: true } });
  try {
    const result = await waitViaDaemon({ socketPath: current.socketPath, team: "t", member: "me", seconds: 1, serverBound: true });
    assert.equal(result.type, "nothing");
    // A team without a binding is not affected by the capability either way.
    const local = await waitViaDaemon({ socketPath: current.socketPath, team: "t", member: "me", seconds: 1 });
    assert.equal(local.type, "nothing");
  } finally { await current.close(); }
});
