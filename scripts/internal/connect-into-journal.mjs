#!/usr/bin/env node

// connect-into-journal.mjs <hold|release|count> <team-dir> <server-instance-id> <remote-team-id>
//
// `remote.sh connect --into` gives a local team the id of a team that already exists on the server. The
// team's roster journal (roster.jsonl) may hold key_rotated records of an OLD key; the first push to the
// new team would send them. They are kept out of that push by writing a roster_synced record for each,
// bound to the NEW server and team id only (the same record the engine writes after a push).
//
//   hold     appends one such record per key_rotated record that has none yet; every record it writes
//            carries "connect_into": true so the way back can find exactly those
//   release  removes the records this command wrote for that server and team (undo only)
//   count    prints how many key_rotated records are held back for that server and team
//
// Prints one line: the number of records written, removed or counted. Nothing else is touched.

import { existsSync, readFileSync, writeFileSync, appendFileSync, renameSync } from "node:fs";
import { join } from "node:path";

const [, , mode, teamDir, serverId, remoteTeamId] = process.argv;
if (!["hold", "release", "count"].includes(mode) || !teamDir || !serverId || !remoteTeamId) {
  console.error("usage: connect-into-journal.mjs hold|release|count <team-dir> <server-instance-id> <remote-team-id>");
  process.exit(2);
}
const path = join(teamDir, "roster.jsonl");
const lines = existsSync(path) ? readFileSync(path, "utf8").split("\n").filter((l) => l.trim() !== "") : [];
const records = lines.map((line) => {
  try { return JSON.parse(line); } catch { return null; }
});
if (records.some((r) => r === null)) {
  console.error("the roster journal has a line that is not JSON; nothing was changed");
  process.exit(1);
}
const forPair = (r) => r.type === "roster_synced" && r.server_instance_id === serverId && r.remote_team_id === remoteTeamId;
const held = new Set(records.filter(forPair).map((r) => r.mutation_id));

if (mode === "count") {
  console.log(String(records.filter((r) => r.type === "key_rotated" && held.has(r.id)).length));
} else if (mode === "hold") {
  const out = [];
  for (const r of records) {
    if (r.type === "key_rotated" && typeof r.id === "string" && !held.has(r.id)) {
      out.push(JSON.stringify({
        type: "roster_synced", mutation_id: r.id, server_seq: "0", wire_id: "connect-into",
        server_instance_id: serverId, remote_team_id: remoteTeamId, connect_into: true,
      }));
      held.add(r.id);
    }
  }
  if (out.length > 0) appendFileSync(path, `${out.join("\n")}\n`);
  console.log(String(out.length));
} else {
  const keep = lines.filter((line, i) => !(forPair(records[i]) && records[i].connect_into === true));
  const removed = lines.length - keep.length;
  if (removed > 0) {
    const tmp = `${path}.tmp.${process.pid}`;
    writeFileSync(tmp, keep.length ? `${keep.join("\n")}\n` : "");
    renameSync(tmp, path);
  }
  console.log(String(removed));
}
