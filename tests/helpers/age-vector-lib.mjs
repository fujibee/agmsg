// A small, deterministic age-v1 (X25519) encryptor for test vectors. The product encrypts with
// random keys; a vector has to fix the file key and the ephemeral key so two implementations
// can compare bytes. Test-only: never imported by scripts/.

import { createCipheriv, createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, hkdfSync } from "node:crypto";

const CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
const GEN = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];

function polymod(values) {
  let chk = 1;
  for (const v of values) {
    const top = chk >>> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (let i = 0; i < 5; i += 1) if ((top >>> i) & 1) chk ^= GEN[i];
  }
  return chk >>> 0;
}
const hrpExpand = (hrp) => [...[...hrp].map((c) => c.charCodeAt(0) >> 5), 0, ...[...hrp].map((c) => c.charCodeAt(0) & 31)];

function toWords(bytes) {
  const out = [];
  let acc = 0, bits = 0;
  for (const b of bytes) {
    acc = (acc << 8) | b; bits += 8;
    while (bits >= 5) { bits -= 5; out.push((acc >> bits) & 31); }
  }
  if (bits > 0) out.push((acc << (5 - bits)) & 31);
  return out;
}

export function bech32(hrp, bytes) {
  const data = toWords(bytes);
  const mod = polymod([...hrpExpand(hrp), ...data, 0, 0, 0, 0, 0, 0]) ^ 1;
  const check = Array.from({ length: 6 }, (_, i) => (mod >>> (5 * (5 - i))) & 31);
  return `${hrp}1${[...data, ...check].map((d) => CHARSET[d]).join("")}`;
}

const PKCS8_X25519 = Buffer.from("302e020100300506032b656e04220420", "hex");
const privateKeyOf = (raw) => createPrivateKey({ key: Buffer.concat([PKCS8_X25519, raw]), format: "der", type: "pkcs8" });
const publicRaw = (key) => Buffer.from(createPublicKey(key).export({ format: "jwk" }).x, "base64url");

export function x25519Public(privateHex) { return publicRaw(privateKeyOf(Buffer.from(privateHex, "hex"))); }
export const ageRecipient = (privateHex) => bech32("age", x25519Public(privateHex));
export const ageIdentity = (privateHex) => bech32("age-secret-key-", Buffer.from(privateHex, "hex")).toUpperCase();

const b64 = (buf) => Buffer.from(buf).toString("base64").replace(/=+$/u, "");

// One X25519 recipient, one 64 KiB-or-smaller payload chunk: the shape every vector here uses.
export function ageSealFixed({ recipientPublicHex, fileKeyHex, ephemeralPrivateHex, payloadNonceHex, plaintext }) {
  const recipientPub = Buffer.from(recipientPublicHex, "hex");
  const fileKey = Buffer.from(fileKeyHex, "hex");
  const ephPriv = privateKeyOf(Buffer.from(ephemeralPrivateHex, "hex"));
  const ephPub = publicRaw(ephPriv);
  const shared = diffieHellman({
    privateKey: ephPriv,
    publicKey: createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b656e032100", "hex"), recipientPub]), format: "der", type: "spki" }),
  });
  const wrapKey = Buffer.from(hkdfSync("sha256", shared, Buffer.concat([ephPub, recipientPub]), "age-encryption.org/v1/X25519", 32));
  const wrap = createCipheriv("chacha20-poly1305", wrapKey, Buffer.alloc(12), { authTagLength: 16 });
  const wrapped = Buffer.concat([wrap.update(fileKey), wrap.final(), wrap.getAuthTag()]);
  const body = b64(wrapped).match(/.{1,64}/gu).join("\n");
  const headerToMac = `age-encryption.org/v1\n-> X25519 ${b64(ephPub)}\n${body}\n---`;
  const macKey = Buffer.from(hkdfSync("sha256", fileKey, Buffer.alloc(0), "header", 32));
  const mac = createHmac("sha256", macKey).update(headerToMac).digest();
  const header = Buffer.from(`${headerToMac} ${b64(mac)}\n`, "utf8");
  const nonce = Buffer.from(payloadNonceHex, "hex");
  const payloadKey = Buffer.from(hkdfSync("sha256", fileKey, nonce, "payload", 32));
  const plain = Buffer.from(plaintext);
  if (plain.length > 65536) throw new Error("the vector encryptor handles one chunk");
  const chunkNonce = Buffer.concat([Buffer.alloc(11), Buffer.from([1])]);
  const chunk = createCipheriv("chacha20-poly1305", payloadKey, chunkNonce, { authTagLength: 16 });
  const sealed = Buffer.concat([chunk.update(plain), chunk.final(), chunk.getAuthTag()]);
  return Buffer.concat([header, nonce, sealed]);
}

export const sha256Hex = (data) => createHash("sha256").update(data).digest("hex");
