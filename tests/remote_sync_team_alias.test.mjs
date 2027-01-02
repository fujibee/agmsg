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

function fakeFs({ existingLines = [], realFolders = [], teamId = "id-1" } = {}) {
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
    teamIdCall: async () => teamId,
  };
}

test("a team_name that arrives writes the alias, via a temp file then one rename", async () => {
  const fs = fakeFs();
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.renames.length, 1);
  assert.equal(fs.writes[0].path, fs.renames[0].from);
  assert.equal(fs.renames[0].to, "/fixture/skill/teams/.aliases");
  assert.equal(fs.writes[0].text, "my-team\tid-1\tagmsg\n");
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

test("a name with whitespace, a comma, or a shell-special character is never written as a usable alias", async () => {
  for (const unfollowable of ["red team", "red,team", "red;team", "red$team", "red@team"]) {
    const fs = fakeFs();
    await followRemoteTeamName({ local_team: "my-team" }, unfollowable, fs);
    assert.equal(fs.writes.length, 1);
    assert.equal(fs.writes[0].text, `my-team-unfollowable\t\t${unfollowable}\n`);
  }
});

test("an unfollowable name leaves an existing, earlier-followable alias untouched", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "red team", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "my-team\tid-1\tagmsg\nmy-team-unfollowable\t\tred team\n");
});

test("a followable name clears a stale unfollowable note from an earlier round", async () => {
  const fs = fakeFs({ existingLines: ["my-team-unfollowable\t\tred team"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "my-team\tid-1\tagmsg\n");
});

test("a real folder under the server's name already existing changes nothing", async () => {
  const fs = fakeFs({ realFolders: ["agmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("a second round with the same name and id already on file writes nothing again", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("rule 1: only my-team follows, even with a valid, differing team_name", async () => {
  const fs = fakeFs();
  await followRemoteTeamName({ local_team: "renamed-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("rule 4 self-heals: a real folder appearing after an alias was written clears the stale line", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"], realFolders: ["agmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "");
});

test("a real folder changes nothing a second time once the stale line is already cleared", async () => {
  const fs = fakeFs({ realFolders: ["agmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("the server's name equal to the local team removes an existing alias line", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"] });
  await followRemoteTeamName({ local_team: "my-team" }, "my-team", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "");
});

test("the server's name equal to the local team, with no alias on file, writes nothing", async () => {
  const fs = fakeFs();
  await followRemoteTeamName({ local_team: "my-team" }, "my-team", fs);
  assert.equal(fs.writes.length, 0);
});

test("a second, different team_name replaces the recorded one, keeping any other team's line", async () => {
  const fs = fakeFs({ existingLines: ["other-team\tsomething", "my-team\tid-1\told-shown"] });
  await followRemoteTeamName({ local_team: "my-team" }, "new-shown", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "other-team\tsomething\nmy-team\tid-1\tnew-shown\n");
});

test("rule 3: my-team renamed away and a new my-team made under a different id writes the new id", async () => {
  const fs = fakeFs({ existingLines: ["my-team\told-id\tagmsg"], teamId: "new-id" });
  await followRemoteTeamName({ local_team: "my-team" }, "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "my-team\tnew-id\tagmsg\n");
});
