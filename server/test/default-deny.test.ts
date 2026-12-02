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
    const app = Fastify({ logger: false, exposeHeadRoutes: false });
    enforceDefaultDeny(app, "open");
    app.get("/v1/health", async () => ({}));
    app.get("/v1/surprise", async () => ({}));
    await expect(app.ready()).rejects.toThrow(/no class for: GET \/v1\/surprise/);
  });

  it("refuses to start when a classified route is not served", async () => {
    const app = Fastify({ logger: false, exposeHeadRoutes: false });
    enforceDefaultDeny(app, "open");
    app.get("/v1/health", async () => ({}));
    await expect(app.ready()).rejects.toThrow(/classified but not served: GET \/v1\/capabilities/);
  });

  for (const method of ["HEAD", "OPTIONS", "PUT"] as const) {
    it(`refuses to start when an explicit ${method} route has no class`, async () => {
      const app = Fastify({ logger: false, exposeHeadRoutes: false });
      enforceDefaultDeny(app, "open");
      app.get("/v1/health", async () => ({}));
      app.route({ method, url: "/unclassified", handler: async () => ({}) });
      await expect(app.ready()).rejects.toThrow(new RegExp(`no class for: ${method} /unclassified`));
    });
  }

  it("refuses to be installed on an app that derives HEAD routes", () => {
    expect(() => enforceDefaultDeny(Fastify({ logger: false }), "open")).toThrow(/exposeHeadRoutes: false/);
  });

  it("serves no HEAD route unless one is classified, and refuses an explicit HEAD on a classified GET path", async () => {
    const table = routeClasses("open");
    const plain = Fastify({ logger: false, exposeHeadRoutes: false });
    enforceDefaultDeny(plain, "open");
    for (const key of Object.keys(table)) {
      const [method, url] = key.split(" ") as ["GET" | "POST", string];
      plain.route({ method, url, handler: async () => ({}) });
    }
    await plain.ready();
    expect((await plain.inject({ method: "HEAD", url: "/v1/health" })).statusCode).toBe(404);
    expect((await plain.inject({ method: "OPTIONS", url: "/v1/health" })).statusCode).toBe(404);
    await plain.close();
    for (const headFirst of [true, false]) {
      const app = Fastify({ logger: false, exposeHeadRoutes: false });
      enforceDefaultDeny(app, "open");
      if (headFirst) app.head("/v1/health", async () => ({}));
      for (const key of Object.keys(table)) {
        const [method, url] = key.split(" ") as ["GET" | "POST", string];
        app.route({ method, url, handler: async () => ({}) });
        if (!headFirst && key === "GET /v1/health") app.head("/v1/health", async () => ({}));
      }
      await expect(app.ready()).rejects.toThrow(/no class for: HEAD \/v1\/health/);
    }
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
