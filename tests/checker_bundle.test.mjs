// The keys-only checker is one bundled file. It must open exactly what the
// installed code opens and refuse exactly what it refuses.
import assert from "node:assert/strict";
import { copyFile, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
import test from "node:test";
import * as installed from "../scripts/internal/sync-cipher.mjs";
import { isForMember as installedIsForMember } from "../scripts/internal/message-address.mjs";

const manifest = JSON.parse(await readFile(
  new URL("../docs/spec/vectors/age-v1-vectors.json", import.meta.url), "utf8"));
const byName = new Map(manifest.vectors.map((vector) => [vector.name, vector]));

function resolveEnvelope(vector) {
  const source = vector.envelope_from ? byName.get(vector.envelope_from) : vector;
  return { ...source.envelope, ...(vector.envelope_override || {}) };
}

async function outcome(open, input) {
  try { return { ok: await open(input) }; } catch (error) {
    return { error: error.constructor.name, message: error.message };
  }
}

test("the bundled checker opens every pinned vector as the installed code does", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-checker-bundle-"));
  try {
    // From an empty directory: nothing beside it, no node_modules above it.
    const bundlePath = join(scratch, "agmsg-check.mjs");
    await copyFile(new URL("../scripts/internal/vendor/agmsg-check.mjs", import.meta.url), bundlePath);
    const bundled = await import(pathToFileURL(bundlePath).href);

    const identityPaths = {};
    for (const [name, recipientSet] of Object.entries(manifest.recipient_sets)) {
      const path = join(scratch, `${name}.identity`);
      await writeFile(path, `${recipientSet.identity}\n`, { mode: 0o600 });
      identityPaths[name] = path;
    }
    let opened = 0;
    let refused = 0;
    for (const vector of manifest.vectors) {
      const envelope = resolveEnvelope(vector);
      const input = {
        envelope, protocol_version: vector.binding_override?.protocol_version || manifest.binding.protocol_version,
        team_id: vector.binding_override?.team_id || manifest.binding.team_id,
        wire_id: vector.binding_override?.wire_id || manifest.binding.wire_id,
        identity_file: identityPaths[vector.identity],
        expected_recipients: [manifest.recipient_sets.team_a.recipient],
        max_blob_bytes: 1_048_576,
      };
      const here = await outcome(installed.openEnvelope, input);
      const there = await outcome(bundled.openEnvelope, input);
      assert.deepEqual(there, here, vector.name);
      if (here.ok) opened += 1; else refused += 1;
    }
    assert.ok(opened > 0 && refused > 0, `vectors open ${opened}, refuse ${refused}`);

    for (const projection of [{ to_agent: "alice" }, { to_agent: "Alice" }, {}, null]) {
      assert.equal(bundled.isForMember(projection, "alice"), installedIsForMember(projection, "alice"));
    }
  } finally {
    await rm(scratch, { recursive: true });
  }
});

test("run as a program the bundle fires no other module's command line", async () => {
  const scratch = await mkdtemp(join(tmpdir(), "agmsg-checker-program-"));
  try {
    const bundlePath = join(scratch, "agmsg-check.mjs");
    await copyFile(new URL("../scripts/internal/vendor/agmsg-check.mjs", import.meta.url), bundlePath);
    // Each of these is the first argument one of the bundled modules' own
    // command lines answers to. None may start here: no output, no wait on
    // stdin, no failure.
    for (const args of [[], ["seal"], ["seal-batch"], ["seal-batch", "3"], ["roster-kinds"], ["key"]]) {
      const run = spawnSync(process.execPath, [bundlePath, ...args], {
        input: "", encoding: "utf8", timeout: 20000, cwd: scratch,
      });
      assert.equal(run.error, undefined, args.join(" "));
      assert.equal(run.status, 0, `${args.join(" ")}: ${run.stderr}`);
      assert.equal(run.stdout, "", args.join(" "));
      assert.equal(run.stderr, "", args.join(" "));
    }
  } finally {
    await rm(scratch, { recursive: true });
  }
});
