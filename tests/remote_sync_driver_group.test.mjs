import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const module_ = fileURLToPath(new URL("../scripts/internal/remote-sync.mjs", import.meta.url));
const posix = process.platform !== "win32";

const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
async function until(check, ms = 5000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { if (check()) return true; await new Promise((r) => setTimeout(r, 50)); }
  return check();
}

test("a timed-out driver is ended together with the process it started", { skip: !posix }, async () => {
  const { killDriverGroup } = await import(module_);
  const dir = mkdtempSync(join(tmpdir(), "agmsg-group-"));
  const pidFile = join(dir, "child.pid");
  // a driver stand-in: bash leads its own group and starts a sleeping child (the shape of a sqlite3 under a driver)
  const child = spawn("bash", ["-c", `sleep 60 & echo $! > '${pidFile}'; wait`], { detached: true, stdio: "ignore" });
  assert.ok(await until(() => existsSync(pidFile) && readFileSync(pidFile, "utf8").trim() !== ""));
  const grandchild = Number(readFileSync(pidFile, "utf8").trim());
  assert.ok(alive(grandchild));
  const closed = new Promise((resolve) => child.on("close", resolve));
  killDriverGroup(child);
  await closed;
  assert.ok(await until(() => !alive(grandchild)), "the sleeping child outlived its driver");
});

test("an engine that exits while a driver runs ends the driver's group", { skip: !posix }, async () => {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-group-"));
  const pidFile = join(dir, "child.pid");
  const harness = `
    import { spawn } from "node:child_process";
    const { liveDriverGroups } = await import(${JSON.stringify(module_)});
    const c = spawn("bash", ["-c", "sleep 60 & echo $! > '${pidFile}'; wait"], { detached: true, stdio: "ignore" });
    liveDriverGroups.add(c.pid);
    await new Promise((r) => setTimeout(r, 700));
    process.exit(0);`;
  const run = spawnSync(process.execPath, ["--input-type=module", "-e", harness], { timeout: 15000 });
  assert.equal(run.status, 0, String(run.stderr));
  const grandchild = Number(readFileSync(pidFile, "utf8").trim());
  assert.ok(await until(() => !alive(grandchild)), "the sleeping child outlived the engine");
});

test("the roster journal is read again only when it changed", async () => {
  const { rosterSequencesFor } = await import(module_);
  const { writeFileSync, appendFileSync } = await import("node:fs");
  const dir = mkdtempSync(join(tmpdir(), "agmsg-roster-"));
  const journal = join(dir, "roster.jsonl");
  const config = { local_team: "demo", server_instance_id: "s1", remote_team_id: "t1" };
  const line = (seq) => JSON.stringify({ type: "roster_synced", server_instance_id: "s1", remote_team_id: "t1", server_seq: String(seq) }) + "\n";
  writeFileSync(journal, line(4));
  const dependencies = { rosterFile: join(dir, "roster.json") };
  assert.deepEqual(await rosterSequencesFor(config, dependencies), ["4"]);
  let reads = 0;
  const counting = { ...dependencies, statCall: async (p) => { reads += 1; return (await import("node:fs/promises")).stat(p); } };
  assert.deepEqual(await rosterSequencesFor(config, counting), ["4"]);
  // an unchanged journal gives the kept answer even if its text is replaced by something unreadable of the same size and time
  const before = (await import("node:fs")).statSync(journal);
  appendFileSync(journal, line(9));
  assert.deepEqual(await rosterSequencesFor(config, dependencies), ["4", "9"]);
  assert.ok(before.size < (await import("node:fs")).statSync(journal).size);
  assert.ok(reads >= 1);
});

test("a driver that exits non-zero while a process it started stays alive does not leave that process behind", { skip: !posix }, async () => {
  const { runDriver } = await import(module_);
  const dir = mkdtempSync(join(tmpdir(), "agmsg-group-"));
  const pidFile = join(dir, "child.pid");
  // the leader starts a sleeper that keeps no pipe open, then fails
  const call = runDriver({ args: ["-c", `sleep 60 >/dev/null 2>&1 & echo $! > '${pidFile}'; exit 3`],
    label: "fixture", operation: "fails", parse: () => null, input: [], team: "t" });
  await assert.rejects(call, /failed/u);
  const sleeper = Number(readFileSync(pidFile, "utf8").trim());
  assert.ok(await until(() => !alive(sleeper)), "the process the driver started outlived it");
});

test("an engine stopped by SIGTERM while it holds the team config lock releases the lock and ends its driver group", { skip: !posix }, async () => {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-sig-"));
  const pidFile = join(dir, "child.pid");
  const ready = join(dir, "ready");
  mkdirSync(join(dir, "teams", "sigteam"), { recursive: true });
  const harness = `
    import { spawn } from "node:child_process";
    import { writeFileSync } from "node:fs";
    const m = await import(${JSON.stringify(module_)});
    m.takeEngineLifetimeLock("sigteam");
    const c = spawn("bash", ["-c", "sleep 60 & echo $! > '${pidFile}'; wait"], { detached: true, stdio: "ignore" });
    m.liveDriverGroups.add(c.pid);
    await m.withTeamConfigLock("sigteam", async () => {
      writeFileSync(${JSON.stringify(ready)}, "x");
      await new Promise((r) => setTimeout(r, 30000));
    });`;
  const engine = spawn(process.execPath, ["--input-type=module", "-e", harness],
    { env: { ...process.env, SKILL_DIR: dir, AGMSG_SYNC_CONNECTION_DIR: dir }, stdio: "ignore" });
  const exited = new Promise((resolve) => engine.on("exit", (code, signal) => resolve({ code, signal })));
  assert.ok(await until(() => existsSync(ready) && existsSync(pidFile) && readFileSync(pidFile, "utf8").trim() !== ""));
  const sleeper = Number(readFileSync(pidFile, "utf8").trim());
  assert.ok(existsSync(join(dir, "teams", "sigteam", ".config.lock")), "the lock is held");
  engine.kill("SIGTERM");
  const result = await exited;
  assert.equal(result.code, 143);
  assert.ok(!existsSync(join(dir, "teams", "sigteam", ".config.lock")), "the config lock was left behind");
  assert.ok(await until(() => !alive(sleeper)), "the driver group outlived the engine");
});

test("an engine that exits while a roster driver holds the team lock lets the driver finish and release it", { skip: !posix }, async () => {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-lockdrv-"));
  const teamDir = join(dir, "teams", "lockteam");
  mkdirSync(teamDir, { recursive: true });
  const ready = join(dir, "ready");
  const done = join(dir, "done");
  const lockLib = fileURLToPath(new URL("../scripts/lib/registry-lock.sh", import.meta.url));
  // the driver stand-in takes the team lock the way the real one does, holds it for a moment, then releases it
  const driver = `. '${lockLib}'; agmsg_lock_acquire '${teamDir}' || exit 1; : > '${ready}'; sleep 1.5; agmsg_lock_release; : > '${done}'`;
  const harness = `
    const m = await import(${JSON.stringify(module_)});
    const call = m.runDriver({ args: ["-c", ${JSON.stringify(driver)}], label: "fixture", operation: "holds",
      parse: () => null, input: [], team: "lockteam", holdsRegistryLock: true });
    call.catch(() => {});
    const { existsSync } = await import("node:fs");
    while (!existsSync(${JSON.stringify(ready)})) await new Promise((r) => setTimeout(r, 20));
    // the engine's SIGTERM handler ends in process.exit(143)
    process.exit(143);`;
  const run = spawnSync(process.execPath, ["--input-type=module", "-e", harness], { timeout: 15000 });
  assert.equal(run.status, 143, String(run.stderr));
  assert.ok(await until(() => existsSync(done), 8000), "the driver was ended before it could release the lock");
  assert.ok(!existsSync(join(teamDir, ".config.lock")), "the team lock was left behind");
  assert.ok(!existsSync(join(teamDir, ".config.lock.holder")), "a holder record was left behind");
});

test("a driver that does not hold the team lock is still ended with the engine", { skip: !posix }, async () => {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-lockdrv-"));
  const pidFile = join(dir, "child.pid");
  const harness = `
    const m = await import(${JSON.stringify(module_)});
    const call = m.runDriver({ args: ["-c", "sleep 60 & echo $! > '${pidFile}'; wait"], label: "fixture",
      operation: "storage", parse: () => null, input: [], team: "t" });
    call.catch(() => {});
    const { existsSync } = await import("node:fs");
    while (!existsSync(${JSON.stringify(pidFile)})) await new Promise((r) => setTimeout(r, 20));
    process.exit(0);`;
  const run = spawnSync(process.execPath, ["--input-type=module", "-e", harness], { timeout: 15000 });
  assert.equal(run.status, 0, String(run.stderr));
  const sleeper = Number(readFileSync(pidFile, "utf8").trim());
  assert.ok(await until(() => !alive(sleeper)), "the storage driver's child outlived the engine");
});
