// CLI for the key file. Tools take the file by path; no key text is ever printed.
//   create <path>                         make the file if it is not there (never replaces); prints {status, created, revision}
//   status <path>                         {status, revision, org, agent, teams} (no key bytes); exit 1 when absent
//   set-namespace <path> --org <o> --agent <a>   record the server-assigned organisation and agent name
//   put-team-key <path> --team <id> [--kind own-key|service-key] --key-id <k>   secret on stdin; written, then read back
import process from "node:process";
import { closeSync, openSync, readFileSync, writeSync } from "node:fs";
import { KeyFileError, createKeyFile, keyFileMaterial, putTeamKey, readKeyFile, setNamespace } from "./key-file.mjs";

const [command, path, ...rest] = process.argv.slice(2);
const pick = (flag) => { const i = rest.indexOf(flag); return i >= 0 ? rest[i + 1] : undefined; };
const out = (value) => process.stdout.write(`${JSON.stringify(value)}\n`);

try {
  if (!path) throw new KeyFileError("usage", "usage: key-file-cli.mjs create|status|set-namespace <path> ...");
  if (command === "create") {
    out({ status: "ok", ...createKeyFile(path) });
  } else if (command === "status") {
    const doc = readKeyFile(path);
    if (!doc) { out({ status: "absent" }); process.exit(1); }
    out({ status: "ok", revision: doc.revision, org: doc.agent.org, agent: doc.agent.agent, teams: Object.keys(doc.teams).length });
  } else if (command === "set-namespace") {
    const org = pick("--org");
    const agent = pick("--agent");
    if (!org || !agent) throw new KeyFileError("usage", "set-namespace needs --org and --agent");
    out({ status: "ok", ...setNamespace(path, { org, agent }) });
  } else if (command === "put-team-key") {
    const team = pick("--team");
    const keyId = pick("--key-id");
    if (!team || !keyId) throw new KeyFileError("usage", "put-team-key needs --team and --key-id (and --kind for a new team)");
    const secret = readFileSync(0, "utf8").split("\n").map((l) => l.trim()).find((l) => l.startsWith("AGE-SECRET-KEY-"));
    if (!secret) throw new KeyFileError("shape", "no team key was given on stdin; the file was left untouched");
    const doc = readKeyFile(path);
    if (!doc) throw new KeyFileError("missing", "the key file is not there; the team key was not saved");
    // No --kind: the team keeps the kind it has in the file, and a team not yet there is own-key.
    const kind = pick("--kind") ?? doc.teams[team]?.kind ?? "own-key";
    const done = putTeamKey(path, doc.revision, team, kind, keyId, secret);
    // Read back from disk: success is what a fresh reader sees, not what this process wrote.
    const back = keyFileMaterial(path).teams?.[team];
    if (!back || back.keys?.[keyId] !== secret) throw new KeyFileError("readback", "the team key was written but could not be read back; it was not saved");
    out({ status: "ok", revision: done.revision ?? readKeyFile(path).revision });
  } else if (command === "team-kind") {
    // team-kind <path> <team>: prints the kind the file records for the team (own-key when none).
    const doc = readKeyFile(path);
    process.stdout.write(`${doc?.teams?.[rest[0]]?.kind ?? "own-key"}\n`);
  } else if (command === "write-device-identity") {
    // Hands the device age key to a caller that needs it by path (the escrow bundle open): a new
    // 0600 file at the given place, which the caller removes. The key text goes to that file only.
    const outPath = pick("--out");
    if (!outPath) throw new KeyFileError("usage", "write-device-identity needs --out");
    const fd = openSync(outPath, "wx", 0o600);
    try { writeSync(fd, `${keyFileMaterial(path).age_secret}\n`); } finally { closeSync(fd); }
    out({ status: "ok" });
  } else {
    throw new KeyFileError("usage", "usage: key-file-cli.mjs create|status|set-namespace|put-team-key|write-device-identity <path> ...");
  }
} catch (error) {
  const code = error instanceof KeyFileError ? error.code : "error";
  const message = error instanceof KeyFileError ? error.message : "the key file could not be used";
  process.stderr.write(`agmsg: ${message}\n`);
  out({ status: code, message });
  process.exit(2);
}
