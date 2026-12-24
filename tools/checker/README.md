# Keys-only checker bundle

`scripts/internal/vendor/agmsg-check.mjs` is the one file the keys-only checker runs from. It is bundled
from the same sources as the installed code (`sync-cipher.mjs`, `age-lib.mjs` with the vendored age,
`message-address.mjs`, `strict-jsonl.mjs`), so there is no second implementation to drift. It needs only
node on the host.

```
tools/checker/build.sh   # rewrites scripts/internal/vendor/agmsg-check.mjs
tools/checker/check.sh   # rebuilds into a scratch directory and fails if it differs
```

Both need network (`npm ci`, for the pinned esbuild only) and leave their scratch directory for you to
delete. Rebuild and commit the bundle whenever one of the bundled sources changes. `check.sh` runs in
`release.yml` before publish, so a tag never carries a bundle that differs from its sources.
`tests/checker_bundle.test.mjs` holds the bundle and the installed code to the same pinned vectors.
