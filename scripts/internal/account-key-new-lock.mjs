// new-lock orchestration: the request/poll/confirm/commit sequence a connected computer runs to
// renew the account's lock when every other way in is lost. Every check of the server's answers
// is the server's own; this module's job is to never sign or show anything the server's answer
// has not first been checked against a value this device itself holds (the nonce it made, or
// the version-plus-one rule). The CLI layer (TTY reading, opening a local browser, network
// transport) is injected so this stays testable against a stub without a real terminal or HTTP
// stack; see the companion CLI wiring for how production supplies them.
import { createHash, randomBytes } from "node:crypto";
import {
  changeCommitText, checkRekeyBind, resetRequestText, signChangeCommit, signResetRequest,
} from "./account-key-rekey.mjs";

// The fingerprint and short code shown to a person comparing the browser page against the
// terminal: sha256 hex of the account_pub string, first 16 hex, shown in groups of four.
export function accountKeyFingerprint(accountPub) {
  return createHash("sha256").update(Buffer.from(accountPub, "utf8")).digest("hex").slice(0, 16);
}
export function accountKeyShortCode(accountPub) {
  return accountKeyFingerprint(accountPub).match(/.{4}/gu).join("-");
}

export class NewLockRefused extends Error {
  constructor(code, message) {
    super(message);
    this.name = "NewLockRefused";
    this.code = code;
  }
}

// deps:
//   orgId, deviceId, oldVersion (this device's own current account-key read, taken before this call),
//   signPem (this device's own sign key), postJson(path, body) -> parsed JSON, getJson(path) ->
//   parsed JSON (both throw on a non-2xx the same way the server's refusal should read),
//   waitMs(ms) (overridable in tests so polling does not really sleep), pollIntervalMs,
//   pollTimeoutMs, confirmShortCode(shortCode) -> boolean (the TTY y/N read; never called before
//   the binding has been checked), openLink(link) -> void (the local browser open; always
//   called, whether or not --print-link also prints it -- that's the caller's business),
//   nonce/requestId/expiresAt/now are overridable only for deterministic tests.
export async function runNewLock(deps) {
  const {
    orgId, deviceId, oldVersion, signPem, postJson, getJson, waitMs,
    pollIntervalMs = 2000, pollTimeoutMs = 600_000, confirmShortCode, openLink,
    nonce = randomBytes(32), requestId = randomBytes(16).toString("hex"),
    now = () => Math.floor(Date.now() / 1000),
  } = deps;

  const expiresAt = deps.expiresAt ?? now() + 600;
  if (!Number.isSafeInteger(expiresAt)) throw new TypeError("expiresAt must be a safe integer (Unix seconds)");
  // The signed text and the request body carry the SAME decimal-string bytes -- not a number in
  // the body and a stringified number in the text, which could drift if either side's
  // stringification ever changed.
  const expiresAtDecimal = String(expiresAt);
  const nonceSha256Hex = createHash("sha256").update(nonce).digest("hex");
  const resetFields = { orgId, deviceId, requestId, nonceSha256Hex, expiresAt };
  const resetSig = signResetRequest(signPem, resetFields);
  await postJson("/v1/account-key/rekey", {
    request_id: requestId, nonce_sha256: nonceSha256Hex, expires_at: expiresAtDecimal, sig: resetSig,
  });

  await openLink({ requestId, nonceHex: nonce.toString("hex") });

  const deadline = now() + Math.ceil(pollTimeoutMs / 1000);
  let pending = null;
  while (now() < deadline) {
    const answer = await getJson(`/v1/account-key/rekey/${requestId}`);
    if (answer && answer.status === "pending") { pending = answer; break; }
    await waitMs(pollIntervalMs);
  }
  if (!pending) throw new NewLockRefused("timed_out", "the browser step was not completed in time");

  const newVersion = Number(pending.version);
  const newPub = pending.new_pub;
  const bindOk = checkRekeyBind(nonce, { orgId, requestId, newVersion, newPub }, pending.binding);
  if (!bindOk) throw new NewLockRefused("binding_mismatch", "the browser's answer did not match what this device asked for; nothing was signed");

  if (!Number.isSafeInteger(newVersion) || newVersion !== oldVersion + 1) {
    throw new NewLockRefused("unexpected_version", `expected version ${oldVersion + 1}, the server offered ${pending.version}; nothing was signed`);
  }

  const shortCode = accountKeyShortCode(newPub);
  const confirmed = await confirmShortCode(shortCode);
  if (!confirmed) throw new NewLockRefused("not_confirmed", "the short code was not confirmed; nothing was signed");

  const commitFields = { orgId, oldVersion, newVersion, newPub, deviceId };
  const commitSig = signChangeCommit(signPem, commitFields);
  await postJson(`/v1/account-key/rekey/${requestId}/commit`, { sig: commitSig });

  return { version: newVersion, pub: newPub, shortCode };
}
