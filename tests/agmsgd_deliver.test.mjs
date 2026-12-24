import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createDeliverHandler } from "../scripts/daemon/deliver.mjs";
import { requestAgent } from "../scripts/internal/agent-request.mjs";

// A stand-in for `bash deliver-one.sh`: records its argv and prints `line`.
function fakeSpawn(line, calls) {
  return (cmd, args) => {
    calls.push([cmd, ...args]);
    const child = new EventEmitter();
    child.stdout = new EventEmitter();
    setImmediate(() => {
      if (line !== null) child.stdout.emit("data", Buffer.from(`${line}\n`));
      child.emit("close", 0);
    });
    return child;
  };
}
const ID = "01a2a7e6-0b68-779d-84ac-14f8d2507ad1";
const req = (extra = {}) => ({ type: "deliver", team: "t", member: "m", id: ID, timeout_ms: 4000, ...extra });

test("deliver handler: delivered needs the server sequence of this very id", async () => {
  const calls = [];
  const h = createDeliverHandler({ installRoot: "/r", spawnProcess: fakeSpawn(`{"type":"delivered","id":"${ID}","server_seq":412}`, calls) });
  assert.deepEqual(await h(req()), { type: "delivered", id: ID, server_seq: 412 });
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0].slice(0, 1), ["bash"]);
  assert.deepEqual(calls[0].slice(2), ["t", ID, "4"]);
});

test("deliver handler: no sequence, another id, or no output is unknown, never delivered", async () => {
  for (const line of [`{"type":"delivered","id":"${ID}"}`, `{"type":"delivered","id":"ffff","server_seq":1}`, null, "not json"]) {
    const h = createDeliverHandler({ installRoot: "/r", spawnProcess: fakeSpawn(line, []) });
    assert.equal((await h(req())).type, "unknown", String(line));
  }
});

test("deliver handler: queued and unknown pass their reason on, stripped of quotes", async () => {
  const h = createDeliverHandler({ installRoot: "/r", spawnProcess: fakeSpawn(`{"type":"queued","id":"${ID}","reason":"server unreachable"}`, []) });
  assert.deepEqual(await h(req()), { type: "queued", id: ID, reason: "server unreachable" });
});

test("deliver handler: a bad id, team, member or timeout is an error and starts nothing", async () => {
  const calls = [];
  const h = createDeliverHandler({ installRoot: "/r", spawnProcess: fakeSpawn(null, calls) });
  for (const bad of [{ id: "x; rm" }, { id: "" }, { team: "../x" }, { team: ".hidden" }, { member: "" }, { timeout_ms: 0 }, { timeout_ms: "5" }]) {
    assert.equal((await h(req(bad))).type, "error", JSON.stringify(bad));
  }
  assert.equal(calls.length, 0);
});

test("deliver handler: a second request for the same id shares the run, never a second one", async () => {
  const calls = [];
  const h = createDeliverHandler({ installRoot: "/r", spawnProcess: fakeSpawn(`{"type":"delivered","id":"${ID}","server_seq":5}`, calls) });
  const [a, b] = await Promise.all([h(req()), h(req())]);
  assert.deepEqual(a, b);
  assert.equal(calls.length, 1);
});

test("deliver handler: the timeout is clamped", async () => {
  const calls = [];
  const h = createDeliverHandler({ installRoot: "/r", spawnProcess: fakeSpawn(`{"type":"queued","id":"${ID}","reason":"r"}`, calls) });
  await h(req({ timeout_ms: 99_999_999 }));
  assert.equal(calls[0][4], "120");
});

// A tiny socket server standing in for agmsgd.
async function agmsgd(script) {
  const dir = mkdtempSync(join(tmpdir(), "agmsgd-deliver-test-"));
  const path = join(dir, "c.sock");
  const server = createServer(socket => {
    let buf = "", step = 0;
    socket.on("data", chunk => {
      buf += chunk.toString("utf8");
      let at;
      while ((at = buf.indexOf("\n")) >= 0) {
        const msg = JSON.parse(buf.slice(0, at)); buf = buf.slice(at + 1);
        const out = script(step++, msg);
        if (out !== null) socket.write(`${JSON.stringify(out)}\n`);
      }
    });
    socket.on("error", () => {});
  });
  await new Promise(resolve => server.listen(path, resolve));
  return { path, close: () => { server.close(); rmSync(dir, { recursive: true, force: true }); } };
}

test("agent client: hello as agent, one deliver request, the answer comes back (exit 0)", async () => {
  const seen = [];
  const s = await agmsgd((step, msg) => { seen.push(msg); return step === 0 ? { type: "hello_ok" } : { type: "delivered", id: ID, server_seq: 9 }; });
  try {
    const r = await requestAgent(s.path, req(), 2000);
    assert.equal(r.code, 0);
    assert.deepEqual(JSON.parse(r.line), { type: "delivered", id: ID, server_seq: 9 });
    assert.equal(seen[0].role, "agent");
    assert.equal(seen[1].type, "deliver");
  } finally { s.close(); }
});

test("agent client: an old agmsgd (error at hello, or an error to the request) is exit 10", async () => {
  const old = await agmsgd(() => ({ type: "error", reason: "role must be control" }));
  const noReq = await agmsgd(step => step === 0 ? { type: "hello_ok" } : { type: "error", reason: "unknown request type: deliver" });
  try {
    assert.equal((await requestAgent(old.path, req(), 2000)).code, 10);
    assert.equal((await requestAgent(noReq.path, req(), 2000)).code, 10);
  } finally { old.close(); noReq.close(); }
});

test("agent client: no socket, or no answer in time, is exit 11", async () => {
  assert.equal((await requestAgent(join(tmpdir(), "agmsgd-no-such.sock"), req(), 500)).code, 11);
  const silent = await agmsgd(step => step === 0 ? { type: "hello_ok" } : null);
  try { assert.equal((await requestAgent(silent.path, req(), 300)).code, 11); } finally { silent.close(); }
});

import { createControlServer } from "../scripts/daemon/control.mjs";

test("deliver over the agent role: hello, one deliver request, one answer; an oversize request cuts the connection", async () => {
  const dir = mkdtempSync(join(tmpdir(), "agmsgd-deliver-ctl-"));
  const path = join(dir, "c.sock");
  const deliver = createDeliverHandler({ installRoot: "/r", spawnProcess: fakeSpawn(`{"type":"delivered","id":"${ID}","server_seq":3}`, []) });
  const handle = await createControlServer(path, { onStop: async () => ({}), onStatus: async () => ({}), requests: { deliver } });
  try {
    const r = await requestAgent(path, req(), 2000);
    assert.equal(r.code, 0);
    assert.deepEqual(JSON.parse(r.line), { type: "delivered", id: ID, server_seq: 3 });
    const big = await requestAgent(path, req({ pad: "x".repeat(1024 * 1024 + 10) }), 2000);
    assert.equal(big.code, 11);
  } finally { await handle.close(); rmSync(dir, { recursive: true, force: true }); }
});
