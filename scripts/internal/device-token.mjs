// Device keys and the access-token client for an accounts-profile server.
//
// One device per install directory. The device holds two keys made here, once:
// an Ed25519 signing key and an age X25519 identity. The server learns only the
// public halves, at /v1/device/code. After a person approves the request the
// client proves it holds the signing key by signing a single-use nonce, and
// exchanges that for a short-lived opaque access token. Many tokens may be live
// at once; issuing one never revokes another.
//
// The token is never printed. It lives in a 0600 cache file and is handed to
// curl through a config file by the caller (see remote.sh).
//
// CLI contract (one JSON object on stdout unless stated; the token is never printed)
//   Environment: AGMSG_INSTALL_DIR = the install directory that owns run/device/
//                (falls back to AGMSG_HOME). Without it every command exits 2.
//   info [endpoint]            -> {device_id, token_valid_until, state, origin}
//       Pass the endpoint to get that server's device_id and state; without it
//       device_id is null. Exit 0. state: ok|device_revoked|device_expired|
//       grant_missing|audience_mismatch|rate_limited|device_replaced (the last refusal).
//   keys                       -> {device_recipient, device_sign_key}; makes the keys. Exit 0.
//   adopt <endpoint> <device_id> <nonce> [--api-origin <url>] [--data-origin <url>]
//       stores device_id for that server and exchanges the nonce for the first
//       token. Origins are the API/data addresses of the approval already in hand.
//       Exit 0, nothing on stdout; exit 1 with the refusal code alone on stdout,
//       or {status, unchanged:true, message} when its account check wrote nothing.
//   sign-grant <endpoint> <team_id>...
//       -> {status:"ok", body:{client_id, device_id, nonce, audience, team_ids, sig}} exit 0;
//          {status:<code>, message} exit 1. Send only the `body` object.
//   token-file <endpoint>      -> {status:"ok", expires_at, file} | {status:<code>, message}
//   curl-config <endpoint> <out-file> [--force [nonce]]
//       writes a 0600 curl -K file holding only the Authorization header.
//       -> {status:"ok"} exit 0 | {status:<code>, message} exit 1.
//   forget <endpoint>          -> {status:"ok"}. Drops this install's device id, cached token and last
//       refusal for that server (the keys stay), so the next connect approves again. Exit 0.
//   sign-epoch <team_id> <epoch> <key_id> <snapshot-file>  -> base64url signature on stdout.
//   code-body <origin> [--team <team_id>] [--machine <name>] [--agent <name>] [--e2ee|--e2ee-unset] [--features "<f> ..."]
//       -> the /v1/device/code body for this install at that approval origin, one JSON object.
//       env_markers and machine_anchor are included only when the server lists the feature
//       (env-markers, machine-anchor); --e2ee-unset leaves the e2ee_team_ids field out (a team whose
//       kind this install never recorded: nothing is said, so the server writes nothing);
//       --features passes a list already read from the server's
//       /v1/health, otherwise it is read here. Exit 0; exit 1 with {status, message}.
//   resume <origin> [--org <org_id>] [--data-origin <origin>]
//       proves this install's sign key to the server and adopts whichever already-approved
//       device row it names, trying each candidate at the token exchange until one works.
//       --org / --data-origin narrow an answer naming more than one organization, from
//       whatever this install already has on record; with neither, more than one match is
//       {status:"ambiguous", orgs:[...]}, never picked silently.
//       -> {status:"ok", device_id, org_id, data_origin} exit 0 | {status:"not_found"|"ambiguous"|<code>, ...} exit 1.
import { execFileSync } from "node:child_process";
import { createHash, createHmac, createPrivateKey, createPublicKey, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import {
  chmodSync, existsSync, linkSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync,
  readdirSync, rmSync, statSync, writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";

const TOKEN_DOMAIN = "agmsg-token-v1\n";
const REFRESH_MARGIN_MS = 60_000;
const BECH32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
const REQUEST_TIMEOUT_MS = 30_000;
const CLIENT_ID = "agmsg-cli";
// The longest wait a server's Retry-After is allowed to impose. A larger or unreadable value is
// not obeyed as written: a hostile or broken server must not park a machine for days.
const MAX_RETRY_AFTER_S = 3600;

export const FAILURE_CODES = [
  "token_expired", "device_revoked", "device_expired", "device_replaced", "grant_missing",
  "audience_mismatch", "rate_limited", "device_keys_required", "unauthenticated",
  "access_denied", "expired_token", "unreachable", "bad_response",
];

// Lowercase scheme and host, port only when not the default, no path, no slash.
export function audienceOf(endpoint) {
  const url = new URL(endpoint);
  if (url.protocol !== "https:" && url.protocol !== "http:") throw new Error("endpoint must be http(s)");
  const host = url.hostname.toLowerCase();
  const defaultPort = url.protocol === "https:" ? "443" : "80";
  const port = url.port && url.port !== defaultPort ? `:${url.port}` : "";
  return `${url.protocol}//${host}${port}`;
}

const b64url = (buffer) => Buffer.from(buffer).toString("base64url");

function polymod(values) {
  const generator = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  let chk = 1;
  for (const value of values) {
    const top = chk >>> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ value;
    for (let i = 0; i < 5; i += 1) if ((top >>> i) & 1) chk ^= generator[i];
  }
  return chk >>> 0;
}

function bech32Encode(hrp, bytes) {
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

function paths(installDir) {
  const dir = join(installDir, "run", "device");
  return {
    dir,
    sign: join(dir, "sign.key"),
    age: join(dir, "age.key"),
    meta: join(dir, "device.json"),
    // Set when the keys live in a key file (AGMSG_KEY_FILE): sign and age are then not read from
    // run/device; the rest of run/device stays what it was, a cache that may vanish.
    keyFile: process.env.AGMSG_KEY_FILE || null,
    tokenFor: (audience) => join(dir, `token.${createHash("sha256").update(audience).digest("hex").slice(0, 16)}.json`),
  };
}

function ensurePrivateDir(dir) {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  try { chmodSync(dir, 0o700); } catch { /* mounts without permission bits */ }
}

// Stage in a private scratch directory, then link into place without replacing:
// two callers at once end with ONE key on disk, the winner's.
function writeOnce(file, contents) {
  if (existsSync(file)) return;
  const scratch = mkdtempSync(join(file.replace(/[^/\\]+$/u, ""), ".stage."));
  try {
    const staged = join(scratch, "k");
    writeFileSync(staged, contents, { mode: 0o600 });
    try { chmodSync(staged, 0o600); } catch { /* see above */ }
    try { linkSync(staged, file); } catch (error) { if (error.code !== "EEXIST") throw error; }
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

function writeAtomic(file, contents) {
  const staged = `${file}.${process.pid}.tmp`;
  writeFileSync(staged, contents, { mode: 0o600 });
  try { chmodSync(staged, 0o600); } catch { /* see above */ }
  renameSync(staged, file);
}

// Only a missing file means "no metadata yet". A file that is there but cannot
// be read, is not JSON, or has the wrong shape is a local storage fault: it is
// reported (without its path or bytes) and never read as "no device".
function readMeta(p) {
  let text;
  try {
    text = readFileSync(p.meta, "utf8");
  } catch (cause) {
    // Absent means nothing at that path at all: a dangling link or a directory is something
    // that is there and cannot be read, which is a fault.
    if (cause?.code === "ENOENT") {
      let present = true;
      try { lstatSync(p.meta); } catch (inner) { present = inner?.code !== "ENOENT"; }
      if (!present) return {};
    }
    const error = new Error("the device metadata file is unreadable");
    error.code = typeof cause?.code === "string" ? cause.code : "EMETA";
    throw error;
  }
  let meta;
  try { meta = JSON.parse(text); } catch { meta = null; }
  const objectOf = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
  const ok = objectOf(meta) &&
    (meta.devices === undefined || (objectOf(meta.devices) && Object.values(meta.devices).every((v) => typeof v === "string"))) &&
    (meta.last_refusal === undefined || objectOf(meta.last_refusal));
  if (!ok) {
    const error = new Error("the device metadata file is not valid");
    error.code = "EMETA";
    throw error;
  }
  return meta;
}

// The key file is read here with a small reader of its own, so this module still runs alone
// (the agmsg cloud CLI carries it by itself). key-file.mjs makes, checks and replaces the file.
function keyFileKeys(path) {
  let doc;
  try { doc = JSON.parse(readFileSync(path, "utf8")); } catch (cause) {
    const error = new Error("the key file cannot be read");
    error.code = cause?.code === "ENOENT" ? "EKEYFILE_MISSING" : "EKEYFILE";
    throw error;
  }
  if (!doc || doc.format !== "agmsg-key-file-v1" || typeof doc.device?.sign_pem !== "string"
      || typeof doc.device?.age_secret !== "string") {
    const error = new Error("the key file is not a key file this agmsg reads");
    error.code = "EKEYFILE";
    throw error;
  }
  return doc.device;
}
function signPem(p) { return p.keyFile ? keyFileKeys(p.keyFile).sign_pem : readFileSync(p.sign, "utf8"); }
function haveSignKey(p) {
  if (!p.keyFile) return existsSync(p.sign);
  try { keyFileKeys(p.keyFile); return true; } catch (cause) { if (cause.code === "EKEYFILE_MISSING") return false; throw cause; }
}

function signPublicB64url(p) {
  const pub = createPublicKey(createPrivateKey(signPem(p)));
  return b64url(pub.export({ format: "der", type: "spki" }).subarray(-32));
}

function ageRecipient(p) {
  const text = p.keyFile ? keyFileKeys(p.keyFile).age_secret : readFileSync(p.age, "utf8");
  const line = text.split("\n").find((l) => l.startsWith("AGE-SECRET-KEY-1"));
  if (!line) throw new Error("device age identity is unreadable");
  const jwk = createPrivateKey({ key: Buffer.concat([
    Buffer.from("302e020100300506032b656e04220420", "hex"), ageSecretBytes(line.trim()),
  ]), format: "der", type: "pkcs8" }).export({ format: "jwk" });
  return bech32Encode("age", Buffer.from(jwk.x, "base64url"));
}

function ageSecretBytes(line) {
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

// Makes the device keys when this install has none. Returns the public halves.
// device_id is per server (audience): null until a person has approved this
// device at that server.
export function ensureDevice(installDir, audience = null) {
  const p = paths(installDir);
  ensurePrivateDir(p.dir);
  if (p.keyFile) {
    // The key file is made before anything is asked of a server (key-file-cli.mjs create); a
    // missing file is an error here, never a quiet second set of keys.
    try {
      return {
        device_id: audience ? (readMeta(p).devices?.[audience] ?? null) : null,
        recipient: ageRecipient(p), sign_pub: signPublicB64url(p), age_identity_file: null,
      };
    } catch (cause) {
      const error = new Error("the device key files are unreadable");
      error.code = typeof cause?.code === "string" ? cause.code : "EKEY";
      throw error;
    }
  }
  if (!existsSync(p.sign)) {
    const { privateKey } = generateKeyPairSync("ed25519");
    writeOnce(p.sign, privateKey.export({ format: "pem", type: "pkcs8" }));
  }
  if (!existsSync(p.age)) {
    const { privateKey } = generateKeyPairSync("x25519");
    const raw = Buffer.from(privateKey.export({ format: "jwk" }).d, "base64url");
    const secret = bech32Encode("age-secret-key-", raw).toUpperCase();
    writeOnce(p.age, `# created by agmsg\n${secret}\n`);
  }
  try {
    return {
      device_id: audience ? (readMeta(p).devices?.[audience] ?? null) : null,
      recipient: ageRecipient(p),
      sign_pub: signPublicB64url(p),
      age_identity_file: p.age,
    };
  } catch (cause) {
    // Never carry the file's bytes or path in the message.
    const error = new Error("the device key files are unreadable");
    error.code = typeof cause?.code === "string" ? cause.code : "EKEY";
    throw error;
  }
}

function updateMeta(p, change) {
  const meta = readMeta(p);
  change(meta);
  writeAtomic(p.meta, JSON.stringify(meta));
}

function signBytes(installDir, text) {
  const p = paths(installDir);
  return b64url(sign(null, Buffer.from(text, "utf8"), createPrivateKey(signPem(p))));
}

export function signNonce(installDir, audience, deviceId, nonce) {
  return signBytes(installDir, `${TOKEN_DOMAIN}${audience}\n${deviceId}\n${nonce}`);
}

export function signGrantAdd(installDir, audience, deviceId, nonce, teamIds) {
  return signBytes(installDir,
    `agmsg-grant-add-v1\n${audience}\n${deviceId}\n${nonce}\n${[...teamIds].sort().join(",")}`);
}

export function signEpoch(installDir, teamId, epoch, keyId, snapshotBytes) {
  const digest = createHash("sha256").update(snapshotBytes).digest("hex");
  return signBytes(installDir, `agmsg-epoch-v1\n${teamId}\n${epoch}\n${keyId}\n${digest}`);
}

// The v2 registration signs the epoch together with the account seal and the key version it was
// made for, so a stored body cannot be re-paired with another seal. Seven lines, LF only, no
// trailing newline; both hashes are lowercase hex over DECODED bytes.
export function epochV2SignedText(teamId, epoch, keyId, snapshotBytes, accountKeyVersion, accountSealBytes) {
  const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
  return ["agmsg-epoch-v2", teamId, String(epoch), keyId, sha(snapshotBytes), String(accountKeyVersion), sha(accountSealBytes)].join("\n");
}

// Signs an already-built v2 text (the builder makes the text; tests inject a fixed key instead).
export function signEpochText(installDir, text) { return signBytes(installDir, text); }

export function signEpochV2(installDir, teamId, epoch, keyId, snapshotBytes, accountKeyVersion, accountSealBytes) {
  return signBytes(installDir, epochV2SignedText(teamId, epoch, keyId, snapshotBytes, accountKeyVersion, accountSealBytes));
}

function readCache(p, audience, deviceId) {
  try {
    const cache = JSON.parse(readFileSync(p.tokenFor(audience), "utf8"));
    if (cache.device_id === deviceId && typeof cache.access_token === "string" &&
        Number.isFinite(cache.expires_at)) return cache;
  } catch { /* none or unreadable: fetch a new one */ }
  return null;
}

// Retry-After as a whole number of seconds, from the header (delta-seconds or an HTTP date) or the
// agmsg body's retry_after_s, never above MAX_RETRY_AFTER_S; null when the server named none.
// It is a minimum wait: callers use the larger of it and their own backoff.
export function retryAfterOf(headers, json = null, now = Date.now()) {
  const raw = typeof headers?.get === "function" ? headers.get("retry-after") : null;
  let seconds = NaN;
  if (typeof raw === "string" && /^\s*\d{1,9}\s*$/u.test(raw)) seconds = Number(raw);
  else if (typeof raw === "string" && raw.trim() !== "") {
    const at = Date.parse(raw);
    if (Number.isFinite(at)) seconds = Math.ceil((at - now) / 1000);
  }
  if (!Number.isFinite(seconds)) {
    const named = json?.retry_after_s ?? json?.error?.details?.retry_after_s;
    if (typeof named === "number" || (typeof named === "string" && /^\d{1,9}$/u.test(named))) seconds = Number(named);
  }
  if (!Number.isFinite(seconds) || seconds < 0) return null;
  return Math.min(MAX_RETRY_AFTER_S, Math.max(1, Math.ceil(seconds)));
}

async function post(url, body, fetchImpl) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS);
  try {
    const response = await fetchImpl(url, {
      method: "POST",
      headers: { "content-type": "application/json", "agmsg-protocol-version": "1" },
      body: JSON.stringify(body),
      signal: controller.signal,
      redirect: "error",
    });
    let json = null;
    try { json = await response.json(); } catch { /* non-JSON body */ }
    return {
      status: response.status, json, headers: response.headers,
      retryAfterS: response.status === 429 ? retryAfterOf(response.headers, json) : null,
    };
  } catch {
    return { status: 0, json: null, headers: null };
  } finally {
    clearTimeout(timer);
  }
}

// The control plane answers {error: "<code>"}; a data route answers
// {error: {code, details}}. Both are read here.
function errorCodeOf(json) {
  const e = json?.error;
  if (typeof e === "string") return e;
  if (e && typeof e === "object" && typeof e.code === "string") return e.code;
  return null;
}

export function nonceFromRefusal(json) {
  const n = json?.nonce ?? json?.error?.details?.nonce;
  return typeof n === "string" ? n : null;
}

function failure(res, fallback) {
  const code = errorCodeOf(res.json);
  if (res.status === 0) return { status: "unreachable", message: "could not reach the server" };
  if (res.status === 429) {
    return {
      status: "rate_limited", message: "the server asked us to slow down",
      retry_after_s: res.retryAfterS ?? null,
    };
  }
  if (code === "audience_mismatch") {
    return { status: code, message: "the server answers to a different origin", expected: res.json?.expected_audience ?? null };
  }
  if (code && FAILURE_CODES.includes(code)) {
    return { status: code, message: res.json?.message ?? code, nonce: nonceFromRefusal(res.json) };
  }
  return { status: fallback, message: `unexpected answer (HTTP ${res.status})` };
}

// `retryAt` (rate_limited only): when the server's wait ends, as an ISO instant. It is what keeps
// separate processes from asking again before then (see tokenFor) and what status shows.
function recordRefusal(p, audience, state, expected = null, retryAt = null) {
  try {
    updateMeta(p, (meta) => {
      meta.last_refusal = meta.last_refusal ?? {};
      if (state === "ok") delete meta.last_refusal[audience];
      else meta.last_refusal[audience] = retryAt ? { state, expected, retry_at: retryAt } : { state, expected };
    });
  } catch { /* status only */ }
}

// The instant a rate_limited answer's wait ends. With no Retry-After the wait is a short default,
// so that no caller asks again in a tight loop.
const DEFAULT_RATE_LIMIT_WAIT_S = 30;
function retryAtOf(f, now) {
  if (f.status !== "rate_limited") return null;
  return new Date(now() + (f.retry_after_s ?? DEFAULT_RATE_LIMIT_WAIT_S) * 1000).toISOString();
}

// The nonce + /v1/token exchange for one specific device id, with no meta
// side effect either way: the caller decides whether and when a device id
// becomes this install's device_id for the audience. Shared by tokenFor
// (the device id already on file) and resume (a candidate not yet committed).
async function exchangeToken(audience, installDir, deviceId, opts = {}, readOnly = false) {
  const fetchImpl = opts.fetch ?? globalThis.fetch;
  const now = opts.now ?? Date.now;
  const p = paths(installDir);
  let nonce = opts.nonce ?? null;
  if (!nonce) {
    const res = await post(`${audience}/v1/token/nonce`, { device_id: deviceId }, fetchImpl);
    if (res.status !== 200 || typeof res.json?.nonce !== "string") {
      // A refusal of the device itself (revoked, replaced, expired) can come here,
      // before the exchange: record it the same way so status names it.
      const f = failure(res, "bad_response");
      if (!readOnly && f.status !== "unreachable" && f.status !== "bad_response") recordRefusal(p, audience, f.status, f.expected ?? null, retryAtOf(f, now));
      return f;
    }
    nonce = res.json.nonce;
  }
  let sig = signNonce(installDir, audience, deviceId, nonce);
  let res = await post(`${audience}/v1/token`, { device_id: deviceId, nonce, audience, sig }, fetchImpl);
  if (res.status === 0) {
    // `post()` never reached an answer, so we cannot tell whether the server already consumed
    // this nonce -- it is delete-and-check, and a nonce used twice (including a resend of this
    // exact signed request) is refused the same as one that was never valid. Retry once, but with
    // a brand new nonce, never by resending this payload.
    const freshNonceRes = await post(`${audience}/v1/token/nonce`, { device_id: deviceId }, fetchImpl);
    if (freshNonceRes.status === 200 && typeof freshNonceRes.json?.nonce === "string") {
      nonce = freshNonceRes.json.nonce;
      sig = signNonce(installDir, audience, deviceId, nonce);
      res = await post(`${audience}/v1/token`, { device_id: deviceId, nonce, audience, sig }, fetchImpl);
    } else if (freshNonceRes.status !== 0) {
      // The nonce request itself got an answer -- a refusal of the device (revoked, replaced),
      // a rate limit, or a malformed body -- and that is a real decision, not a dropped
      // connection. It must be read on its own terms, never folded back into the first
      // request's "unreachable".
      res = freshNonceRes;
    }
  }
  if (res.status !== 200 || typeof res.json?.access_token !== "string") {
    const f = failure(res, "bad_response");
    if (!readOnly && f.status !== "unreachable" && f.status !== "bad_response") recordRefusal(p, audience, f.status, f.expected ?? null, retryAtOf(f, now));
    return f;
  }
  const parsed = typeof res.json.expires_at === "string" ? Date.parse(res.json.expires_at) : NaN;
  const expiresAt = Number.isFinite(parsed) ? parsed : now() + (Number(res.json.expires_in) || 0) * 1000;
  if (!readOnly) {
    writeAtomic(p.tokenFor(audience), JSON.stringify({
      device_id: deviceId, access_token: res.json.access_token, expires_at: expiresAt,
    }));
    recordRefusal(p, audience, "ok");
  }
  // This private probe result stays in memory inside the account check. Public
  // tokenFor/adopt callers retain their file-only result and never receive it.
  if (readOnly) return { status: "ok", expires_at: expiresAt, accessToken: res.json.access_token };
  return { status: "ok", expires_at: expiresAt, file: p.tokenFor(audience) };
}

// Returns {status:'ok', expires_at, file} or {status:<code>, message}.
// opts.nonce: a fresh nonce already in hand (from /v1/device/token or a 401).
// opts.force: skip the cache (after a data route said token_expired).
export async function tokenFor(endpoint, installDir, opts = {}) {
  const now = opts.now ?? Date.now;
  const audience = audienceOf(endpoint);
  const p = paths(installDir);
  const device = ensureDevice(installDir, audience);
  if (!device.device_id) return { status: "device_unapproved", message: "this machine has not been approved at this server" };
  if (!opts.force) {
    const cached = readCache(p, audience, device.device_id);
    if (cached && cached.expires_at - now() > REFRESH_MARGIN_MS) {
      return { status: "ok", expires_at: cached.expires_at, file: p.tokenFor(audience) };
    }
  }
  // A wait the server asked for is honoured across processes: while it runs, no request is made.
  const waiting = readMeta(p).last_refusal?.[audience];
  if (waiting?.state === "rate_limited" && Date.parse(waiting.retry_at) > now()) {
    return {
      status: "rate_limited", message: "the server asked us to slow down",
      retry_after_s: Math.max(1, Math.ceil((Date.parse(waiting.retry_at) - now()) / 1000)),
      retry_at: waiting.retry_at,
    };
  }
  return exchangeToken(audience, installDir, device.device_id, opts);
}

// Adopts a device_id the server returned at approval and fetches the first token
// with the nonce that came with it.
export async function adopt(endpoint, installDir, deviceId, nonce, opts = {}) {
  const audience = audienceOf(endpoint);
  const p = paths(installDir);
  let refusal;
  try { refusal = await checkAccountAdoption(endpoint, installDir, deviceId, opts); }
  catch { return accountCheckUnavailable(); }
  if (refusal) return refusal;
  ensureDevice(installDir, audience);
  // A refusal recorded at this server belonged to the credential the approval just replaced: a
  // wait the server asked of it (rate_limited) must not stop the first token of the new one.
  updateMeta(p, (meta) => {
    meta.devices = { ...meta.devices, [audience]: deviceId };
    if (meta.last_refusal) delete meta.last_refusal[audience];
  });
  return tokenFor(endpoint, installDir, { ...opts, nonce, force: true });
}

export const ACCOUNT_MISMATCH_MESSAGE = "This computer is connected to another agmsg cloud account. Nothing was changed.\n"
  + "To keep that account, approve again with the sign-in you used before.\n"
  + "To move this computer to the new account, run: agmsg-cloud logout, then run agmsg-cloud again. The teams of the old account stay on this computer with their messages, but no longer sync.";

function accountCheckUnavailable() {
  return { status: "account_check_unavailable", unchanged: true,
    message: "Could not check this approval just now. Nothing was changed. Run the same command again." };
}

// Resolve only local service links before deciding whether a network check is
// relevant. Explicit origins come from the approval answer already in hand.
function accountService(endpoint, installDir, opts) {
  const origin = audienceOf(endpoint), p = paths(installDir);
  const meta = readMeta(p), held = meta.devices ?? {};
  if (!Object.values(held).some(Boolean)) return { protected: false };
  const normalize = (value) => {
    try { return typeof value === "string" && value ? audienceOf(value) : null; } catch { return null; }
  };
  const pairs = Object.entries(meta.data_plane ?? {})
    .map(([api, data]) => [normalize(api), normalize(data)]).filter(([api, data]) => api && data);
  const bindings = [], service = new Set([origin]);
  for (const value of [opts.apiOrigin, opts.dataOrigin]) {
    const address = normalize(value);
    if (address) service.add(address);
  }
  const closeService = () => {
    let changed;
    do {
      changed = false;
      for (const [a, d] of [...pairs, ...bindings.map((b) => [b.api, b.data])]) {
        if (!service.has(a) && !service.has(d)) continue;
        if (!service.has(a) || !service.has(d)) changed = true;
        service.add(a); service.add(d);
      }
    } while (changed);
  };
  let names, damaged = false;
  try { names = readdirSync(join(installDir, "teams")); }
  catch (error) {
    if (error.code === "ENOENT") return { protected: false };
    names = []; damaged = true;
  }
  for (const name of names) {
    let config;
    try { config = JSON.parse(readFileSync(join(installDir, "teams", name, "config.json"), "utf8")); }
    catch (error) { if (error.code !== "ENOENT") damaged = true; continue; }
    const binding = config?.remote_binding;
    if (!binding || binding.disconnected_at) continue;
    const data = normalize(binding.endpoint);
    const api = normalize(binding.device_endpoint) ?? data;
    if (api && data) bindings.push({ api, data });
  }
  closeService();
  const hasHeld = [...service].some((address) => held[address]);
  const protects = hasHeld && bindings.some((b) => service.has(b.api) || service.has(b.data));
  if (!protects) return { protected: false, uncertain: hasHeld && damaged, readOnly: bindings.length > 0 };
  const api = normalize(opts.apiOrigin) ?? bindings.find((b) => b.data === origin && b.api !== b.data)?.api
    ?? pairs.find(([, data]) => data === origin)?.[0] ?? origin;
  // A new approval can associate itself with this service, but cannot reclassify
  // an existing cloud connection by supplying its own health response.
  const healthOrigin = bindings.find((b) => service.has(b.data) && b.api !== b.data)?.api
    ?? pairs.find(([, data]) => service.has(data))?.[0]
    ?? [...service].find((address) => held[address]) ?? origin;
  return { protected: true, readOnly: true, held, bindings, pairs, service, api, healthOrigin };
}

async function listDevicesForAccount(api, token, fetchImpl) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS);
  try {
    const response = await fetchImpl(`${api}/v1/devices`, {
      headers: { authorization: `Bearer ${token}`, "agmsg-protocol-version": "1" },
      signal: controller.signal, redirect: "error",
    });
    let json = null;
    try { json = await response.json(); } catch { /* malformed response */ }
    return { status: response.status, json };
  } catch { return { status: 0, json: null }; }
  finally { clearTimeout(timer); }
}

// The old device's authenticated org-wide list includes proven AND unproven
// machines, including an approved candidate that has not bought a token yet.
async function checkAccountAdoption(endpoint, installDir, candidateId, opts) {
  const heldHere = readMeta(paths(installDir)).devices?.[audienceOf(endpoint)];
  if (candidateId && heldHere === candidateId) return null;
  const context = accountService(endpoint, installDir, opts);
  if (context.uncertain) return accountCheckUnavailable();
  if (!context.protected) return null;
  const { held, service, bindings, pairs, api, healthOrigin } = context;
  const fetchImpl = opts.fetch ?? globalThis.fetch;
  const features = await serverFeatures(healthOrigin, fetchImpl);
  if (!Array.isArray(features)) return accountCheckUnavailable();
  if (!features.includes("machine-anchor")) return null;
  const dataOrigins = new Set(bindings.map((b) => b.data));
  const entries = Object.entries(held).filter(([address, id]) => service.has(address) && id)
    .sort(([a], [b]) => Number(dataOrigins.has(b)) - Number(dataOrigins.has(a)));
  const seen = new Set();
  for (const [address, id] of entries) {
    if (id === candidateId || seen.has(id)) continue;
    seen.add(id);
    const tokenOrigin = bindings.find((b) => b.api === address)?.data
      ?? pairs.find(([api]) => api === address)?.[1] ?? address;
    let checked = await exchangeToken(tokenOrigin, installDir, id, { ...opts, nonce: null }, true);
    if (checked.status === "unauthenticated") {
      checked = await exchangeToken(tokenOrigin, installDir, id, { ...opts, nonce: null }, true);
      if (checked.status === "unauthenticated") continue;
    }
    if (["device_revoked", "device_expired", "device_replaced"].includes(checked.status)) continue;
    if (checked.status !== "ok") return accountCheckUnavailable();
    // Never forward an old bearer to an API known only from a NEW approval's
    // hint. A prior local binding/mapping or this same origin must establish it.
    const oldApi = bindings.find((b) => b.data === tokenOrigin && b.api !== b.data)?.api
      ?? pairs.find(([, data]) => data === tokenOrigin)?.[0]
      ?? (api === tokenOrigin ? tokenOrigin : null);
    if (!oldApi) return accountCheckUnavailable();
    const response = await listDevicesForAccount(oldApi, checked.accessToken, fetchImpl);
    if (response.status === 404) continue;
    const rows = response.json?.devices;
    if (response.status !== 200 || !Array.isArray(rows) || !rows.length ||
      !rows.every((row) => row && typeof row.id === "string" && row.id &&
        typeof row.thisMachine === "boolean") ||
      new Set(rows.map((row) => row.id)).size !== rows.length) return accountCheckUnavailable();
    const caller = rows.filter((row) => row.thisMachine);
    if (caller.length !== 1 || caller[0].id !== id) return accountCheckUnavailable();
    if (!rows.some((row) => row.id === candidateId)) {
      return { status: "account_mismatch", unchanged: true, message: ACCOUNT_MISMATCH_MESSAGE };
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Device resume (rc.11): a client that holds the private sign key of an
// already-approved key set, but has lost its device_id (a backup restored
// from before the approval, or a crash between approval and adopt), proves
// that and gets back the device ids the key is already live under. No owner
// action, no new row. Server-side life of the device row (approve, reuse,
// replace, revoke, idle-retire) is unchanged; resume only reads it.
// The signature covers both of this install's public device keys, and the server matches on both
// (a third party who only ever saw the sign key, not the age recipient too,
// cannot get a resume answer naming this install's device).
const RESUME_DOMAIN = "agmsg-device-resume-v1\n";

// -> {status:"ok", devices:[{device_id, org_id, data_origin}]} | {status:"not_found"} | failure().
// A 404 at either step (no key pair known to the server, or a key pair the
// server has forgotten) is "not_found": the caller falls back to a fresh
// approval exactly as it would with no resume feature at all.
async function resumeDevices(endpoint, installDir, opts = {}) {
  const fetchImpl = opts.fetch ?? globalThis.fetch;
  const p = paths(installDir);
  if (!haveSignKey(p)) return { status: "not_found" };
  const audience = audienceOf(endpoint);
  const device = opts.readOnly
    ? { sign_pub: signPublicB64url(p), recipient: ageRecipient(p) }
    : ensureDevice(installDir);
  const signPub = device.sign_pub;
  const devicePub = device.recipient;
  // The nonce route takes only sign_key (strict schema server-side); device_pubkey is
  // in the signed request below, never here.
  const nonceRes = await post(`${audience}/v1/device/resume/nonce`, { sign_key: signPub }, fetchImpl);
  if (nonceRes.status === 404) return { status: "not_found" };
  if (nonceRes.status !== 200 || typeof nonceRes.json?.nonce !== "string") return failure(nonceRes, "bad_response");
  const nonce = nonceRes.json.nonce;
  const sig = signBytes(installDir, `${RESUME_DOMAIN}${audience}\n${signPub}\n${devicePub}\n${nonce}`);
  const res = await post(`${audience}/v1/device/resume`,
    { client_id: CLIENT_ID, sign_key: signPub, device_pubkey: devicePub, nonce, sig }, fetchImpl);
  if (res.status === 404) return { status: "not_found" };
  if (res.status !== 200 || !Array.isArray(res.json?.devices)) return failure(res, "bad_response");
  const devices = res.json.devices;
  // Every row is validated against the contract, not just the array shape: a 200 with any
  // malformed or mixed row is bad_response (retried like a transient failure, never a
  // fallback to a new code and never a silent pick from the valid rows alone) -- only a
  // valid, empty array is genuinely "no row" (not_found).
  const rowOk = (d) => d && typeof d === "object" && typeof d.device_id === "string" && d.device_id !== ""
    && typeof d.org_id === "string" && d.org_id !== ""
    && (d.data_origin === undefined || typeof d.data_origin === "string");
  if (!devices.every(rowOk)) {
    return { status: "bad_response", message: "the server's answer named a device row this install cannot read" };
  }
  if (devices.length === 0) return { status: "not_found" };
  return { status: "ok", devices };
}

// resumeDevices, retried on a transient failure (429, 5xx, network) within a
// bounded total wait -- never longer than the caller's own one-shot bound --
// and never turned into a fallback to a new approval: that fallback is for
// "no row" or "no feature" only. opts.maxWaitMs caps the total time spent
// waiting, default 20s; opts.now / opts.sleep are for tests.
async function resumeDevicesRetrying(endpoint, installDir, opts = {}) {
  const maxWaitMs = opts.maxWaitMs ?? 20_000;
  const sleep = opts.sleep ?? ((ms) => new Promise((r) => setTimeout(r, ms)));
  let waited = 0;
  for (;;) {
    const r = await resumeDevices(endpoint, installDir, opts);
    const transient = r.status === "rate_limited" || r.status === "unreachable" || r.status === "bad_response";
    if (!transient) return r;
    const waitMs = Math.max((r.retry_after_s ?? 2) * 1000, 1000);
    // The server's own wait already exceeds what is left of this one call's bound: reporting it
    // now, without a second request, is the whole point of a bound -- waiting out part of it and
    // then asking anyway would spend a request this call was never going to have time to use.
    if (waited + waitMs > maxWaitMs) return r;
    waited += waitMs;
    await sleep(waitMs);
  }
}

// Narrows resume's answer to the row to adopt. The answer is used as it is
// (rc.12): every listed row was proven by the key holder at its own code
// request, and a proof is accepted once, so a row cannot be planted with
// someone else's keys.
//   - Exactly one organization in the answer: used, whatever the hint says.
//   - More than one organization: the saved org (hint.orgId) breaks the tie if
//     it is one of them; otherwise a saved data origin (hint.dataOrigin)
//     breaks it only when it names exactly one entry. Neither ever refuses and
//     neither ever forces a new approval -- a hint that names nothing in the
//     answer is simply ignored, not a mismatch: {status:"ambiguous", orgs}
//     names every organization and lets the caller settle it (--org).
// One organization holding two live rows for the same key (decideGrant can
// leave two) is not ambiguous: both are returned, in the server's own order,
// for the caller to try at the token exchange.
export function pickResumeCandidates(devices, hint = {}) {
  const pool = (devices ?? []).filter((d) => d && typeof d.device_id === "string" && typeof d.org_id === "string");
  if (pool.length === 0) return { status: "not_found" };
  const orgs = [...new Set(pool.map((d) => d.org_id))];
  if (orgs.length === 1) return { status: "ok", candidates: pool };
  let orgId = hint.orgId && orgs.includes(hint.orgId) ? hint.orgId : null;
  if (!orgId && hint.dataOrigin) {
    const matches = pool.filter((d) => d.data_origin === hint.dataOrigin);
    if (matches.length === 1) orgId = matches[0].org_id;
  }
  if (!orgId) return { status: "ambiguous", orgs };
  return { status: "ok", candidates: pool.filter((d) => d.org_id === orgId) };
}

// Resumes and adopts: tries each candidate at the token exchange, in the
// order given, until one works. The device meta only ever records the one
// that worked, so a resume that finds nothing usable leaves this install
// exactly as unapproved as it was before -- the caller falls back to a fresh
// approval only on {status:"not_found"} (no row at all, or no feature);
// {status:"ambiguous"} is a stop, not a fallback, since more than one
// organization with no saved org among them is never picked silently.
// The success answer carries org_id so the caller can say which organization
// it joined -- the single one in the answer, or the saved one that broke a tie.
export async function resume(endpoint, installDir, hint = {}, opts = {}) {
  const audience = audienceOf(endpoint);
  const p = paths(installDir);
  const accountOpts = { ...opts, dataOrigin: opts.dataOrigin ?? hint.dataOrigin };
  let found;
  try {
    const context = accountService(endpoint, installDir, accountOpts);
    if (context.uncertain) return accountCheckUnavailable();
    found = await resumeDevicesRetrying(endpoint, installDir, { ...opts, readOnly: context.readOnly || opts.readOnly });
  } catch { return accountCheckUnavailable(); }
  if (found.status !== "ok") return found;
  const picked = pickResumeCandidates(found.devices, hint);
  if (picked.status !== "ok") return picked;
  let last = { status: "not_found" };
  for (const device of picked.candidates) {
    let refusal;
    try { refusal = await checkAccountAdoption(endpoint, installDir, device.device_id,
      { ...accountOpts, apiOrigin: opts.apiOrigin ?? endpoint, dataOrigin: accountOpts.dataOrigin ?? device.data_origin }); }
    catch { return accountCheckUnavailable(); }
    if (refusal) return refusal;
    last = await exchangeToken(audience, installDir, device.device_id, { ...opts, nonce: null, force: true });
    if (last.status === "ok") {
      updateMeta(p, (meta) => { meta.devices = { ...meta.devices, [audience]: device.device_id }; });
      return { ...last, device_id: device.device_id, org_id: device.org_id, data_origin: device.data_origin ?? null };
    }
  }
  return last;
}

// Body fields for POST /v1/device/code (a first approval: both public keys).
export function codeBody(installDir, { teamIds = [], machineName = null, envMarkers = null } = {}) {
  const d = ensureDevice(installDir);
  const body = { client_id: CLIENT_ID, machine_name: machineName ?? "machine", device_recipient: d.recipient, device_sign_key: d.sign_pub };
  if (teamIds.length) body.team_ids = teamIds;
  if (envMarkers) body.env_markers = envMarkers;
  return body;
}

// ---------------------------------------------------------------------------
// One builder for the /v1/device/code body (core and the agmsg cloud CLI).
//
// Install anchor: a value this install derives for itself, the same after a
// reinstall or a wipe of the same install, different for another install on
// the same host (another OS user, a side install). Never the raw host id:
//   HMAC-SHA256(key = "agmsg-install-anchor-v1|" + realm,
//               JSON ["agmsg-install-anchor", 1, platform, host id, os user, scope])
// The realm is chosen by this client only: a fixed string for the agmsg cloud
// approval origins listed here, the canonical origin for any other server, so a
// server that claims the cloud's realm still gets a different value.

const TRUSTED_REALMS = new Map([
  ["https://api.agmsg.cloud", "agmsg.cloud"],
  ["https://api.stg.agmsg.cloud", "stg.agmsg.cloud"],
]);

export function anchorRealm(approvalOrigin) {
  const origin = audienceOf(approvalOrigin);
  return TRUSTED_REALMS.get(origin) ?? origin;
}

const SCRIPTS_DIR = join(dirname(fileURLToPath(import.meta.url)), "..");

function readFirstLine(file) {
  try { return readFileSync(file, "utf8").split(/\r?\n/, 1)[0].trim(); } catch { return ""; }
}

// The one host answer (terminal-record.sh identify --write) applied to this store before a body
// reads the record, so every caller of the body builder (remote.sh, the agmsg cloud CLI) builds
// the anchor and platform from the same answer. remote.sh has already run it and printed its line
// for this store (AGMSG_HOST_RECONCILED names that store); anyone else gets it here, silently.
// Best effort: a failure leaves the record as it was.
function reconcileHost(installDir) {
  if (process.env.AGMSG_HOST_RECONCILED === installDir) return;
  const script = join(SCRIPTS_DIR, "terminal-record.sh");
  if (!existsSync(script)) return;
  try {
    execFileSync("bash", [script, "identify", "--write"], {
      env: { ...process.env, SKILL_DIR: installDir }, stdio: ["ignore", "ignore", "ignore"], timeout: 20_000,
    });
  } catch { /* the record stays as it was */ }
}

// The always-on host driver recorded for this install (run/install-terminal,
// a driver whose terminal.conf says host=1), or null.
function recordedHostDriver(installDir) {
  const name = readFirstLine(join(installDir, "run", "install-terminal"));
  if (!/^[a-z0-9][a-z0-9-]*$/.test(name)) return null;
  try {
    const conf = readFileSync(join(SCRIPTS_DIR, "drivers", "terminals", name, "terminal.conf"), "utf8");
    return /^host=1$/m.test(conf) ? name : null;
  } catch { return null; }
}

// Per-agent instance ids a host exposes. A host not listed here has none, and
// the minted seed is used.
const HOST_INSTANCE_ENV = { muse: "JARVIS_HATCHLING_ID" };

// Test seam: AGMSG_TEST_HOST_ROOT names a directory that stands in for the host's
// own files (/.dockerenv, /run/.containerenv, /etc/machine-id,
// /proc/sys/kernel/osrelease), and with it AGMSG_TEST_PLATFORM can name the
// platform. Neither is read unless AGMSG_TEST_HOST_ROOT is set.
function hostPath(path) {
  const root = process.env.AGMSG_TEST_HOST_ROOT;
  return root ? join(root, path) : path;
}
function currentPlatform() {
  return process.env.AGMSG_TEST_HOST_ROOT && process.env.AGMSG_TEST_PLATFORM
    ? process.env.AGMSG_TEST_PLATFORM : process.platform;
}

function inContainer() {
  return existsSync(hostPath("/.dockerenv")) || existsSync(hostPath("/run/.containerenv"))
    || (typeof process.env.container === "string" && process.env.container !== "");
}

function isWsl() {
  if (currentPlatform() !== "linux") return false;
  if (process.env.WSL_DISTRO_NAME) return true;
  return /microsoft/i.test(readFirstLine(hostPath("/proc/sys/kernel/osrelease")));
}

// A system id is a hex id (IOPlatformUUID, /etc/machine-id, MachineGuid):
// anything else, or one made only of 0s or fs, is a placeholder.
function usableSystemId(id) {
  const v = String(id ?? "").trim();
  if (!/^[0-9a-f-]{16,}$/i.test(v)) return null;
  return /^[0-]+$/.test(v) || /^[f-]+$/i.test(v) ? null : v;
}
// A host's instance id: any non-empty value that is not a placeholder word.
function usableInstanceId(id) {
  const v = String(id ?? "").trim();
  if (v.length < 4 || /^[0-]+$/.test(v) || /^[f-]+$/i.test(v)) return null;
  return /^(null|undefined|unknown|none|not[-_ ]?set|default)\b/i.test(v) ? null : v;
}

function systemHostId(platform) {
  try {
    if (platform === "darwin") {
      const out = execFileSync("/usr/sbin/ioreg", ["-rd1", "-c", "IOPlatformExpertDevice"],
        { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000 });
      return usableSystemId(/"IOPlatformUUID"\s*=\s*"([^"]+)"/.exec(out)?.[1]);
    }
    if (platform === "linux" || platform === "wsl") {
      if (platform === "linux" && inContainer()) return null;
      return usableSystemId(readFirstLine(hostPath("/etc/machine-id")));
    }
    if (platform === "win32") {
      const out = execFileSync("reg", ["query", "HKLM\\SOFTWARE\\Microsoft\\Cryptography", "/v", "MachineGuid"],
        { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000, windowsHide: true });
      return usableSystemId(/MachineGuid\s+REG_SZ\s+(\S+)/.exec(out)?.[1]);
    }
  } catch { /* no id: the seed is used */ }
  return null;
}

// The OS user, by a value that survives a rename: the POSIX uid, or the
// Windows user SID (`whoami /user`, one process). It is worked out once and
// stored in run/device/anchor-user; later runs reuse the stored value and never
// ask again, so a lookup that fails later (whoami timing out, PATH) cannot give
// the same install another anchor. If the first lookup finds no SID, a random
// value is stored instead, like the host seed. The value only enters the HMAC.
function windowsUserSid() {
  let out = "";
  try {
    out = process.env.AGMSG_TEST_HOST_ROOT
      ? readFileSync(hostPath("whoami-user.csv"), "utf8")
      : execFileSync("whoami", ["/user", "/fo", "csv", "/nh"],
        { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000, windowsHide: true });
  } catch { return null; }
  return /"(S-1-[0-9]+(?:-[0-9]+)+)"\s*$/.exec(out.trim())?.[1] ?? null;
}

const OS_USER_SHAPE = /^(uid:[0-9]+|sid:S-1-[0-9]+(?:-[0-9]+)+|seed:[0-9a-f]{32})$/;

function osUser(installDir) {
  const file = join(paths(installDir).dir, "anchor-user");
  const stored = readFirstLine(file);
  if (OS_USER_SHAPE.test(stored)) return stored;
  let value;
  if (currentPlatform() === "win32") {
    const sid = windowsUserSid();
    value = sid ? `sid:${sid}` : `seed:${randomBytes(16).toString("hex")}`;
  } else if (typeof process.getuid === "function") {
    value = `uid:${process.getuid()}`;
  } else {
    value = `seed:${randomBytes(16).toString("hex")}`;
  }
  ensurePrivateDir(paths(installDir).dir);
  // A stored value of the wrong shape (edited, truncated) is replaced.
  if (existsSync(file)) writeAtomic(file, `${value}\n`); else writeOnce(file, `${value}\n`);
  const back = readFirstLine(file);
  if (!OS_USER_SHAPE.test(back)) throw new Error("the install anchor user record could not be stored");
  return back;
}

function realOrSame(path) {
  try { return realpathSync(path); } catch { return path; }
}

// default for the standard install, cmd:<name> for a --cmd side install under
// ~/.agents/skills (independent of where the home directory lives, so a
// restored install keeps it), dir:<realpath> for anything else.
function installScope(installDir) {
  const own = realOrSame(installDir);
  const skills = realOrSame(join(homedir(), ".agents", "skills"));
  let scope = `dir:${own}`;
  if (dirname(own) === skills) {
    const name = own.slice(skills.length + 1);
    scope = name === "agmsg" ? "default" : `cmd:${name}`;
  }
  const store = process.env.AGMSG_STORAGE_PATH;
  if (store) scope += `;store:${realOrSame(store)}`;
  return scope;
}

// The seed: minted once when the host offers no usable id; once it exists it is
// the host id for good, so the anchor never changes under a working machine.
function seedPath(installDir) { return join(paths(installDir).dir, "anchor-seed"); }
function readSeed(installDir) {
  const v = readFirstLine(seedPath(installDir));
  return /^[0-9a-f]{32}$/.test(v) ? v : null;
}
// A seed file that is not 32 lowercase hex (truncated, edited) is replaced: it
// cannot have produced an anchor, so nothing that matched it is lost.
function mintSeed(installDir) {
  const p = paths(installDir);
  ensurePrivateDir(p.dir);
  const seed = randomBytes(16).toString("hex");
  if (existsSync(seedPath(installDir))) writeAtomic(seedPath(installDir), `${seed}\n`);
  else writeOnce(seedPath(installDir), `${seed}\n`);
  const back = readSeed(installDir);
  if (!back) throw new Error("the install anchor seed could not be stored");
  return back;
}

export function anchorPreimage(installDir) {
  const driver = recordedHostDriver(installDir);
  const platform = driver ?? (isWsl() ? "wsl" : currentPlatform());
  let host = readSeed(installDir);
  if (!host) {
    host = driver ? usableInstanceId(process.env[HOST_INSTANCE_ENV[driver] ?? ""]) : systemHostId(platform);
    if (!host) host = mintSeed(installDir);
  }
  return ["agmsg-install-anchor", 1, platform, host, osUser(installDir), installScope(installDir)];
}

export function installAnchor(installDir, approvalOrigin, preimage = anchorPreimage(installDir)) {
  const key = `agmsg-install-anchor-v1|${anchorRealm(approvalOrigin)}`;
  return createHmac("sha256", key).update(JSON.stringify(preimage)).digest("hex");
}

// The same rules as lib/env-markers.sh, read from the same drivers/env-markers.conf.
export function envMarkers() {
  let conf;
  try { conf = readFileSync(join(SCRIPTS_DIR, "drivers", "env-markers.conf"), "utf8"); } catch { return []; }
  const seen = [];
  // Read like `IFS=' ' read -r id check arg extra`: spaces trimmed and folded,
  // a CR kept (so a CRLF line's path does not exist, as in the shell).
  for (const line of conf.split("\n")) {
    const parts = line.split(" ").filter((x) => x !== "");
    const [id, check, arg] = parts;
    if (!id || id.startsWith("#") || parts.length > 3) continue;
    if (!/^[a-z][a-z0-9-]*$/.test(id) || id.length > 32 || seen.includes(id)) continue;
    if (check === "dir") {
      if (!arg?.startsWith("/")) continue;
      try { if (!statSync(arg).isDirectory()) continue; } catch { continue; }
    } else if (check === "env") {
      if (!/^[A-Z_][A-Z0-9_]*$/.test(arg ?? "") || !process.env[arg]) continue;
    } else if (check === "record") {
      // The install's own record of its terminal names this marker (see lib/env-markers.sh).
      if (!/^[a-z][a-z0-9-]*$/.test(arg ?? "")) continue;
      let rec = "";
      try { rec = readFileSync(join(SCRIPTS_DIR, "..", "run", "install-terminal"), "utf8").split("\n", 1)[0]; } catch { continue; }
      if (rec !== arg) continue;
    } else continue;
    seen.push(id);
  }
  return seen;
}

async function serverFeatures(origin, fetchImpl) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS);
  try {
    const res = await fetchImpl(`${origin}/v1/health`, { signal: controller.signal, redirect: "error" });
    if (res.status === 429) {
      // Not "no features": that reading drops the markers and the anchor from the code request,
      // which a cloud then refuses as a client too old. The caller states it and asks again later.
      let json = null;
      try { json = await res.json(); } catch { /* non-JSON body */ }
      return { rateLimited: true, retryAfterS: retryAfterOf(res.headers, json) };
    }
    if (res.status !== 200) return null;
    const json = await res.json();
    return Array.isArray(json?.features) ? json.features.filter((f) => typeof f === "string") : null;
  } catch { return null; } finally { clearTimeout(timer); }
}

// The /v1/device/code body for this install at approvalOrigin. opts.features:
// the server's feature list when the caller already read it; otherwise it is
// read from <origin>/v1/health here.
export async function fullCodeBody(installDir, approvalOrigin, opts = {}) {
  const origin = audienceOf(approvalOrigin);
  let features = opts.features ?? null;
  // A server whose features cannot be read gets neither markers nor anchor, as
  // remote.sh has always done: the code request itself then says what is wrong.
  if (!features) {
    const probed = await serverFeatures(origin, opts.fetch ?? globalThis.fetch);
    if (probed?.rateLimited) {
      return {
        status: "rate_limited",
        message: "the server asked this machine to slow down, so its feature list could not be read; nothing was sent",
        retry_after_s: probed.retryAfterS ?? null,
      };
    }
    features = probed ?? [];
  }
  const has = (f) => features.includes(f);
  reconcileHost(installDir);
  // The agent this approval is for, shown on the approval screen beside the computer's name.
  // Only a server that lists agent-name gets it; it is display only (not in the key proof).
  // Checked first (before codeBody can create device keys), whether or not the server lists the
  // feature, after NFC and with the server's rule (1 to 64 UTF-16 units, no control characters,
  // no space at either end); an empty name given on purpose is refused, not dropped.
  let agentName = null;
  if (typeof opts.agentName === "string") {
    agentName = opts.agentName.normalize("NFC");
    if (agentName.length < 1 || agentName.length > 64 || /\p{Cc}/u.test(agentName) || agentName !== agentName.trim()) {
      return {
        status: "bad_agent_name",
        message: "--agent-name must be 1 to 64 characters with no control characters and no space at either end; nothing was changed",
      };
    }
  }
  const body = codeBody(installDir, {
    teamIds: opts.teamIds ?? [],
    machineName: opts.machineName ?? null,
    envMarkers: has("env-markers") ? envMarkers() : null,
  });
  if (agentName !== null && has("agent-name")) body.agent_name = agentName;
  // A server that lists e2ee-team-flag is told which of the requested teams keep their key only on their
  // owner's computers: the same ids as team_ids for such a team (--e2ee, or a team that already has its own
  // key), an empty list otherwise. The empty list says this is a client that knows the flag; after an approval
  // with the lock, the server clears a wrong flag on a named team, only while the team is empty on the server
  // (no key, no message). The ids are a subset of team_ids, else the server answers 400. A server without the feature
  // gets no field at all (it refuses a key it does not know). Not covered by the key proof, which signs
  // origin, sign key, recipient and issued_at.
  // A server that lists one-team-kind takes one kind of team. The same ids then travel as own_key_team_ids,
  // meaning "this computer already holds this team's key" and not "make it an --e2ee team"; the server
  // decides the route at approval. Never both fields in one request: e2ee_team_ids is kept exactly as above
  // for every server that does not list the name. A team whose kind is not recorded (--e2ee-unset: the
  // owner's older own-key teams) says nothing here either: an empty list would say "this is an ordinary team".
  if (has("one-team-kind")) {
    if (body.team_ids?.length && opts.e2eeUnset !== true) body.own_key_team_ids = opts.e2ee === true ? [...body.team_ids] : [];
  } else if (has("e2ee-team-flag") && body.team_ids?.length && opts.e2eeUnset !== true) body.e2ee_team_ids = opts.e2ee === true ? [...body.team_ids] : [];
  if (has("machine-anchor")) {
    const preimage = anchorPreimage(installDir);
    body.machine_anchor = installAnchor(installDir, origin, preimage);
    body.platform = preimage[2]; // display only: darwin, linux, win32, wsl, or the always-on driver
  }
  // Key proof on the code request (rc.11): proves this install holds the private half of the
  // sign key it is registering, so a third party cannot register a device under a public key it
  // only ever observed. The server accepts issued_at up to the device code's own lifetime (15
  // min) in the past and 60 s in the future, else clock_skew; a request with none at all, when
  // the feature is listed, gets key_proof_required.
  if (has("device-key-proof")) {
    const nowSec = Math.floor((opts.now ? opts.now() : Date.now()) / 1000);
    // opts.issuedAtAfter: the issued_at of a body this same request already sent once (a 429 or
    // a key_proof_reused on it). Forced strictly past it, not just the clock's own second, so a
    // re-sign within the same wall-clock second cannot reproduce that exact signature and digest.
    const issuedAt = typeof opts.issuedAtAfter === "number" ? Math.max(nowSec, opts.issuedAtAfter + 1) : nowSec;
    body.issued_at = issuedAt;
    body.key_proof = signBytes(installDir,
      `agmsg-device-code-proof-v1\n${origin}\n${body.device_sign_key}\n${body.device_recipient}\n${issuedAt}`);
  }
  return { status: "ok", body };
}

// Grant add for an existing device: no keys, a signed single-use nonce.
export async function grantAddBody(endpoint, installDir, teamIds, opts = {}) {
  const fetchImpl = opts.fetch ?? globalThis.fetch;
  const audience = audienceOf(endpoint);
  const device = ensureDevice(installDir, audience);
  if (!device.device_id) return { status: "device_unapproved", message: "this machine has not been approved at this server" };
  const res = await post(`${audience}/v1/token/nonce`, { device_id: device.device_id }, fetchImpl);
  if (res.status !== 200 || typeof res.json?.nonce !== "string") return failure(res, "bad_response");
  const nonce = res.json.nonce;
  return {
    status: "ok",
    body: {
      client_id: CLIENT_ID, device_id: device.device_id, nonce, audience, team_ids: teamIds,
      sig: signGrantAdd(installDir, audience, device.device_id, nonce, teamIds),
    },
  };
}

// Status for `info <endpoint>`: never the token.
export function infoFor(installDir, endpoint = null) {
  const audience = endpoint ? audienceOf(endpoint) : null;
  const p = paths(installDir);
  if (!haveSignKey(p)) return { device_id: null, token_valid_until: null, state: "ok", origin: null, data_plane_url: null };
  const d = ensureDevice(installDir, audience);
  const cached = audience && d.device_id ? readCache(p, audience, d.device_id) : null;
  const refusal = audience ? readMeta(p).last_refusal?.[audience] : null;
  const dataPlane = audience ? readMeta(p).data_plane?.[audience] ?? null : null;
  return {
    device_id: d.device_id,
    token_valid_until: cached && cached.expires_at > Date.now() ? new Date(cached.expires_at).toISOString() : null,
    state: refusal?.state ?? "ok",
    retry_at: refusal?.state === "rate_limited" ? refusal.retry_at ?? null : null,
    origin: refusal?.state === "audience_mismatch" ? refusal.expected ?? null : null,
    data_plane_url: dataPlane,
  };
}

// Records that <apiEndpoint>'s device/approve answers point data-plane calls at
// <dataPlaneEndpoint> (agmsg cloud's api/sync host split). Read back by `info` so a
// reused approval (no new device/token poll) can still find the data origin.
// The api (app) origin that fronts a data-plane endpoint, from the pairs recordDataPlane keeps, and
// whether the server splits api from data at all: a recorded pair, or an agmsg cloud host (an install
// from before the pair was recorded has none). A self-hosted server serves both from one origin.
export function apiOriginOf(installDir, dataPlaneEndpoint) {
  const p = paths(installDir);
  const dataAudience = audienceOf(dataPlaneEndpoint);
  const pairs = readMeta(p).data_plane ?? {};
  const api = Object.keys(pairs).find((key) => pairs[key] === dataAudience);
  const host = new URL(dataAudience).hostname;
  const cloud = host === "agmsg.cloud" || host.endsWith(".agmsg.cloud");
  return { origin: api ?? dataAudience, split: api !== undefined || cloud };
}

export function recordDataPlane(installDir, apiEndpoint, dataPlaneEndpoint) {
  const p = paths(installDir);
  const apiAudience = audienceOf(apiEndpoint);
  const dataAudience = audienceOf(dataPlaneEndpoint);
  updateMeta(p, (meta) => { meta.data_plane = { ...meta.data_plane, [apiAudience]: dataAudience }; });
}

// Forgets the device approved at one server: its id, the cached token and the last refusal.
// The keys stay, so approving again needs no new identity.
export function forgetDevice(installDir, endpoint) {
  const audience = audienceOf(endpoint);
  const p = paths(installDir);
  if (!existsSync(p.meta)) return { status: "ok" };
  updateMeta(p, (meta) => {
    if (meta.devices) delete meta.devices[audience];
    if (meta.last_refusal) delete meta.last_refusal[audience];
    if (meta.data_plane) delete meta.data_plane[audience];
  });
  rmSync(p.tokenFor(audience), { force: true });
  return { status: "ok" };
}

// Writes a curl config file holding only the Authorization header, mode 0600.
// The caller adds it with a second -K, so the token is in no argv and no shell
// variable.
export async function writeCurlConfig(endpoint, installDir, outFile, opts = {}) {
  const r = await tokenFor(endpoint, installDir, opts);
  if (r.status !== "ok") return r;
  const token = JSON.parse(readFileSync(r.file, "utf8")).access_token;
  if (!/^[A-Za-z0-9._~+/=-]+$/u.test(token)) return { status: "bad_response", message: "the server issued a token with unexpected characters" };
  writeAtomic(outFile, `header = "Authorization: Bearer ${token}"\n`);
  return { status: "ok", expires_at: r.expires_at };
}

function out(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }

async function main(argv) {
  const [command, ...rest] = argv;
  const installDir = process.env.AGMSG_INSTALL_DIR ?? process.env.AGMSG_HOME;
  const need = () => { if (!installDir) { out({ status: "error", message: "AGMSG_INSTALL_DIR is not set" }); process.exit(2); } return installDir; };
  if (command === "info") {
    out(infoFor(need(), rest[0] ?? null));
  } else if (command === "keys") {
    const b = codeBody(need());
    out({ device_recipient: b.device_recipient, device_sign_key: b.device_sign_key });
  } else if (command === "adopt") {
    const opts = {};
    for (let index = 3; index < rest.length; index += 2) {
      if (!rest[index + 1] || !["--api-origin", "--data-origin"].includes(rest[index])) {
        throw new Error("adopt expects --api-origin <url> or --data-origin <url>");
      }
      opts[rest[index] === "--api-origin" ? "apiOrigin" : "dataOrigin"] = rest[index + 1];
    }
    const r = await adopt(rest[0], need(), rest[1], rest[2], opts);
    if (r.status === "ok") process.exit(0);
    if (r.unchanged === true) { out(r); process.exit(1); }
    process.stdout.write(`${r.status}\n`);
    process.exit(1);
  } else if (command === "sign-grant") {
    const r = await grantAddBody(rest[0], need(), rest.slice(1));
    out(r);
    process.exit(r.status === "ok" ? 0 : 1);
  } else if (command === "token-file") {
    const r = await tokenFor(rest[0], need());
    out(r);
    process.exit(r.status === "ok" ? 0 : 1);
  } else if (command === "curl-config") {
    const r = await writeCurlConfig(rest[0], need(), rest[1], { force: rest[2] === "--force", nonce: rest[3] });
    out(r.status === "ok" ? { status: "ok" } : r);
    process.exit(r.status === "ok" ? 0 : 1);
  } else if (command === "retry-after") {
    // retry-after <header value>: whole seconds, 1 to 3600, for a shell that was given an HTTP date.
    const seconds = retryAfterOf(new Headers({ "retry-after": rest[0] ?? "" }));
    if (seconds === null) process.exit(1);
    process.stdout.write(`${seconds}\n`);
  } else if (command === "forget") {
    out(forgetDevice(need(), rest[0]));
  } else if (command === "record-data-plane") {
    recordDataPlane(need(), rest[0], rest[1]);
    out({ status: "ok" });
  } else if (command === "code-body") {
    const [origin, ...opts] = rest;
    const pick = (flag) => { const i = opts.indexOf(flag); return i >= 0 ? opts[i + 1] : undefined; };
    // --agent=<name> (an empty value kept as given) or --agent <name>; absent -> null.
    const agentArg = () => {
      const eq = opts.find((o) => o.startsWith("--agent="));
      if (eq !== undefined) return eq.slice("--agent=".length);
      const v = pick("--agent");
      return v === undefined ? null : v;
    };
    const team = pick("--team");
    const featuresArg = pick("--features");
    const issuedAtAfterArg = pick("--issued-at-after");
    const r = await fullCodeBody(need(), origin, {
      teamIds: team ? [team] : [],
      machineName: pick("--machine") ?? null,
      agentName: agentArg(),
      features: featuresArg === undefined ? null : featuresArg.split(/\s+/).filter(Boolean),
      issuedAtAfter: issuedAtAfterArg === undefined ? null : Number(issuedAtAfterArg),
      e2ee: opts.includes("--e2ee"),
      e2eeUnset: opts.includes("--e2ee-unset"),
    });
    // Exit 3 for a refused --agent-name: the caller has nothing to add to the stated rule.
    if (r.status !== "ok") { process.stderr.write(`agmsg: ${r.message}\n`); out(r); process.exit(r.status === "bad_agent_name" ? 3 : 1); }
    out(r.body);
  } else if (command === "sign-epoch") {
    // sign-epoch <team_id> <epoch> <key_id> <snapshot-file>
    process.stdout.write(`${signEpoch(need(), rest[0], rest[1], rest[2], readFileSync(rest[3]))}\n`);
  } else if (command === "resume") {
    const [origin, ...opts] = rest;
    const pick = (flag) => { const i = opts.indexOf(flag); return i >= 0 ? opts[i + 1] : undefined; };
    const hint = {};
    const org = pick("--org");
    const dataOrigin = pick("--data-origin");
    if (org) hint.orgId = org;
    else if (dataOrigin) hint.dataOrigin = dataOrigin;
    const r = await resume(origin, need(), hint);
    out(r);
    process.exit(r.status === "ok" ? 0 : 1);
  } else {
    out({ status: "error", message: "usage: device-token.mjs info [endpoint]|keys|adopt <endpoint> <device_id> <nonce>|forget <endpoint>|sign-grant <endpoint> <team_id>...|token-file <endpoint>|curl-config <endpoint> <out-file> [--force [nonce]]|sign-epoch <team_id> <epoch> <key_id> <snapshot-file>|record-data-plane <api-endpoint> <data-plane-endpoint>|resume <origin> [--org <org_id>] [--data-origin <origin>]" });
    process.exit(2);
  }
}

function isMain() {
  // Through a symlinked path (macOS /var -> /private/var) the two spellings
  // differ, so compare the real paths.
  try { return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url)); } catch { return false; }
}

if (isMain()) {
  main(process.argv.slice(2)).catch((error) => {
    out({ status: "error", message: String(error?.message ?? error) });
    process.exit(1);
  });
}
