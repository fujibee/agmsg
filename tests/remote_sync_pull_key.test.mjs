import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const module = resolve(fileURLToPath(import.meta.url), "..", "..", "scripts", "internal", "remote-sync.mjs");

async function fixture() {
  const dir = await mkdtemp(join(tmpdir(), "agmsg-pull-key-test-"));
  const keyId = "epoch-test";
  const blob = Buffer.from(JSON.stringify({ key_id: keyId }), "utf8").toString("base64");
  const bundle = join(dir, "bundle");
  await writeFile(bundle, JSON.stringify({
    identities: [{ key_id: keyId, identity: "AGE-SECRET-KEY-TEST" }],
    snapshots: [{ history: [{ key_id: keyId, recipients: ["age1test"] }] }],
  }));
  return { dir, blob, bundle };
}

test("the snapshot identity file exists only while it is used", async () => {
  const { withSnapshotIdentity } = await import(module);
  const { blob, bundle } = await fixture();
  let seen;
  await withSnapshotIdentity(blob, bundle, async (file, recipients) => {
    seen = file;
    assert.deepEqual(recipients, ["age1test"]);
    assert.equal((await readFile(file, "utf8")).trim(), "AGE-SECRET-KEY-TEST");
  });
  assert.equal(existsSync(seen), false);
  // no bundle, or no identity for that key: nothing is written and `use` gets null
  assert.equal(await withSnapshotIdentity(blob, undefined, async (file) => file), null);
  assert.equal(await withSnapshotIdentity(
    Buffer.from(JSON.stringify({ key_id: "other" })).toString("base64"), bundle, async (file) => file), null);
});

test("a TERM while the identity file exists removes it and ends with 143", async () => {
  const { blob, bundle } = await fixture();
  const script = `
    import { withSnapshotIdentity } from ${JSON.stringify(module)};
    await withSnapshotIdentity(${JSON.stringify(blob)}, ${JSON.stringify(bundle)}, async (file) => {
      process.stdout.write(file + "\\n");
      process.kill(process.pid, "SIGTERM");
      await new Promise((resolve) => setTimeout(resolve, 5000));
    });`;
  const run = spawnSync(process.execPath, ["--input-type=module", "-e", script], { encoding: "utf8", timeout: 20000 });
  const file = run.stdout.trim();
  assert.ok(file.includes("agmsg-pull-key-"), run.stderr);
  assert.equal(run.status, 143);
  assert.equal(existsSync(file), false);
});
