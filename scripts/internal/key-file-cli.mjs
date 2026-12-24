// CLI for the key file. Tools take the file by path; no key text is ever printed.
//   create <path>                         make the file if it is not there (never replaces); prints {status, created, revision}
//   status <path>                         {status, revision, org, agent, teams} (no key bytes); exit 1 when absent
//   set-namespace <path> --org <o> --agent <a>   record the server-assigned organisation and agent name
import process from "node:process";
import { KeyFileError, createKeyFile, readKeyFile, setNamespace } from "./key-file.mjs";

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
  } else {
    throw new KeyFileError("usage", "usage: key-file-cli.mjs create|status|set-namespace <path> ...");
  }
} catch (error) {
  const code = error instanceof KeyFileError ? error.code : "error";
  const message = error instanceof KeyFileError ? error.message : "the key file could not be used";
  process.stderr.write(`agmsg: ${message}\n`);
  out({ status: code, message });
  process.exit(2);
}
