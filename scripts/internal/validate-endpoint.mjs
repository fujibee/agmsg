#!/usr/bin/env node

import { validateEndpointFor } from "./remote-sync.mjs";

// Internal: validate-endpoint.mjs [--sealed] <endpoint>. --sealed is passed by
// remote.sh for a team whose bodies are sealed (age-v1), never by a user.
const args = process.argv.slice(2);
const sealed = args[0] === "--sealed";
if (sealed) args.shift();
if (args.length !== 1) {
  console.error("agmsg: internal error: validate-endpoint.mjs needs exactly one endpoint argument");
  process.exit(1);
}

const result = validateEndpointFor(args[0], { sealed });
if (!result.ok) {
  console.error(`agmsg: ${result.message}`);
  process.exit(1);
}
