// Give a throwaway test install the completion record required by the real daemon.
import { createHash } from "node:crypto";
import { readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";

const root = process.argv[2];
const db = new DatabaseSync(join(root, "run/install.db"));
db.exec(readFileSync(join(root, "scripts/daemon/schema.sql"), "utf8"));
db.prepare("UPDATE meta SET install_id = ?, node_path = ?").run("escrow-restart-test", process.execPath);
db.close();
writeFileSync(join(root, "VERSION"), "test\n");
const files = [];
function walk(dir) {
  for (const entry of readdirSync(join(root, dir), { withFileTypes: true })) {
    const path = `${dir}/${entry.name}`;
    if (entry.isDirectory()) walk(path);
    else if (entry.isFile()) files.push({ path, digest: createHash("sha256").update(readFileSync(join(root, path))).digest("hex") });
  }
}
walk("scripts");
files.sort((a, b) => a.path.localeCompare(b.path));
const bootstrap = readFileSync(join(root, "scripts/daemon/agmsgd"), "utf8");
writeFileSync(join(root, "run/install-manifest.json"), JSON.stringify({
  install_id: "escrow-restart-test", gen: 1, version: "test",
  bootstrap_version: Number(/^const BOOTSTRAP_VERSION = (\d+);/mu.exec(bootstrap)[1]),
  created_at: new Date().toISOString(), digest_algo: "sha256", files,
}));
