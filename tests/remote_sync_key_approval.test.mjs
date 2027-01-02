import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import test from "node:test";
import { access, mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { KEY_IMPORT_REQUIRED, ESCROW_SYNC_INSTALLED, ESCROW_SYNC_OWN_KEY,
  loadConfigFetchingNewerKey, runLoop } from "../scripts/internal/remote-sync.mjs";

// A distinct result from the existing escrow child: the server answered that
// this device cannot receive the key. A transport failure remains result 1.
const APPROVAL_REQUIRED = 16;
const missing = () => Object.assign(new Error("rotation requires its confirmed snapshot"), { code: KEY_IMPORT_REQUIRED });
const stop = () => Object.assign(new Error("fixture stops here"), { retryable: false });

async function waitingLoop(status) {
  const records = [];
  const order = [];
  await assert.rejects(runLoop({ local_team: "demo", server_url: "https://sync.example.test" }, {}, {
    scriptsRoot: "/fixture/scripts",
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => { order.push("cycle"); throw missing(); },
    escrowSyncCall: async (_team, fetch) => { assert.equal(fetch, true); order.push("fetch"); return status; },
    readKeyWaitCall: async () => null,
    waitHeldEpochCall: async () => 1,
    keyWaitLogCall: async () => {},
    recordRefusalCall: async (team, fact) => { order.push("record"); records.push({ team, ...fact }); },
    eventCall: async () => {},
    sleepCall: async () => { order.push("wait"); throw stop(); },
  }), /fixture stops here/);
  return { records, order };
}

test("a rotated default team first fetches with its existing approval, then records an explicit denial before waiting", async () => {
  const { records, order } = await waitingLoop(APPROVAL_REQUIRED);
  assert.deepEqual(order, ["cycle", "fetch", "record", "wait"]);
  assert.equal(records.length, 1);
  assert.equal(records[0].code, "key-approval-required");
});

test("an unreachable key server does not turn into an approval request or an own-key handoff", async () => {
  const { records, order } = await waitingLoop(1);
  assert.deepEqual(order, ["cycle", "fetch", "record", "wait"]);
  assert.equal(records.length, 1);
  assert.equal(records[0].key_route, "checking");
  assert.notEqual(records[0].code, "key-approval-required");
});

test("an own-key team records the handoff state immediately instead of requesting another server approval", async () => {
  const { records, order } = await waitingLoop(ESCROW_SYNC_OWN_KEY);
  assert.deepEqual(order, ["cycle", "fetch", "record", "wait"]);
  assert.equal(records[0].code, "key-import-required");
  assert.equal(records[0].key_route, "own");
});

test("after the approval makes the key available, the same engine reloads it and resumes without another command", async () => {
  const config = { local_team: "demo", marker: "old" };
  const seen = [];
  let fetches = 0;
  await assert.rejects(runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async (current) => {
      seen.push(current.marker);
      if (current.marker === "old") throw missing();
      throw stop();
    },
    escrowSyncCall: async () => { fetches += 1; return ESCROW_SYNC_INSTALLED; },
    loadConfigCall: async () => ({ local_team: "demo", marker: "new" }),
    sleepCall: async () => { throw new Error("must not wait after installing the key"); },
    isRetryableCall: () => false,
    isRefusalCall: () => false,
    eventCall: async () => {},
  }), /fixture stops here/);
  assert.deepEqual(seen, ["old", "new"]);
  assert.equal(fetches, 1);
});

test("startup denial is persisted for status after the engine has exited", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-key-approval-"));
  await mkdir(join(root, "run"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  try {
    await assert.rejects(loadConfigFetchingNewerKey("demo", "/fixture/scripts", {
      loadConfigCall: async () => { throw missing(); },
      escrowSyncCall: async () => APPROVAL_REQUIRED,
      waitHeldEpochCall: async () => 1,
      sleepCall: async () => { throw stop(); },
    }), /fixture stops here/);
    // A fresh read, with no in-memory record from the engine, is what status
    // uses after that engine has exited. Only public state is stored here.
    const record = JSON.parse(await readFile(join(root, "run", "remote-sync.demo.refusal.json"), "utf8"));
    assert.equal(record.code, "key-approval-required");
    assert.equal(record.key_route, "approval");
    assert.equal(record.held_epoch, 1);
    assert.doesNotMatch(JSON.stringify(record), /AGE-SECRET|Bearer|access_token/);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
  }
});

test("startup clears a key wait only after a confirmed held-key advance and preserves other refusals", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-key-wait-clear-"));
  await mkdir(join(root, "run"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  const file = join(root, "run", "remote-sync.demo.refusal.json");
  try {
    await writeFile(file, JSON.stringify({ status: null, code: "key-approval-required", key_route: "approval", held_epoch: 1 }));
    const loaded = { local_team: "demo" };
    const old = { loadConfigCall: async () => loaded, confirmedHeldEpochCall: async () => 1 };
    assert.equal(await loadConfigFetchingNewerKey("demo", "/fixture/scripts", old), loaded);
    assert.equal(JSON.parse(await readFile(file, "utf8")).held_epoch, 1);
    await loadConfigFetchingNewerKey("demo", "/fixture/scripts", { ...old, confirmedHeldEpochCall: async () => 2 });
    await assert.rejects(access(file), { code: "ENOENT" });
    await writeFile(file, JSON.stringify({ status: null, code: "key-import-required", key_route: "checking" }));
    await loadConfigFetchingNewerKey("demo", "/fixture/scripts", { ...old, confirmedHeldEpochCall: async () => 2 });
    assert.equal(JSON.parse(await readFile(file, "utf8")).held_epoch, undefined);
    await writeFile(file, JSON.stringify({ status: 403, code: "device_revoked" }));
    await loadConfigFetchingNewerKey("demo", "/fixture/scripts", { loadConfigCall: async () => loaded });
    assert.equal(JSON.parse(await readFile(file, "utf8")).code, "device_revoked");
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
  }
});

for (const status of [APPROVAL_REQUIRED, 1]) test(`key-wait start and end logs occur once across startup restarts (child=${status})`, async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-key-wait-restart-"));
  await mkdir(join(root, "run"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  try {
    for (let restart = 0; restart < 2; restart += 1) {
      await assert.rejects(loadConfigFetchingNewerKey("demo", "/fixture/scripts", {
        loadConfigCall: async () => { throw missing(); },
        escrowSyncCall: async () => status,
        waitHeldEpochCall: async () => 1,
        sleepCall: async () => { throw stop(); },
      }), /fixture stops here/);
    }
    const log = join(root, "run", "remote-sync.demo.log");
    assert.equal((await readFile(log, "utf8")).trim().split("\n").length, 1);
    await loadConfigFetchingNewerKey("demo", "/fixture/scripts", {
      loadConfigCall: async () => ({}), confirmedHeldEpochCall: async () => 2,
    });
    await loadConfigFetchingNewerKey("demo", "/fixture/scripts", {
      loadConfigCall: async () => ({}), confirmedHeldEpochCall: async () => 2,
    });
    const lines = (await readFile(log, "utf8")).trim().split("\n");
    assert.equal(lines.length, 2);
    assert.match(lines[1], /now holds the newer key.*Messages kept here are sent now/u);
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
  }
});

test("a wait that ends on a successful cycle logs its end without a child install result", async () => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-key-wait-cycle-"));
  await mkdir(join(root, "run"));
  const previous = process.env.AGMSG_SYNC_CONNECTION_DIR;
  process.env.AGMSG_SYNC_CONNECTION_DIR = root;
  let cycles = 0;
  try {
    await assert.rejects(runLoop({ local_team: "demo", server_url: "https://sync.example.test" }, {}, {
      collectInstallBaselineCall: async () => null,
      cycleCall: async () => {
        cycles += 1;
        if (cycles === 1) throw missing();
        if (cycles === 2) return {};
        throw stop();
      },
      escrowSyncCall: async () => APPROVAL_REQUIRED,
      waitHeldEpochCall: async () => 1,
      confirmedHeldEpochCall: async () => 2,
      sleepCall: async () => {}, eventCall: async () => {},
      isRetryableCall: () => false, isRefusalCall: () => false,
    }), /fixture stops here/);
    const lines = (await readFile(join(root, "run", "remote-sync.demo.log"), "utf8")).trim().split("\n");
    assert.equal(lines.length, 2);
    assert.match(lines[1], /now holds the newer key/u);
    await assert.rejects(access(join(root, "run", "remote-sync.demo.refusal.json")), { code: "ENOENT" });
  } finally {
    if (previous === undefined) delete process.env.AGMSG_SYNC_CONNECTION_DIR;
    else process.env.AGMSG_SYNC_CONNECTION_DIR = previous;
  }
});
