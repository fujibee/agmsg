// The shared credential suites must pass against the throwaway stub server and fail when one
// rule is broken. This proves the suites test something; it says nothing about a real server.
import { spawnSync } from "node:child_process";
import { createServer } from "node:net";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";

const dir = fileURLToPath(new URL(".", import.meta.url));
async function freePort() {
  return new Promise(resolve => {
    const s = createServer().listen(0, "127.0.0.1", () => { const { port } = s.address(); s.close(() => resolve(port)); });
  });
}
async function runTap(runner, fixture, mutate) {
  const port = await freePort();
  const result = spawnSync(process.execPath, ["--test-reporter=tap", `${dir}${runner}`, "--base-url", `http://127.0.0.1:${port}`, "--fixture-module", `${dir}${fixture}`], {
    env: { ...process.env, ...(mutate ? { AUTHZ_STUB_MUTATE: mutate } : {}) }, encoding: "utf8", timeout: 60_000,
  });
  return { status: result.status, out: result.stdout };
}
async function run(runner, fixture, mutate) {
  const port = await freePort();
  const result = spawnSync(process.execPath, [`${dir}${runner}`, "--base-url", `http://127.0.0.1:${port}`, "--fixture-module", `${dir}${fixture}`], {
    env: { ...process.env, ...(mutate ? { AUTHZ_STUB_MUTATE: mutate } : {}) }, encoding: "utf8", timeout: 60_000,
  });
  return result.status;
}

it("the token contract passes against the stub", async () => {
  expect(await run("authz.run.mjs", "authz.stub.fixture.mjs")).toBe(0);
});
it("the keys contract passes against the stub", async () => {
  expect(await run("authz-keys.run.mjs", "authz-keys.stub.fixture.mjs")).toBe(0);
});
it("the token contract still passes when token_expired offers no nonce", async () => {
  expect(await run("authz.run.mjs", "authz.stub.fixture.mjs", "expired_no_nonce")).toBe(0);
});
it("the token contract still passes when the code carries a same-origin one-click link", async () => {
  expect(await run("authz.run.mjs", "authz.stub.fixture.mjs", "complete_link")).toBe(0);
});
it("the token contract skips exactly the per-device narrowing cases, with the stated reason and no todo, when the profile does not narrow", async () => {
  const narrowing = ["says grant_missing, without a retry hint, when the device holds no team", "lets one device hold grants for several teams"];
  const whole = await runTap("authz.run.mjs", "authz.stub.fixture.mjs", "no_narrowing_claim");
  expect(whole.status).toBe(0);
  for (const name of narrowing) {
    const line = whole.out.split("\n").find(l => l.includes(` - ${name}`));
    expect(line, name).toMatch(/# SKIP profile-specific: this profile gives every approved device all of the org's teams/);
    expect(line, name).not.toMatch(/# TODO/);
  }
  // With narrowing claimed, neither case is skipped for the profile reason and neither is a todo.
  const narrowed = await runTap("authz.run.mjs", "authz.stub.fixture.mjs");
  expect(narrowed.status).toBe(0);
  expect(narrowed.out).not.toMatch(/# SKIP profile-specific/);
  for (const name of narrowing) expect(narrowed.out.split("\n").find(l => l.includes(` - ${name}`)) ?? "", name).not.toMatch(/# TODO/);
});
it.each(["keys_optional", "nonce_reuse", "oracle", "revoke_others", "no_audience_check", "expired_bad_nonce", "expired_reason", "wrong_team_ids", "complete_link_bad_origin"])("the token contract fails when the stub breaks %s", async mutation => {
  expect(await run("authz.run.mjs", "authz.stub.fixture.mjs", mutation)).not.toBe(0);
});
it.each(["epoch_unsigned", "epoch_canonical_only", "revoked_cached", "team_oracle"])("the keys contract fails when the stub breaks %s", async mutation => {
  expect(await run("authz-keys.run.mjs", "authz-keys.stub.fixture.mjs", mutation)).not.toBe(0);
});
