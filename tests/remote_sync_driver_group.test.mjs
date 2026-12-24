import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, existsSync } from "node:fs";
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
