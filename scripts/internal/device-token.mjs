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
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, sign } from "node:crypto";
import {
  chmodSync, existsSync, linkSync, mkdirSync, mkdtempSync, readFileSync, renameSync,
  rmSync, writeFileSync,
} from "node:fs";
import { join } from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";

const TOKEN_DOMAIN = "agmsg-token-v1\n";
const REFRESH_MARGIN_MS = 60_000;
const BECH32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
const REQUEST_TIMEOUT_MS = 30_000;

export const FAILURE_CODES = [
  "token_expired", "device_revoked", "device_expired", "grant_missing",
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

function readMeta(p) {
  try { return JSON.parse(readFileSync(p.meta, "utf8")); } catch { return {}; }
}

function signPublicB64url(p) {
  const pub = createPublicKey(createPrivateKey(readFileSync(p.sign, "utf8")));
  return b64url(pub.export({ format: "der", type: "spki" }).subarray(-32));
}

function ageRecipient(p) {
  const text = readFileSync(p.age, "utf8");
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

// Makes the device keys when this install has none. Returns the public halves
// and the device_id (null until a person has approved this device).
export function ensureDevice(installDir) {
  const p = paths(installDir);
  ensurePrivateDir(p.dir);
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
  return {
    device_id: readMeta(p).device_id ?? null,
    recipient: ageRecipient(p),
    sign_pub: signPublicB64url(p),
    age_identity_file: p.age,
  };
}

export function signNonce(installDir, audience, deviceId, nonce) {
  const p = paths(installDir);
  const message = Buffer.from(`${TOKEN_DOMAIN}${audience}\n${deviceId}\n${nonce}`, "utf8");
  return b64url(sign(null, message, createPrivateKey(readFileSync(p.sign, "utf8"))));
}

function readCache(p, audience, deviceId) {
  try {
    const cache = JSON.parse(readFileSync(p.tokenFor(audience), "utf8"));
    if (cache.device_id === deviceId && typeof cache.access_token === "string" &&
        Number.isFinite(cache.expires_at)) return cache;
  } catch { /* none or unreadable: fetch a new one */ }
  return null;
}

async function post(url, body, fetchImpl) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS);
  try {
    const response = await fetchImpl(url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
      signal: controller.signal,
      redirect: "error",
    });
    let json = null;
    try { json = await response.json(); } catch { /* non-JSON body */ }
    return { status: response.status, json };
  } catch {
    return { status: 0, json: null };
  } finally {
    clearTimeout(timer);
  }
}

function failure(res, fallback) {
  const code = res.json && typeof res.json.error === "string" ? res.json.error : null;
  if (res.status === 0) return { status: "unreachable", message: "could not reach the server" };
  if (res.status === 429) return { status: "rate_limited", message: "the server asked us to slow down", retry_after: res.json?.retry_after ?? null };
  if (code === "audience_mismatch") {
    return { status: code, message: "the server answers to a different origin", expected: res.json?.expected_audience ?? res.json?.audience ?? null };
  }
  if (code && FAILURE_CODES.includes(code)) return { status: code, message: res.json?.message ?? code, nonce: res.json?.nonce ?? null };
  return { status: fallback, message: `unexpected answer (HTTP ${res.status})` };
}

// Returns {status:'ok', expires_at, file} or {status:<code>, message}.
// opts.nonce: a fresh nonce already in hand (from /v1/device/token or a 401).
// opts.force: skip the cache (after a data route said token_expired).
export async function tokenFor(endpoint, installDir, opts = {}) {
  const fetchImpl = opts.fetch ?? globalThis.fetch;
  const now = opts.now ?? Date.now;
  const audience = audienceOf(endpoint);
  const p = paths(installDir);
  const device = ensureDevice(installDir);
  if (!device.device_id) return { status: "device_unapproved", message: "this machine has not been approved yet" };
  if (!opts.force) {
    const cached = readCache(p, audience, device.device_id);
    if (cached && cached.expires_at - now() > REFRESH_MARGIN_MS) {
      return { status: "ok", expires_at: cached.expires_at, file: p.tokenFor(audience) };
    }
  }
  let nonce = opts.nonce ?? null;
  if (!nonce) {
    const res = await post(`${audience}/v1/token/nonce`, { device_id: device.device_id }, fetchImpl);
    if (res.status !== 200 || typeof res.json?.nonce !== "string") return failure(res, "bad_response");
    nonce = res.json.nonce;
  }
  const sig = signNonce(installDir, audience, device.device_id, nonce);
  let res = await post(`${audience}/v1/token`, { device_id: device.device_id, nonce, sig }, fetchImpl);
  if (res.status === 401 && res.json?.error === "token_expired" && typeof res.json.nonce === "string" && !opts.retried) {
    return tokenFor(endpoint, installDir, { ...opts, nonce: res.json.nonce, retried: true, force: true });
  }
  if (res.status !== 200 || typeof res.json?.access_token !== "string") return failure(res, "bad_response");
  const expiresAt = Number.isFinite(res.json.expires_at)
    ? res.json.expires_at * (res.json.expires_at < 1e12 ? 1000 : 1)
    : now() + (Number(res.json.expires_in) || 0) * 1000;
  writeAtomic(p.tokenFor(audience), JSON.stringify({
    device_id: device.device_id, access_token: res.json.access_token, expires_at: expiresAt,
  }));
  return { status: "ok", expires_at: expiresAt, file: p.tokenFor(audience) };
}

// Starts the device flow with this install's keys. deviceId is sent for a
// re-approval or a grant-add (same device, no new keys needed server side).
export async function requestDeviceCode(endpoint, installDir, { teamIds = [], machineName = null, fetch: fetchImpl = globalThis.fetch } = {}) {
  const audience = audienceOf(endpoint);
  const device = ensureDevice(installDir);
  const body = { device_recipient: device.recipient, device_sign_key: device.sign_pub };
  if (teamIds.length) body.team_ids = teamIds;
  if (machineName) body.machine_name = machineName;
  if (device.device_id) {
    body.device_id = device.device_id;
    body.sig = signNonce(installDir, audience, device.device_id, `device-code:${teamIds.join(",")}`);
  }
  const res = await post(`${audience}/v1/device/code`, body, fetchImpl);
  if (res.status !== 200 || typeof res.json?.device_code !== "string") return failure(res, "bad_response");
  return { status: "ok", ...res.json };
}

// One poll. {status:'pending'|'slow_down'} keeps waiting; {status:'ok', device_id, nonce}
// ends; anything else is a stated stop.
export async function pollDeviceToken(endpoint, installDir, deviceCode, { fetch: fetchImpl = globalThis.fetch } = {}) {
  const audience = audienceOf(endpoint);
  const res = await post(`${audience}/v1/device/token`, { device_code: deviceCode }, fetchImpl);
  const code = res.json?.error;
  if (code === "authorization_pending") return { status: "pending" };
  if (code === "slow_down") return { status: "slow_down" };
  if (res.status === 200 && typeof res.json?.device_id === "string" && typeof res.json?.nonce === "string") {
    const p = paths(installDir);
    ensureDevice(installDir);
    writeAtomic(p.meta, JSON.stringify({ ...readMeta(p), device_id: res.json.device_id }));
    return { status: "ok", device_id: res.json.device_id, nonce: res.json.nonce };
  }
  return failure(res, "bad_response");
}

function out(value) { process.stdout.write(`${JSON.stringify(value)}\n`); }

async function main(argv) {
  const [command, ...rest] = argv;
  const installDir = process.env.AGMSG_INSTALL_DIR ?? process.env.AGMSG_HOME;
  const need = () => { if (!installDir) { out({ status: "error", message: "AGMSG_INSTALL_DIR is not set" }); process.exit(2); } return installDir; };
  if (command === "info") {
    const d = ensureDevice(need());
    out({ device_id: d.device_id, recipient: d.recipient, sign_pub: d.sign_pub });
  } else if (command === "token-file") {
    // Ensures a fresh token and prints only the cache file's path.
    const r = await tokenFor(rest[0], need());
    out(r);
    process.exit(r.status === "ok" ? 0 : 1);
  } else if (command === "sign") {
    const [audience, deviceId, nonce] = rest;
    process.stdout.write(`${signNonce(need(), audienceOf(audience), deviceId, nonce)}\n`);
  } else if (command === "code") {
    const r = await requestDeviceCode(rest[0], need(), { teamIds: rest.slice(1) });
    out(r);
    process.exit(r.status === "ok" ? 0 : 1);
  } else if (command === "poll") {
    const r = await pollDeviceToken(rest[0], need(), rest[1]);
    if (r.status === "ok") {
      const t = await tokenFor(rest[0], need(), { nonce: r.nonce, force: true });
      out({ status: t.status, device_id: r.device_id, ...(t.status === "ok" ? {} : { message: t.message }) });
      process.exit(t.status === "ok" ? 0 : 1);
    }
    out(r);
    process.exit(r.status === "pending" || r.status === "slow_down" ? 3 : 1);
  } else {
    out({ status: "error", message: "usage: device-token.mjs info|token-file <endpoint>|sign <endpoint> <device_id> <nonce>|code <endpoint> [team_id...]|poll <endpoint> <device_code>" });
    process.exit(2);
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2)).catch((error) => {
    out({ status: "error", message: String(error?.message ?? error) });
    process.exit(1);
  });
}
