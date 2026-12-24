// Account key change records: the account pair is X25519 (age) and cannot sign, so each version
// also carries an Ed25519 sign key derived from the account private half. A change record moves
// a pinned { org_id, version, pub, sign_pub } forward one version at a time (old_version ->
// old_version + 1 exactly), verified against a key the client already holds -- never against a
// key the same answer that is being verified also supplies. The chain stops, and the pin does
// not move, at the first link that does not verify.
import { createPrivateKey, createPublicKey, hkdfSync, sign, verify } from "node:crypto";

export const ACCOUNT_SIGN_INFO = "agmsg-account-sign-v1";
export const CHANGE_TEXT_FORMAT = "agmsg-account-key-change-v1";
export const DEVICE_CERT_FORMAT = "agmsg-device-cert-v1";

const PKCS8_ED25519_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const SPKI_ED25519_PREFIX = Buffer.from("302a300506032b6570032100", "hex");

// seed = HKDF-SHA-256(IKM = the 32-byte X25519 scalar, salt = empty, info = ACCOUNT_SIGN_INFO).
// The account pair itself (age X25519) never signs; this derived Ed25519 pair is what every
// change record and device certificate verifies against.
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

function signText(seed, text) {
  return sign(null, Buffer.from(text, "utf8"), ed25519PrivateKeyFromSeed(seed)).toString("base64url");
}

function verifyText(rawPub, text, sigB64url) {
  if (!rawPub || !sigB64url) return false;
  const pubBuf = Buffer.isBuffer(rawPub) ? rawPub : Buffer.from(rawPub, "hex");
  try {
    return verify(null, Buffer.from(text, "utf8"), ed25519PublicKeyFromRaw(pubBuf), Buffer.from(sigB64url, "base64url"));
  } catch {
    return false;
  }
}

// Seven lines; "-" for an old-key change, a device id for a device change. The kind a verifier
// uses is read from this seventh line, never from a separate field on the record, so a record
// cannot choose which key it is checked against.
export function changeRecordText({ orgId, oldVersion, newVersion, newPub, newSignPub, deviceId }) {
  return [CHANGE_TEXT_FORMAT, orgId, String(oldVersion), String(newVersion), newPub, newSignPub, deviceId ?? "-"].join("\n");
}

export function signChangeRecord(seed, fields) {
  return signText(seed, changeRecordText(fields));
}

export function kindOfChangeRecord(record) {
  return record.device_id ? "device" : "old-key";
}

// Signed with the CURRENT version's sign key, wherever the account key is open in the browser
// with the lock (first approval of a device, the switch page). A host certificate
// (approved_kind = "host") never verifies a change record.
export function deviceCertText({ orgId, accountVersion, deviceId, deviceSignPub, approvedKind }) {
  return [DEVICE_CERT_FORMAT, orgId, String(accountVersion), deviceId, deviceSignPub, approvedKind].join("\n");
}

export function signDeviceCert(seed, fields) {
  return signText(seed, deviceCertText(fields));
}

// Verifies one device certificate against the sign_pub the client holds for its account_version
// (versionSignPubs: Map<version, rawSignPubHex>, built from the pin plus the chain walked so
// far -- never from a value the certificate or the record itself supplies). Refuses a
// certificate whose org does not match, whose account_version has not actually been reached in
// this chain yet, or whose approved_kind is not "computer".
function verifyDeviceCert(cert, { orgId, oldVersion, versionSignPubs }) {
  if (!cert || cert.org_id !== orgId) return false;
  if (cert.approved_kind !== "computer") return false;
  const accountVersion = Number(cert.account_version);
  // A certificate counts only for exactly old_version -- one from an earlier version (a
  // removed computer's, never re-issued past its own removal) or a later one never counts.
  if (!Number.isSafeInteger(accountVersion) || accountVersion !== oldVersion) return false;
  const holderSignPub = versionSignPubs.get(accountVersion);
  if (!holderSignPub) return false;
  const text = deviceCertText({
    orgId: cert.org_id, accountVersion, deviceId: cert.device_id,
    deviceSignPub: cert.device_sign_pub, approvedKind: cert.approved_kind,
  });
  return verifyText(holderSignPub, text, cert.sig);
}

// Follows records link by link from the pin { org_id, version, pub, sign_pub }. Every check
// below must hold, or the chain stops there and the pin does not move:
//   0. the record's org_id equals the pin's.
//   1. old_version equals the version held; new_version is a safe integer equal to
//      old_version + 1 (never skipped, never repeated).
//   2. old-key link (device_id is "-"/absent): the signature verifies against the HELD sign_pub
//      -- the pin's, or an earlier link's own new_sign_pub. Nothing per record is taken from the
//      caller for this kind.
//   3. device link: `certificates` (the ones this client already holds, e.g. from its own C4
//      read -- never supplied per record by whoever is answering the chain) must contain one
//      naming this device, signed by a sign_pub already reached in this chain at or below
//      old_version, with approved_kind "computer"; the record's own signature then verifies
//      against that certificate's device_sign_pub.
// Returns the pin unchanged from the point it stops; never crosses an invalid link.
//
// Rule 5: two different records naming the same old_version are both refused, even if one of
// them would otherwise verify -- a server that shows a client only one of two conflicting
// records could otherwise walk different clients down different, mutually exclusive histories.
// recordKey() flattens a record's own fields (not its signature) so two records differing only
// in an attacker's forged content, but naming the same old_version, are told apart from one
// record simply repeated in the input.
function recordKey(record) {
  return JSON.stringify([record.org_id, record.old_version, record.new_version, record.new_pub, record.new_sign_pub, record.device_id, record.sig]);
}
export function followChangeChain(pin, records, certificates = []) {
  const seenByOldVersion = new Map();
  for (const record of records) {
    const keys = seenByOldVersion.get(record.old_version) ?? new Set();
    keys.add(recordKey(record));
    seenByOldVersion.set(record.old_version, keys);
  }
  const equivocatedOldVersions = new Set(
    [...seenByOldVersion.entries()].filter(([, keys]) => keys.size > 1).map(([oldVersion]) => oldVersion),
  );

  let current = { org_id: pin.org_id, version: pin.version, pub: pin.pub, sign_pub: pin.sign_pub };
  const versionSignPubs = new Map([[pin.version, pin.sign_pub]]);
  let consumed = 0;
  for (let i = 0; i < records.length; i++) {
    const record = records[i];
    if (record.org_id !== pin.org_id) break;
    if (equivocatedOldVersions.has(record.old_version)) break;
    const oldVersion = Number(record.old_version);
    const newVersion = Number(record.new_version);
    if (!Number.isSafeInteger(oldVersion) || oldVersion !== current.version) break;
    if (!Number.isSafeInteger(newVersion) || newVersion !== oldVersion + 1) break;
    const kind = kindOfChangeRecord(record);
    const text = changeRecordText({
      orgId: record.org_id, oldVersion, newVersion, newPub: record.new_pub,
      newSignPub: record.new_sign_pub, deviceId: kind === "device" ? record.device_id : null,
    });
    let ok;
    if (kind === "old-key") {
      ok = verifyText(current.sign_pub, text, record.sig);
    } else {
      const cert = certificates.find((c) => c.device_id === record.device_id);
      ok = verifyDeviceCert(cert, { orgId: pin.org_id, oldVersion, versionSignPubs })
        && verifyText(cert.device_sign_pub, text, record.sig);
    }
    if (!ok) break;
    current = { org_id: pin.org_id, version: newVersion, pub: record.new_pub, sign_pub: record.new_sign_pub };
    versionSignPubs.set(newVersion, record.new_sign_pub);
    consumed = i + 1;
  }
  return { pin: current, consumed, moved: consumed > 0, stoppedEarly: consumed < records.length };
}
