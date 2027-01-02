// age without the age binary.
//
// agmsg's end-to-end encryption and the key bundle a server holds for a second machine are
// age X25519 files. The age and age-keygen programs do that work when they are on PATH. A new
// user has neither, and is never asked to install them: when they are missing, the same
// operations run here, through the vendored age implementation (./vendor/age.mjs, built from
// the pinned age-encryption package; see tools/vendor-age/README.md). The files are the same
// format either way, so a team keyed by one machine opens on another by either path.
//
//   JS_AGE_VERSION       what a team's age configuration records when the JS path is in use
//   ageMode()            "binary" when the age program is on PATH or AGMSG_AGE_BIN names one,
//                        "js" when neither is so. AGMSG_AGE_IMPL=js|binary forces one (tests).
//   jsEncryptSync        recipients[], plaintext -> age file bytes. Synchronous because the
//                        callers (sealEnvelope and the seal-batch workers) are; the work runs on a
//                        helper thread this thread waits on.
//   jsDecrypt            identity text, age file -> plaintext (async)
//   jsGenerateIdentity   -> { identity, recipient }
//   jsRecipientOf        identity text -> recipient
//   identityFileText     the text age-keygen -o writes for an identity
//
// Failures throw an Error with a stated message; nothing here falls back silently.

import { accessSync, constants, statSync } from "node:fs";
import { delimiter, isAbsolute, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { MessageChannel, Worker, isMainThread, parentPort, receiveMessageOnPort, workerData }
  from "node:worker_threads";

// AGMSG_AGE_VENDOR names another module to load instead of the bundled one (tests).
let vendored = null;
async function age() {
  // The bundled path is a plain string literal in its own import() so a bundler
  // (tools/checker) can follow it and carry the module inside its one file.
  if (process.env.AGMSG_AGE_VENDOR) {
    vendored ??= await import(pathToFileURL(resolve(process.env.AGMSG_AGE_VENDOR)).href);
  } else {
    vendored ??= await import("./vendor/age.mjs");
  }
  return vendored;
}

function executableOnPath(name, env) {
  const names = process.platform === "win32" ? [name, `${name}.exe`, `${name}.cmd`] : [name];
  if (isAbsolute(name) || name.includes("/") || name.includes("\\")) {
    return names.some((n) => { try { accessSync(n, constants.X_OK); return statSync(n).isFile(); } catch { return false; } });
  }
  for (const dir of String(env.PATH ?? "").split(delimiter)) {
    if (!dir) continue;
    for (const n of names) {
      try {
        const file = join(dir, n);
        accessSync(file, constants.X_OK);
        if (statSync(file).isFile()) return true;
      } catch { /* next */ }
    }
  }
  return false;
}

// Looked up on every call, not cached: a PATH or AGMSG_AGE_BIN that changes under a long-lived
// process (a test, a user who installs age while the engine runs) is honoured at the next call,
// and the lookup is a few stat calls with no process started.
export function ageMode(env = process.env) {
  if (env.AGMSG_AGE_IMPL === "js") return "js";
  if (env.AGMSG_AGE_IMPL === "binary") return "binary";
  // A program named explicitly that is not there is a mistake to state, not a reason to fall back.
  if (env.AGMSG_AGE_BIN) return "binary";
  return executableOnPath("age", env) ? "binary" : "js";
}

// The version string recorded in a team's age configuration. Informational only.
export const JS_AGE_VERSION = "agmsg-js-age (age-encryption 0.3.1)";

export async function jsGenerateIdentity() {
  const { generateIdentity, identityToRecipient } = await age();
  const identity = await generateIdentity();
  return { identity, recipient: await identityToRecipient(identity) };
}

export async function jsRecipientOf(identityText) {
  const { identityToRecipient } = await age();
  const line = String(identityText).split(/\r?\n/u).map((l) => l.trim())
    .find((l) => l && !l.startsWith("#"));
  if (!line || !/^AGE-SECRET-KEY-1[0-9A-Z]+$/u.test(line)) {
    throw new Error("not a valid age identity (expected AGE-SECRET-KEY-1...)");
  }
  return identityToRecipient(line);
}

// What `age-keygen -o <file>` writes. The comment lines are the same ones age-keygen writes.
export function identityFileText(identity, recipient, now = new Date()) {
  return `# created: ${now.toISOString().replace(/\.\d{3}Z$/u, "Z")}\n# public key: ${recipient}\n${identity}\n`;
}

export async function jsEncrypt(recipients, plaintext) {
  const { Encrypter } = await age();
  const encrypter = new Encrypter();
  for (const recipient of recipients) {
    try { encrypter.addRecipient(recipient); } catch {
      throw new Error(`not a valid age recipient: ${String(recipient).slice(0, 12)}...`);
    }
  }
  return Buffer.from(await encrypter.encrypt(plaintext));
}

export async function jsDecrypt(identityText, ageFile) {
  const { Decrypter } = await age();
  const line = String(identityText).split(/\r?\n/u).map((l) => l.trim())
    .find((l) => l && !l.startsWith("#"));
  if (!line) throw new Error("no age identity was given");
  const decrypter = new Decrypter();
  decrypter.addIdentity(line);
  return Buffer.from(await decrypter.decrypt(ageFile));
}

// ---- synchronous encryption through a helper thread ------------------------------------------

let helper = null;
function helperThread() {
  if (!helper) {
    const thread = new Worker(new URL(import.meta.url), { workerData: { agmsgAgeHelper: true } });
    helper = thread;
    thread.unref();
    // Only clear the reference when it still names the thread the event is about: a thread dropped
    // after a timeout exits later, and must not clear the replacement made since.
    const forget = () => { if (helper === thread) helper = null; };
    thread.on("error", forget);
    thread.on("exit", forget);
  }
  return helper;
}

// The caller is blocked here, so the worker's "error" and "exit" events cannot run on it. The wait
// is bounded instead: a helper that dies or never answers ends in a stated error and the helper
// is dropped, so the next call starts a fresh one. AGMSG_AGE_HELPER_TIMEOUT_MS overrides the limit.
const HELPER_TIMEOUT_MS = 20000;

// Test hook: the helper currently held, or null.
export const _helperForTest = () => helper;

export function jsEncryptSync(recipients, plaintext) {
  const limit = Number(process.env.AGMSG_AGE_HELPER_TIMEOUT_MS) > 0
    ? Number(process.env.AGMSG_AGE_HELPER_TIMEOUT_MS) : HELPER_TIMEOUT_MS;
  const shared = new Int32Array(new SharedArrayBuffer(4));
  const { port1, port2 } = new MessageChannel();
  const thread = helperThread();
  thread.postMessage({ shared, port: port2, recipients, plaintext }, [port2]);
  const outcome = Atomics.wait(shared, 0, 0, limit);
  if (outcome === "timed-out") {
    port1.close();
    helper = null;
    thread.terminate().catch(() => {});
    throw new Error(`the bundled age helper did not answer within ${limit} ms`
      + " (it failed to start or stopped); nothing was encrypted");
  }
  const received = receiveMessageOnPort(port1);
  port1.close();
  if (!received) throw new Error("the bundled age helper gave no answer; nothing was encrypted");
  if (received.message.error) throw new Error(received.message.error);
  return Buffer.from(received.message.bytes);
}

if (!isMainThread && workerData?.agmsgAgeHelper) {
  let startup = null;
  try { await age(); } catch (error) { startup = error; }
  parentPort.on("message", async ({ shared, port, recipients, plaintext }) => {
    try {
      if (startup) throw new Error(`the bundled age could not be loaded: ${startup?.message ?? startup}`);
      const bytes = await jsEncrypt(recipients, plaintext);
      port.postMessage({ bytes: new Uint8Array(bytes) });
    } catch (error) {
      port.postMessage({ error: String(error?.message ?? error) });
    }
    Atomics.store(shared, 0, 1);
    Atomics.notify(shared, 0);
  });
}
