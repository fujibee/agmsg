import type { FastifyInstance, FastifyPluginAsync, FastifyReply, FastifyRequest } from "fastify";
import type { Pool } from "pg";
import type { Config } from "../config.js";
import type { EscrowBackend } from "../escrow.js";
import { ProtocolError, errorBody } from "../errors.js";
import { registerKeyRoutes } from "./keys.js";
import { authenticateBearer, issueNonce } from "./token.js";

// <origin>/v1/... is how a device reaches the data plane in the accounts profile, with
// `Authorization: Bearer <access token>` and `Agmsg-Team-ID`. This scope checks the token, the
// device and the team before any /v1 handler runs, on every request and with no cache.
//
// Answers that must not depend on why a request is refused:
//   - a missing, malformed, unknown, and revoked-or-idle-expired credential all answer the same
//     401 `unauthenticated`, so a caller cannot probe which tokens or devices once existed. Only a
//     token that was valid and has simply run out says `token_expired`, with a fresh nonce so the
//     client can mint the next one without another round trip;
//   - a request for any team but the device's own answers exactly like a request for a team that
//     does not exist, so a device cannot learn another team is there. (Grants today are the
//     device's own team; the grant list on the device row widens this later.)

const BEARER = /^Bearer ([A-Za-z0-9_-]{16,128})$/u;

function unauthenticated(): ProtocolError {
  return new ProtocolError(401, "unauthenticated", "credential is not valid");
}

// Carries no team id: a body that echoed the requested id would differ between a team that exists
// and one that does not, which is the one thing this answer must not do.
function teamNotFound(): ProtocolError {
  return new ProtocolError(404, "team-not-found", "team is not provisioned");
}

export type Caller = { deviceId: string; teamId: string };

// The device each request resolved to, for the handlers and hooks after onRequest.
const callers = new WeakMap<FastifyRequest, Caller>();
export function callerOf(request: FastifyRequest): Caller | undefined {
  return callers.get(request);
}

type Options = {
  pool: Pool;
  config: Config;
  escrow: EscrowBackend | null;
  // The data-plane plugin, passed in so this module does not import app.ts.
  dataPlane: FastifyPluginAsync<{ pool: Pool; config: Config; health?: boolean }>;
};

export const registerBearerScope: FastifyPluginAsync<Options> = async (app, options) => {
  const { pool, config, dataPlane, escrow } = options;
  void app.register(async (scope: FastifyInstance) => {
    const refuse = (reply: FastifyReply, error: ProtocolError) => {
      void reply.header("Cache-Control", "no-store").status(error.statusCode).send(errorBody(error));
      return reply;
    };
    scope.addHook("onRequest", async (request: FastifyRequest, reply) => {
      const header = request.headers.authorization;
      const match = typeof header === "string" ? BEARER.exec(header) : null;
      if (!match?.[1]) return refuse(reply, unauthenticated());
      const auth = await authenticateBearer(pool, match[1]);
      if (!auth.ok) {
        if (auth.reason === "token_expired") {
          // A fresh nonce goes only to a device that is still live: a revoked or idle-expired device's old
          // token gets the same flat refusal as an unknown one, so it cannot tell it was once valid.
          const live = await pool.query(
            `SELECT 1 FROM devices
              WHERE device_id = $1 AND revoked_at IS NULL
                AND coalesce(last_token_at, activated_at) > clock_timestamp() - interval '90 days'`,
            [auth.deviceId]);
          if (live.rowCount === 0) return refuse(reply, unauthenticated());
          const { nonce } = await issueNonce(pool, auth.deviceId);
          return refuse(reply, new ProtocolError(401, "token_expired", "access token has expired", { nonce }));
        }
        return refuse(reply, unauthenticated());
      }
      const home = await pool.query<{ team_id: string }>(
        `SELECT team_id FROM devices WHERE device_id = $1 AND revoked_at IS NULL`, [auth.deviceId]);
      const teamId = home.rows[0]?.team_id;
      if (!teamId) return refuse(reply, unauthenticated());
      // The teams this device may reach: its live grant list, or (no list recorded) its own team. A request
      // names the team in Agmsg-Team-ID, and in the path where a route has one; a team that is not granted
      // answers exactly like one that does not exist, an empty list reaches nothing, and with no header the
      // device's own team is meant (when it is still granted).
      const grants = auth.teamGrants === "all" ? [teamId] : auth.teamGrants;
      const named = request.headers["agmsg-team-id"];
      const target = typeof named === "string" ? named : teamId;
      if (Array.isArray(named) || !grants.includes(target)) return refuse(reply, teamNotFound());
      request.headers["agmsg-team-id"] = target;
      callers.set(request, { deviceId: auth.deviceId, teamId: target });
      const pathTeam = (request.params as { teamId?: string }).teamId;
      if (pathTeam !== undefined && pathTeam !== target) return refuse(reply, teamNotFound());
    });
    scope.addHook("preHandler", async (request, reply) => {
      const route = request.routeOptions.url ?? "";
      // A team lookup by name answers across every team on the server.
      if (route.endsWith("/v1/teams")) {
        void reply.status(404).send(errorBody(new ProtocolError(404, "not-found", "no such route")));
        return reply;
      }
      // A device may register only the team it is bound to.
      if (route.endsWith("/v1/connect")) {
        const body = request.body as { team_id?: unknown } | null;
        if (body?.team_id !== request.headers["agmsg-team-id"]) return refuse(reply, teamNotFound());
      }
    });
    // When a device last fetched, for the owner's device list. Written after a SUCCESSFUL GET
    // /v1/messages only (a refused request, whatever the reason, records nothing), at most once a
    // minute, so a polling client costs one conditional UPDATE that almost always changes no row. It
    // runs after the response is sent, so a slow or failing write can neither delay nor fail the fetch
    // it describes; a failure is logged by class name only.
    scope.addHook("onResponse", async (request, reply) => {
      if (request.method !== "GET" || reply.statusCode !== 200 ||
          !(request.routeOptions.url ?? "").endsWith("/v1/messages")) return;
      const caller = callers.get(request);
      if (!caller) return;
      try {
        await pool.query(
          `UPDATE devices SET last_fetch_at = clock_timestamp()
            WHERE device_id = $1
              AND (last_fetch_at IS NULL OR last_fetch_at < clock_timestamp() - interval '1 minute')`,
          [caller.deviceId],
        );
      } catch (error) {
        request.log.warn({ event: "last-fetch-write-failed", error_name: error instanceof Error ? error.name : typeof error });
      }
    });
    // The health probe is open and registered once at the origin, not here.
    void scope.register(dataPlane, { pool, config, health: false });
    // Its own context: the no-store header it sets applies to key routes only.
    void scope.register(async (keys) => { registerKeyRoutes(keys, { pool, escrow }); });
  });
};
