import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import test from "node:test";
import { followRemoteTeamName } from "../scripts/internal/remote-sync.mjs";

// followRemoteTeamName never touches the real filesystem in these tests:
// every fs call is injected, and AGMSG_SYNC_CONNECTION_DIR is a path that is
// never actually read or written (the fakes below intercept every I/O
// before it happens).
process.env.AGMSG_SYNC_CONNECTION_DIR = "/fixture/skill";

function fakeFs({ existingLines = [], realFolders = [] } = {}) {
  const writes = [];
  const renames = [];
  return {
    writes, renames,
    readFileCall: async () => {
      if (existingLines.length === 0) {
        throw Object.assign(new Error("ENOENT"), { code: "ENOENT" });
      }
      return `${existingLines.join("\n")}\n`;
    },
    writeFileCall: async (path, text) => { writes.push({ path, text }); },
    renameCall: async (from, to) => { renames.push({ from, to }); },
    statCall: async (path) => {
      const name = path.split("/").pop();
      if (realFolders.includes(name)) return {};
      throw Object.assign(new Error("ENOENT"), { code: "ENOENT" });
    },
  };
}

test("a team_name that arrives writes the alias, via a temp file then one rename", async () => {
  const fs = fakeFs();
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.renames.length, 1);
  assert.equal(fs.writes[0].path, fs.renames[0].from);
  assert.equal(fs.renames[0].to, "/fixture/skill/teams/.aliases");
  assert.equal(fs.writes[0].text, "my-team\tagmsg\n");
});

test("a missing team_name changes nothing", async () => {
  const fs = fakeFs();
  await followRemoteTeamName({ local_team: "my-team" }, undefined, fs);
  assert.equal(fs.writes.length, 0);
});

test("an invalid team_name (the protocol's own name-shape check) changes nothing", async () => {
  const fs = fakeFs();
  for (const bad of ["", ".", "..", "-leading-dash", "has/slash", "has\\backslash", "a\ncontrol"]) {
    await followRemoteTeamName({ local_team: "my-team" }, bad, fs);
  }
  assert.equal(fs.writes.length, 0);
});

test("a real folder under the server's name already existing changes nothing", async () => {
  const fs = fakeFs({ realFolders: ["agmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("a second round with the same name already on file writes nothing again", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tagmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("rule 1: only my-team follows, even with a valid, differing team_name", async () => {
  const fs = fakeFs();
  await followRemoteTeamName({ local_team: "renamed-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("rule 2 self-heals: a real folder appearing after an alias was written clears the stale line", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tagmsg"], realFolders: ["agmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "");
});

test("a real folder changes nothing a second time once the stale line is already cleared", async () => {
  const fs = fakeFs({ realFolders: ["agmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("the server's name equal to the local team changes nothing", async () => {
  const fs = fakeFs();
  await followRemoteTeamName({ local_team: "my-team" }, "my-team", fs);
  assert.equal(fs.writes.length, 0);
});

test("a second, different team_name replaces the recorded one, keeping any other team's line", async () => {
  const fs = fakeFs({ existingLines: ["other-team\tsomething", "my-team\told-shown"] });
  await followRemoteTeamName({ local_team: "my-team" }, "new-shown", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "other-team\tsomething\nmy-team\tnew-shown\n");
});
