// new-lock and remove-device: the signed texts and HMAC binding this device's own CLI builds and
// checks when renewing or removing an account key lock. Every check of these values is the
// server's (R14); this module only builds and verifies them on the CLI side. No account-level
// pin or chain is kept here -- a server that lies can swap a key, as elsewhere in this design.
import { createHmac, createPrivateKey, createPublicKey, sign, verify } from "node:crypto";

export const RESET_REQUEST_FORMAT = "agmsg-reset-v1";
export const REKEY_BIND_FORMAT = "agmsg-rekey-bind-v1";
export const CHANGE_TEXT_FORMAT = "agmsg-account-key-change-v1";
export const REMOVE_DEVICE_FORMAT = "agmsg-remove-device-v1";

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

// R14 step 1: POST /v1/account-key/rekey. Device-signed over org, device_id, request_id, the
// sha256 of the CLI's own 32-byte nonce, and the request's expiry.
export function resetRequestText({ orgId, deviceId, requestId, nonceSha256Hex, expiresAt }) {
  return lines(RESET_REQUEST_FORMAT, orgId, deviceId, requestId, nonceSha256Hex, String(expiresAt));
}

export function signResetRequest(signPem, fields) {
  return signText(signPem, resetRequestText(fields));
}

export function verifyResetRequest(pubPem, fields, sig) {
  return verifyText(pubPem, resetRequestText(fields), sig);
}

// R14 step 2/3: the page's binding, and the CLI's check of it with the nonce it alone holds.
// HMAC-SHA-256(key = the 32-byte nonce, message = the bind text), base64url.
export function rekeyBindText({ orgId, requestId, newVersion, newPub }) {
  return lines(REKEY_BIND_FORMAT, orgId, requestId, String(newVersion), newPub);
}

export function rekeyBindHmac(nonce32, fields) {
  return createHmac("sha256", nonce32).update(Buffer.from(rekeyBindText(fields), "utf8")).digest("base64url");
}

// Constant-time-safe only in that both sides are short, fixed-length base64url strings produced
// by the same HMAC; a plain equality check is what the CLI needs here (it is comparing its own
// recomputation against the server's claim, not a secret against a guess).
export function checkRekeyBind(nonce32, fields, serverBindingB64url) {
  return typeof serverBindingB64url === "string" && rekeyBindHmac(nonce32, fields) === serverBindingB64url;
}

// R14 step 4: the device's commit signature, checked by the server against the device's already
// -registered key. Six lines, no sign_pub (C9's account sign key is not part of this reduced
// design): org, old_version, new_version, new_pub, device_id.
export function changeCommitText({ orgId, oldVersion, newVersion, newPub, deviceId }) {
  return lines(CHANGE_TEXT_FORMAT, orgId, String(oldVersion), String(newVersion), newPub, deviceId);
}

export function signChangeCommit(signPem, fields) {
  return signText(signPem, changeCommitText(fields));
}

export function verifyChangeCommit(pubPem, fields, sig) {
  return verifyText(pubPem, changeCommitText(fields), sig);
}

// remove-device (CLI, from either another computer or the device removing itself: target may
// equal signer_device_id).
export function removeDeviceText({ orgId, signerDeviceId, targetDeviceId, at }) {
  return lines(REMOVE_DEVICE_FORMAT, orgId, signerDeviceId, targetDeviceId, String(at));
}

export function signRemoveDevice(signPem, fields) {
  return signText(signPem, removeDeviceText(fields));
}

export function verifyRemoveDevice(pubPem, fields, sig) {
  return verifyText(pubPem, removeDeviceText(fields), sig);
}
