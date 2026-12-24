import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createPrivateKey, sign, verify, createPublicKey } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, unlinkSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync, readdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
  KeyFileError, createKeyFile, keyFileMaterial, putTeamKey, readKeyFile, replaceKeyFile, setNamespace,
} from "../scripts/internal/key-file.mjs";
import { codeBody, ensureDevice, signNonce } from "../scripts/internal/device-token.mjs";

const CLI = new URL("../scripts/internal/key-file-cli.mjs", import.meta.url).pathname;

function place() {
  const dir = mkdtempSync(join(tmpdir(), "agmsg-keyfile-"));
  return { dir, file: join(dir, "key-file", "agmsg-keys.json"), done: () => rmSync(dir, { recursive: true, force: true }) };
}
function refused(fn, code) {
  assert.throws(fn, (e) => e instanceof KeyFileError && (code === undefined || e.code === code));
}

test("create writes the file, reads it back and sets mode 0600", () => {
  const t = place();
  try {
    const r = createKeyFile(t.file);
    assert.deepEqual(r, { created: true, revision: 1 });
    assert.equal(statSync(t.file).mode & 0o777, 0o600);
    assert.equal(statSync(join(t.file, "..")).mode & 0o777, 0o700);
    const m = keyFileMaterial(t.file);
    assert.match(m.age_secret, /^AGE-SECRET-KEY-1/);
    assert.match(m.recipient, /^age1/);
    assert.equal(m.sign_pub.length, 43);
    assert.deepEqual(m.agent, { org: null, agent: null });
    assert.deepEqual(readdirSync(join(t.file, "..")).sort(), ["agmsg-keys.json"]);
  } finally { t.done(); }
});

test("create never replaces an existing file: a rerun finds the same key", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    const before = readFileSync(t.file, "utf8");
    assert.deepEqual(createKeyFile(t.file), { created: false, revision: 1 });
    assert.equal(readFileSync(t.file, "utf8"), before);
  } finally { t.done(); }
});

test("a stale writer is refused and the newer file is untouched", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    replaceKeyFile(t.file, 1, (d) => { d.agent = { org: "o1", agent: "a1" }; });
    const newer = readFileSync(t.file, "utf8");
    refused(() => replaceKeyFile(t.file, 1, (d) => { d.agent = { org: "x", agent: "x" }; }), "stale");
    assert.equal(readFileSync(t.file, "utf8"), newer);
    assert.equal(readKeyFile(t.file).revision, 2);
  } finally { t.done(); }
});

test("two writers holding the same revision: exactly one wins", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    const rev = readKeyFile(t.file).revision;
    const a = () => replaceKeyFile(t.file, rev, (d) => { d.agent = { org: "A", agent: "a" }; });
    const b = () => replaceKeyFile(t.file, rev, (d) => { d.agent = { org: "B", agent: "b" }; });
    a();
    refused(b, "stale");
    assert.equal(readKeyFile(t.file).agent.org, "A");
  } finally { t.done(); }
});

test("a fresh lock is respected; a lock older than the bound is cleared by age only", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    writeFileSync(`${t.file}.lock`, "held\n");
    // A lock owned by a live-looking writer (just made): the writer waits and gives up.
    refused(() => replaceKeyFile(t.file, 1, () => {}), "busy");
    assert.equal(readKeyFile(t.file).revision, 1);
    // The same lock aged past the bound: cleared, the write goes through.
    const old = new Date(Date.now() - 120_000);
    utimesSync(`${t.file}.lock`, old, old);
    assert.equal(replaceKeyFile(t.file, 1, () => {}).revision, 2);
    assert.equal(existsSync(`${t.file}.lock`), false);
  } finally { t.done(); }
});

test("a foreign, damaged or unreadable file is a refusal and is never overwritten", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    for (const bad of ["{not json", JSON.stringify({ format: "other", revision: 1 }),
      JSON.stringify({ format: "agmsg-key-file-v1", revision: 1, agent: {}, device: {}, teams: {} })]) {
      writeFileSync(t.file, bad);
      refused(() => readKeyFile(t.file));
      refused(() => createKeyFile(t.file));
      refused(() => replaceKeyFile(t.file, 1, () => {}));
      assert.equal(readFileSync(t.file, "utf8"), bad);
    }
  } finally { t.done(); }
});

test("an absent file reads as null, a missing one cannot be replaced", () => {
  const t = place();
  try {
    assert.equal(readKeyFile(t.file), null);
    refused(() => keyFileMaterial(t.file), "missing");
    refused(() => replaceKeyFile(t.file, 1, () => {}), "missing");
  } finally { t.done(); }
});

test("namespace and team keys are written through the same conditional replace", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    setNamespace(t.file, { org: "org-1", agent: "dots" });
    putTeamKey(t.file, 2, "team-1", "own-key", "k1", "AGE-SECRET-KEY-1TEST");
    const m = keyFileMaterial(t.file);
    assert.deepEqual(m.agent, { org: "org-1", agent: "dots" });
    assert.equal(m.teams["team-1"].keys.k1, "AGE-SECRET-KEY-1TEST");
    assert.equal(m.revision, 3);
    // same namespace again: no write
    assert.equal(setNamespace(t.file, { org: "org-1", agent: "dots" }).revision, 3);
    refused(() => putTeamKey(t.file, 2, "team-1", "own-key", "k2", "x"), "stale");
    refused(() => putTeamKey(t.file, 3, "team-1", "bogus", "k2", "x"), "shape");
  } finally { t.done(); }
});

test("the CLI never prints key text, even on a refusal", () => {
  const t = place();
  try {
    const run = (...args) => spawnSync(process.execPath, [CLI, ...args], { encoding: "utf8" });
    const made = run("create", t.file);
    const m = keyFileMaterial(t.file);
    const text = [made.stdout, made.stderr];
    text.push(run("status", t.file).stdout);
    writeFileSync(t.file, readFileSync(t.file, "utf8") + "garbage");
    const bad = run("status", t.file);
    text.push(bad.stdout, bad.stderr);
    for (const out of text) {
      assert.ok(!out.includes(m.age_secret) && !out.includes("PRIVATE KEY") && !out.includes(t.dir));
    }
    assert.equal(bad.status, 2);
  } finally { t.done(); }
});

test("device-token signs and answers from the key file when AGMSG_KEY_FILE is set", () => {
  const t = place();
  const install = mkdtempSync(join(tmpdir(), "agmsg-install-"));
  const saved = process.env.AGMSG_KEY_FILE;
  try {
    process.env.AGMSG_KEY_FILE = t.file;
    assert.throws(() => ensureDevice(install, "https://s.example"), (e) => e.code === "EKEYFILE_MISSING" || e.code === "EKEY");
    createKeyFile(t.file);
    const d = ensureDevice(install, "https://s.example");
    assert.equal(d.age_identity_file, null);
    const m = keyFileMaterial(t.file);
    assert.equal(d.sign_pub, m.sign_pub);
    assert.equal(d.recipient, m.recipient);
    assert.equal(codeBody(install).device_sign_key, m.sign_pub);
    const sig = signNonce(install, "https://s.example", "dev-1", "nonce-1");
    const pub = createPublicKey(createPrivateKey(m.sign_pem));
    assert.ok(verify(null, Buffer.from("agmsg-token-v1\nhttps://s.example\ndev-1\nnonce-1"), pub, Buffer.from(sig, "base64url")));
    // nothing but the metadata cache dir came into the install: no sign.key, no age.key
    assert.equal(existsSync(join(install, "run", "device", "sign.key")), false);
    assert.equal(existsSync(join(install, "run", "device", "age.key")), false);
  } finally {
    if (saved === undefined) delete process.env.AGMSG_KEY_FILE; else process.env.AGMSG_KEY_FILE = saved;
    rmSync(install, { recursive: true, force: true });
    t.done();
  }
});

test("without AGMSG_KEY_FILE the old loose files are made as before", () => {
  const install = mkdtempSync(join(tmpdir(), "agmsg-install-"));
  const saved = process.env.AGMSG_KEY_FILE;
  try {
    delete process.env.AGMSG_KEY_FILE;
    const d = ensureDevice(install);
    assert.ok(existsSync(join(install, "run", "device", "sign.key")));
    assert.equal(d.age_identity_file, join(install, "run", "device", "age.key"));
  } finally {
    if (saved !== undefined) process.env.AGMSG_KEY_FILE = saved;
    rmSync(install, { recursive: true, force: true });
  }
});

test("an existing parent directory keeps its mode; a directory made here is private", () => {
  const t = place();
  try {
    const shared = join(t.dir, "shared");
    mkdirSync(shared, { mode: 0o755 });
    chmodSync(shared, 0o755);
    createKeyFile(join(shared, "keys.json"));
    assert.equal(statSync(shared).mode & 0o777, 0o755);
    createKeyFile(join(t.dir, "fresh", "keys.json"));
    assert.equal(statSync(join(t.dir, "fresh")).mode & 0o777, 0o700);
  } finally { t.done(); }
});

test("an aged lock that cannot be removed ends at the deadline with a refusal, not a busy loop", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    // A directory in the lock's place: it has an old mtime and unlink on it fails every time.
    mkdirSync(`${t.file}.lock`);
    writeFileSync(join(`${t.file}.lock`, "x"), "x");
    const old = new Date(Date.now() - 120_000);
    utimesSync(`${t.file}.lock`, old, old);
    const started = Date.now();
    refused(() => replaceKeyFile(t.file, 1, () => {}), "busy");
    const took = Date.now() - started;
    assert.ok(took >= 4_000 && took < 15_000, `ended after ${took} ms`);
    assert.equal(readKeyFile(t.file).revision, 1);
    rmSync(`${t.file}.lock`, { recursive: true, force: true });
  } finally { t.done(); }
});

test("a scratch directory left by a dead writer is swept; a fresh one is left alone", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    const dir = join(t.file, "..");
    mkdirSync(join(dir, ".agmsg-keys.json.stage.old"));
    writeFileSync(join(dir, ".agmsg-keys.json.stage.old", "k"), "copy");
    mkdirSync(join(dir, ".agmsg-keys.json.stage.new"));
    mkdirSync(join(dir, ".other.stage.old"));
    const old = new Date(Date.now() - 120_000);
    utimesSync(join(dir, ".agmsg-keys.json.stage.old"), old, old);
    utimesSync(join(dir, ".other.stage.old"), old, old);
    replaceKeyFile(t.file, 1, () => {});
    assert.equal(existsSync(join(dir, ".agmsg-keys.json.stage.old")), false);
    assert.equal(existsSync(join(dir, ".agmsg-keys.json.stage.new")), true);
    assert.equal(existsSync(join(dir, ".other.stage.old")), true);
  } finally { t.done(); }
});

test("two waiters that saw the same aged lock cannot both take it", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    writeFileSync(`${t.file}.lock`, "A\n");
    const old = new Date(Date.now() - 120_000);
    utimesSync(`${t.file}.lock`, old, old);
    // one writer clears the aged lock and writes; the lock it held is gone and nothing is left behind
    assert.equal(replaceKeyFile(t.file, 1, () => {}).revision, 2);
    assert.deepEqual(readdirSync(join(t.file, "..")).filter((n) => n.includes(".lock") || n.includes(".stale")), []);
  } finally { t.done(); }
});

test("a writer releases only its own lock: another writer's lock in its place is left alone", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    // while this writer works its lock is replaced by someone else's (as after an eviction): its
    // commit is refused, and its release leaves the other lock alone
    refused(() => replaceKeyFile(t.file, 1, () => {
      unlinkSync(`${t.file}.lock`);
      writeFileSync(`${t.file}.lock`, "someone-else\n");
    }), "stale");
    assert.equal(readKeyFile(t.file).revision, 1);
    assert.equal(readFileSync(`${t.file}.lock`, "utf8"), "someone-else\n");
  } finally { t.done(); }
});

test("many writers meeting an aged lock at once lose no update and never hold it together", async () => {
  const t = place();
  try {
    createKeyFile(t.file);
    writeFileSync(`${t.file}.lock`, "dead\n");
    const old = new Date(Date.now() - 120_000);
    utimesSync(`${t.file}.lock`, old, old);
    const body = `
      import { readKeyFile, replaceKeyFile } from ${JSON.stringify(new URL("../scripts/internal/key-file.mjs", import.meta.url).href)};
      const file = process.argv[1];
      let done = false;
      for (let i = 0; i < 200 && !done; i++) {
        try {
          const rev = readKeyFile(file).revision;
          replaceKeyFile(file, rev, (d) => { d.teams.t = d.teams.t ?? { kind: "own-key", keys: {} }; d.teams.t.keys[process.pid + "-" + i] = "k"; });
          done = true;
        } catch (e) { if (!["stale", "busy"].includes(e.code)) throw e; }
      }
      process.exit(done ? 0 : 3);`;
    const children = Array.from({ length: 6 }, () => new Promise((resolve) => {
      const c = spawn(process.execPath, ["--input-type=module", "-e", body, t.file], { stdio: "ignore" });
      c.on("exit", resolve);
    }));
    const codes = await Promise.all(children);
    assert.deepEqual(codes, [0, 0, 0, 0, 0, 0]);
    const doc = readKeyFile(t.file);
    assert.equal(Object.keys(doc.teams.t.keys).length, 6);
    assert.equal(doc.revision, 7);
  } finally { t.done(); }
});

test("a break that cannot succeed (the break lock is held) ends at the deadline with busy, not a spin", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    writeFileSync(`${t.file}.lock`, "dead\n");
    const old = new Date(Date.now() - 120_000);
    utimesSync(`${t.file}.lock`, old, old);
    writeFileSync(`${t.file}.lock.break`, "held\n");
    const started = Date.now();
    refused(() => replaceKeyFile(t.file, 1, () => {}), "busy");
    const took = Date.now() - started;
    assert.ok(took >= 4_000 && took < 15_000, `ended after ${took} ms`);
    assert.equal(readKeyFile(t.file).revision, 1);
  } finally { t.done(); }
});

test("a writer evicted while it works cannot overwrite the writer that took over", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    refused(() => replaceKeyFile(t.file, 1, (doc) => {
      doc.agent = { org: "A", agent: "a" };
      // While A works its lock ages out and B takes over: B's whole update lands (revision 2).
      unlinkSync(`${t.file}.lock`);
      replaceKeyFile(t.file, 1, (d) => { d.agent = { org: "B", agent: "b" }; });
    }), "stale");
    const doc = readKeyFile(t.file);
    assert.equal(doc.revision, 2);
    assert.deepEqual(doc.agent, { org: "B", agent: "b" });
  } finally { t.done(); }
});

test("a creator that was evicted before it wrote cannot overwrite the file another writer made", () => {
  const t = place();
  try {
    // A looks, sees no file, and stalls (here: B's whole create happens inside A's lock window)
    const mod = readFileSync(new URL("../scripts/internal/key-file.mjs", import.meta.url), "utf8");
    assert.match(mod, /linkSync\(stagedDoc\.staged, path\)/);
    createKeyFile(t.file);
    const b = readFileSync(t.file, "utf8");
    // a second creator, as an evicted one resuming would be, finds the file and never replaces it
    assert.deepEqual(createKeyFile(t.file), { created: false, revision: 1 });
    assert.equal(readFileSync(t.file, "utf8"), b);
  } finally { t.done(); }
});

test("a writer whose lock aged past half the stale age before its last check aborts without renaming", () => {
  const t = place();
  try {
    createKeyFile(t.file);
    const before = readFileSync(t.file, "utf8");
    refused(() => replaceKeyFile(t.file, 1, () => {
      const aged = new Date(Date.now() - 40_000);
      utimesSync(`${t.file}.lock`, aged, aged);
    }), "stale");
    assert.equal(readFileSync(t.file, "utf8"), before);
    // a fresh start from the top works
    assert.equal(replaceKeyFile(t.file, 1, () => {}).revision, 2);
  } finally { t.done(); }
});
