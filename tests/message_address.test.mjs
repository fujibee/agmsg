import assert from "node:assert/strict";
import test from "node:test";
import { isForMember } from "../scripts/internal/message-address.mjs";

test("a message is for the member named in to_agent, exactly", () => {
  assert.equal(isForMember({ to_agent: "alice" }, "alice"), true);
  assert.equal(isForMember({ to_agent: "alice" }, "Alice"), false);
  assert.equal(isForMember({ to_agent: "alice " }, "alice"), false);
});

test("a missing or odd field is for nobody", () => {
  for (const projection of [null, undefined, "x", 3, {}, { to_agent: null }, { to_agent: 5 }, { to_agent: ["alice"] }]) {
    assert.equal(isForMember(projection, "alice"), false);
  }
  assert.equal(isForMember({ to_agent: "alice" }, undefined), false);
  assert.equal(isForMember({ to_agent: "" }, ""), true);
});
