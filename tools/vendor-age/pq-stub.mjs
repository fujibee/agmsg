// agmsg uses X25519 recipients only; the post-quantum hybrids are not bundled.
const unsupported = () => { throw new Error("post-quantum age recipients are not supported by the bundled age"); };
export const MLKEM768P256 = { keygen: unsupported, getPublicKey: unsupported, encapsulate: unsupported, decapsulate: unsupported };
export const MLKEM768X25519 = MLKEM768P256;
