import { execSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

const serverDir = fileURLToPath(new URL("..", import.meta.url));

// The build's step after `tsc`: what puts migrations/ into dist/.
function copyStep(): string {
  const pkg = JSON.parse(readFileSync(join(serverDir, "package.json"), "utf8")) as { scripts: { build: string } };
  const parts = pkg.scripts.build.split("&&").map((part) => part.trim());
  expect(parts[0]).toMatch(/^tsc /);
  expect(parts).toHaveLength(2);
  return parts[1] as string;
}

// A server directory of its own: migrations/ plus the build's own helper scripts.
// It is left in the system temp directory afterwards, like other scratch
// fixtures, rather than removed by a computed path.
function fixture(): string {
  const work = mkdtempSync(join(tmpdir(), "agmsg-build-migrations-"));
  mkdirSync(join(work, "migrations"));
  // tsc has already made dist/ when this step runs.
  mkdirSync(join(work, "dist"));
  if (existsSync(join(serverDir, "scripts"))) {
    cpSync(join(serverDir, "scripts"), join(work, "scripts"), { recursive: true });
  }
  return work;
}

describe("build: migrations in dist", () => {
  it("ships a migration added after an earlier build, without nesting the directory", () => {
    const dir = fixture();
    writeFileSync(join(dir, "migrations", "001_initial.sql"), "-- one\n");
    execSync(copyStep(), { cwd: dir });
    writeFileSync(join(dir, "migrations", "002_next.sql"), "-- two\n");
    execSync(copyStep(), { cwd: dir });
    expect(readdirSync(join(dir, "dist", "migrations")).sort()).toEqual(["001_initial.sql", "002_next.sql"]);
  });

  it("ships the current contents of a migration that changed, and drops one that was removed", () => {
    const dir = fixture();
    writeFileSync(join(dir, "migrations", "001_initial.sql"), "-- old\n");
    writeFileSync(join(dir, "migrations", "002_gone.sql"), "-- gone\n");
    execSync(copyStep(), { cwd: dir });
    writeFileSync(join(dir, "migrations", "001_initial.sql"), "-- new\n");
    rmSync(join(dir, "migrations", "002_gone.sql"));
    execSync(copyStep(), { cwd: dir });
    expect(readdirSync(join(dir, "dist", "migrations"))).toEqual(["001_initial.sql"]);
    expect(readFileSync(join(dir, "dist", "migrations", "001_initial.sql"), "utf8")).toBe("-- new\n");
  });
});
