import type { FastifyInstance, FastifyReply, FastifyRequest } from "fastify";
import type { Pool } from "pg";
import { z } from "zod";
import type { Config } from "../config.js";
import { removeDevice } from "./device-removal.js";
import { userCodeDigestOf } from "./codes.js";
import {
  AdmissionError, decideGrant, findPendingGrant, issueGrant,
  listTeams, pollToken,
} from "./device-flow.js";
import { DEVICE_LIMITS, FixedWindowCounter } from "./limits.js";
import {
  accountOfSession, createSession, ensureOwnerAccount, readCookie, secretsMatch,
  SESSION_COOKIE, sessionCookie,
} from "./owner.js";
import {
  PAGE_HEADERS, codeEntryPage, decisionPage, messagePage, signInPage,
} from "./page.js";
import { authenticateBearer, issueNonce, issueToken, verifyGrantAddSignature } from "./token.js";

// Routes that exist only in the accounts profile, at the origin:
//   POST /v1/device/code, /v1/device/token, /v1/token, /v1/token/nonce  (the machine)
//   GET  /approve, POST /approve/signin, /approve/decision, /v1/device/approve (the owner)
//   GET  /v1/devices                                            (a device, by Bearer)
// /t/<secret>/..., POST /v1/devices and POST /v1/device/activate are removed:
// a device is bound with its keys at approval and never gets a path secret.
// The machine-facing bodies are strict: an unknown field is a 400, never dropped.

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu);
const age1Recipient = /^age1[0-9a-z]{58}$/u;
// 32 raw bytes, base64url with no padding: 43 characters.
const ed25519Base64url = /^[A-Za-z0-9_-]{43}$/u;

const codeBody = z.object({
  client_id: z.string().min(1).max(128),
  scope: z.enum(["login"]).default("login"),
  // The machine's own label. Rendered to the owner as a claim, so nothing that
  // could fake page copy: no control characters, no edge whitespace, NFC only.
  machine_name: z.string().min(1).max(128).refine(
    (name) => name === name.trim() && !/[\u0000-\u001f\u007f]/u.test(name) && name === name.normalize("NFC"),
  ),
  client_version: z.string().max(64).optional(),
  // What kind of agent this is (claude-code, codex, ...). Shown in the device list.
  device_type: z.string().min(1).max(64).regex(/^[A-Za-z0-9._-]+$/u).optional(),
  // The age X25519 recipient and the Ed25519 signing public key. Required: a
  // device row never exists without both (closes the old "empty key slot").
  device_recipient: z.string().regex(age1Recipient),
  device_sign_key: z.string().regex(ed25519Base64url),
  // The team the machine wants to join. Fixed here and not changeable at
  // approval; omitted when the owner should choose. team_ids is the same
  // thing as a list (the contract's own shape); only its first entry is used
  // today, since a device's grants are the whole org regardless (the current
  // re-plan) and this server has nowhere else to put a second one yet.
  team_id: uuid.optional(),
  team_ids: z.array(uuid).min(1).optional(),
  // Ids of the environment markers that matched on the machine: ids only, never
  // values. At most 8, unique; the server stores them and does not interpret them.
  env_markers: z.array(z.string().regex(/^[a-z][a-z0-9-]{0,31}$/u)).max(8)
    .refine((ids) => new Set(ids).size === ids.length).optional(),
}).strict();

// Grant-add: an already-approved device asks for (today, a no-op) grants on
// more teams, proving itself with its own signature instead of sending keys
// again. Same /v1/device/code endpoint, distinguished by carrying device_id.
const grantAddBody = z.object({
  client_id: z.string().min(1).max(128),
  device_id: z.string().min(1).max(128),
  nonce: z.string().min(1).max(256),
  audience: z.string().min(1).max(512),
  team_ids: z.array(uuid).min(1),
  sig: z.string().min(1).max(256),
}).strict();

const tokenBody = z.object({
  device_code: z.string().min(1).max(512),
  client_id: z.string().min(1).max(128),
}).strict();

const nonceBody = z.object({
  device_id: z.string().min(1).max(128),
}).strict();

const tokenIssueBody = z.object({
  device_id: z.string().min(1).max(128),
  nonce: z.string().min(1).max(256),
  audience: z.string().min(1).max(512),
  sig: z.string().min(1).max(256),
}).strict();

const approveBody = z.object({
  user_code: z.string().min(1).max(64),
  decision: z.enum(["approve", "deny"]),
  team_id: uuid.optional(),
}).strict();

function bearer(request: FastifyRequest): string | null {
  const header = request.headers.authorization;
  return header?.startsWith("Bearer ") ? header.slice("Bearer ".length) : null;
}

function noStore(reply: FastifyReply): void {
  void reply.header("cache-control", "no-store").header("pragma", "no-cache");
}

export async function registerDeviceRoutes(
  app: FastifyInstance,
  options: { pool: Pool; config: Config },
): Promise<void> {
  const { pool, config } = options;
  const accountId = await ensureOwnerAccount(pool);
  const publicUrl = config.publicUrl ?? "";
  const secureCookie = publicUrl.startsWith("https:");
  const ownerSecret = config.ownerSecret ?? "";

  const issueLimiter = new FixedWindowCounter();
  const signInLimiter = new FixedWindowCounter();
  const actionLimiter = new FixedWindowCounter();
  const attemptLimiter = new FixedWindowCounter();
  const tokenLimiter = new FixedWindowCounter();
  const unknownCodeLimiter = new FixedWindowCounter();
  const tokenIssueLimiter = new FixedWindowCounter();
  const sweeper = setInterval(() => {
    const now = Date.now();
    for (const limiter of [
      issueLimiter, signInLimiter, actionLimiter, attemptLimiter, tokenLimiter,
      unknownCodeLimiter, tokenIssueLimiter,
    ]) limiter.sweep(now);
  }, 10 * 60 * 1000);
  sweeper.unref();
  app.addHook("onClose", async () => { clearInterval(sweeper); });

  // The approval page posts forms; JSON is already parsed by Fastify.
  app.addContentTypeParser(
    "application/x-www-form-urlencoded",
    { parseAs: "string" },
    (_request, body, done) => {
      done(null, Object.fromEntries(new URLSearchParams(typeof body === "string" ? body : body.toString("utf8"))));
    },
  );

  // ---- the machine ----------------------------------------------------

  app.post("/v1/device/code", async (request, reply) => {
    noStore(reply);
    const raw = request.body as Record<string, unknown> | undefined;
    // A grant-add request (an already-approved device asking for more teams)
    // carries device_id instead of machine_name/keys: checked first, since it
    // is a different shape entirely, not a malformed version of the other one.
    if (raw && typeof raw === "object" && raw.device_id !== undefined) {
      const grantAdd = grantAddBody.safeParse(raw);
      if (!grantAdd.success) return reply.status(400).send({ error: "bad_request" });
      if (!config.deviceClientIds.includes(grantAdd.data.client_id)) {
        return reply.status(400).send({ error: "invalid_client" });
      }
      if (!tokenIssueLimiter.hit(`grant-add:${request.ip}`, DEVICE_LIMITS.tokenIssuesPerAddressPerHour, Date.now())) {
        return reply.status(429).send({ error: "slow_down" });
      }
      const verified = await verifyGrantAddSignature(pool, {
        deviceId: grantAdd.data.device_id, nonce: grantAdd.data.nonce, sig: grantAdd.data.sig,
        audience: grantAdd.data.audience, teamIds: grantAdd.data.team_ids, expectedAudience: publicUrl,
      });
      if (!verified) return reply.status(401).send({ error: "unauthenticated" });
      // grantAdd.data.device_id is UUID-shaped once verifyGrantAddSignature
      // accepted it (the same check gates the devices row lookup above), so
      // this query cannot repeat the 22P02 crash.
      const existing = await pool.query<{ name: string; device_type: string }>(
        `SELECT name, device_type FROM devices WHERE device_id = $1`, [grantAdd.data.device_id],
      );
      const device = existing.rows[0];
      if (!device) return reply.status(401).send({ error: "unauthenticated" });
      const issued = await issueGrant(pool, {
        clientId: grantAdd.data.client_id, machineName: device.name, deviceType: device.device_type,
        teamId: grantAdd.data.team_ids[0] ?? null, envMarkers: [],
        deviceRecipient: null, deviceSignKey: null, existingDeviceId: grantAdd.data.device_id,
      });
      const verificationUri = `${publicUrl}/approve`;
      return reply.status(200).send({
        device_code: issued.material.deviceCode, user_code: issued.material.userCode,
        verification_uri: verificationUri, expires_in: issued.expiresIn, interval: issued.interval,
      });
    }
    // Missing keys get their own named refusal (the contract's
    // device_keys_required), distinct from a malformed body: an old client
    // needs the "update agmsg" message, not a bare 400.
    if (raw && typeof raw === "object" && (raw.device_recipient === undefined || raw.device_sign_key === undefined)) {
      return reply.status(400).send({
        error: "device_keys_required",
        message: "this agmsg needs updating to reach this server: run npx agmsg@latest install --update, then agmsg cloud",
      });
    }
    const body = codeBody.safeParse(request.body);
    if (!body.success) return reply.status(400).send({ error: "bad_request" });
    if (!config.deviceClientIds.includes(body.data.client_id)) {
      return reply.status(400).send({ error: "invalid_client" });
    }
    if (!issueLimiter.hit(`ip:${request.ip}`, DEVICE_LIMITS.issuePerAddressPerHour, Date.now())) {
      return reply.status(429).send({ error: "slow_down" });
    }
    let issued;
    try {
      issued = await issueGrant(pool, {
        clientId: body.data.client_id,
        machineName: body.data.machine_name,
        deviceType: body.data.device_type ?? "unknown",
        teamId: body.data.team_id ?? body.data.team_ids?.[0] ?? null,
        envMarkers: body.data.env_markers ?? [],
        deviceRecipient: body.data.device_recipient,
        deviceSignKey: body.data.device_sign_key,
      });
    } catch (error) {
      if (error instanceof AdmissionError) {
        return reply.status(503).send({ error: "temporarily_unavailable" });
      }
      throw error;
    }
    const verificationUri = `${publicUrl}/approve`;
    // verification_uri_complete is optional in the shared contract; this profile
    // does not offer one yet, so the owner always types the code shown on the machine.
    return reply.status(200).send({
      device_code: issued.material.deviceCode,
      user_code: issued.material.userCode,
      verification_uri: verificationUri,
      expires_in: issued.expiresIn,
      interval: issued.interval,
    });
  });

  app.post("/v1/device/token", async (request, reply) => {
    noStore(reply);
    const body = tokenBody.safeParse(request.body);
    if (!body.success) return reply.status(400).send({ error: "bad_request" });
    const now = Date.now();
    if (!tokenLimiter.hit(`tok:${request.ip}`, DEVICE_LIMITS.tokenPollsPerAddressPerHour, now) ||
        unknownCodeLimiter.over(`unk:${request.ip}`, DEVICE_LIMITS.unknownDeviceCodesPerAddressPerHour, now)) {
      return reply.status(429).send({ error: "slow_down" });
    }
    const result = await pollToken(pool, {
      deviceCode: body.data.device_code, clientId: body.data.client_id, accountId,
    }, config.limits.devices);
    if ("unknown" in result) {
      unknownCodeLimiter.hit(`unk:${request.ip}`, DEVICE_LIMITS.unknownDeviceCodesPerAddressPerHour, now);
    }
    switch (result.status) {
      case "slow_down":
        return reply.status(400).send({ error: "slow_down", interval: result.interval });
      case "limit_reached":
        // The stated refusal, in this endpoint's flat error shape: the limit and
        // its value are named. 403 like every limit-reached; the grant is not
        // consumed, so a later poll succeeds once a device is removed.
        return reply.status(403).send({
          error: "limit-reached", limit: "devices", value: result.value.toString(),
        });
      case "ready":
        // No credential here: the machine takes {device_id, nonce} to POST
        // /v1/token, signed by the key it already sent at /v1/device/code.
        // team_ids names the team(s) this approval granted (the team the owner
        // chose; the added team for a grant-add) -- optional in the shared
        // contract, since another profile may not have one to report yet, but
        // this server always knows it.
        return reply.status(200).send({ device_id: result.deviceId, nonce: result.nonce, team_ids: [result.teamId] });
      default:
        return reply.status(400).send({ error: result.status });
    }
  });

  // A cold-start nonce. Answers any device id, known or not, with the same
  // shape: looking the device up here would be an existence oracle. An unknown
  // or wrong device simply never produces a verifying signature at /v1/token.
  app.post("/v1/token/nonce", async (request, reply) => {
    noStore(reply);
    const body = nonceBody.safeParse(request.body);
    if (!body.success) return reply.status(400).send({ error: "bad_request" });
    if (!tokenIssueLimiter.hit(`nonce:${request.ip}`, DEVICE_LIMITS.tokenIssuesPerAddressPerHour, Date.now())) {
      return reply.status(429).send({ error: "slow_down" });
    }
    const issued = await issueNonce(pool, body.data.device_id);
    return reply.status(200).send({ nonce: issued.nonce, expires_in: issued.expiresIn });
  });

  app.post("/v1/token", async (request, reply) => {
    noStore(reply);
    const body = tokenIssueBody.safeParse(request.body);
    if (!body.success) return reply.status(400).send({ error: "bad_request" });
    if (!tokenIssueLimiter.hit(`token:${request.ip}`, DEVICE_LIMITS.tokenIssuesPerAddressPerHour, Date.now())) {
      return reply.status(429).send({ error: "slow_down" });
    }
    const result = await issueToken(pool, {
      deviceId: body.data.device_id, nonce: body.data.nonce, sig: body.data.sig,
      audience: body.data.audience, expectedAudience: publicUrl,
    });
    if (!result.ok) {
      // Before the signature verifies, every refusal but audience_mismatch
      // (which is about the request, not a device) is the one identical
      // unauthenticated body. Only device_revoked and device_expired, which
      // can only be reached once the signature itself verifies, say more.
      if (result.reason === "audience_mismatch") {
        return reply.status(401).send({ error: result.reason, expected_audience: result.expectedAudience });
      }
      return reply.status(401).send({ error: result.reason });
    }
    return reply.status(200).send({
      access_token: result.token, expires_in: result.expiresIn, expires_at: result.expiresAt,
    });
  });

  // A device lists the live devices of its own team, by Bearer alone: the
  // team is the caller's own home team (the one it was approved into), not a
  // header -- the contract calls this with no Agmsg-Team-ID at all.
  app.get("/v1/devices", async (request, reply) => {
    noStore(reply);
    const token = bearer(request);
    if (!token) return reply.status(401).send({ error: "unauthenticated" });
    const auth = await authenticateBearer(pool, token);
    if (!auth.ok) {
      if (auth.reason === "token_expired") {
        const nonce = await issueNonce(pool, auth.deviceId);
        return reply.status(401).send({ error: { code: "token_expired", details: { nonce: nonce.nonce } } });
      }
      return reply.status(401).send({ error: "unauthenticated" });
    }
    const home = await pool.query<{ team_id: string }>(
      `SELECT team_id FROM devices WHERE device_id = $1`, [auth.deviceId],
    );
    const teamId = home.rows[0]?.team_id;
    if (!teamId) return reply.status(401).send({ error: "unauthenticated" });
    const { rows } = await pool.query<{
      device_id: string; name: string; device_type: string; created_at: Date; last_fetch_at: Date | null;
      device_pubkey: string | null;
    }>(
      `SELECT device_id, name, device_type, created_at, last_fetch_at, device_pubkey FROM devices
        WHERE team_id = $1 AND revoked_at IS NULL AND activated_at IS NOT NULL
        ORDER BY created_at, device_id`,
      [teamId],
    );
    return reply.status(200).send({
      devices: rows.map((row) => ({
        id: row.device_id,
        devicePubkey: row.device_pubkey,
        label: row.name,
        createdAt: row.created_at.toISOString(),
        thisMachine: row.device_id === auth.deviceId,
        type: row.device_type,
        lastFetchAt: row.last_fetch_at ? row.last_fetch_at.toISOString() : null,
      })),
    });
  });

  // Removed in the token contract: the activation step, and the slot-filler
  // for a key that is now bound at approval. Not registered at all (rather
  // than a stub that answers 404) -- default-deny (auth-class.ts) already
  // answers 404 for any route with no declared class, and a route that is
  // both registered and absent from the class table would fail the server's
  // own startup consistency check.

  // ---- the owner ------------------------------------------------------

  const ownerOf = async (request: FastifyRequest): Promise<string | null> =>
    accountOfSession(pool, readCookie(request.headers.cookie, SESSION_COOKIE));

  // A cookie-authenticated POST must come from the page itself: SameSite=Strict
  // keeps the cookie off cross-site requests, and the Origin check refuses the
  // rest (including a non-browser caller that has no Origin).
  const sameOrigin = (request: FastifyRequest): boolean => request.headers.origin === publicUrl;

  const sendPage = (reply: FastifyReply, status: number, html: string) =>
    reply.status(status).headers(PAGE_HEADERS).send(html);

  app.get("/approve", async (request, reply) => {
    if (!actionLimiter.hit(`act:${request.ip}`, DEVICE_LIMITS.actionsPerAddressPerHour, Date.now())) {
      return sendPage(reply, 429, messagePage("Slow down", "Too many requests. Try again later."));
    }
    const query = z.object({ user_code: z.string().max(64).optional() }).safeParse(request.query);
    const userCode = query.success ? (query.data.user_code ?? "") : "";
    if (!(await ownerOf(request))) return sendPage(reply, 200, signInPage(userCode, false));
    if (userCode === "") return sendPage(reply, 200, codeEntryPage(null));
    if (!attemptLimiter.hit(`code:${request.ip}`, DEVICE_LIMITS.codeAttemptsPerAddressPerHour, Date.now())) {
      return sendPage(reply, 429, messagePage("Slow down", "Too many codes entered. Try again later."));
    }
    const digest = userCodeDigestOf(userCode);
    const grant = digest ? await findPendingGrant(pool, digest) : null;
    if (!grant) return sendPage(reply, 404, codeEntryPage("That code is not valid or has expired."));
    return sendPage(reply, 200, decisionPage({
      userCode, clientId: grant.clientId, machineName: grant.machineName,
      teamId: grant.teamId, teams: grant.teamId === null ? await listTeams(pool) : [],
    }));
  });

  app.post("/approve/signin", async (request, reply) => {
    const form = (request.body ?? {}) as Record<string, unknown>;
    const userCode = typeof form.user_code === "string" ? form.user_code.slice(0, 64) : "";
    if (!signInLimiter.hit(`in:${request.ip}`, DEVICE_LIMITS.signInPerAddressPerHour, Date.now())) {
      return sendPage(reply, 429, messagePage("Slow down", "Too many sign-in attempts. Try again later."));
    }
    const given = typeof form.secret === "string" ? form.secret.slice(0, 512) : "";
    if (!secretsMatch(given, ownerSecret)) {
      return sendPage(reply, 401, signInPage(userCode, true));
    }
    const value = await createSession(pool, accountId);
    const target = userCode === "" ? "/approve" : `/approve?user_code=${encodeURIComponent(userCode)}`;
    return reply.status(303).header("set-cookie", sessionCookie(value, secureCookie))
      .header("location", target).header("cache-control", "no-store").send();
  });

  // The decision itself, shared by the page form and the JSON route.
  async function decide(
    request: FastifyRequest,
    input: { userCode: string; decision: "approve" | "deny"; teamId: string | null },
  ): Promise<{ status: number; reason: string | null }> {
    if (!sameOrigin(request)) return { status: 403, reason: "forbidden" };
    if (!(await ownerOf(request))) return { status: 401, reason: "unauthenticated" };
    if (!actionLimiter.hit(`act:${request.ip}`, DEVICE_LIMITS.actionsPerAddressPerHour, Date.now()) ||
        !attemptLimiter.hit(`code:${request.ip}`, DEVICE_LIMITS.codeAttemptsPerAddressPerHour, Date.now())) {
      return { status: 429, reason: "slow_down" };
    }
    const digest = userCodeDigestOf(input.userCode);
    if (!digest) return { status: 404, reason: "not_found" };
    const result = await decideGrant(pool, {
      userCodeDigest: digest, decision: input.decision, teamId: input.teamId,
    });
    if (result.ok) return { status: 200, reason: null };
    return { status: result.reason === "not_found" ? 404 : 409, reason: result.reason };
  }

  app.post("/approve/decision", async (request, reply) => {
    const form = (request.body ?? {}) as Record<string, unknown>;
    const parsed = approveBody.safeParse({
      user_code: form.user_code,
      decision: form.decision,
      ...(typeof form.team_id === "string" && form.team_id !== "" ? { team_id: form.team_id } : {}),
    });
    if (!parsed.success) return sendPage(reply, 400, messagePage("Not understood", "The form was incomplete."));
    const outcome = await decide(request, {
      userCode: parsed.data.user_code, decision: parsed.data.decision, teamId: parsed.data.team_id ?? null,
    });
    if (outcome.status === 200) {
      return sendPage(reply, 200, messagePage(
        parsed.data.decision === "approve" ? "Approved" : "Denied",
        parsed.data.decision === "approve" ? "You can return to the device." : "The device was refused.",
      ));
    }
    return sendPage(reply, outcome.status, messagePage("Not done", `The request was refused (${outcome.reason}).`));
  });

  // The owner removes a device (step 1, see device-removal.ts). The secret stops
  // at once with the same answer as an unknown one; unknown, already removed and
  // not-ours are all 404. No body is accepted beyond an empty object.
  app.delete("/v1/devices/:id", async (request, reply) => {
    noStore(reply);
    if (!sameOrigin(request)) return reply.status(403).send({ error: "forbidden" });
    if (!(await ownerOf(request))) return reply.status(401).send({ error: "unauthenticated" });
    if (!actionLimiter.hit(`act:${request.ip}`, DEVICE_LIMITS.actionsPerAddressPerHour, Date.now())) {
      return reply.status(429).send({ error: "slow_down" });
    }
    if (!z.object({}).strict().safeParse(request.body ?? {}).success) {
      return reply.status(400).send({ error: "bad_request" });
    }
    const id = uuid.safeParse((request.params as { id?: string }).id);
    if (!id.success) return reply.status(404).send({ error: "not_found" });
    const removed = await removeDevice(pool, id.data);
    return removed.ok ? reply.status(204).send() : reply.status(404).send({ error: "not_found" });
  });

  app.post("/v1/device/approve", async (request, reply) => {
    noStore(reply);
    const body = approveBody.safeParse(request.body);
    if (!body.success) return reply.status(400).send({ error: "bad_request" });
    const outcome = await decide(request, {
      userCode: body.data.user_code, decision: body.data.decision, teamId: body.data.team_id ?? null,
    });
    return outcome.status === 200
      ? reply.status(200).send({ ok: true })
      : reply.status(outcome.status).send({ error: outcome.reason });
  });
}
