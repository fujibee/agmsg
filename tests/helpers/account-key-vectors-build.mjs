// Builds tests/fixtures/account-key-vectors.json from fixed inputs. The same file is copied byte
// for byte into the cloud repo and read by the browser's age code, so every value here is fixed
// (no clock, no randomness). Run `node tests/helpers/account-key-vectors-build.mjs --write` to
// regenerate it; the test compares the file with this builder's output.

import nodeCrypto, { createCipheriv, createHash, createPrivateKey, hkdfSync, sign } from "node:crypto";
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { canonicalJson, ageSnapshotDigest } from "../../scripts/internal/remote-sync.mjs";
import { ageIdentity, ageRecipient, ageSealFixed, sha256Hex, x25519Public } from "./age-vector-lib.mjs";
import { deriveAccountSignSeed, ed25519RawPublicFromSeed, signChangeRecord } from "../../scripts/internal/account-key-chain.mjs";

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

// C8: one old-key record, one device record, and one invalid link (a tampered signature), all
// from a fixed pin, account pairs and device sign seed -- no randomness.
function buildChangeChainVectors(V1) {
  const orgId = "0f3c5e7a-1b2d-4c6e-8f90-a1b2c3d4e5f6";
  const pin = { account_key_version: 3, account_pub: V1.recipient };
  const oldSeed = deriveAccountSignSeed(Buffer.from(V1.private_hex, "hex"));
  const oldSignPub = ed25519RawPublicFromSeed(oldSeed);

  // Link 1 (old-key): version 3 -> 4, a brand-new account pair.
  const V1b = { ...pair("0c".repeat(32)), account_key_version: 4 };
  const link1Fields = { orgId, oldVersion: 3, newVersion: 4, newPub: V1b.recipient, deviceId: null };
  const link1 = { kind: "old-key", org_id: orgId, old_version: 3, new_version: 4, new_pub: V1b.recipient,
    device_id: null, sig: signChangeRecord(oldSeed, link1Fields) };
  const newSeed = deriveAccountSignSeed(Buffer.from(V1b.private_hex, "hex"));
  const newSignPub = ed25519RawPublicFromSeed(newSeed);

  // Link 2 (device): version 4 -> 5, signed by a fixed device Ed25519 seed (not the device's age
  // key -- the device's own sign key, copied into the record at commit).
  const deviceSeed = Buffer.from("0d".repeat(32), "hex");
  const deviceSignPub = ed25519RawPublicFromSeed(deviceSeed);
  const V1c = { ...pair("0e".repeat(32)), account_key_version: 5 };
  const deviceId = "dev_fedcba9876543210";
  const link2Fields = { orgId, oldVersion: 4, newVersion: 5, newPub: V1c.recipient, deviceId };
  const link2 = { kind: "device", org_id: orgId, old_version: 4, new_version: 5, new_pub: V1c.recipient,
    device_id: deviceId, sig: signChangeRecord(deviceSeed, link2Fields) };

  // Link 3: same shape as a valid old-key link, but one signature byte is flipped. The chain
  // must stop here and the pin must land on version 5 (link 2's result), not go further.
  const V1d = { ...pair("0f".repeat(32)), account_key_version: 6 };
  const link3Fields = { orgId, oldVersion: 5, newVersion: 6, newPub: V1d.recipient, deviceId: null };
  const goodSig = Buffer.from(signChangeRecord(newSeed, link3Fields), "base64url");
  goodSig[0] ^= 0xff;
  const link3Invalid = { kind: "old-key", org_id: orgId, old_version: 5, new_version: 6, new_pub: V1d.recipient,
    device_id: null, sig: goodSig.toString("base64url") };

  return {
    org_id: orgId, pin,
    old_sign_seed_hex: oldSeed.toString("hex"), old_sign_pub_hex: oldSignPub.toString("hex"),
    new_sign_seed_hex: newSeed.toString("hex"), new_sign_pub_hex: newSignPub.toString("hex"),
    device_sign_seed_hex: deviceSeed.toString("hex"), device_sign_pub_hex: deviceSignPub.toString("hex"),
    records: [link1, link2, link3Invalid],
    record_sign_pubs: [
      { previousSignPub: oldSignPub.toString("hex"), deviceSignPub: null },
      { previousSignPub: null, deviceSignPub: deviceSignPub.toString("hex") },
      { previousSignPub: newSignPub.toString("hex"), deviceSignPub: null },
    ],
    expected: { consumed: 2, moved: true, stoppedEarly: true, final_pin: { account_key_version: 5, account_pub: V1c.recipient } },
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
    note: "Every key in this file is a fixed TEST key made from a repeated byte (01, 02, 03, 0b); none is used anywhere real, so a secret-scanner alert on an AGE-SECRET-KEY string here can be closed. Fixed inputs only. V1 account pair, V2 device pair, V3 short code, V4 handoff seals, V5 v2 body, V6 refusal, V7 change-record chain (C8), V8 account-key wraps (R0b).",
    epoch_key: epochKey,
    epoch_key_2: epochKey2,
    V1, V2, V3, V4, V5, V6, V7, V8: buildWraps(V1, committedK),
  };
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1] && process.argv.includes("--write")) {
  writeFileSync(new URL("../fixtures/account-key-vectors.json", import.meta.url), `${JSON.stringify(buildVectors(), null, 2)}\n`);
}
