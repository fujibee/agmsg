// Account key change records (design section 4, interface C8): the account pair is X25519 (age)
// and cannot sign, so each version also carries an Ed25519 sign key derived from the account
// private half. A change record moves a pinned {account_key_version, account_pub} forward one
// version at a time, verified link by link; the chain stops, and the pin does not move, at the
// first link that does not verify.
import { createPrivateKey, createPublicKey, hkdfSync, sign, verify } from "node:crypto";

export const ACCOUNT_SIGN_INFO = "agmsg-account-sign-v1";
export const CHANGE_TEXT_FORMAT = "agmsg-account-key-change-v1";

const PKCS8_ED25519_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const SPKI_ED25519_PREFIX = Buffer.from("302a300506032b6570032100", "hex");

// seed = HKDF-SHA-256(IKM = the 32-byte X25519 scalar, salt = empty, info = ACCOUNT_SIGN_INFO).
// The account pair itself (age X25519) never signs; this derived Ed25519 pair is what every
// change record verifies against.
export function deriveAccountSignSeed(x25519PrivateScalar) {
  return Buffer.from(hkdfSync("sha256", x25519PrivateScalar, Buffer.alloc(0), ACCOUNT_SIGN_INFO, 32));
}

export function ed25519PrivateKeyFromSeed(seed) {
  return createPrivateKey({ key: Buffer.concat([PKCS8_ED25519_PREFIX, seed]), format: "der", type: "pkcs8" });
}

export function ed25519RawPublicFromSeed(seed) {
  const der = createPublicKey(ed25519PrivateKeyFromSeed(seed)).export({ format: "der", type: "spki" });
  return der.subarray(der.length - 32);
}

export function ed25519PublicKeyFromRaw(rawPub32) {
  return createPublicKey({ key: Buffer.concat([SPKI_ED25519_PREFIX, rawPub32]), format: "der", type: "spki" });
}

// The same signed text for both kinds (R14 step 4 and 6): "-" for an old-key change, a device id
// for a device change.
export function changeRecordText({ orgId, oldVersion, newVersion, newPub, deviceId }) {
  return [CHANGE_TEXT_FORMAT, orgId, String(oldVersion), String(newVersion), newPub, deviceId ?? "-"].join("\n");
}

export function signChangeRecord(seed, fields) {
  const text = changeRecordText(fields);
  return sign(null, Buffer.from(text, "utf8"), ed25519PrivateKeyFromSeed(seed)).toString("base64url");
}

// previousSignPub / deviceSignPub are raw 32-byte Ed25519 public keys. An old-key record
// verifies against the PREVIOUS version's sign_pub; a device record verifies against the
// signer's device key copied into the record at commit time.
export function verifyChangeRecord(record, { previousSignPub, deviceSignPub } = {}) {
  const { kind, org_id: orgId, old_version: oldVersion, new_version: newVersion, new_pub: newPub, device_id: deviceId, sig } = record;
  if (kind !== "old-key" && kind !== "device") return false;
  const rawPub = kind === "old-key" ? previousSignPub : deviceSignPub;
  if (!rawPub || !sig) return false;
  const text = changeRecordText({ orgId, oldVersion, newVersion, newPub, deviceId: kind === "device" ? deviceId : null });
  try {
    return verify(null, Buffer.from(text, "utf8"), ed25519PublicKeyFromRaw(rawPub), Buffer.from(sig, "base64url"));
  } catch {
    return false;
  }
}

// Follows records link by link from the pinned version. Each link's old_version must match the
// version the chain currently holds, and new_version must be a safe positive integer strictly
// greater than old_version -- a same-version, decreasing, non-integer or non-numeric new_version
// is rejected independently of the signature, so a validly-signed record can never move the pin
// backward or sideways (skipped versions, e.g. 3 -> 5, are still accepted: the design does not
// require consecutive version numbers). An old-key link's deviceSignPub is irrelevant and a
// device link's previousSignPub is irrelevant, so the caller passes whichever lookup it has for
// each record (recordSignPubs: an array parallel to records, one { previousSignPub,
// deviceSignPub } per record -- the server-returned sign_pub chain, or the committed device's
// copied key). Stops, and returns the pin UNCHANGED from that point, at the first record that
// fails any of the above -- never crosses an invalid link (C8).
export function followChangeChain(pin, records, recordSignPubs) {
  let current = { account_key_version: pin.account_key_version, account_pub: pin.account_pub };
  let consumed = 0;
  for (let i = 0; i < records.length; i++) {
    const record = records[i];
    const oldVersion = Number(record.old_version);
    const newVersion = Number(record.new_version);
    if (!Number.isSafeInteger(oldVersion) || oldVersion !== current.account_key_version) break;
    if (!Number.isSafeInteger(newVersion) || newVersion <= oldVersion) break;
    if (!verifyChangeRecord(record, recordSignPubs[i] ?? {})) break;
    current = { account_key_version: newVersion, account_pub: record.new_pub };
    consumed = i + 1;
  }
  return { pin: current, consumed, moved: consumed > 0, stoppedEarly: consumed < records.length };
}
