#!/usr/bin/env node
// Command line of the sync cipher: `seal` seals one request read from stdin,
// `seal-batch [expected-count]` seals a stream of them. Kept out of
// sync-cipher.mjs so a bundle that carries the library never runs it.
import process from "node:process";
import { createInterface } from "node:readline";
import { MAX_BATCH_REQUESTS, progressReporter, readStdin, runSealBatch, sealBatchWindows,
  sealEnvelope } from "./sync-cipher.mjs";

async function cli() {
  if (process.argv[2] === "seal") {
    process.stdout.write(`${JSON.stringify(sealEnvelope(JSON.parse(await readStdin())))}\n`);
    return;
  }
  if (process.argv[2] !== "seal-batch") {
    throw new Error("usage: sync-cipher-cli.mjs seal | seal-batch [expected-count]");
  }
  const expected = process.argv[3] === undefined ? null : Number(process.argv[3]);
  if (expected !== null && (!Number.isInteger(expected) || expected < 0 ||
      expected > MAX_BATCH_REQUESTS)) {
    throw new Error(`seal-batch accepts at most ${MAX_BATCH_REQUESTS} requests`);
  }
  const onProgress = progressReporter(expected);
  let base = 0;
  // Per-request failures are results, not an exit code: the caller commits the
  // envelopes that succeeded and retries the rest on its next cycle.
  for await (const window of sealBatchWindows(
    createInterface({ input: process.stdin, crlfDelay: Infinity }))) {
    if (base + window.length > MAX_BATCH_REQUESTS) {
      throw new Error(`seal-batch accepts at most ${MAX_BATCH_REQUESTS} requests`);
    }
    const offset = base;
    await runSealBatch(window, {
      // The window is an implementation detail of how much is held at once;
      // callers index results against what they sent.
      onResult: (result) => process.stdout.write(`${JSON.stringify(
        { type: "sync_seal_result", ...result, index: offset + result.index })}\n`),
      onProgress,
    });
    base += window.length;
  }
}

if (["seal", "seal-batch"].includes(process.argv[2])) {
  cli().catch((error) => {
    process.stderr.write(`${error.state ? `${error.state}: ` : ""}${error.message}\n`);
    process.exitCode = 1;
  });
}
