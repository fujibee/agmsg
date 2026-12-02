import type { FastifyInstance } from "fastify";
import type { Profile } from "./config.js";

// Default deny: every route the server registers must be named here with the kind of
// credential it expects. A route that is registered but not named stops the server
// from starting; a name with no route stops it too, so this list cannot drift from
// what is served. At request time a route with no class is refused before any handler
// runs, so a route added by a later plugin cannot be reached by accident either.
//
//   none         open to anyone by design (the health probe)
//   open         the open profile: reaching the server is the permission
//   device-flow  the machine side of device approval (no credential yet)
//   capability   a device's secret, in the path or as a Bearer secret (being replaced by `bearer`)
//   bearer       an access token for a live device, checked on every request
//   owner        an owner's session on the approval and device-removal pages
export type AuthClass = "none" | "open" | "device-flow" | "capability" | "bearer" | "owner";

const DATA = [
  "GET /v1/capabilities", "GET /v1/members", "GET /v1/messages", "POST /v1/messages",
  "POST /v1/read-state/sync", "POST /v1/roster-snapshot", "GET /v1/roster-snapshot",
  "POST /v1/connect", "GET /v1/teams", "GET /v1/teams/:teamId", "GET /v1/teams/:teamId/messages",
];

const OPEN: Record<string, AuthClass> = {
  "GET /v1/health": "none",
  ...Object.fromEntries(DATA.map((route) => [route, "open" as const])),
};

const ACCOUNTS: Record<string, AuthClass> = {
  "GET /v1/health": "none",
  "POST /v1/device/code": "device-flow",
  "POST /v1/device/token": "device-flow",
  "POST /v1/device/activate": "capability",
  "GET /v1/devices": "capability",
  "POST /v1/devices": "capability",
  "GET /approve": "owner",
  "POST /approve/signin": "owner",
  "POST /approve/decision": "owner",
  "DELETE /v1/devices/:id": "owner",
  "POST /v1/device/approve": "owner",
  // The data plane and key routes behind /t/:secret.
  "GET /t/:secret/v1/health": "capability",
  ...Object.fromEntries(
    [...DATA.filter((route) => route !== "GET /v1/teams" && route !== "POST /v1/connect"),
      "GET /v1/keys/bundle", "POST /v1/keys/epochs", "GET /v1/teams", "POST /v1/connect",
    ].map((route) => {
      const [method, path] = route.split(" ");
      return [`${method} /t/:secret${path}`, "capability" as const];
    }),
  ),
};

export function routeClasses(profile: Profile): Record<string, AuthClass> {
  return profile === "accounts" ? ACCOUNTS : OPEN;
}

// Fastify answers HEAD for every GET route by registering a HEAD twin that runs the GET's own handler.
// Only such a twin is served under its GET's class. A HEAD with a handler of its own (registered before or
// after the GET), and any other method, OPTIONS included, is a route like any other and needs its own entry.
function classOf(table: Record<string, AuthClass>, method: string, url: string): AuthClass | undefined {
  // At request time a registered HEAD is either a twin or was classified at startup.
  return table[`${method} ${url}`] ?? (method === "HEAD" ? table[`GET ${url}`] : undefined);
}

// Install before any route is registered.
export function enforceDefaultDeny(app: FastifyInstance, profile: Profile): void {
  const table = routeClasses(profile);
  const seen = new Set<string>();
  const unclassified: string[] = [];
  const getHandlers = new Map<string, unknown>();
  app.addHook("onRoute", (route) => {
    for (const method of [route.method].flat()) {
      const key = `${method} ${route.url}`;
      if (method === "GET") getHandlers.set(route.url, route.handler);
      const isTwin = method === "HEAD" && table[key] === undefined && table[`GET ${route.url}`] !== undefined &&
        getHandlers.get(route.url) === route.handler;
      if (isTwin) continue;
      seen.add(key);
      if (table[key] === undefined) unclassified.push(key);
    }
  });
  app.addHook("onReady", async () => {
    const missing = Object.keys(table).filter((key) => !seen.has(key));
    if (unclassified.length > 0 || missing.length > 0) {
      throw new Error(
        `route auth classes are out of step with the routes served` +
        (unclassified.length > 0 ? `; no class for: ${unclassified.join(", ")}` : "") +
        (missing.length > 0 ? `; classified but not served: ${missing.join(", ")}` : ""),
      );
    }
  });
  app.addHook("onRequest", async (request, reply) => {
    const route = request.routeOptions?.url;
    if (route === undefined) return;
    if (classOf(table, request.method, route) === undefined) {
      void reply.header("Cache-Control", "no-store").status(404).send({ error: { code: "not-found", message: "no such route" } });
      return reply;
    }
  });
}
