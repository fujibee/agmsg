// The key file: one small file that holds this agent's keys and nothing else.
//
// Contents: the device signing key and the device age key, the team keys of every team the
// device is in, and the agent's own namespace (org and agent). No server state lives in it
// (no device id, token, cursor or locator): after a reset the server is asked who this key is.
//
// Rules
//   - Written BEFORE an approval is asked for: createKeyFile() generates, writes atomically,
//     and reads the file back; only then does an approval bind that key.
//   - Read by path only. Nothing here prints, logs or returns key text except
//     keyFileMaterial(), which hands it to the caller in memory.
//   - Replacement is atomic and conditional: replaceKeyFile() takes a lock, compares the
//     revision inside the file, and renames only when it is unchanged. A stale writer is
//     refused and the file is left exactly as it was. A lock is cleared only by age (the
//     lock file's own mtime), never by process id: a pid means nothing on a shared mount.
//   - Mode 0600 (directory 0700) where the host has modes; otherwise the host's own rule
//     applies and the README says so.
//
// Stdlib only and no install-directory assumption, so a bundler can take this file whole.
import { createPrivateKey, createPublicKey, generateKeyPairSync, randomBytes } from "node:crypto";
import {
  chmodSync, closeSync, constants, fsyncSync, linkSync, lstatSync, mkdirSync, mkdtempSync, openSync,
  readdirSync, readFileSync, renameSync, rmSync, statSync, unlinkSync, writeFileSync, writeSync,
} from "node:fs";
import { basename, dirname, join } from "node:path";

export const KEY_FILE_FORMAT = "agmsg-key-file-v1";
export const LOCK_STALE_MS = 60_000;
const LOCK_WAIT_MS = 5_000;
const TEAM_KINDS = ["own-key", "service-key"];
const BECH32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";

// A refusal to read or write this file. Messages never carry the path or any key bytes.
export class KeyFileError extends Error {
  constructor(code, message) {
    super(message);
    this.name = "KeyFileError";
    this.code = code;
  }
}

// ---- key text (shared with device-token.mjs so both paths make the same bytes) ----------------

function polymod(values) {
  const gen = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  let chk = 1;
  for (const v of values) {
    const top = chk >>> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (let i = 0; i < 5; i++) if ((top >>> i) & 1) chk ^= gen[i];
  }
  return chk >>> 0;
}

export function bech32Encode(hrp, bytes) {
  const data = [];
  let acc = 0;
  let bits = 0;
  for (const byte of bytes) {
    acc = (acc << 8) | byte;
    bits += 8;
    while (bits >= 5) { bits -= 5; data.push((acc >>> bits) & 31); }
  }
  if (bits > 0) data.push((acc << (5 - bits)) & 31);
  const expand = [...hrp].map((c) => c.charCodeAt(0) >>> 5)
    .concat([0], [...hrp].map((c) => c.charCodeAt(0) & 31));
  const mod = polymod(expand.concat(data, [0, 0, 0, 0, 0, 0])) ^ 1;
  const checksum = Array.from({ length: 6 }, (_, i) => (mod >>> (5 * (5 - i))) & 31);
  return `${hrp}1${data.concat(checksum).map((n) => BECH32[n]).join("")}`;
}

export function ageSecretBytes(line) {
  const lower = line.toLowerCase();
  const data = [...lower.slice(lower.lastIndexOf("1") + 1)].map((c) => BECH32.indexOf(c)).slice(0, -6);
  const out = [];
  let acc = 0;
  let bits = 0;
  for (const v of data) {
    acc = (acc << 5) | v;
    bits += 5;
    if (bits >= 8) { bits -= 8; out.push((acc >>> bits) & 255); }
  }
  return Buffer.from(out);
}

export function ageRecipientOfSecret(secretLine) {
  const jwk = createPrivateKey({ key: Buffer.concat([
    Buffer.from("302e020100300506032b656e04220420", "hex"), ageSecretBytes(secretLine.trim()),
  ]), format: "der", type: "pkcs8" }).export({ format: "jwk" });
  return bech32Encode("age", Buffer.from(jwk.x, "base64url"));
}

export function signPublicOfPem(pem) {
  const pub = createPublicKey(createPrivateKey(pem));
  return pub.export({ format: "der", type: "spki" }).subarray(-32).toString("base64url");
}

export function generateDeviceKeys() {
  const sign = generateKeyPairSync("ed25519").privateKey.export({ format: "pem", type: "pkcs8" });
  const raw = Buffer.from(generateKeyPairSync("x25519").privateKey.export({ format: "jwk" }).d, "base64url");
  return { sign_pem: sign, age_secret: bech32Encode("age-secret-key-", raw).toUpperCase() };
}

// ---- shape ---------------------------------------------------------------------------------------

const isObject = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const isText = (v) => typeof v === "string" && v.length > 0;

function refuse(code, message) { throw new KeyFileError(code, message); }

function validate(doc) {
  if (!isObject(doc) || doc.format !== KEY_FILE_FORMAT) {
    refuse("format", "this is not an agmsg key file of a version this agmsg reads; the file was left untouched");
  }
  const ok = Number.isInteger(doc.revision) && doc.revision >= 1
    && isObject(doc.agent) && (doc.agent.org === null || isText(doc.agent.org))
    && (doc.agent.agent === null || isText(doc.agent.agent))
    && isObject(doc.device) && isText(doc.device.sign_pem) && isText(doc.device.age_secret)
    && isObject(doc.teams)
    && Object.values(doc.teams).every((t) => isObject(t) && TEAM_KINDS.includes(t.kind) && isObject(t.keys)
      && Object.values(t.keys).every(isText));
  if (!ok) refuse("shape", "the key file is damaged or incomplete; the file was left untouched");
  return doc;
}

// ---- read ----------------------------------------------------------------------------------------

// Absent (nothing at that path) is `null`; a file that is there and cannot be read or is not a
// key file is a refusal. Never one read as the other.
export function readKeyFile(path) {
  let text;
  try {
    text = readFileSync(path, "utf8");
  } catch (cause) {
    if (cause?.code === "ENOENT") {
      let present = true;
      try { lstatSync(path); } catch (inner) { present = inner?.code !== "ENOENT"; }
      if (!present) return null;
    }
    refuse("unreadable", "the key file is there but cannot be read; the file was left untouched");
  }
  let doc;
  try { doc = JSON.parse(text); } catch { refuse("shape", "the key file is damaged or incomplete; the file was left untouched"); }
  return validate(doc);
}

// What a signer or the checker needs, in memory only. No install directory involved.
export function keyFileMaterial(path) {
  const doc = readKeyFile(path);
  if (!doc) refuse("missing", "there is no key file at the given place");
  return {
    sign_pem: doc.device.sign_pem,
    age_secret: doc.device.age_secret,
    sign_pub: signPublicOfPem(doc.device.sign_pem),
    recipient: ageRecipientOfSecret(doc.device.age_secret),
    agent: { org: doc.agent.org, agent: doc.agent.agent },
    teams: doc.teams,
    revision: doc.revision,
  };
}

// ---- write ---------------------------------------------------------------------------------------

// Private mode goes only on a directory this code makes. An existing directory (a shared mount,
// a parent somebody else owns) keeps its permissions as they are.
function ensurePrivateDir(dir) {
  const made = mkdirSync(dir, { recursive: true, mode: 0o700 });
  if (made !== undefined) {
    try { chmodSync(dir, 0o700); } catch { /* a mount without permission bits */ }
  }
}

// Scratch directories are named for the one key file they belong to, so a sweep never reaches
// anything else that lives in the same directory.
const stagePrefix = (path) => `.${basename(path)}.stage.`;

function stageAndSync(path, text) {
  const dir = dirname(path);
  const scratch = mkdtempSync(join(dir, stagePrefix(path)));
  const staged = join(scratch, "k");
  const fd = openSync(staged, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600);
  try {
    writeSync(fd, text);
    try { fsyncSync(fd); } catch { /* a mount that cannot sync */ }
  } finally { closeSync(fd); }
  try { chmodSync(staged, 0o600); } catch { /* see above */ }
  return { scratch, staged };
}

function sleepMs(ms) { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms); }

// A scratch directory left by a process that died between staging and cleanup holds a second copy
// of the key text: those older than the lock bound are removed before a new one is made.
function sweepStale(path) {
  const dir = dirname(path);
  let names;
  try { names = readdirSync(dir); } catch { return; }
  for (const name of names) {
    if (!name.startsWith(stagePrefix(path))) continue;
    try {
      const path = join(dir, name);
      if (Date.now() - statSync(path).mtimeMs > LOCK_STALE_MS) rmSync(path, { recursive: true, force: true });
    } catch { /* gone already */ }
  }
}

// Removing an aged lock is itself serialized by a second lock (the break lock, taken the same way),
// and the lock is looked at again under it: only the very file that was judged aged is removed.
// A fresh lock a faster waiter has just taken is never removed, and no lock name is ever free
// while somebody holds it. A holder that works longer than the bound is treated as dead and its
// lock is removed; its commit then finds its token gone (owns() is false) or its lock older than
// half the bound, and is refused, see replaceKeyFile and publishReplace for the remaining limit.
function breakStale(path, lock, seen) {
  const breaker = `${lock}.break`;
  let staged;
  try { staged = stageAndSync(path, "break\n"); } catch { return false; }
  try {
    try { linkSync(staged.staged, breaker); } catch (error) {
      if (error.code !== "EEXIST") return false;
      try { if (Date.now() - statSync(breaker).mtimeMs > LOCK_STALE_MS) unlinkSync(breaker); } catch { /* gone */ }
      return false;
    }
    try {
      const now = statSync(lock);
      if (now.ino === seen.ino && now.dev === seen.dev && Date.now() - now.mtimeMs > LOCK_STALE_MS) {
        unlinkSync(lock);
        return true;
      }
      return false;
    } catch (error) { return error.code === "ENOENT"; }
    finally { try { unlinkSync(breaker); } catch { /* gone */ } }
  } finally { rmSync(staged.scratch, { recursive: true, force: true }); }
}

// The lock is a hard link to a staged file: link() fails if the name exists, on a local disk and
// on a shared mount. It is cleared only when its own mtime is older than LOCK_STALE_MS.
function withLock(path, work) {
  const dir = dirname(path);
  const lock = `${path}.lock`;
  const deadline = Date.now() + LOCK_WAIT_MS;
  sweepStale(path);
  let stagedLock;
  const token = `${randomBytes(12).toString("hex")}\n`;
  try { stagedLock = stageAndSync(path, token); } catch { refuse("lock", "the key file cannot be locked here; the file was left untouched"); }
  const { scratch, staged } = stagedLock;
  try {
    for (;;) {
      try { linkSync(staged, lock); break; } catch (error) {
        if (error.code !== "EEXIST") refuse("lock", "the key file cannot be locked here; the file was left untouched");
      }
      try {
        const seen = statSync(lock);
        if (Date.now() - seen.mtimeMs > LOCK_STALE_MS) {
          if (!seen.isFile()) throw Object.assign(new Error("lock is not a file"), { code: "ENOTFILE" });
          // Only a removal that happened retries at once; every failed attempt waits and meets the deadline.
          if (breakStale(path, lock, seen)) continue;
        }
      } catch (error) {
        // The lock vanished between the link and the look: try again at once. Any other error
        // (cannot stat it, cannot remove an aged one) is not transient: it waits and ends at the deadline.
        if (error.code === "ENOENT") continue;
      }
      if (Date.now() > deadline) refuse("busy", "another writer holds the key file; the file was left untouched, try again");
      sleepMs(25);
    }
    // Released only when it is still this writer's own lock (its token inside).
    const owns = () => { try { return readFileSync(lock, "utf8") === token; } catch { return false; } };
    const lockAge = () => { try { return Date.now() - statSync(lock).mtimeMs; } catch { return Infinity; } };
    try { return work(owns, lockAge); } finally {
      try { if (readFileSync(lock, "utf8") === token) unlinkSync(lock); } catch { /* already gone or not ours */ }
    }
  } finally { rmSync(scratch, { recursive: true, force: true }); }
}

// The new content is staged and synced BEFORE any ownership check, so what is left between the
// last check and the publishing step is one system call, not a write and a sync.
function stageDoc(path, doc) { return stageAndSync(path, `${JSON.stringify(doc)}\n`); }

// Create: published by link(), which never replaces. A creator that was evicted and resumes finds
// the file another writer made and is refused; it cannot overwrite it.
function publishNew(path, stagedDoc) {
  try { linkSync(stagedDoc.staged, path); } catch (error) {
    if (error.code === "EEXIST") refuse("exists", "a key file was made meanwhile; read it again. The file was left untouched");
    throw error;
  }
}

// Replace: checks, then renames at once. Rename replaces by name, so this is a bounded gap, not an
// exclusion proof. The writer renames only while it still owns the lock AND its lock is younger
// than half the stale age. The remaining limit: a writer paused for longer than half the stale age
// AFTER that check can overwrite a newer write, and nothing detects it afterwards. Accepted and
// stated in the PR; checking after the rename cannot see it (the writer reads back its own file).
function publishReplace(path, stagedDoc, stillMine) {
  if (!stillMine()) refuse("stale", "a newer key file is there; read it again and retry. The file was left untouched");
  renameSync(stagedDoc.staged, path);
}

function sameDoc(a, b) { return JSON.stringify(a) === JSON.stringify(b); }

// Generates, writes and reads back. Run it BEFORE asking for an approval. An existing file is
// never replaced: it is returned as it is (the same key), so a reset or a rerun resumes.
export function createKeyFile(path, { agent = null, org = null } = {}) {
  ensurePrivateDir(dirname(path));
  return withLock(path, () => {
    const existing = readKeyFile(path);
    if (existing) return { created: false, revision: existing.revision };
    const doc = {
      format: KEY_FILE_FORMAT, revision: 1, agent: { org, agent },
      device: generateDeviceKeys(), teams: {},
    };
    const stagedDoc = stageDoc(path, doc);
    try { publishNew(path, stagedDoc); } finally { rmSync(stagedDoc.scratch, { recursive: true, force: true }); }
    const back = readKeyFile(path);
    if (!back || !sameDoc(back, doc)) refuse("readback", "the key file was written but did not read back the same; it cannot be used");
    return { created: true, revision: back.revision };
  });
}

// Atomic and conditional. `change(doc)` edits a copy; the file is replaced only when its
// revision is still `expectedRevision`. A stale writer is refused and the file stays as it was.
export function replaceKeyFile(path, expectedRevision, change) {
  if (!readKeyFile(path)) refuse("missing", "there is no key file at the given place");
  return withLock(path, (owns, lockAge) => {
    const current = readKeyFile(path);
    if (!current) refuse("missing", "there is no key file at the given place");
    if (current.revision !== expectedRevision) {
      refuse("stale", "a newer key file is there; read it again and retry. The file was left untouched");
    }
    const next = JSON.parse(JSON.stringify(current));
    change(next);
    next.revision = current.revision + 1;
    validate(next);
    const stagedDoc = stageDoc(path, next);
    try {
      publishReplace(path, stagedDoc, () => owns() && lockAge() < LOCK_STALE_MS / 2
        && readKeyFile(path)?.revision === expectedRevision);
    } finally { rmSync(stagedDoc.scratch, { recursive: true, force: true }); }
    const back = readKeyFile(path);
    if (!sameDoc(back, next)) refuse("readback", "the key file was written but did not read back the same");
    return { revision: back.revision };
  });
}

// Sets the agent's namespace once the server has named the organisation (at approval).
export function setNamespace(path, { org, agent }) {
  const current = readKeyFile(path);
  if (!current) refuse("missing", "there is no key file at the given place");
  if (current.agent.org === org && current.agent.agent === agent) return { revision: current.revision };
  return replaceKeyFile(path, current.revision, (doc) => { doc.agent = { org, agent }; });
}

// Adds or replaces one team key; used by unlock and handoff (a later change) with the same rules.
export function putTeamKey(path, expectedRevision, teamId, kind, keyId, secret) {
  if (!TEAM_KINDS.includes(kind)) refuse("shape", "unknown team kind; the file was left untouched");
  return replaceKeyFile(path, expectedRevision, (doc) => {
    doc.teams[teamId] = doc.teams[teamId] ?? { kind, keys: {} };
    doc.teams[teamId].kind = kind;
    doc.teams[teamId].keys[keyId] = secret;
  });
}
