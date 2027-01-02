import { enforceDefaultDeny } from "./auth-class.js";
import Fastify, {
  type FastifyInstance,
  type FastifyReply,
  type FastifyRequest,
} from "fastify";
import fp from "fastify-plugin";
import * as duplicateKeyJson from "json-dup-key-validator";
import type { Pool } from "pg";
import { ZodError, z } from "zod";
import { originFeatures, teamFeatures } from "./accounts/features.js";
import { registerDeviceRoutes } from "./accounts/routes.js";
import { registerBearerScope } from "./accounts/scope.js";
import { CLAIM_GENERATION_HEADER, parseClaimGeneration, withClaimGeneration } from "./claim-fence.js";
import { READ_DEVICE_HEADER, parseReadDevice, withReadDevice } from "./read-mark-guard.js";
import type { Config } from "./config.js";
import type { EscrowBackend } from "./escrow.js";
import { limitsFor } from "./limits.js";
import { errorBody, DatabaseUnavailableError, ProtocolError } from "./errors.js";
import {
  MAX_REQUEST_BYTES,
  connectSchema,
  messagesQuerySchema,
  parseSequence,
  postMessagesSchema,
  readRangesSyncSchema,
  readStateSyncSchema,
  rosterSnapshotSchema,
  teamNameSchema,
  uuidV7Schema,
} from "./protocol.js";
import {
  connectTeam,
  getCapabilities,
  getMembers,
  getRosterSnapshot,
  getTeamSnapshot,
  resolveTeamsByName,
  getMessages,
  health,
  postMessages,
  syncReadRanges,
  syncReadState,
  writeRosterSnapshot,
} from "./storage.js";

const emptyQuerySchema = z.object({}).strict();
const teamParamsSchema = z.object({ teamId: uuidV7Schema }).strict();

function teamParams(request: FastifyRequest): z.infer<typeof teamParamsSchema> {
  return teamParamsSchema.parse({ teamId: (request.params as { teamId?: unknown }).teamId });
}
const teamLookupQuerySchema = z.object({ name: teamNameSchema }).strict();

function requireProtocol(request: FastifyRequest): void {
  const version = request.headers["agmsg-protocol-version"];
  if (version !== "1") {
    throw new ProtocolError(
      426,
      "unsupported-protocol-version",
      "Agmsg-Protocol-Version must match /v1",
      { requested_version: version ?? null, supported_versions: [1] },
    );
  }
}

function requestedTeamId(request: FastifyRequest): string {
  const parsed = uuidV7Schema.safeParse(request.headers["agmsg-team-id"]);
  if (!parsed.success) {
    throw new ProtocolError(400, "invalid-request", "Agmsg-Team-ID is invalid");
  }
  return parsed.data;
}


async function scopedTeamId(
  _pool: Pool,
  request: FastifyRequest,
): Promise<string> {
  // No credential — deliberately. On the remote-sync path, reaching the server
  // IS the permission, the same way reaching the filesystem is the permission
  // for a local team. The trust boundary is the network the server sits on
  // (LAN / tailscale / VPN, or loopback for self-host), not a per-request
  // secret; see docs/design/remote-sync.md. The team comes from the
  // Agmsg-Team-ID header alone, and the data-plane operations already reject a
  // team that does not exist (404), so an unknown id cannot read another team's
  // data. Do NOT "restore" a credential check here reading this as an
  // oversight: there is no credential to check. The pre-connect pairing and
  // per-credential revoke routes this replaced have been removed.
  requireProtocol(request);
  return requestedTeamId(request);
}

export type AppOptions = {
  // Test seam: where the request log goes. Production logs to stdout.
  logStream?: { write: (line: string) => void };
  // The loaded escrow backend; null (or absent) when none is configured.
  escrow?: EscrowBackend | null;
};

export function createApp(
  pool: Pool,
  config: Config,
  options: AppOptions = {},
): FastifyInstance {
  const app = Fastify({
    logger: config.logLevel === "silent" ? false : {
      level: config.logLevel,
      ...(options.logStream ? { stream: options.logStream } : {}),
      redact: {
        paths: [
          // Nothing here issues or accepts one any more, but a client may
          // still send an Authorization header and it must not reach the log.
          "req.headers.authorization",
        ],
        censor: "[REDACTED]",
      },
      serializers: {
        // No credential rides in the URL; the Authorization header is redacted above.
        req(request: FastifyRequest) {
          return {
            method: request.method,
            url: request.url,
            host: request.host,
            remoteAddress: request.ip,
          };
        },
      },
    },
    bodyLimit: MAX_REQUEST_BYTES,
    // Every route is declared, HEAD included (see auth-class.ts); no derived HEAD twins.
    exposeHeadRoutes: false,
  });

  enforceDefaultDeny(app, config.profile);

  if (config.profile === "accounts") {
    // A device reaches the data plane only with a Bearer access token (the scope in
    // accounts/scope.ts). Health stays open at the origin, because it is the probe a
    // client reads before it has any credential.
    app.setErrorHandler(protocolErrorHandler);
    app.addHook("onSend", async (_request, reply, payload) => {
      reply.header("Agmsg-Protocol-Version", "1");
      return payload;
    });
    // The origin probe is open, so it must not say which teams exist: it ignores
    // Agmsg-Team-ID entirely, where the open profile uses it as a binding check.
    app.get("/v1/health", healthHandler(pool, originFeatures("accounts", config.escrowBackend), false));
    // Fastify's default 404 writes the requested URL into the log. Answer without it.
    app.setNotFoundHandler((_request, reply) => {
      void reply.status(404).send(errorBody(new ProtocolError(404, "not-found", "no such route")));
    });
    void app.register(registerDeviceRoutes, { pool, config });
    void app.register(registerBearerScope, { pool, config, dataPlane, escrow: options.escrow ?? null });
  } else {
    void app.register(dataPlane, { pool, config });
  }
  return app;
}

// The v1 protocol data plane — its content-type parser, hooks, error handling,
// and routes — as a registerable Fastify plugin, so the reference server can be
// embedded as a sub-app in another Fastify host, not only run standalone.
//
// `fastify-plugin` keeps the parser/hooks/error handler applied to the
// registration context (so a standalone createApp answers byte-for-byte as
// before, unknown-route 404s included); a host that wants isolation registers
// this inside its own encapsulating scope.
//
// Embedding contract: the plugin owns the responses for the v1 routes it
// registers, and their content-type parsing, protocol header, and error
// mapping. Everything else — unknown routes, and the host's own routes — is the
// host's responsibility, by contract, not by accident. Register before
// ready()/listen(); routes are not introspectable until then (register runs
// asynchronously).
async function dataPlaneRoutes(
  app: FastifyInstance,
  opts: { pool: Pool; config: Config; health?: boolean },
): Promise<void> {
  const { pool, config } = opts;
  const limits = limitsFor(config);
  app.removeContentTypeParser("application/json");
  app.addContentTypeParser(
    "application/json",
    { parseAs: "buffer" },
    (_request, body, done) => {
      try {
        const bytes = typeof body === "string" ? Buffer.from(body) : body;
        const source = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
        done(null, duplicateKeyJson.parse(source, false));
      } catch (error) {
        const parsingError = error instanceof Error ? error : new Error("invalid JSON");
        Object.assign(parsingError, { statusCode: 400 });
        done(parsingError, undefined);
      }
    },
  );

  app.addHook("onRequest", async (request) => {
    const encoding = request.headers["content-encoding"];
    if (encoding !== undefined && encoding !== "identity") {
      throw new ProtocolError(
        400,
        "invalid-request",
        "Content-Encoding must be identity",
      );
    }
  });

  // The claim generation a fronting gateway sends. It is parsed once, in
  // onRequest, so a malformed value is refused before anything else; it is then
  // kept for the whole handler (every query it makes) by entering the store in
  // preHandler, AFTER the body has been parsed, so it does not depend on the
  // async context surviving the request stream's events. Callback hooks, because
  // only that form can hand the continuation to the store. No header: nothing
  // changes.
  const claimGenerations = new WeakMap<FastifyRequest, string | null>();
  const readDevices = new WeakMap<FastifyRequest, string | null>();
  app.addHook("onRequest", (request, _reply, done) => {
    try {
      claimGenerations.set(request, parseClaimGeneration(request.headers[CLAIM_GENERATION_HEADER]));
      readDevices.set(request, parseReadDevice(request.headers[READ_DEVICE_HEADER]));
    } catch (error) {
      done(error as Error);
      return;
    }
    done();
  });
  app.addHook("preHandler", (request, _reply, done) => {
    withClaimGeneration(claimGenerations.get(request) ?? null,
      () => withReadDevice(readDevices.get(request) ?? null, done));
  });

  app.addHook("onSend", async (_request, reply, payload) => {
    reply.header("Agmsg-Protocol-Version", "1");
    return payload;
  });

  app.setErrorHandler(protocolErrorHandler);

  if (opts.health !== false) {
    app.get("/v1/health", healthHandler(pool, originFeatures(config.profile, config.escrowBackend)));
  }

  app.get("/v1/capabilities", async (request, reply) => {
    emptyQuerySchema.parse(request.query);
    const teamId = await scopedTeamId(pool, request);
    reply.header("Cache-Control", "no-store");
    return getCapabilities(pool, teamId, teamFeatures(config.profile, config.escrowBackend, limits), limits);
  });

  app.get("/v1/members", async (request) => {
    emptyQuerySchema.parse(request.query);
    return getMembers(pool, await scopedTeamId(pool, request));
  });

  app.get("/v1/messages", async (request) => {
    const teamId = await scopedTeamId(pool, request);
    const query = messagesQuerySchema.parse(request.query);
    return getMessages(pool, teamId, parseSequence(query.after), query.limit);
  });

  app.post("/v1/messages", { bodyLimit: MAX_REQUEST_BYTES }, async (request) => {
    const teamId = await scopedTeamId(pool, request);
    const body = postMessagesSchema.parse(request.body);
    return postMessages(pool, teamId, body.messages,
      config.retentionMaxLiveMessages, (notice) => {
        app.log.info({ event: "retention.applied", ...notice },
          "automatic live-message retention applied");
      });
  });

  app.post("/v1/read-state/sync", { bodyLimit: MAX_REQUEST_BYTES }, async (request, reply) => {
    emptyQuerySchema.parse(request.query);
    const teamId = await scopedTeamId(pool, request);
    const body = readStateSyncSchema.parse(request.body);
    reply.header("Cache-Control", "no-store");
    return syncReadState(pool, teamId, body, config.readMarkGuardFn);
  });

  app.post("/v1/read-state/ranges", { bodyLimit: MAX_REQUEST_BYTES }, async (request, reply) => {
    emptyQuerySchema.parse(request.query);
    const teamId = await scopedTeamId(pool, request);
    const body = readRangesSyncSchema.parse(request.body);
    reply.header("Cache-Control", "no-store");
    return syncReadRanges(pool, teamId, body, config.readMarkGuardFn);
  });

  app.post("/v1/roster-snapshot", { bodyLimit: MAX_REQUEST_BYTES }, async (request, reply) => {
    emptyQuerySchema.parse(request.query);
    const teamId = await scopedTeamId(pool, request);
    const body = rosterSnapshotSchema.parse(request.body);
    reply.header("Cache-Control", "no-store");
    return writeRosterSnapshot(pool, teamId, body);
  });

  app.get("/v1/roster-snapshot", async (request, reply) => {
    emptyQuerySchema.parse(request.query);
    const teamId = await scopedTeamId(pool, request);
    reply.header("Cache-Control", "no-store");
    return getRosterSnapshot(pool, teamId);
  });

  // Registers a team the client owns. No credential: reaching the server is the
  // permission, the way reaching the filesystem is locally. The client mints
  // the team_id, so this route never scopes to an existing one.
  app.post("/v1/connect", { bodyLimit: MAX_REQUEST_BYTES }, async (request, reply) => {
    requireProtocol(request);
    emptyQuerySchema.parse(request.query);
    const body = connectSchema.parse(request.body);
    reply.header("Cache-Control", "no-store");
    return connectTeam(pool, body, teamFeatures(config.profile, config.escrowBackend, limits), limits);
  });

  // The other half of connect: a second machine takes a team it does not have.
  // Scoped by the id in the path rather than by a credential, for the reason
  // /v1/connect has none — reaching the server is the permission. Knowing a
  // team_id is therefore enough to read a team, which the design records as
  // accepted for this minimum rather than overlooked.
  // Look a team up by name, so a second machine does not have to be handed a
  // UUID by a human. A name is not unique -- only team_id is -- so this always
  // answers with a list and the caller decides; one match is the ordinary case,
  // not a guarantee.
  app.get("/v1/teams", async (request, reply) => {
    requireProtocol(request);
    const query = teamLookupQuerySchema.parse(request.query);
    reply.header("Cache-Control", "no-store");
    return resolveTeamsByName(pool, query.name);
  });

  app.get("/v1/teams/:teamId", async (request, reply) => {
    requireProtocol(request);
    emptyQuerySchema.parse(request.query);
    const params = teamParams(request);
    reply.header("Cache-Control", "no-store");
    return getTeamSnapshot(pool, params.teamId, teamFeatures(config.profile, config.escrowBackend, limits), limits);
  });

  // History is paged rather than returned whole: a team that has been running
  // is thousands of messages, and the caller already has to handle a cursor
  // because retention can move min_available_seq under it mid-pull.
  app.get("/v1/teams/:teamId/messages", async (request, reply) => {
    requireProtocol(request);
    const params = teamParams(request);
    const query = messagesQuerySchema.parse(request.query);
    reply.header("Cache-Control", "no-store");
    return getMessages(pool, params.teamId, parseSequence(query.after), query.limit);
  });

}

export const dataPlane = fp(dataPlaneRoutes, {
  name: "agmsg-data-plane",
  fastify: "5.x",
});

function protocolErrorHandler(
  error: unknown,
  _request: unknown,
  reply: FastifyReply,
): void {
  if (error instanceof ProtocolError) {
    void reply.status(error.statusCode).send(errorBody(error));
    return;
  }
  if (
    error instanceof ZodError ||
    error instanceof SyntaxError ||
    statusCode(error) === 400 ||
    statusCode(error) === 415
  ) {
    const protocolError = new ProtocolError(
      400,
      "invalid-request",
      "request body, query, or JSON framing is invalid",
    );
    void reply.status(400).send(errorBody(protocolError));
    return;
  }
  if (statusCode(error) === 413) {
    const protocolError = new ProtocolError(
      413,
      "request-too-large",
      "request body exceeds 2 MiB",
    );
    void reply.status(413).send(errorBody(protocolError));
    return;
  }
  requestLog(reply, error);
  const protocolError = new ProtocolError(
    500,
    "internal-error",
    "an internal server error occurred",
  );
  void reply.status(500).send(errorBody(protocolError));
}

function healthHandler(pool: Pool, features: readonly string[], bindTeam = true) {
  return async (request: FastifyRequest, reply: FastifyReply) => {
    // Parsed OUTSIDE the try: the catch below turns anything thrown into 503
    // "database unavailable", so a malformed header validated in there would be
    // reported as a dead server. Same substitution this branch is fixing on the
    // client, one layer down.
    const teamId = !bindTeam || request.headers["agmsg-team-id"] === undefined
      ? undefined
      : requestedTeamId(request);
    try {
      // The team header is OPTIONAL here, and only here.
      //
      // /v1/health answers two different questions. "Is this server up" is asked
      // before any team exists — by an operator checking an endpoint, by a
      // probe, by a client that has not connected yet — and requiring a team
      // would make that unanswerable. "Am I still bound to the team I think I
      // am" is asked by a configured client, which always has one to send.
      //
      // So: echo the team back when asked about one, and stay answerable when
      // not. A client that sends the header and gets no team_id treats that as a
      // disagreement rather than as consent, which is what makes the optional
      // side safe — the check lives on the side that knows what it expects.
      // The team comes back from the DB, never from the header we were handed.
      // Returning the caller's own value would let it compare its value with
      // itself and read that as agreement — true even for a team this server has
      // never had. health() reads the row and omits team_id when there is none,
      // staying 200 — this route is also how "is the server up" is asked, and a
      // 404 would be indistinguishable from "no such route".
      return await health(pool, teamId, features);
    } catch (error) {
      // Narrowed on purpose: this response claims the DATABASE is
      // unreachable, so only a DatabaseUnavailableError -- thrown solely when
      // pool.connect() itself failed -- may produce it. Anything else (a
      // routing bug, a validation failure, a query-level error after a
      // connection was already established) is a different problem and must
      // not be reported as the database being down; rethrowing lets the
      // plugin's own error handler classify and log it instead.
      if (!(error instanceof DatabaseUnavailableError)) throw error;
      requestLog(reply, error);
      return reply.status(503).send({
        status: "unavailable",
        protocol: { supported_versions: [1] },
        database: "unavailable",
      });
    }
  };
}

function requestLog(reply: { log: { error: (value: unknown) => void } }, error: unknown) {
  // Log a safe, structured record rather than the raw Error: when the plugin is
  // embedded in another host, that host's logger may not redact, so the plugin
  // must not hand it an object that could carry sensitive fields. The class name
  // is enough to correlate an internal-error 500 with its cause in the source.
  reply.log.error({
    event: "internal-error",
    error_name: error instanceof Error ? error.name : typeof error,
  });
}

function statusCode(error: unknown): number | undefined {
  if (typeof error !== "object" || error === null || !("statusCode" in error)) {
    return undefined;
  }
  return typeof error.statusCode === "number" ? error.statusCode : undefined;
}
