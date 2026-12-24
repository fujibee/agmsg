// Builds tests/fixtures/account-key-vectors.json from fixed inputs. The same file is copied byte
// for byte into the cloud repo and read by the browser's age code, so every value here is fixed
// (no clock, no randomness). Run `node tests/helpers/account-key-vectors-build.mjs --write` to
// regenerate it; the test compares the file with this builder's output.

import nodeCrypto, { createCipheriv, createHash, createPrivateKey, hkdfSync, sign } from "node:crypto";
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { canonicalJson, ageSnapshotDigest } from "../../scripts/internal/remote-sync.mjs";
import { ageIdentity, ageRecipient, ageSealFixed, sha256Hex, x25519Public } from "./age-vector-lib.mjs";
import { deriveAccountSignSeed, ed25519RawPublicFromSeed, signChangeRecord, signDeviceCert } from "../../scripts/internal/account-key-chain.mjs";

const hex = (byte, n) => byte.repeat(n);
const pair = (privateHex) => ({
  private_hex: privateHex,
  public_hex: x25519Public(privateHex).toString("hex"),
  recipient: ageRecipient(privateHex),
  identity: ageIdentity(privateHex),
});

export const fingerprintOf = (accountPub) => sha256Hex(Buffer.from(accountPub, "utf8")).slice(0, 16);
export const groupedCode = (fingerprint) => fingerprint.match(/.{4}/gu).join("-");

const PKCS8_ED25519 = Buffer.from("302e020100300506032b657004220420", "hex");
export const signV2Text = (seedHex, text) => sign(null, Buffer.from(text, "utf8"),
  createPrivateKey({ key: Buffer.concat([PKCS8_ED25519, Buffer.from(seedHex, "hex")]), format: "der", type: "pkcs8" })).toString("base64url");

// R0b wraps of the account private scalar. Stored `ciphertext` = IV || ct || tag.
export const wrapAad = ({ orgId, version, accountPub, kind }) =>
  Buffer.from(["agmsg-account-wrap-v1", orgId, String(version), accountPub, kind].join("\n"), "utf8");
export function gcmWrap(key, iv, plaintext, aad) {
  const cipher = createCipheriv("aes-256-gcm", key, iv, { authTagLength: 16 });
  cipher.setAAD(aad);
  return Buffer.concat([iv, cipher.update(plaintext), cipher.final(), cipher.getAuthTag()]);
}
export const hkdf = (ikm, salt, info) => Buffer.from(hkdfSync("sha256", ikm, salt, info, 32));
export const ARGON2 = { alg: "argon2id", m: 65536, t: 3, p: 1 };
export const hasArgon2 = typeof nodeCrypto.argon2Sync === "function";
export const argonKey = (digits, salt) => nodeCrypto.argon2Sync("argon2id", {
  message: Buffer.from(digits, "utf8"), nonce: salt, parallelism: ARGON2.p, tagLength: 32, memory: ARGON2.m, passes: ARGON2.t });

function buildWraps(V1, committedK) {
  const orgId = "0f3c5e7a-1b2d-4c6e-8f90-a1b2c3d4e5f6";
  const scalar = Buffer.from(V1.private_hex, "hex");
  const common = { org_id: orgId, account_key_version: V1.account_key_version, account_pub: V1.recipient };
  const aad = (kind) => wrapAad({ orgId, version: V1.account_key_version, accountPub: V1.recipient, kind });
  const prf = Buffer.from("11".repeat(32), "hex");
  const passSalt = Buffer.from("12".repeat(32), "hex");
  const passIv = Buffer.from("13".repeat(12), "hex");
  const kek = hkdf(prf, passSalt, "agmsg-account-key-v1");
  const passkey = {
    ...common, plaintext_hex: scalar.toString("hex"), prf_first_output_hex: prf.toString("hex"),
    salt_hex: passSalt.toString("hex"), iv_hex: passIv.toString("hex"), hkdf_info: "agmsg-account-key-v1",
    aad: aad("passkey").toString("utf8"), kek_hex: kek.toString("hex"),
    ciphertext_b64: gcmWrap(kek, passIv, scalar, aad("passkey")).toString("base64"),
  };
  const digits = "123456";
  const dSalt = Buffer.from("14".repeat(32), "hex");
  const dIv = Buffer.from("15".repeat(12), "hex");
  // Without crypto.argon2Sync (Node before 24.7) K comes from the committed file; everything
  // derived from it is still rebuilt, and only the Argon2 step itself goes unchecked.
  const K = hasArgon2 ? argonKey(digits, dSalt) : Buffer.from(committedK, "hex");
  const pinEnc = hkdf(K, Buffer.alloc(0), "pin-enc-v1");
  const pinAuth = hkdf(K, Buffer.alloc(0), "pin-auth-v1");
  const digitsWrap = {
    ...common, plaintext_hex: scalar.toString("hex"), digits, salt_hex: dSalt.toString("hex"), iv_hex: dIv.toString("hex"),
    kdf: ARGON2, k_hex: K.toString("hex"), pin_auth_hex: pinAuth.toString("hex"), pin_enc_hex: pinEnc.toString("hex"),
    hkdf_info_auth: "pin-auth-v1", hkdf_info_enc: "pin-enc-v1", aad: aad("digits").toString("utf8"),
    enc_wrap_b64: gcmWrap(pinEnc, dIv, scalar, aad("digits")).toString("base64"),
  };
  return { passkey, digits: digitsWrap };
}

// The account change-record chain: the sign key derivation, one old-key record (1 -> 2), one device record (2 -> 3, with its
// certificate signed by version 2), and the refused cases: a substituted sign_pub, a device
// certificate signed by an unknown key, a host certificate, a skipped version, a non-integer
// version. All from fixed inputs -- no randomness.
function buildChangeChainVectors(V1) {
  const orgId = "0f3c5e7a-1b2d-4c6e-8f90-a1b2c3d4e5f6";
  const seed1 = deriveAccountSignSeed(Buffer.from(V1.private_hex, "hex"));
  const signPub1 = ed25519RawPublicFromSeed(seed1);
  const pin = { org_id: orgId, version: V1.account_key_version, pub: V1.recipient, sign_pub: signPub1.toString("hex") };

  // Link 1 (old-key): version 3 -> 4.
  const V2key = { ...pair("0c".repeat(32)), account_key_version: V1.account_key_version + 1 };
  const seed2 = deriveAccountSignSeed(Buffer.from(V2key.private_hex, "hex"));
  const signPub2 = ed25519RawPublicFromSeed(seed2);
  const link1Fields = { orgId, oldVersion: pin.version, newVersion: V2key.account_key_version, newPub: V2key.recipient, newSignPub: signPub2.toString("hex"), deviceId: null };
  const link1 = { org_id: orgId, old_version: pin.version, new_version: V2key.account_key_version, new_pub: V2key.recipient,
    new_sign_pub: signPub2.toString("hex"), device_id: null, sig: signChangeRecord(seed1, link1Fields) };

  // Device: the certificate is signed by version 2's own key, naming a live computer.
  const deviceSeed = Buffer.from("0d".repeat(32), "hex");
  const deviceSignPub = ed25519RawPublicFromSeed(deviceSeed);
  const deviceId = "dev_fedcba9876543210";
  const certFields = { orgId, accountVersion: V2key.account_key_version, deviceId, deviceSignPub: deviceSignPub.toString("hex"), approvedKind: "computer" };
  const certificate = { org_id: orgId, account_version: V2key.account_key_version, device_id: deviceId,
    device_sign_pub: deviceSignPub.toString("hex"), approved_kind: "computer", sig: signDeviceCert(seed2, certFields) };

  // Link 2 (device): version 4 -> 5, signed by that device's own sign key.
  const V3key = { ...pair("0e".repeat(32)), account_key_version: V2key.account_key_version + 1 };
  const seed3 = deriveAccountSignSeed(Buffer.from(V3key.private_hex, "hex"));
  const signPub3 = ed25519RawPublicFromSeed(seed3);
  const link2Fields = { orgId, oldVersion: V2key.account_key_version, newVersion: V3key.account_key_version, newPub: V3key.recipient, newSignPub: signPub3.toString("hex"), deviceId };
  const link2 = { org_id: orgId, old_version: V2key.account_key_version, new_version: V3key.account_key_version, new_pub: V3key.recipient,
    new_sign_pub: signPub3.toString("hex"), device_id: deviceId, sig: signChangeRecord(deviceSeed, link2Fields) };

  // Refused: a record claiming old_version 1 with a signature from an unrelated made-up key
  // (a substituted sign_pub -- the server serving its own key instead of the held one).
  const attackerSeed = Buffer.from("10".repeat(32), "hex");
  const attackerFields = { orgId, oldVersion: pin.version, newVersion: pin.version + 1, newPub: "age1attacker", newSignPub: "11".repeat(32), deviceId: null };
  const substitutedSignPub = { org_id: orgId, old_version: pin.version, new_version: pin.version + 1, new_pub: "age1attacker",
    new_sign_pub: "11".repeat(32), device_id: null, sig: signChangeRecord(attackerSeed, attackerFields) };

  // Refused: a device certificate signed by a key the client never reached in this chain.
  const unknownSeed = Buffer.from("12".repeat(32), "hex");
  const unknownCertFields = { orgId, accountVersion: V2key.account_key_version, deviceId, deviceSignPub: deviceSignPub.toString("hex"), approvedKind: "computer" };
  const certificateUnknownSigner = { org_id: orgId, account_version: V2key.account_key_version, device_id: deviceId,
    device_sign_pub: deviceSignPub.toString("hex"), approved_kind: "computer", sig: signDeviceCert(unknownSeed, unknownCertFields) };

  // Refused: the same certificate shape, correctly signed by version 2's key, but approved_kind
  // is "host" -- a host certificate never verifies a change record.
  const hostCertFields = { orgId, accountVersion: V2key.account_key_version, deviceId, deviceSignPub: deviceSignPub.toString("hex"), approvedKind: "host" };
  const certificateHost = { org_id: orgId, account_version: V2key.account_key_version, device_id: deviceId,
    device_sign_pub: deviceSignPub.toString("hex"), approved_kind: "host", sig: signDeviceCert(seed2, hostCertFields) };

  // Refused: a correctly-signed old-key record that skips a version (old_version + 2).
  const skippedFields = { orgId, oldVersion: pin.version, newVersion: pin.version + 2, newPub: V2key.recipient, newSignPub: signPub2.toString("hex"), deviceId: null };
  const skippedVersion = { org_id: orgId, old_version: pin.version, new_version: pin.version + 2, new_pub: V2key.recipient,
    new_sign_pub: signPub2.toString("hex"), device_id: null, sig: signChangeRecord(seed1, skippedFields) };

  // Refused: new_version is not a number at all.
  const nonIntegerVersion = { org_id: orgId, old_version: pin.version, new_version: "two", new_pub: V2key.recipient,
    new_sign_pub: signPub2.toString("hex"), device_id: null, sig: link1.sig };

  // Refused: a certificate signed by an EARLIER version's key (a removed computer's, never
  // re-issued past its own removal) -- counts only for exactly old_version, never "at or below".
  const certificateOlderVersion = { org_id: orgId, account_version: pin.version, device_id: deviceId,
    device_sign_pub: deviceSignPub.toString("hex"), approved_kind: "computer",
    sig: signDeviceCert(seed1, { orgId, accountVersion: pin.version, deviceId, deviceSignPub: deviceSignPub.toString("hex"), approvedKind: "computer" }) };

  // Refused: a second, different record for the SAME old_version as link1 -- both are refused,
  // even though this one on its own would otherwise verify (signed correctly by version 1's key).
  const forkedFields = { orgId, oldVersion: pin.version, newVersion: pin.version + 1, newPub: "age1forked", newSignPub: "13".repeat(32), deviceId: null };
  const forkedRecord = { org_id: orgId, old_version: pin.version, new_version: pin.version + 1, new_pub: "age1forked",
    new_sign_pub: "13".repeat(32), device_id: null, sig: signChangeRecord(seed1, forkedFields) };

  return {
    org_id: orgId, pin,
    sign_seed_1_hex: seed1.toString("hex"), sign_pub_1_hex: signPub1.toString("hex"),
    sign_seed_2_hex: seed2.toString("hex"), sign_pub_2_hex: signPub2.toString("hex"),
    sign_seed_3_hex: seed3.toString("hex"), sign_pub_3_hex: signPub3.toString("hex"),
    device_sign_seed_hex: deviceSeed.toString("hex"), device_sign_pub_hex: deviceSignPub.toString("hex"),
    device_id: deviceId,
    records: [link1, link2],
    certificates: [certificate],
    refused: { substitutedSignPub, certificateUnknownSigner, certificateHost, skippedVersion, nonIntegerVersion, certificateOlderVersion, forkedRecord },
    expected: { consumed: 2, moved: true, stoppedEarly: false,
      final_pin: { org_id: orgId, version: V3key.account_key_version, pub: V3key.recipient, sign_pub: signPub3.toString("hex") } },
  };
}

export function buildVectors({ committedK } = {}) {
  const V1 = { ...pair("01".repeat(32)), account_key_version: 3 };
  const V2 = { ...pair("02".repeat(32)), device_id: "dev_0123456789abcdef" };
  const epochKey = { ...pair("03".repeat(32)), key_id: "k-vector-1" };
  const epochKey2 = { ...pair("0b".repeat(32)), key_id: "k-vector-2" };
  const V3 = { account_pub: V1.recipient };
  V3.fingerprint = fingerprintOf(V1.recipient);
  V3.code = groupedCode(V3.fingerprint);

  const snapshot = {
    profile: "age-v1",
    server_instance_id: "srv-vector-0001",
    team_id: "team-vector-0001",
    epoch_revision: "0",
    writer_generation: "0",
    authorized_writers: [epochKey.key_id],
    previous_snapshot_sha256: null,
    history: [{ epoch_revision: "0", effective_from_seq: "1", cipher: "age-v1", key_id: epochKey.key_id, recipients: [epochKey.recipient] }],
  };
  // Epoch 2 is the epoch being registered; every seal carries the cumulative document for 1..2.
  const snapshot2 = {
    ...snapshot,
    epoch_revision: "1",
    authorized_writers: [epochKey2.key_id],
    previous_snapshot_sha256: ageSnapshotDigest(snapshot),
    history: [...snapshot.history,
      { epoch_revision: "1", effective_from_seq: "5", cipher: "age-v1", key_id: epochKey2.key_id, recipients: [epochKey2.recipient] }],
  };
  const handoff = { format_version: 1, type: "agmsg_age_v1_handoff", snapshots: [snapshot, snapshot2],
    identities: [{ key_id: epochKey.key_id, identity: epochKey.identity }, { key_id: epochKey2.key_id, identity: epochKey2.identity }] };
  const plaintext = canonicalJson(handoff);
  const seal = (target, fileKeyByte, ephByte, nonceByte) => {
    const inputs = { file_key_hex: hex(fileKeyByte, 16), ephemeral_private_hex: hex(ephByte, 32), payload_nonce_hex: hex(nonceByte, 16) };
    const bytes = ageSealFixed({ recipientPublicHex: target.public_hex, fileKeyHex: inputs.file_key_hex,
      ephemeralPrivateHex: inputs.ephemeral_private_hex, payloadNonceHex: inputs.payload_nonce_hex, plaintext });
    return { ...inputs, sealed_b64: bytes.toString("base64") };
  };
  const V4 = {
    plaintext, epochs: [1, 2], snapshot_sha256: ageSnapshotDigest(snapshot2),
    to_account: seal(V1, "04", "05", "06"),
    to_device: seal(V2, "07", "08", "09"),
  };

  const snapshotBytes = Buffer.from(canonicalJson(snapshot2), "utf8");
  const signSeed = "0a".repeat(32);
  const epoch = 2;
  const accountSealHash = createHash("sha256").update(Buffer.from(V4.to_account.sealed_b64, "base64")).digest("hex");
  const signedText = `agmsg-epoch-v2\n${snapshot.team_id}\n${epoch}\n${epochKey2.key_id}\n${sha256Hex(snapshotBytes)}\n${V1.account_key_version}\n${accountSealHash}`;
  const body = {
    v: 2,
    epoch,
    key_id: epochKey2.key_id,
    recipient: epochKey2.recipient,
    snapshot_b64: snapshotBytes.toString("base64"),
    sig: signV2Text(signSeed, signedText),
    account: { account_key_version: V1.account_key_version, account_pub: V1.recipient, sealed_b64: V4.to_account.sealed_b64, epochs: V4.epochs },
    device_copies: [{ device_id: V2.device_id, recipient: V2.recipient, sealed_b64: V4.to_device.sealed_b64, epochs: V4.epochs }],
    account_sig: null,
  };
  const V5 = {
    team_id: snapshot.team_id, epoch, key_id: epochKey2.key_id,
    device_sign_seed_hex: signSeed,
    snapshot_bytes_sha256: sha256Hex(snapshotBytes),
    account_seal_sha256: accountSealHash,
    signed_text: signedText,
    body,
    body_canonical: canonicalJson(body),
  };
  const V6 = {
    body: { ...body, identity: epochKey2.identity },
    expected: { status: 400, error: "bad_request" },
  };
  const V7 = buildChangeChainVectors(V1);

  return {
    format: "agmsg-account-key-vectors-v1",
    note: "Every key in this file is a fixed TEST key made from a repeated byte (01, 02, 03, 0b); none is used anywhere real, so a secret-scanner alert on an AGE-SECRET-KEY string here can be closed. Fixed inputs only. V1 account pair, V2 device pair, V3 short code, V4 handoff seals, V5 v2 body, V6 refusal, V7 change-record chain, V8 account-key wraps (R0b).",
    epoch_key: epochKey,
    epoch_key_2: epochKey2,
    V1, V2, V3, V4, V5, V6, V7, V8: buildWraps(V1, committedK),
  };
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1] && process.argv.includes("--write")) {
  writeFileSync(new URL("../fixtures/account-key-vectors.json", import.meta.url), `${JSON.stringify(buildVectors(), null, 2)}\n`);
}
