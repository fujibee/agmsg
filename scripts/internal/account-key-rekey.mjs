// new-lock: the signed texts and HMAC binding this device's own CLI builds and checks when
// renewing an account key lock. Every check of these values is the server's; this module only
// builds and verifies them on the CLI side. No account-level pin or chain is kept here -- a
// server that lies can swap a key, as elsewhere in this design. Removal is a browser click and
// confirmation with no lock and no CLI command, so it has no signed text here.
import { createHmac, createPrivateKey, createPublicKey, sign, verify } from "node:crypto";

export const RESET_REQUEST_FORMAT = "agmsg-reset-v1";
export const REKEY_BIND_FORMAT = "agmsg-rekey-bind-v1";
export const CHANGE_TEXT_FORMAT = "agmsg-account-key-change-v1";

// A field joined into one of these texts unchecked lets two different sets of fields produce the
// same bytes (a line break smuggled inside a string field shifts everything after it into the
// next line), and lets `undefined`/`null` sign a text that says the literal word "undefined" or
// "null". Every field here is either a line-break-free string or a safe integer; refuse anything
// else before building the text, not after.
function str(name, value) {
  if (typeof value !== "string" || value === "" || value.includes("\n") || value.includes("\r")) {
    throw new TypeError(`${name} must be a non-empty string with no line break`);
  }
  return value;
}
function int(name, value) {
  if (!Number.isSafeInteger(value)) throw new TypeError(`${name} must be a safe integer`);
  return String(value);
}

function lines(...parts) {
  return parts.join("\n");
}

function signText(signPem, text) {
  return sign(null, Buffer.from(text, "utf8"), createPrivateKey(signPem)).toString("base64url");
}

function verifyText(pubPem, text, sigB64url) {
  if (!pubPem || !sigB64url) return false;
  try {
    return verify(null, Buffer.from(text, "utf8"), createPublicKey(pubPem), Buffer.from(sigB64url, "base64url"));
  } catch {
    return false;
  }
}

// The signed request that starts a lock renewal. Device-signed, six lines: the format line, org,
// device_id, request_id, the sha256 of the CLI's own 32-byte nonce, and the request's expiry
// (unix seconds -- pending confirmation on the server side of which exact form it signs too).
export function resetRequestText({ orgId, deviceId, requestId, nonceSha256Hex, expiresAt }) {
  return lines(RESET_REQUEST_FORMAT, str("orgId", orgId), str("deviceId", deviceId), str("requestId", requestId),
    str("nonceSha256Hex", nonceSha256Hex), int("expiresAt", expiresAt));
}

export function signResetRequest(signPem, fields) {
  return signText(signPem, resetRequestText(fields));
}

export function verifyResetRequest(pubPem, fields, sig) {
  return verifyText(pubPem, resetRequestText(fields), sig);
}

// The page's binding over the new key it is about to make live, and the CLI's own recomputation
// of it with the nonce it alone holds. HMAC-SHA-256(key = the 32-byte nonce, message = this
// text), base64url.
export function rekeyBindText({ orgId, requestId, newVersion, newPub }) {
  return lines(REKEY_BIND_FORMAT, str("orgId", orgId), str("requestId", requestId), int("newVersion", newVersion), str("newPub", newPub));
}

export function rekeyBindHmac(nonce32, fields) {
  return createHmac("sha256", nonce32).update(Buffer.from(rekeyBindText(fields), "utf8")).digest("base64url");
}

// Constant-time-safe only in that both sides are short, fixed-length base64url strings produced
// by the same HMAC; a plain equality check is what the CLI needs here (it is comparing its own
// recomputation against the server's claim, not a secret against a guess). Refuses rather than
// throwing on a malformed server answer too (a version sent as a string, say) -- `fields` here
// comes from the server's pending-key answer, not from this device's own input.
export function checkRekeyBind(nonce32, fields, serverBindingB64url) {
  if (typeof serverBindingB64url !== "string") return false;
  try {
    return rekeyBindHmac(nonce32, fields) === serverBindingB64url;
  } catch {
    return false;
  }
}

// The device's signature that commits the new key, checked by the server against the device's
// already-registered key. Six lines, no account-level sign key (that belongs to the client-side
// change-record design, which is not planned for this release): org, old_version, new_version,
// new_pub, device_id.
export function changeCommitText({ orgId, oldVersion, newVersion, newPub, deviceId }) {
  return lines(CHANGE_TEXT_FORMAT, str("orgId", orgId), int("oldVersion", oldVersion), int("newVersion", newVersion),
    str("newPub", newPub), str("deviceId", deviceId));
}

export function signChangeCommit(signPem, fields) {
  return signText(signPem, changeCommitText(fields));
}

export function verifyChangeCommit(pubPem, fields, sig) {
  return verifyText(pubPem, changeCommitText(fields), sig);
}
