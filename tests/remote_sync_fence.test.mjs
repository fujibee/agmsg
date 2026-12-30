import assert from "node:assert/strict";
import test from "node:test";
import { ESCROW_SYNC_INSTALLED, ESCROW_SYNC_OWN_KEY, KEY_IMPORT_REQUIRED, loadConfigFetchingNewerKey, runEscrowSync, runLoop } from "../scripts/internal/remote-sync.mjs";

const config = { local_team: "demo" };

function importRequired() {
  const error = new Error("key rotation selected epoch 2; import that key out of band before sync can continue");
  error.code = KEY_IMPORT_REQUIRED;
  return error;
}

function stopError() { const stop = new Error("stop"); stop.retryable = false; return stop; }

test("runLoop: a key this machine does not hold fetches it, then asks again without long waits", async () => {
  const syncs = [];
  const sleeps = [];
  let cycles = 0;
  await assert.rejects(() => runLoop(config, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => { cycles += 1; if (cycles <= 2) throw importRequired(); throw stopError(); },
    escrowSyncCall: async (team, fetchNewer) => { syncs.push([team, fetchNewer]); return 0; },
    sleepCall: async (ms) => { sleeps.push(ms); },
    isRetryableCall: () => false,
    isRefusalCall: () => false,
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(syncs, [["demo", true], ["demo", true]]);
  assert.ok(sleeps.every((ms) => ms <= 5000), `waits stayed short: ${sleeps}`);
  assert.equal(cycles, 3);
});

test("runLoop: when the new key was installed the engine reloads its configuration and goes on without waiting", async () => {
  const cfg = { local_team: "demo", marker: "old" };
  const sleeps = [];
  const seen = [];
  let cycles = 0;
  await assert.rejects(() => runLoop(cfg, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async (c) => { cycles += 1; seen.push(c.marker); if (cycles === 1) throw importRequired(); throw stopError(); },
    escrowSyncCall: async () => ESCROW_SYNC_INSTALLED,
    loadConfigCall: async () => ({ local_team: "demo", marker: "new" }),
    sleepCall: async (ms) => { sleeps.push(ms); },
    isRetryableCall: () => false,
    isRefusalCall: () => false,
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(seen, ["old", "new"]);
  assert.deepEqual(sleeps, []);
});

test("runLoop: after a bounded number of tries it says what to run, waits a minute, and does not end (default classifiers)", async () => {
  let syncs = 0;
  let cycles = 0;
  const sleeps = [];
  const records = [];
  const written = [];
  const original = process.stderr.write;
  process.stderr.write = (chunk) => { written.push(String(chunk)); return true; };
  try {
    await assert.rejects(() => runLoop(config, {}, {
      collectInstallBaselineCall: async () => null,
      cycleCall: async () => {
        cycles += 1;
        if (cycles <= 45) throw importRequired();
        throw stopError();
      },
      escrowSyncCall: async () => { syncs += 1; return 0; },
      sleepCall: async (ms) => { sleeps.push(ms); },
      readKeyWaitCall: async () => null,
      waitHeldEpochCall: async () => 1,
      keyWaitLogCall: async (_team, line) => { written.push(line); },
      recordRefusalCall: async (team, record) => { records.push([team, record.code]); },
      eventCall: async () => {},
    }), /stop/);
  } finally { process.stderr.write = original; }
  assert.deepEqual(records, [["demo", KEY_IMPORT_REQUIRED]], "status can show it");
  // 40 quick tries, then the wait is a minute and one more try each time: the
  // engine survives well past the bound instead of ending on this error.
  assert.equal(syncs, 45);
  assert.equal(sleeps.filter((ms) => ms === 60000).length, 6);
  assert.equal(sleeps.filter((ms) => ms === 3000).length, 39);
  const lines = written.filter((text) => text.includes("new one could not be fetched yet"));
  assert.equal(lines.length, 1, "said once");
  assert.ok(lines.length >= 1, "a stated line names what happened");
  assert.doesNotMatch(lines[0], /escrow-install|approval|own key/u);
});

test("runLoop: a team that keeps its own key is told the hand route at once, not escrow-install", async () => {
  let syncs = 0;
  let cycles = 0;
  const records = [];
  const written = [];
  const original = process.stderr.write;
  process.stderr.write = (chunk) => { written.push(String(chunk)); return true; };
  try {
    await assert.rejects(() => runLoop(config, {}, {
      collectInstallBaselineCall: async () => null,
      cycleCall: async () => {
        cycles += 1;
        if (cycles <= 3) throw importRequired();
        throw stopError();
      },
      escrowSyncCall: async () => { syncs += 1; return ESCROW_SYNC_OWN_KEY; },
      sleepCall: async () => {},
      readKeyWaitCall: async () => null,
      waitHeldEpochCall: async () => 1,
      keyWaitLogCall: async (_team, line) => { written.push(line); },
      recordRefusalCall: async (team, record) => { records.push([team, record.code]); },
      eventCall: async () => {},
    }), /stop/);
  } finally { process.stderr.write = original; }
  assert.deepEqual(records, [["demo", KEY_IMPORT_REQUIRED]], "status can show it");
  const lines = written.filter((text) => text.includes("If this team keeps its own key"));
  assert.equal(lines.length, 1, "said once, on the first try");
  assert.match(lines[0], /key\.sh show <the team's name there> --key-id <key-id> --reveal-secret/u);
  assert.match(lines[0], /may differ from this one's/u);
  assert.match(lines[0], /key\.sh' import 'demo' --key-id <key-id> --identity-stdin/u);
  assert.match(lines[0], /sync start/u);
  assert.doesNotMatch(lines[0], /escrow-install/u);
  assert.equal(syncs, 3, "it keeps asking, so a key that does arrive is still taken");
});

test("engine start: a team that keeps its own key names the hand route after the same bounded tries", async () => {
  let tries = 0;
  await assert.rejects(() => loadConfigFetchingNewerKey("demo", "/skill/scripts", {
    loadConfigCall: async () => { throw importRequired(); },
    escrowSyncCall: async () => { tries += 1; return ESCROW_SYNC_OWN_KEY; },
    sleepCall: async () => {},
  }), (error) => {
    assert.match(error.message, /key\.sh' import 'demo' --key-id <key-id> --identity-stdin/u);
    assert.doesNotMatch(error.message, /escrow-install/u);
    return true;
  });
  assert.equal(tries, 10);
});

test("runLoop: after a key rotation becomes effective the newest epoch is sent once", async () => {
  const syncs = [];
  const cfg = { ...config, age_v1_runtime_history: [] };
  let cycles = 0;
  await assert.rejects(() => runLoop(cfg, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async (c) => {
      cycles += 1;
      if (cycles === 2) c.age_v1_runtime_history = [{}];
      if (cycles >= 4) throw stopError();
      return {};
    },
    escrowSyncCall: async (team, fetchNewer) => { syncs.push([team, fetchNewer]); return 0; },
    sleepCall: async () => {},
    isRetryableCall: () => false,
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(syncs, [["demo", false]]);
});

test("runEscrowSync passes only the team and --fetch on the command line, and no secret", async () => {
  const calls = [];
  const spawnCall = (cmd, args, options) => {
    calls.push({ cmd, args, options });
    return { on(event, fn) { if (event === "close") setImmediate(() => fn(10)); }, kill() {} };
  };
  process.env.AGMSG_SYNC_TOKEN = "must-not-leak";
  try {
    assert.equal(await runEscrowSync("demo", "/skill/scripts", true, spawnCall), ESCROW_SYNC_INSTALLED);
  } finally { delete process.env.AGMSG_SYNC_TOKEN; }
  assert.deepEqual(calls[0].args, ["/skill/scripts/remote.sh", "escrow-sync", "demo", "--fetch"]);
  assert.equal(calls[0].options.env.AGMSG_SYNC_TOKEN, undefined);
  await runEscrowSync("demo", "/skill/scripts", false, spawnCall);
  assert.deepEqual(calls[1].args, ["/skill/scripts/remote.sh", "escrow-sync", "demo"]);
});

test("engine start: a team another machine rotated fetches the newer key and loads, bounded", async () => {
  let loads = 0;
  const loaded = await loadConfigFetchingNewerKey("demo", "/skill/scripts", {
    loadConfigCall: async () => { loads += 1; if (loads === 1) throw importRequired(); return { local_team: "demo" }; },
    escrowSyncCall: async () => ESCROW_SYNC_INSTALLED,
    sleepCall: async () => { throw new Error("no wait after an install"); },
  });
  assert.deepEqual(loaded, { local_team: "demo" });
  let tries = 0;
  await assert.rejects(() => loadConfigFetchingNewerKey("demo", "/skill/scripts", {
    loadConfigCall: async () => { throw importRequired(); },
    escrowSyncCall: async () => { tries += 1; return 0; },
    sleepCall: async () => {},
  }), /escrow-install .*sync start/su);
  assert.equal(tries, 10);
  await assert.rejects(() => loadConfigFetchingNewerKey("demo", "/skill/scripts", {
    loadConfigCall: async () => { throw new Error("some other fault"); },
    escrowSyncCall: async () => { throw new Error("must not run"); },
  }), /some other fault/);
});

test("publishIdentityExclusive: two different keys for one key id, only the first is kept", async (t) => {
  const { spawnSync } = await import("node:child_process");
  if (spawnSync("age-keygen", ["--version"]).error) { t.skip("age-keygen is not installed"); return; }
  const { mkdtempSync, writeFileSync, readFileSync, existsSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const { execFileSync } = await import("node:child_process");
  const { publishIdentityExclusive } = await import("../scripts/internal/remote-sync.mjs");
  const dir = mkdtempSync(join(tmpdir(), "agmsg-excl-"));
  const make = (name) => {
    const path = join(dir, name);
    const out = execFileSync("age-keygen", [], { encoding: "utf8" });
    writeFileSync(path, out.split("\n").filter((l) => l.startsWith("AGE-SECRET-KEY-")).join("\n") + "\n", { mode: 0o600 });
    return path;
  };
  const a = make("a.key");
  const b = make("b.key");
  const destination = join(dir, "keys", "epoch-x.key");
  const results = await Promise.allSettled([
    publishIdentityExclusive(destination, a), publishIdentityExclusive(destination, b)]);
  assert.equal(results.filter((r) => r.status === "fulfilled").length, 1);
  assert.equal(results.filter((r) => r.status === "rejected").length, 1);
  const winner = results[0].status === "fulfilled" ? a : b;
  assert.equal(readFileSync(destination, "utf8"), readFileSync(winner, "utf8"));
  // The same key again is accepted and changes nothing.
  await publishIdentityExclusive(destination, winner);
  assert.equal(existsSync(destination), true);
});

test("publishIdentityExclusive: a run cut after the temp file (a stray temp, no key file) is finished by the next run; a run cut after the key file is accepted again", async (t) => {
  const { spawnSync } = await import("node:child_process");
  if (spawnSync("age-keygen", ["--version"]).error) { t.skip("age-keygen is not installed"); return; }
  const { mkdtempSync, writeFileSync, readFileSync, existsSync, mkdirSync, readdirSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const { execFileSync } = await import("node:child_process");
  const { publishIdentityExclusive } = await import("../scripts/internal/remote-sync.mjs");
  const dir = mkdtempSync(join(tmpdir(), "agmsg-cut-"));
  const source = join(dir, "src.key");
  const out = execFileSync("age-keygen", [], { encoding: "utf8" });
  writeFileSync(source, out.split("\n").filter((l) => l.startsWith("AGE-SECRET-KEY-")).join("\n") + "\n", { mode: 0o600 });
  const destination = join(dir, "keys", "epoch-cut.key");
  mkdirSync(join(dir, "keys"), { recursive: true });
  // A run killed after writing its temp file and before the link: a stray temp (a half-written one too), no key file.
  writeFileSync(`${destination}.99999.deadbeef.tmp`, "AGE-SECRET-KEY-HALF", { mode: 0o600 });
  assert.equal(existsSync(destination), false, "a cut before the link leaves no key file, so no half key is ever in use");
  await publishIdentityExclusive(destination, source);
  assert.equal(readFileSync(destination, "utf8"), readFileSync(source, "utf8"));
  // A run killed after the key file and before the configuration step: the next run finds the same key and goes on.
  await publishIdentityExclusive(destination, source);
  assert.equal(readFileSync(destination, "utf8"), readFileSync(source, "utf8"));
  assert.ok(readdirSync(join(dir, "keys")).includes("epoch-cut.key"));
});

test("keyRotationPending: a rotation announced but not yet in force holds new sealing, and clears once it is", async () => {
  const { mkdtempSync, mkdirSync, writeFileSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const { keyRotationPending } = await import("../scripts/internal/remote-sync.mjs");
  const root = mkdtempSync(join(tmpdir(), "agmsg-pending-"));
  mkdirSync(join(root, "teams", "t"), { recursive: true });
  const previous = { teams: process.env.AGMSG_TEAMS_DIR, skill: process.env.SKILL_DIR, home: process.env.AGMSG_HOME };
  process.env.AGMSG_TEAMS_DIR = join(root, "teams");
  process.env.SKILL_DIR = root;
  try {
    const config = { local_team: "t", cipher_profile: "age-v1", age_v1: { epoch_snapshots: [{ history: [{ epoch_revision: "0", effective_from_seq: "1" }] }] } };
    assert.equal(await keyRotationPending(config), false);
    writeFileSync(join(root, "teams", "t", "roster.jsonl"),
      '{"type":"key_rotated","id":"x","epoch":"1","key_id":"k","fingerprint":"f"}\n');
    assert.equal(await keyRotationPending(config), true);
    config.age_v1_runtime_history = [{ epoch_revision: "1", effective_from_seq: "7" }];
    assert.equal(await keyRotationPending(config), false);
  } finally {
    for (const [key, value] of [["AGMSG_TEAMS_DIR", previous.teams], ["SKILL_DIR", previous.skill]]) {
      if (value === undefined) delete process.env[key]; else process.env[key] = value;
    }
  }
});
