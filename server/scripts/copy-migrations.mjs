// Build step after tsc: make dist/migrations an exact copy of migrations/.
//
// `cp -R migrations dist/migrations` copied INTO dist/migrations once it
// existed, so a rebuild nested the new set as dist/migrations/migrations and
// the server kept starting from the old one. A migration removed from the
// source also stayed in dist. Replacing the directory as a whole fixes both,
// and node:fs works where the npm script shell has no cp (Windows).
//
// Paths are fixed relative to the directory npm runs the build from (server/).
import { cpSync, rmSync } from "node:fs";

rmSync("dist/migrations", { recursive: true, force: true });
cpSync("migrations", "dist/migrations", { recursive: true });
