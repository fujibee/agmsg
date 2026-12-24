#!/usr/bin/env node
// Command-line form of strict-jsonl.mjs for the bash storage driver:
// `node strict-jsonl-cli.mjs key1 key2 ...` reads one strict JSON object from
// stdin, requires exactly those keys, and prints it. Kept out of the library so
// a bundle that carries strict-jsonl.mjs never runs it.
import process from "node:process";
import { parseStrictJsonl } from "./strict-jsonl.mjs";

async function main() {
  const expectedKeys = process.argv.slice(2).sort();
  if (expectedKeys.length < 1 || new Set(expectedKeys).size !== expectedKeys.length) {
    throw new Error("expected object keys are required");
  }
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  const source = new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks));
  const records = parseStrictJsonl(source);
  if (records.length !== 1 || !records[0] || typeof records[0] !== "object" ||
      Array.isArray(records[0]) ||
      Object.keys(records[0]).sort().join(",") !== expectedKeys.join(",")) {
    throw new Error("exactly one strict JSON object is required");
  }
  process.stdout.write(`${JSON.stringify(records[0])}\n`);
}

main().catch((error) => {
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 1;
});
