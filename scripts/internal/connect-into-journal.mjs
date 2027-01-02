#!/usr/bin/env node

// connect-into-journal.mjs aside <team-dir> <backup-file>
//
// `remote.sh connect --into` gives a local team the id of a team that already exists on the server. The
// team's roster journal (roster.jsonl) may hold key_rotated records of an OLD key. Left there, the first
// push to the new team would send them (roster-sync.mjs: every roster record without a roster_synced record
// for the new server and team is sent), and a record marked as synced for the new pair would instead be
// activated as a key epoch of the new team (remote-sync.mjs: journalKeyRotations). So they are taken OUT of
// the journal: each goes, as its own line, into <backup-file> (created 0600, appended to, never overwritten),
// and the journal is rewritten without them (atomically, same mode). Every other line stays as it was.
//
// Prints the number of records moved. Running it again moves nothing more.

import { existsSync, readFileSync, writeFileSync, appendFileSync, renameSync, statSync, chmodSync } from "node:fs";
import { join } from "node:path";

const [, , mode, teamDir, backupFile] = process.argv;
if (mode !== "aside" || !teamDir || !backupFile) {
  console.error("usage: connect-into-journal.mjs aside <team-dir> <backup-file>");
  process.exit(2);
}
const path = join(teamDir, "roster.jsonl");
if (!existsSync(path)) { console.log("0"); process.exit(0); }
const lines = readFileSync(path, "utf8").split("\n").filter((l) => l.trim() !== "");
const kept = [];
const moved = [];
for (const line of lines) {
  let record = null;
  try { record = JSON.parse(line); } catch {
    console.error("the roster journal has a line that is not JSON; nothing was changed");
    process.exit(1);
  }
  (record && record.type === "key_rotated" ? moved : kept).push(line);
}
if (moved.length > 0) {
  appendFileSync(backupFile, `${moved.join("\n")}\n`, { mode: 0o600 });
  chmodSync(backupFile, 0o600);
  const tmp = `${path}.tmp.${process.pid}`;
  writeFileSync(tmp, kept.length ? `${kept.join("\n")}\n` : "", { mode: statSync(path).mode & 0o777 });
  renameSync(tmp, path);
}
console.log(String(moved.length));
