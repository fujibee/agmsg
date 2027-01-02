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

const SNAPSHOT = { team_id: "id-1", remote_team_id: "remote-1", server_instance_id: "server-1" };

function config(overrides = {}) {
  return { local_team: "my-team", ...SNAPSHOT, ...overrides };
}

function fakeFs({ existingLines = [], realFolders = [], binding = SNAPSHOT } = {}) {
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
    currentBindingCall: async () => binding,
  };
}

test("a team_name that arrives writes the alias, via a temp file then one rename", async () => {
  const fs = fakeFs();
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.renames.length, 1);
  assert.equal(fs.writes[0].path, fs.renames[0].from);
  assert.equal(fs.renames[0].to, "/fixture/skill/teams/.aliases");
  assert.equal(fs.writes[0].text, "my-team\tid-1\tagmsg\n");
});

test("a missing team_name changes nothing", async () => {
  const fs = fakeFs();
  await followRemoteTeamName(config(), undefined, fs);
  assert.equal(fs.writes.length, 0);
});

test("dots are followable (requireName's own ban on any dot does not apply here), but bare . and .. are refused as path-dangerous", async () => {
  for (const [name, wantWrite] of [["agmsg.team", true], [".", false], ["..", false]]) {
    const fs = fakeFs();
    await followRemoteTeamName(config(), name, fs);
    if (wantWrite) {
      assert.equal(fs.writes.length, 1, name);
      assert.equal(fs.writes[0].text, `my-team\tid-1\t${name}\n`, name);
    } else {
      // Refused, but still worth a display-only note rather than "changes nothing".
      assert.equal(fs.writes.length, 1, name);
      assert.equal(fs.writes[0].text, `my-team-unfollowable\tid-1\t${name}\n`, name);
    }
  }
});

test("a name with whitespace, a comma, or a shell-special character is never written as a usable alias", async () => {
  for (const unfollowable of ["red team", "red,team", "red;team", "red$team", "red@team", "-leading-dash"]) {
    const fs = fakeFs();
    await followRemoteTeamName(config(), unfollowable, fs);
    assert.equal(fs.writes.length, 1, unfollowable);
    assert.equal(fs.writes[0].text, `my-team-unfollowable\tid-1\t${unfollowable}\n`, unfollowable);
  }
});

test("an unfollowable name actively clears an existing, earlier-followable alias -- it is not left running on a name the server no longer offers", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"] });
  await followRemoteTeamName(config(), "red team", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "my-team-unfollowable\tid-1\tred team\n");
});

test("a followable name clears a stale unfollowable note from an earlier round", async () => {
  const fs = fakeFs({ existingLines: ["my-team-unfollowable\tid-1\tred team"] });
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "my-team\tid-1\tagmsg\n");
});

test("a real folder under the server's name already existing changes nothing", async () => {
  const fs = fakeFs({ realFolders: ["agmsg"] });
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("a second round with the same name and id already on file writes nothing again", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"] });
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("rule 1: only my-team follows, even with a valid, differing team_name", async () => {
  const fs = fakeFs();
  await followRemoteTeamName(config({ local_team: "renamed-team" }), "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("rule 4 self-heals: a real folder appearing after an alias was written clears the stale line", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"], realFolders: ["agmsg"] });
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "");
});

test("a real folder changes nothing a second time once the stale line is already cleared", async () => {
  const fs = fakeFs({ realFolders: ["agmsg"] });
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("the server's name equal to the local team removes an existing alias line", async () => {
  const fs = fakeFs({ existingLines: ["my-team\tid-1\tagmsg"] });
  await followRemoteTeamName(config(), "my-team", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "");
});

test("the server's name equal to the local team, with no alias on file, writes nothing", async () => {
  const fs = fakeFs();
  await followRemoteTeamName(config(), "my-team", fs);
  assert.equal(fs.writes.length, 0);
});

test("a second, different team_name replaces the recorded one, keeping any other team's line", async () => {
  const fs = fakeFs({ existingLines: ["other-team\tsomething", "my-team\tid-1\told-shown"] });
  await followRemoteTeamName(config(), "new-shown", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "other-team\tsomething\nmy-team\tid-1\tnew-shown\n");
});

test("rule 3: my-team renamed away and a new my-team made under a different id writes the new id", async () => {
  const fs = fakeFs({
    existingLines: ["my-team\told-id\tagmsg"],
    binding: { team_id: "new-id", remote_team_id: "remote-1", server_instance_id: "server-1" },
  });
  await followRemoteTeamName(config({ team_id: "new-id" }), "agmsg", fs);
  assert.equal(fs.writes.length, 1);
  assert.equal(fs.writes[0].text, "my-team\tnew-id\tagmsg\n");
});

test("a late answer from a pull that started before a rename-away-and-recreate is refused: the fresh binding no longer matches the snapshot", async () => {
  // config() is the snapshot taken when the cycle started; by the time this
  // write is about to happen, the folder now holds a DIFFERENT team (a new
  // my-team, created while the old one's answer was still in flight).
  const fs = fakeFs({
    binding: { team_id: "a-fresh-different-id", remote_team_id: "remote-1", server_instance_id: "server-1" },
  });
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("a late answer is also refused when only the remote binding moved (reconnect to a different server team) even though the local id did not", async () => {
  const fs = fakeFs({
    binding: { team_id: "id-1", remote_team_id: "a-different-remote-team", server_instance_id: "server-1" },
  });
  await followRemoteTeamName(config(), "agmsg", fs);
  assert.equal(fs.writes.length, 0);
});

test("the unfollowable row's id column is never left empty (adjacent tabs collapse under bash read)", async () => {
  const fs = fakeFs({ binding: SNAPSHOT });
  await followRemoteTeamName(config(), "red team", fs);
  assert.ok(!fs.writes[0].text.includes("\t\t"), fs.writes[0].text);
});
