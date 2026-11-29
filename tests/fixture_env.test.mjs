// tests/fixture-env.mjs (#2046): a Node fixture never inherits the developer's
// terminal or agent session.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import test from "node:test";
import { fixtureEnv, isolateTerminalEnv, parseTerminalEnvKeys, terminalEnvKeys } from "./fixture-env.mjs";

const terminals = {
  tmux: { TMUX: "/tmp/tmux-501/default,1234,0", TMUX_PANE: "%3" },
  herdr: { HERDR_ENV: "1", HERDR_PANE_ID: "w1:p1", HERDR_SOCKET_PATH: "/tmp/herdr.sock" },
  orca: { TERM_PROGRAM: "Orca", ORCA_TERMINAL_HANDLE: "handle-1" },
  "claude desktop": { CLAUDE_CODE_ENTRYPOINT: "claude-desktop", CLAUDE_CODE_SESSION_ID: "sid-1" },
  grok: { GROK_SESSION_ID: "g-1", GROK_HOOK_EVENT: "Stop" },
};

test("every terminal and session marker is removed, and self-naming is off", () => {
  for (const [name, markers] of Object.entries(terminals)) {
    const env = isolateTerminalEnv({ PATH: "/usr/bin", AGMSG_SELF_NAME: "on", ...markers });
    for (const key of Object.keys(markers)) assert.equal(env[key], undefined, `${name}: ${key} survived`);
    assert.equal(env.AGMSG_SELF_NAME, "off", name);
    assert.equal(env.PATH, "/usr/bin", name);
  }
});

test("explicit overrides survive, and undefined removes a key", () => {
  const env = fixtureEnv({ TMUX: "/fake/sock,1,0", TMUX_PANE: "%9", AGMSG_SELF_NAME: undefined, KEEP: "x" },
    { TMUX: "/real/sock,2,0", TMUX_PANE: "%1", PATH: "/usr/bin" });
  assert.equal(env.TMUX, "/fake/sock,1,0");
  assert.equal(env.TMUX_PANE, "%9");
  assert.equal(env.AGMSG_SELF_NAME, undefined);
  assert.equal(env.KEEP, "x");
});

test("the key list parses comments, blank lines and stray whitespace", () => {
  assert.deepEqual(parseTerminalEnvKeys("# c\n\n TMUX \r\nTMUX_PANE\n"), ["TMUX", "TMUX_PANE"]);
  assert.ok(terminalEnvKeys.includes("TMUX_PANE"));
  assert.ok(terminalEnvKeys.includes("HERDR_PANE_ID"));
});

test("a child started with the isolated environment sees no terminal", () => {
  const out = spawnSync("bash", ["-c", 'printf "%s|%s|%s" "${TMUX-unset}" "${TMUX_PANE-unset}" "${AGMSG_SELF_NAME-unset}"'],
    { env: fixtureEnv({}, { ...process.env, TMUX: "/real,1,0", TMUX_PANE: "%1" }), encoding: "utf8" });
  assert.equal(out.stdout, "unset|unset|off");
});
