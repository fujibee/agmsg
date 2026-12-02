import Fastify from "fastify";
import type { Pool } from "pg";
import { describe, expect, it } from "vitest";
import { enforceDefaultDeny, routeClasses } from "../src/auth-class.js";
import { createApp } from "../src/app.js";
import { loadConfig } from "../src/config.js";

function config(profile: "open" | "accounts") {
  const base: Record<string, string> = { AGMSG_PROFILE: profile, DATABASE_URL: "postgres://unused/none", LOG_LEVEL: "silent" };
  if (profile === "accounts") Object.assign(base, { AGMSG_PUBLIC_URL: "http://127.0.0.1:1", AGMSG_OWNER_SECRET: "0123456789abcdef0123456789abcdef0123456789abcdef" });
  return loadConfig(base);
}

describe("default deny", () => {
  it("refuses to start when a route has no auth class", async () => {
    const app = Fastify({ logger: false });
    enforceDefaultDeny(app, "open");
    app.get("/v1/health", async () => ({}));
    app.get("/v1/surprise", async () => ({}));
    await expect(app.ready()).rejects.toThrow(/no class for: GET \/v1\/surprise/);
  });

  it("refuses to start when a classified route is not served", async () => {
    const app = Fastify({ logger: false });
    enforceDefaultDeny(app, "open");
    app.get("/v1/health", async () => ({}));
    await expect(app.ready()).rejects.toThrow(/classified but not served: GET \/v1\/capabilities/);
  });

  for (const profile of ["open", "accounts"] as const) {
    it(`serves exactly the classified routes in the ${profile} profile`, async () => {
      const app = createApp(({ query: async () => ({ rows: [], rowCount: 0 }), end: async () => undefined }) as unknown as Pool, config(profile));
      await app.ready();
      await app.close();
      expect(Object.keys(routeClasses(profile)).length).toBeGreaterThan(5);
    });
  }
});
