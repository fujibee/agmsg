# Bundled age

agmsg's end-to-end encryption uses the age file format (X25519 recipients). A new user is never asked
to install `age` or `age-keygen`: when the programs are not on PATH, the same operations run through
`scripts/internal/vendor/age.mjs`, a bundle of the [age-encryption](https://github.com/FiloSottile/typage)
package (typage). The files it reads and writes are the same format the age program uses, so a team keyed
by one machine opens on another by either path. When the age program is on PATH it is used exactly as
before. `scripts/internal/age-lib.mjs` chooses between the two; `AGMSG_AGE_IMPL=js|binary` forces one.

## What is in the bundle

Exact versions are pinned in `package.json` and `package-lock.json` (npm's integrity hashes are the
supply-chain pin):

| package | version | license |
| --- | --- | --- |
| age-encryption | 0.3.1 | BSD-3-Clause |
| @noble/ciphers, @noble/curves, @noble/hashes | 2.4.0 | MIT |
| @scure/base | 2.4.0 | MIT |
| esbuild (build tool only) | 0.28.2 | MIT |

All five bundled packages are plain JavaScript: no native build, no network access at run time, no npm at
install time. Their license texts are in `scripts/internal/vendor/LICENSES-age.txt`.

`entry.mjs` exports only what agmsg uses (`Encrypter`, `Decrypter`, `generateIdentity`,
`identityToRecipient`). The post-quantum recipients are not used by agmsg, so `@noble/post-quantum` is
replaced by the stub `pq-stub.mjs` (a post-quantum recipient then fails with a stated error). Whitespace and
syntax are minified; names are kept.

## Rebuild and verify

```
tools/vendor-age/build.sh          # rewrites scripts/internal/vendor/age.mjs and LICENSES-age.txt
tools/vendor-age/check.sh          # rebuilds into a scratch directory and fails if it differs
```

Both need network (`npm ci`) and leave their scratch directory for you to delete. To change a version: edit
`package.json`, run `npm install --package-lock-only` here, run `build.sh`, commit all of it, and update the
table above.
