#!/usr/bin/env node
// `node wire-kinds-cli.mjs roster-kinds` prints the accepted roster kinds,
// space-separated, so a shell case/list check can share the one definition in
// wire-kinds.mjs instead of carrying its own literal. A separate file so a
// bundle that carries the library never runs it.
import process from "node:process";
import { ROSTER_KINDS } from "./wire-kinds.mjs";

if (process.argv[2] === "roster-kinds") {
  process.stdout.write(ROSTER_KINDS.join(" "));
}
