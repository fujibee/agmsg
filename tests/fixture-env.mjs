// The Node half of the fixture boundary tests/test_helper.bash keeps for Bats
// (#2046): a fixture never inherits the developer's terminal or agent session.
// Without it, an agmsg script started from a Node test under a real tmux or
// herdr pane named that pane after the fixture's seat (fixture:sender), because
// send.sh and inbox.sh name the caller's pane from TMUX/TMUX_PANE.
//
// The keys come from tests/terminal-env-keys.txt, the same file the Bats helper
// reads, so the two cannot drift apart.
import { readFileSync } from "node:fs";

export function parseTerminalEnvKeys(text) {
  return text.split("\n")
    .map((line) => line.replace(/^[ \t\r]+|[ \t\r]+$/gu, ""))
    .filter((line) => line !== "" && !line.startsWith("#"));
}

export const terminalEnvKeys = parseTerminalEnvKeys(
  readFileSync(new URL("./terminal-env-keys.txt", import.meta.url), "utf8"));

// Clears every listed key from <env> (process.env by default) and turns
// self-naming off, so every child that inherits it, whether it is given an env
// or not, starts outside any terminal. A test that wants a terminal or
// self-naming sets those variables for its own child, against a fake.
export function isolateTerminalEnv(env = process.env) {
  for (const key of terminalEnvKeys) delete env[key];
  env.AGMSG_SELF_NAME = "off";
  return env;
}

// A copy of <inherited> with the same boundary, then <overrides> applied; an
// override whose value is undefined removes that key.
export function fixtureEnv(overrides = {}, inherited = process.env) {
  const env = isolateTerminalEnv({ ...inherited });
  for (const [key, value] of Object.entries(overrides)) {
    if (value === undefined) delete env[key];
    else env[key] = value;
  }
  return env;
}
