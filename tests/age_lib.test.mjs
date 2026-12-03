// The bundled age (scripts/internal/age-lib.mjs) against the age program: files made by one open
// with the other, in both directions, so a team keyed on one machine opens on another by either
// path. Cases that need the age program skip where it is not installed; the rest do not need it.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { ageMode, identityFileText, jsDecrypt, jsEncrypt, jsEncryptSync, jsGenerateIdentity, jsRecipientOf }
  from "../scripts/internal/age-lib.mjs";
import { openEnvelope, sealEnvelope } from "../scripts/internal/sync-cipher.mjs";

const manifest = JSON.parse(await readFile(
  new URL("../docs/spec/vectors/age-v1-vectors.json", import.meta.url), "utf8"));
const hasAge = spawnSync("age", ["--version"]).status === 0 && spawnSync("age-keygen", ["--version"]).status === 0;
const needAge = hasAge ? {} : { skip: "age / age-keygen not installed" };
const tool = fileURLToPath(new URL("../scripts/internal/age-tool.mjs", import.meta.url));

async function scratch(fn) {
  const dir = await mkdtemp(join(tmpdir(), "agmsg-age-lib-"));
  try { return await fn(dir); } finally { await rm(dir, { recursive: true, force: true }); }
}

test("JS encrypt, age decrypt: one recipient and several", needAge, async () => {
  await scratch(async (dir) => {
    const a = await jsGenerateIdentity();
    const b = await jsGenerateIdentity();
    const plaintext = Buffer.from("grüße ".repeat(30000)); // several 64 KiB chunks
    const sealed = jsEncryptSync([a.recipient, b.recipient], plaintext);
    for (const [name, key] of [["a", a], ["b", b]]) {
      const file = join(dir, `${name}.key`);
      await writeFile(file, identityFileText(key.identity, key.recipient), { mode: 0o600 });
      const opened = spawnSync("age", ["--decrypt", "--identity", file], { input: sealed });
      assert.equal(opened.status, 0, opened.stderr.toString());
      assert.ok(opened.stdout.equals(plaintext));
    }
  });
});

test("age encrypt, JS decrypt: one recipient and several, and the empty message", needAge, async () => {
  const a = await jsGenerateIdentity();
  const b = await jsGenerateIdentity();
  for (const plaintext of [Buffer.alloc(0), Buffer.from("x"), Buffer.alloc(65536), Buffer.alloc(65537, 7)]) {
    const sealed = spawnSync("age", ["--recipient", a.recipient, "--recipient", b.recipient], { input: plaintext });
    assert.equal(sealed.status, 0);
    assert.ok((await jsDecrypt(a.identity, sealed.stdout)).equals(plaintext));
    assert.ok((await jsDecrypt(b.identity, sealed.stdout)).equals(plaintext));
  }
});

test("JS encrypt, JS decrypt, async and sync agree", async () => {
  const a = await jsGenerateIdentity();
  const data = Buffer.from("same bytes");
  assert.ok((await jsDecrypt(a.identity, await jsEncrypt([a.recipient], data))).equals(data));
  assert.ok((await jsDecrypt(a.identity, jsEncryptSync([a.recipient], data))).equals(data));
});

test("a file for another recipient, and a damaged file, are refused with a stated error", async () => {
  const a = await jsGenerateIdentity();
  const b = await jsGenerateIdentity();
  const sealed = jsEncryptSync([a.recipient], Buffer.from("secret"));
  await assert.rejects(jsDecrypt(b.identity, sealed));
  const damaged = Buffer.from(sealed);
  damaged[damaged.length - 3] ^= 1;
  await assert.rejects(jsDecrypt(a.identity, damaged));
  await assert.rejects(jsDecrypt("", sealed), /no age identity/u);
  await assert.rejects(jsRecipientOf("not an identity"), /not a valid age identity/u);
  assert.throws(() => jsEncryptSync(["age1notarecipient"], Buffer.from("x")), /not a valid age recipient/u);
});

test("keys: the recipient the JS side derives is the one age-keygen derives, from either side's file", needAge, async () => {
  await scratch(async (dir) => {
    const made = await jsGenerateIdentity();
    const file = join(dir, "js.key");
    await writeFile(file, identityFileText(made.identity, made.recipient), { mode: 0o600 });
    assert.equal(spawnSync("age-keygen", ["-y", file]).stdout.toString().trim(), made.recipient);
    const theirs = join(dir, "age.key");
    assert.equal(spawnSync("age-keygen", ["-o", theirs]).status, 0);
    const text = await readFile(theirs, "utf8");
    assert.equal(await jsRecipientOf(text), spawnSync("age-keygen", ["-y", theirs]).stdout.toString().trim());
  });
});

test("age-tool keygen: writes a 0600 identity, refuses to overwrite, derives -y from a file and from stdin", async () => {
  await scratch(async (dir) => {
    const file = join(dir, "k.key");
    const made = spawnSync(process.execPath, [tool, "keygen", "-o", file], { encoding: "utf8" });
    assert.equal(made.status, 0, made.stderr);
    assert.match(made.stderr, /^Public key: age1[0-9a-z]{58}$/mu);
    assert.equal((await stat(file)).mode & 0o777, 0o600);
    const again = spawnSync(process.execPath, [tool, "keygen", "-o", file], { encoding: "utf8" });
    assert.equal(again.status, 1);
    assert.match(again.stderr, /refusing to overwrite/u);
    const fromFile = spawnSync(process.execPath, [tool, "keygen", "-y", file], { encoding: "utf8" }).stdout.trim();
    const fromStdin = spawnSync(process.execPath, [tool, "keygen", "-y"], { encoding: "utf8", input: await readFile(file) }).stdout.trim();
    assert.match(fromFile, /^age1[0-9a-z]{58}$/u);
    assert.equal(fromStdin, fromFile);
    const bad = spawnSync(process.execPath, [tool, "keygen", "-y"], { encoding: "utf8", input: "nonsense\n" });
    assert.equal(bad.status, 1);
    assert.match(bad.stderr, /^agmsg: /u);
  });
});

test("ageMode: the program on PATH is used; without it the bundled age; an explicit missing program is an error to state", async () => {
  await scratch(async (dir) => {
    assert.equal(ageMode({ PATH: dir }), "js");
    await writeFile(join(dir, "age"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    assert.equal(ageMode({ PATH: dir }), process.platform === "win32" ? "js" : "binary");
    assert.equal(ageMode({ PATH: "", AGMSG_AGE_BIN: "/nonexistent/age" }), "binary");
    assert.equal(ageMode({ PATH: dir, AGMSG_AGE_IMPL: "js" }), "js");
    assert.equal(ageMode({ PATH: "", AGMSG_AGE_IMPL: "binary" }), "binary");
  });
});

test("a message sealed by the bundled age opens through the age program's path, and the reverse", needAge, async () => {
  const keys = await jsGenerateIdentity();
  const base = {
    type: "sync_seal", envelope_v: 1, cipher: "age-v1", key_id: manifest.binding.key_id,
    max_blob_bytes: 1_048_576, wire_id: manifest.binding.wire_id,
    team_id: manifest.binding.team_id, protocol_version: 1,
    projection: manifest.canonical_message,
    recipients: [keys.recipient],
  };
  await scratch(async (dir) => {
    const identity = join(dir, "id");
    await writeFile(identity, `${keys.identity}\n`, { mode: 0o600 });
    const open = (envelope) => openEnvelope({ envelope, protocol_version: 1, team_id: base.team_id,
      wire_id: base.wire_id, identity_file: identity, expected_recipients: [keys.recipient], max_blob_bytes: 1_048_576 });
    const saved = { ...process.env };
    try {
      for (const [sealWith, openWith] of [["js", "binary"], ["binary", "js"], ["js", "js"], ["binary", "binary"]]) {
        process.env.AGMSG_AGE_IMPL = sealWith;
        const envelope = sealEnvelope(base);
        process.env.AGMSG_AGE_IMPL = openWith;
        assert.deepEqual(await open(envelope), base.projection, `${sealWith} -> ${openWith}`);
      }
    } finally {
      for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key];
      Object.assign(process.env, saved);
    }
  });
});

// The sealing thread blocks while the helper works, so a helper that cannot start or that stops
// without answering must end in a stated error, never a hang, and a replacement made after a
// timeout must survive the old thread's late exit. Each case runs a script in its own process.
const lib = fileURLToPath(new URL("../scripts/internal/age-lib.mjs", import.meta.url));

async function runScript(dir, body, env) {
  const file = join(dir, "case.mjs");
  await writeFile(file, `const m = await import(${JSON.stringify(lib)});
const { recipient } = await m.jsGenerateIdentity();
const seal = (text) => m.jsEncryptSync([recipient], Buffer.from(text));
${body}
process.exit(0);\n`);
  return spawnSync(process.execPath, [file], { env: { ...process.env, ...env }, encoding: "utf8", timeout: 30000 });
}

test("helper thread: a bundled age that cannot be loaded gives a stated error, not a hang", async () => {
  await scratch(async (dir) => {
    const broken = join(dir, "broken.mjs");
    await writeFile(broken, "throw new Error('cannot start');\n");
    const r = await runScript(dir, `process.env.AGMSG_AGE_VENDOR = ${JSON.stringify(broken)};
try { seal("x"); console.log("sealed"); } catch (e) { console.log("error: " + e.message); }`,
    { AGMSG_AGE_HELPER_TIMEOUT_MS: "2000" });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /error: the bundled age (could not be loaded: cannot start|helper did not answer within 2000 ms)/u);
  });
});

test("helper thread: a helper that stops without answering ends in a stated error within the limit", async () => {
  await scratch(async (dir) => {
    const dying = join(dir, "dying.mjs");
    await writeFile(dying, "process.exit(0);\n");
    const r = await runScript(dir, `process.env.AGMSG_AGE_VENDOR = ${JSON.stringify(dying)};
const t = Date.now();
try { seal("x"); console.log("sealed"); }
catch (e) { console.log("error: " + e.message + " after " + (Date.now() - t < 5000 ? "short" : "long")); }`,
    { AGMSG_AGE_HELPER_TIMEOUT_MS: "1500" });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /error: the bundled age helper did not answer within 1500 ms.* after short/u);
  });
});

test("helper thread: after a timeout, a replacement made before the old exit is delivered is kept and reused", async () => {
  await scratch(async (dir) => {
    const dying = join(dir, "dying.mjs");
    await writeFile(dying, "process.exit(0);\n");
    const r = await runScript(dir, `process.env.AGMSG_AGE_VENDOR = ${JSON.stringify(dying)};
try { seal("x"); } catch {}
delete process.env.AGMSG_AGE_VENDOR;
const out = seal("y");                       // replacement, made before any event has run
const replacement = m._helperForTest();
await new Promise((r) => setTimeout(r, 300)); // the old thread's exit is delivered here
const kept = replacement !== null && m._helperForTest() === replacement;
seal("z");
console.log(out.length > 0 && kept && m._helperForTest() === replacement ? "kept" : "lost");`,
    { AGMSG_AGE_HELPER_TIMEOUT_MS: "1500" });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /kept/u);
  });
});
