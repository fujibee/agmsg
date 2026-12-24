// Builds tests/fixtures/account-key-vectors.json from fixed inputs. The same file is copied byte
// for byte into the cloud repo and read by the browser's age code, so every value here is fixed
// (no clock, no randomness). Run `node tests/helpers/account-key-vectors-build.mjs --write` to
// regenerate it; the test compares the file with this builder's output.

import { createHash, createPrivateKey, sign } from "node:crypto";
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { canonicalJson, ageSnapshotDigest } from "../../scripts/internal/remote-sync.mjs";
import { ageIdentity, ageRecipient, ageSealFixed, sha256Hex, x25519Public } from "./age-vector-lib.mjs";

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

export function buildVectors() {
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
  return {
    format: "agmsg-account-key-vectors-v1",
    note: "Every key in this file is a fixed TEST key made from a repeated byte (01, 02, 03, 0b); none is used anywhere real, so a secret-scanner alert on an AGE-SECRET-KEY string here can be closed. Fixed inputs only. V1 account pair, V2 device pair, V3 short code, V4 handoff seals, V5 v2 body, V6 refusal. V7 is reserved and empty.",
    epoch_key: epochKey,
    epoch_key_2: epochKey2,
    V1, V2, V3, V4, V5, V6, V7: null,
  };
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1] && process.argv.includes("--write")) {
  writeFileSync(new URL("../fixtures/account-key-vectors.json", import.meta.url), `${JSON.stringify(buildVectors(), null, 2)}\n`);
}
