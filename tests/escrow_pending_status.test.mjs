import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();
import assert from "node:assert/strict";
import test from "node:test";
import { EventEmitter } from "node:events";
import { spawn } from "node:child_process";
import { mkdtemp, mkdir, readFile, writeFile, access } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { runLoop, runEscrowSync, setEscrowPending } from "../scripts/internal/remote-sync.mjs";

const config = { local_team: "demo", age_v1_runtime_history: [{ epoch: 1 }] };
const present = async path => { try { await access(path); return true; } catch { return false; } };
async function fixture() {
  const root = await mkdtemp(join(tmpdir(), "agmsg-escrow-status-"));
  await mkdir(join(root, "run"));
  const old = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  return { root, file: join(root, "run", "remote-sync.demo.escrow-pending.json"),
    restore() { if (old === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR; else process.env.AGMSG_SYNC_CONNECTION_DIR = old; } };
}
async function finiteRun({ statuses = [1], cycles = 1, pendingCall = setEscrowPending, onCycle = async () => {}, onOffer = async () => {} } = {}) {
  let clock = Date.now(), completed = 0, offers = 0;
  await assert.rejects(runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => {
      if (completed === cycles) throw new Error("test finished");
      completed++;
      clock += 1000;
      await onCycle(completed);
      return { pushSaturated: false };
    },
    escrowSyncCall: async (_team, fetch, report) => {
      assert.equal(fetch, false);
      offers++;
      await onOffer(offers);
      report.reason = "server_confirmation_failed"; report.httpStatus = 429; report.errorCode = "rate_limited";
      return statuses[Math.min(offers - 1, statuses.length - 1)];
    },
    clockMsCall: () => clock,
    nowCall: () => new Date(clock).toISOString(),
    escrowPendingCall: pendingCall,
    recordCycleCall: async () => {}, clearRefusalCall: async () => {},
    clearDownCall: () => {}, eventCall: async () => {}, sleepCall: async () => {},
    isRetryableCall: () => false,
  }), /test finished/u);
  return { completed, offers };
}
test("refused once, engine restart, success removes the old record and creates no new pending state", async () => {
  const f = await fixture();
  try {
    await finiteRun();
    assert.equal((JSON.parse(await readFile(f.file))).http_status, 429);
    await finiteRun({ statuses: [0], onCycle: async () => {
      assert.equal(await present(f.file), false, "startup discards the previous engine's fact");
    } });
    assert.equal(await present(f.file), false);
  } finally { f.restore(); }
});
test("a successful first offer removes a fact even when this process remembers no retry and startup deletion did not work", async () => {
  const f = await fixture();
  try {
    await writeFile(f.file, JSON.stringify({ type: "escrow_publish_pending", pid: 999999 }));
    let deletes = 0;
    await finiteRun({ statuses: [0], pendingCall: async (team, fact) => {
      if (fact === null && ++deletes === 1) return; // first best-effort removal could not complete
      await setEscrowPending(team, fact);
    } });
    assert.equal(deletes, 2);
    assert.equal(await present(f.file), false);
  } finally { f.restore(); }
});
test("a failed confirmation does not gate the next message/read-mark cycle and ordinary cycles add no pending writes", async () => {
  const f = await fixture();
  try {
    const order = [], pending = [];
    const result = await finiteRun({ cycles: 3,
      onCycle: async n => { order.push("message/read-marks:" + n); },
      onOffer: async () => { order.push("confirmation failed"); },
      pendingCall: async (team, fact) => { pending.push(fact); await setEscrowPending(team, fact); },
    });
    assert.deepEqual(order, ["message/read-marks:1", "confirmation failed", "message/read-marks:2", "message/read-marks:3"]);
    assert.equal(result.offers, 1, "not retried on every cycle");
    assert.equal(pending.length, 2, "one startup removal and one failed-offer fact, no writes on ordinary cycles");
    const fact = JSON.parse(await readFile(f.file));
    assert.equal(fact.pid, process.pid);
    assert.equal(fact.reason, "server_confirmation_failed");
    assert.equal(fact.http_status, 429);
    assert.equal(fact.error_code, "rate_limited");
    assert.equal(fact.exit_status, 1);
    assert.deepEqual(Object.keys(fact).sort(), ["at","attempts","error_code","exit_status","http_status","pid","reason","retry_at","type"]);
  } finally { f.restore(); }
});
test("a successful offer is checked once and adds no file work to subsequent ordinary cycles", async () => {
  const calls = [];
  const result = await finiteRun({ statuses: [0], cycles: 10, pendingCall: async (_team, fact) => calls.push(fact) });
  assert.equal(result.offers, 1);
  assert.deepEqual(calls, [null, null]);
});
test("child result diagnostics retain only typed HTTP/code fields and never response text or token-like lines", async () => {
  const child = new EventEmitter(); child.stdout = new EventEmitter();
  const report = {};
  const running = runEscrowSync("demo", "/fixture/scripts", false, () => child, report);
  child.stdout.emit("data", Buffer.from("arbitrary secret text\nescrow-result 429 rate_limited\nescrow-result 999 bad\nescrow-result 403 bad/secret\nretry-after 20\n"));
  child.emit("close", 1);
  assert.equal(await running, 1);
  assert.deepEqual(report, { retryAfterS: 20, httpStatus: 429, errorCode: "rate_limited", reason: "server_confirmation_failed" });
});
test("an HTTP-only result needs no response parser and keeps the reason without inventing a code", async () => {
  const child = new EventEmitter(); child.stdout = new EventEmitter();
  const report = {};
  const running = runEscrowSync("demo", "/fixture/scripts", false, () => child, report);
  child.stdout.emit("data", Buffer.from("escrow-result 503 -\n"));
  child.emit("close", 1);
  assert.equal(await running, 1);
  assert.deepEqual(report, { httpStatus: 503, reason: "server_confirmation_failed" });
});
test("spawn failures have a bounded non-secret reason", async () => {
  const report = {};
  assert.equal(await runEscrowSync("demo", "/fixture/scripts", false, () => { throw new Error("private path"); }, report), 1);
  assert.deepEqual(report, { reason: "could_not_start" });
});

test("a grandchild holding stdout cannot stop cycles or start overlapping confirmations", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-escrow-pipe-"));
  const release = join(root, "release");
  // After its limit the engine stops keeping the process alive for the pipe, on purpose. This test waits
  // for that pipe to close, so it keeps the process alive itself; Node 22 ends it otherwise.
  const hold = setInterval(() => {}, 1000);
  let starts = 0, grandchild, first, clock = Date.now(), cycles = 0;
  const events = [];
  const spawnCall = () => {
    starts++;
    // Only the first child runs into the real timeout below. A later one is a stub that ends by itself (no
    // process start, so no machine delay can make it late): the test has one real limit, not two.
    if (starts > 1) {
      const stub = new EventEmitter(); stub.stdout = new EventEmitter();
      setTimeout(() => stub.emit("close", 0), Number(process.env.STUB_CLOSE_DELAY_MS ?? 0));
      return stub;
    }
    // The parent exits, but this grandchild keeps its inherited stdout until
    // the fixture releases it. Only the release file ends it; no signal does.
    first = spawn(process.execPath, ["-e", `
      const {spawn}=require('node:child_process');
      spawn(process.execPath,['-e',${JSON.stringify("const fs=require('node:fs');const t=setInterval(()=>{if(fs.existsSync(process.argv[1])){clearInterval(t);process.exit(0)}},10)")},process.argv[1]], {stdio:['ignore',1,'ignore']}).unref();
    `, release], { stdio: ["ignore", "pipe", "ignore"] });
    grandchild = new Promise(resolve => first.on("close", resolve));
    return first;
  };
  try {
    await assert.rejects(runLoop(config, {}, {
      collectInstallBaselineCall: async () => null,
      cycleCall: async () => {
        cycles++;
        clock += 16 * 60_000;
        if (cycles === 4) {
          assert.equal(starts, 1, "no second child while the inherited pipe is held");
          await writeFile(release, "done");
          await grandchild;
        }
        if (cycles === 6) throw new Error("test finished");
        return {};
      },
      escrowSyncCall: (team, fetch, report) => runEscrowSync(team, root, fetch, spawnCall, report, starts === 0 ? { timeoutMs: 200 } : {}),
      clockMsCall: () => clock, nowCall: () => new Date(clock).toISOString(),
      escrowPendingCall: async () => {}, recordCycleCall: async () => {}, clearRefusalCall: async () => {},
      clearDownCall: () => {}, eventCall: async (name) => events.push(name),
      sleepCall: async () => {}, isRetryableCall: () => false,
    }), /test finished/u);
    assert.equal(starts, 2, "the next retry runs after close");
    assert.equal(cycles, 6, "message/read-mark cycles keep running after the timeout");
    assert.equal(events.filter(name => name === "escrow.sync.waiting").length, 1);
  } finally {
    await writeFile(release, "done");
    if (grandchild) await grandchild;
    clearInterval(hold);
  }
});
