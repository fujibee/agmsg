#!/usr/bin/env node

import { validateEndpointFor } from "./remote-sync.mjs";

// Internal: validate-endpoint.mjs [--sealed] (--stdin | <endpoint>). --sealed is passed by
// remote.sh for a team whose bodies are sealed (age-v1), never by a user.
const args = process.argv.slice(2);
const sealed = args[0] === "--sealed";
if (sealed) args.shift();
// `--stdin` reads the endpoint from standard input instead of argv, for an
// endpoint that is itself a credential and must not sit in a process list.
let endpoint;
if (args.length === 1 && args[0] === "--stdin") {
  const { readFileSync } = await import("node:fs");
  endpoint = readFileSync(0, "utf8");
} else if (args.length === 1) {
  endpoint = args[0];
} else {
  console.error("agmsg: internal error: validate-endpoint.mjs needs exactly one endpoint argument");
  process.exit(1);
}

const result = validateEndpointFor(endpoint, { sealed });
if (!result.ok) {
  console.error(`agmsg: ${result.message}`);
  process.exit(1);
}
