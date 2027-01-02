#!/usr/bin/env python3
"""Minimal mock of the remote sync endpoints, for bats tests exercising
scripts/remote.sh without a real server. Not part of the shipped product --
test-only.

Covers /v1/connect, /v1/capabilities, /v1/members, /v1/messages and
/v1/read-state/sync. No credential is issued or checked anywhere: reaching the
server is the permission, the same as the real one (docs/design/remote-sync.md).
"""
import hashlib
import base64
import json
import os
import re
import socket
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import TCPServer, ThreadingMixIn

# MOCK_RESPONSE_DELAY=<seconds>: every non-test request is answered that long after it arrives.
RESPONSE_DELAY = float(os.environ.get("MOCK_RESPONSE_DELAY", "0") or 0)
PULL_MIXED = os.environ.get("MOCK_PULL_MIXED") == "1"
PULL_AGE = os.environ.get("MOCK_PULL_AGE") == "1"
PULL_AGE_ENVELOPE_FILE = os.environ.get("MOCK_PULL_AGE_ENVELOPE_FILE", "")
CONNECT_CIPHERS = (["none"] if os.environ.get("MOCK_CONNECT_NO_AGE") == "1"
                   else ["none", "age-v1"])
# The name /v1/connect answers with. Empty means "echo back what was asked
# for", which is the real server's behaviour and what every other case wants.
CONNECT_TEAM_NAME = os.environ.get("MOCK_CONNECT_TEAM_NAME", "")

# Force /v1/connect to answer with a given HTTP status. Only a test that needs
# the client's non-200 branch sets this; everything else leaves it unset and
# gets the normal handler. Owning the status here is what makes such a test
# hermetic -- the alternative, pointing the client at a port nobody is listening
# on, depends on a port being free, which no test owns.
CONNECT_STATUS = os.environ.get("MOCK_CONNECT_STATUS", "")
# Paired with CONNECT_STATUS: the server's own sentence, for a test of the
# client's "show the server's sentence, not just the status" behavior. Empty
# keeps the bare {"error":{"code":"forced-by-fixture"}} body as before.
CONNECT_MESSAGE = os.environ.get("MOCK_CONNECT_MESSAGE", "")
CONNECT_CODE = os.environ.get("MOCK_CONNECT_CODE", "forced-by-fixture")

# What the server DECLARES this team uses, as distinct from CONNECT_CIPHERS
# above, which is what it would accept. Empty means "no machine has declared
# it" and is sent as JSON null — the state a team connected by an older client
# is in, and the one `pull` must not read as "unencrypted".
TEAM_CIPHER_PROFILE = os.environ.get("MOCK_TEAM_CIPHER_PROFILE", "age-v1")

# Origin-level features the unauthenticated /v1/health lists. Empty means the
# field is absent altogether, the answer a server without any gives.
FEATURES = [f for f in os.environ.get("MOCK_FEATURES", "").split(",") if f]
# Team-level features the capability snapshot (/v1/connect's own response,
# and /v1/capabilities) lists. Separate from FEATURES above: a real server's
# team features are not the same list as its origin features (roster-snapshot
# has no origin-level counterpart at all), so one test setting one must never
# move the other.
TEAM_FEATURES = [f for f in os.environ.get("MOCK_TEAM_FEATURES", "").split(",") if f]
# Answer POST /v1/roster-snapshot with this HTTP status instead of storing the
# snapshot -- a connect that wrote one must report it rather than fail, and
# this is how a test makes that write fail without a real storage backend.
ROSTER_SNAPSHOT_WRITE_STATUS = os.environ.get("MOCK_ROSTER_SNAPSHOT_WRITE_STATUS", "")
# The error code of that answer (a hosted server that keeps encrypted teams only answers a plain
# team's snapshot with 403 e2ee_required).
ROSTER_SNAPSHOT_WRITE_CODE = os.environ.get("MOCK_ROSTER_SNAPSHOT_WRITE_CODE") or "server-error"
# The one roster snapshot this mock holds, team_id -> {"sequence", "epoch", "blob"}.
ROSTER_SNAPSHOTS: dict = {}
# Device approval: how many token polls answer "authorization_pending" before
# the approval arrives, and an optional terminal error to answer with instead.
DEVICE_PENDING = int(os.environ.get("MOCK_DEVICE_PENDING", "0") or 0)
DEVICE_INTERVAL = int(os.environ.get("MOCK_DEVICE_INTERVAL", "0") or 0)
DEVICE_ERROR = os.environ.get("MOCK_DEVICE_ERROR", "")
# MOCK_VERIFICATION_URI_COMPLETE=<url>: sent as-is on /v1/device/code, to test the client's
# same-origin check against both a matching and a mismatched link.
VERIFICATION_URI_COMPLETE = os.environ.get("MOCK_VERIFICATION_URI_COMPLETE", "")
# MOCK_DATA_PLANE_URL=<url>: sent on /v1/device/code and /v1/device/token
# (agmsg cloud's api/sync host split). Empty means a single-origin server.
DATA_PLANE_URL = os.environ.get("MOCK_DATA_PLANE_URL", "")
# MOCK_ROLE=api|sync: the two-origin split's own host, each answering only its own
# routes with a bare 404 (no agmsg-protocol-version header, like a real ALB fixed
# response for an unknown path) on everything else. Empty is the single-origin
# fixture, answering every route, unchanged.
ROLE = os.environ.get("MOCK_ROLE", "")
API_ROLE_PREFIXES = ("/v1/health", "/v1/edge/", "/v1/device/", "/approve", "/v1/token", "/v1/devices", "/v1/account/", "/_test/")
SYNC_ROLE_PREFIXES = ("/v1/health", "/v1/connect", "/v1/teams", "/v1/messages", "/v1/members",
                      "/v1/read-state", "/v1/roster-snapshot", "/v1/token", "/v1/keys",
                      "/v1/capabilities", "/_test/")
# The team the token answer names, as the reference server does for an approval
# bound to one team. Either may be left empty to send one without the other.
# A server that keeps one live device per name: a second token for a name it has
# already issued one for is refused, as the reference server does.
# Key escrow, as the reference server does it: a device registers an age
# recipient, a team's epoch keys are stored, and a bundle of every retained epoch
# is sealed to the asking device's recipient with the real age tool.
ESCROW = {"device_pubkey": "", "epochs": [], "registrations": 0, "epoch_posts": 0, "bundle_gets": 0, "health_gets": 0}
# The account key (interface note C2-C4, C3 body v2). Set by POST /_test/account-set:
#   {"account_pub","version","devices":[{device_id,recipient,state}],"change_after":n,"devices_next":[...]}
# The first `change_after` v2 registrations are answered 409 devices_changed and the device list
# then becomes devices_next. Recorded v2 bodies are read at GET /_test/account-posts.
ACCOUNT = {"set": False, "account_pub": "", "version": 1, "devices": [], "change_after": 0, "devices_next": [], "posts": [], "refuse": "", "read": "", "covers_less": 0, "fail_reads": 0, "bundle_fail": False, "bundle_corrupt": False}
# MOCK_HEALTH_FAIL_AFTER=<n>: every curl health probe after the n-th is a 503.
HEALTH_FAIL_AFTER = int(os.environ.get("MOCK_HEALTH_FAIL_AFTER", "0") or 0)
# MOCK_SYNC_HEALTH_FAIL_FIRST=<n>: the first n health checks made by the sync code
# (not curl) answer 503, so a configure stops part way the way an outage stops it.
# MOCK_ESCROW_LISTED_HEALTH_CALLS=<n>: key-escrow is listed by the first n health answers only,
# so a test can have a server drop the feature between two reads of its capabilities.
ESCROW_LISTED_HEALTH_CALLS = int(os.environ.get("MOCK_ESCROW_LISTED_HEALTH_CALLS", "-1") or -1)
HEALTH_CALLS = 0
# One kind of cloud team (feature "one-team-kind"). GET /v1/teams/<id>/mode answers
# {"mode": own|default|new, "key_form": old|account|null, "account_key": true|false}; the answer is the same
# for an unregistered team and for another account's team ("new"). Set with
# GET /_test/one-kind?team=<id>&mode=<m>&key_form=<f>&account_key=<true|false>&fail=<status|garbage>
ONE_KIND = {"teams": {}, "account_key": True, "fail": ""}
# GET /_test/health-shape?mode=string|absent|list: how the health answer carries "features" (a string where a list
# belongs; no field at all; the normal list).
HEALTH_SHAPE = "list"


def shaped_health(doc):
    if HEALTH_SHAPE == "string":
        return {**doc, "features": ",".join(doc.get("features", []))}
    if HEALTH_SHAPE == "absent":
        return {k: v for k, v in doc.items() if k != "features"}
    return doc


SYNC_HEALTH_FAIL_FIRST = int(os.environ.get("MOCK_SYNC_HEALTH_FAIL_FIRST", "0") or 0)
# MOCK_ESCROW_EXISTS=samekey_otherrecipient | empty: how a repeat of epoch 1 is answered.
ESCROW_EXISTS = os.environ.get("MOCK_ESCROW_EXISTS", "")
# MOCK_ESCROW_BUNDLE_DIGEST=wrong makes the answer's digest disagree with the bundle.
ESCROW_BUNDLE_DIGEST = os.environ.get("MOCK_ESCROW_BUNDLE_DIGEST", "")
# MOCK_ESCROW_TAMPER=identity swaps a private key in the bundle for another one.
ESCROW_TAMPER = os.environ.get("MOCK_ESCROW_TAMPER", "")
# MOCK_ESCROW_DEVICE_REPLACE=1: every approval is a different device, so a new device key is accepted.
ESCROW_DEVICE_REPLACE = os.environ.get("MOCK_ESCROW_DEVICE_REPLACE") == "1"
# MOCK_ESCROW_PRELOAD_KEY_ID=<id> makes the server already hold another key for epoch 1.
if os.environ.get("MOCK_ESCROW_PRELOAD_KEY_ID"):
    ESCROW["epochs"].append({"epoch": 1, "key_id": os.environ["MOCK_ESCROW_PRELOAD_KEY_ID"],
                             "recipient": "age1" + "q" * 58, "identity": "", "snapshot": {}})


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def snapshot_digest(snapshot):
    return hashlib.sha256(canonical(snapshot).encode("utf-8")).hexdigest()


# Key proof on the code request (rc.11/rc.12): /v1/device/code's issued_at + key_proof, checked only when
# "device-key-proof" is in MOCK_FEATURES, and only on a new-device request (grant-add carries
# neither). MOCK_KEY_PROOF_WINDOW_PAST/_FUTURE default to the real windows (15 min, 60 s).
# Accepted once per (device_sign_key, issued_at); a resend of an already-accepted pair is
# key_proof_reused, so a test can tell "the client re-signed" from "the client resent the same
# body" by whether a second identical post still succeeds.
KEY_PROOF_WINDOW_PAST = int(os.environ.get("MOCK_KEY_PROOF_WINDOW_PAST", str(15 * 60)))
KEY_PROOF_WINDOW_FUTURE = int(os.environ.get("MOCK_KEY_PROOF_WINDOW_FUTURE", "60"))
ACCEPTED_KEY_PROOFS: set = set()
# MOCK_KEY_PROOF_REUSED_COUNT=<n>: the first n otherwise-valid proofs answer key_proof_reused
# instead of succeeding, without being recorded as accepted -- so a test can force the reused
# answer deterministically rather than relying on a real captured-and-replayed request.
KEY_PROOF_REUSED_COUNT = int(os.environ.get("MOCK_KEY_PROOF_REUSED_COUNT", "0") or 0)
KEY_PROOF_REUSED_SO_FAR = {"count": 0}

DEVICE_UNIQUE_NAMES = os.environ.get("MOCK_DEVICE_UNIQUE_NAMES") == "1"
DEVICE_MINTED = set()
DEVICE_TOKEN_TEAM_ID = os.environ.get("MOCK_DEVICE_TOKEN_TEAM_ID", "")
DEVICE_TOKEN_TEAM_NAME = os.environ.get("MOCK_DEVICE_TOKEN_TEAM_NAME", "")
# Optional two-account fixture. Approval reads the account from this file;
# existing devices/tokens remain valid, but cannot access another account's teams.
APPROVAL_ORG_FILE = os.environ.get("MOCK_APPROVAL_ORG_FILE", "")
ORG_DEVICES = {}
TOKEN_ORGS = {}
TOKEN_DEVICES = {}
TOKEN_DEVICE_POSTS = {}
TEAM_ORGS = {}
if APPROVAL_ORG_FILE:
    TEAM_ORGS[os.environ.get("MOCK_PULL_TEAM_ID", "018f3f7e-2222-7000-8000-000000000002")] = "org-2"
# A status every request under a capability prefix (/t/<secret>/...) answers with:
# the data side refusing an address, while the routes on the origin keep working.
DATA_STATUS = os.environ.get("MOCK_DATA_STATUS", "")
# GET /_test/data-status?...&tokens=current: the status answers only the tokens issued so far, so a
# device approved afterwards (a new token) is answered normally. None: every bearer request.
DATA_STATUS_TOKENS = None
# "text": the data-side refusal is plain text, not JSON (a gateway or proxy page).
DATA_BODY = os.environ.get("MOCK_DATA_BODY", "")
# A status /v1/device/activate answers with instead of activating (empty: activate).
DEVICE_ACTIVATE_STATUS = os.environ.get("MOCK_DEVICE_ACTIVATE_STATUS", "")
# A limit refusal on one route: MOCK_LIMIT_ROUTE names it (device-code, device-token,
# device-activate, devices, key-epochs, key-bundle), MOCK_LIMIT_MESSAGE is the text the
# server states, MOCK_LIMIT_SHAPE "flat" sends it as {"error": code, "message": text} (the cloud's shape)
# instead of {"error": {"code", "message"}}. Always HTTP 403, code over_machines_cap.
LIMIT_ROUTE = os.environ.get("MOCK_LIMIT_ROUTE", "")
LIMIT_MESSAGE = os.environ.get("MOCK_LIMIT_MESSAGE", "")
LIMIT_SHAPE = os.environ.get("MOCK_LIMIT_SHAPE", "")
LIMIT_ROUTES = {"/v1/device/code": "device-code", "/v1/device/token": "device-token",
                "/v1/device/activate": "device-activate", "/v1/devices": "devices",
                "/v1/keys/epochs": "key-epochs", "/v1/keys/bundle": "key-bundle"}
# A rate limit: MOCK_RATE_LIMIT_PATHS lists routes (comma separated, as the server sees them, e.g.
# /v1/health,/v1/device/code,/v1/device/token); the first MOCK_RATE_LIMIT_FIRST requests to each
# (0 = every one) answer 429 in the shape the server contract fixes: Retry-After, the agmsg JSON body
# {"error":"rate_limited","retry_after_s":N} and the protocol header. MOCK_RATE_LIMIT_RETRY_AFTER is N
# (default 1). MOCK_RATE_LIMIT_BARE=1 sends an edge's bare 429 instead: a text body, no protocol header.
RATE_LIMIT_PATHS = [p for p in os.environ.get("MOCK_RATE_LIMIT_PATHS", "").split(",") if p]
RATE_LIMIT_FIRST = int(os.environ.get("MOCK_RATE_LIMIT_FIRST", "0") or 0)
RATE_LIMIT_RETRY_AFTER = os.environ.get("MOCK_RATE_LIMIT_RETRY_AFTER", "1")
RATE_LIMIT_BARE = os.environ.get("MOCK_RATE_LIMIT_BARE") == "1"
# MOCK_RATE_LIMIT_HEADER_ONLY=1: the cloud's device-code over-limit shape, {"error":"slow_down"} plus the
# Retry-After header and no retry_after_s. MOCK_RATE_LIMIT_NO_WAIT=1: a bare 429 with no Retry-After at all.
RATE_LIMIT_HEADER_ONLY = os.environ.get("MOCK_RATE_LIMIT_HEADER_ONLY") == "1"
RATE_LIMIT_NO_WAIT = os.environ.get("MOCK_RATE_LIMIT_NO_WAIT") == "1"
# MOCK_RATE_LIMIT_SKIP=N: the first N requests to each listed route pass untouched (a connect that has
# to succeed before a later call is limited).
RATE_LIMIT_SKIP = int(os.environ.get("MOCK_RATE_LIMIT_SKIP", "0") or 0)
RATE_LIMIT_SEEN = {}
# MOCK_FAIL_AFTER="<path>:<n>:<code>[:<k>][,...]": the first n requests to that path pass, the next k (every later one
# when k is left out) answer <code> with an error body (a server that goes away in the middle of a run: a cut at a
# chosen step).
FAIL_AFTER = {}
for _item in [x for x in os.environ.get("MOCK_FAIL_AFTER", "").split(",") if x]:
    _parts = _item.split(":")
    FAIL_AFTER[_parts[0]] = [int(_parts[1]), int(_parts[2]), 0, int(_parts[3]) if len(_parts) > 3 else 1 << 30]
# MOCK_DELAY_AFTER="<path>:<n>:<seconds>[,...]": the first n requests to that path answer at once, every later one
# waits that many seconds first (a slow first page of history).
DELAY_AFTER = {}
for _item in [x for x in os.environ.get("MOCK_DELAY_AFTER", "").split(",") if x]:
    _parts = _item.split(":")
    DELAY_AFTER[_parts[0]] = [int(_parts[1]), float(_parts[2]), 0]
DEVICE_SECRET = "mocksecret0123456789abcdef0123456789abcdef"
# Accounts credential, as the contract pins it: a device is approved with both
# public keys; a signed single-use nonce buys a 15-minute opaque access token.
# Once a device has been approved here, every data route needs a live token.
# MOCK_AUTHZ_EXPIRE_FIRST=1: the first data request with a token answers
# token_expired (with a fresh nonce), then the token works again after a new exchange.
AUTHZ = {"sign_key": "", "device_id": "", "nonces": {}, "tokens": {}, "token_posts": 0, "issued": 0,
         "expired_answers": 0, "bad_signatures": 0, "last_token_body": None, "approved": False,
         "expire_next": os.environ.get("MOCK_AUTHZ_EXPIRE_FIRST") == "1", "epoch_sig_ok": 0, "epoch_sig_bad": 0,
         "last_epoch_sig": ""}
# MOCK_AUTHZ_TOKEN_REFUSAL=device_revoked|device_expired|grant_missing: /v1/token answers it after verifying.
AUTHZ_TOKEN_REFUSAL = os.environ.get("MOCK_AUTHZ_TOKEN_REFUSAL", "")
# GET /_test/revoke-device: the device approved so far is revoked, as a removal or an organization
# reset does: its tokens stop working at once (a data route answers 401 unauthenticated) and
# /v1/token answers device_revoked. A device approved afterwards is not affected.
REVOKED_DEVICES = set()
# GET /_test/token-status?value=<code>: /v1/token/nonce and /v1/token answer that status with no
# body until set back to empty (a failing token exchange, not a refusal).
TOKEN_STATUS = ""
# GET /_test/token-fail-next?count=<n>: the next n /v1/token/nonce requests answer 503 with no body,
# then the exchange works again (a passing failure right after an approval).
TOKEN_FAIL_NEXT = [0]  # a list, so both handlers change it without a global statement
AUTHZ_AUDIENCE = ""

# Device resume (rc.11): proves a sign key the server already approved and
# hands back the device ids it is live under, with no token and no owner
# action. Gated behind the "device-resume" feature like any other; off by
# default so a test that does not ask for it never exercises these routes.
#
# MOCK_RESUME_ORG_ID=<id>: the org_id the already-approved AUTHZ device (set
# at /v1/device/code) resumes under. Default "org-1".
# MOCK_RESUME_DATA_ORIGIN=<origin>: data_origin on that same answer, if any.
# MOCK_RESUME_DEVICES=<id>:<org>[:<data-origin>],...: overrides the whole
# answer with an explicit list, for a test that needs more than one candidate
# (two organizations -- ambiguous -- or two live rows in one organization,
# where the core tries each at the token exchange). A device id in this list
# that is not AUTHZ["device_id"] is a row the server names but whose token
# exchange the core's own signature cannot pass, exactly like a row revoked
# since resume looked it up.
RESUME_NONCES: dict = {}
RESUME_DEVICES_ENV = os.environ.get("MOCK_RESUME_DEVICES", "")
RESUME_FABRICATED_DEVICE_IDS = {item.split(":")[0] for item in RESUME_DEVICES_ENV.split(",") if item}
# MOCK_RESUME_RATE_LIMIT_COUNT=<n>: the first n resume requests (nonce or
# resume, combined) answer 429 with Retry-After, then normal answers resume --
# for the client's retry-not-fallback behaviour.
RESUME_RATE_LIMIT_COUNT = int(os.environ.get("MOCK_RESUME_RATE_LIMIT_COUNT", "0") or 0)
RESUME_RATE_LIMIT_RETRY_AFTER = os.environ.get("MOCK_RESUME_RATE_LIMIT_RETRY_AFTER", "1")
RESUME_RATE_LIMITED_SO_FAR = {"count": 0}

# MOCK_SHARED_DEVICE_FILE=<path>: two independent mock processes (api + sync hosts of
# one agmsg-cloud org) stand in for ONE backend's devices table. Whichever approves a
# device first (or sees a grant-add) writes its public key here; the other process
# reads it in on its next request so a token or grant-add it never saw approved still
# verifies -- same as the real split, where both hosts read one database.
SHARED_DEVICE_FILE = os.environ.get("MOCK_SHARED_DEVICE_FILE", "")


def sync_shared_device():
    if not SHARED_DEVICE_FILE:
        return
    # Read-merge-write every time, not once: team_ids granted on the OTHER process
    # since this one last looked must still be seen (team_ids is extended over
    # several requests -- device/code, then a later grant-add -- unlike the device
    # identity, which is set once and only ever read by the process that was not
    # the one approved).
    try:
        with open(SHARED_DEVICE_FILE) as fh:
            shared = json.load(fh)
    except (OSError, ValueError):
        shared = {}
    if not AUTHZ["approved"] and shared.get("sign_key"):
        AUTHZ["approved"] = True
        AUTHZ["device_id"] = shared.get("device_id", "")
        AUTHZ["sign_key"] = shared.get("sign_key", "")
    if not ESCROW["device_pubkey"] and shared.get("device_pubkey"):
        ESCROW["device_pubkey"] = shared["device_pubkey"]
    GRANTED_TEAM_IDS.update(shared.get("granted_team_ids") or [])
    if AUTHZ["approved"] and AUTHZ["sign_key"]:
        try:
            with open(SHARED_DEVICE_FILE, "w") as fh:
                json.dump({"device_id": AUTHZ["device_id"], "sign_key": AUTHZ["sign_key"],
                           "device_pubkey": ESCROW["device_pubkey"],
                           "granted_team_ids": sorted(GRANTED_TEAM_IDS)}, fh)
        except OSError:
            pass


def b64url_decode(text):
    import base64
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def ed25519_verify(public_key_b64url, message, signature_b64url):
    """Verifies with Node's own crypto: the same primitive the client signs with.

    The key and signature go in the environment, not argv: a base64url key can start with `-`,
    and node would read that as an option."""
    script = (
        "const c=require('crypto');"
        "const spki=Buffer.concat([Buffer.from('302a300506032b6570032100','hex'),Buffer.from(process.env.MOCK_PUB,'base64url')]);"
        "let m='';process.stdin.on('data',d=>m+=d);process.stdin.on('end',()=>{"
        "process.exit(c.verify(null,Buffer.from(m,'binary'),c.createPublicKey({key:spki,format:'der',type:'spki'}),"
        "Buffer.from(process.env.MOCK_SIG,'base64url'))?0:1)});")
    try:
        done = subprocess.run(["node", "-e", script], input=message, capture_output=True, timeout=20,
                              env={**os.environ, "MOCK_PUB": public_key_b64url, "MOCK_SIG": signature_b64url})
        return done.returncode == 0
    except Exception:
        return False

EXPIRED_DEVICE_CODES = set()
# Every device code in here answers /v1/device/token with a definitive "gone" --
# a JSON 404, not expired_token and not a bare transport failure -- simulating a
# grant that was approved and then consumed (or otherwise can no longer be
# collected) while this install was not watching. Armed by /_test/device-gone.
GONE_DEVICE_CODES = set()
POLL_FAIL = {"status": 0, "count": 0}
ISSUED_DEVICE_CODES = []
DEVICE_STATE = {"codes": 0, "polls": 0, "activations": 0, "bad_activations": 0, "failed_activations": 0,
                "last_code_body": None}
# What Agmsg-Team-Mode (if any) rode with the LAST /v1/members GET for each team_id --
# the shell callers outside cmd_connect (reapprove, escrow-sync) read this route, and
# this is how a test tells whether one of them threaded the team's own stored mode
# through rather than sending Agmsg-Team-ID alone.
MEMBERS_TEAM_MODE_SEEN = {}


# POST /v1/connect registers a client-owned team once. No credential is issued
# or returned — reaching the server is the permission. A team_id already
# registered is refused 409 (a uniqueness conflict, like a non-fast-forward).
CONNECT_SERVER_ID = "018f3f7e-3333-7000-8000-000000000001"
# What /v1/health reports as the team. Empty means "echo the requested one",
# which is what a per-team edge does; a test sets it via /_test/health-team= to
# make the server disagree with the client's binding.
HEALTH_TEAM_ID = os.environ.get("MOCK_HEALTH_TEAM_ID", "")
# The Agmsg-Client-Version header of the most recently received request, of
# any method or route. None (not the string "unknown") when a request never
# arrived, or arrived with no such header at all -- distinct from the client
# sending the literal value "unknown", which a test needs to tell apart.
# Read back via GET /_test/last-client-version.
LAST_CLIENT_VERSION = None
REGISTERED_TEAM_IDS = set()
# team_id -> {"team_name": str, "members": [...]}, what /v1/connect was sent.
REGISTERED_TEAMS = {}
# MOCK_PER_TEAM_GRANTS=1: a per-team-grants profile. /v1/connect for a team this
# device was not approved or grant-added for refuses team-not-found; agmsg cloud's
# grants are org-wide and never set this (every team this device's org owns is
# already granted).
PER_TEAM_GRANTS = os.environ.get("MOCK_PER_TEAM_GRANTS") == "1"
# MOCK_KEYS_REQUIRE_GRANT=1: agmsg cloud's rule for a device with an account key. /v1/keys/bundle
# answers 404 not_found for a team the device's approval did not NAME (its team_ids at approval);
# every other route answers as before. An approval that names no team grants none.
KEYS_REQUIRE_GRANT = os.environ.get("MOCK_KEYS_REQUIRE_GRANT") == "1"
GRANTED_TEAM_IDS = set()
# The grants of each device key set. An approval sent with the same keys keeps the device and its
# grants (the server reuses the row); one sent with new keys is a new device with none of them.
DEVICE_GRANTS = {}
KEYS_REFUSAL = {"code": "not_found", "status": 0}
# Armed by GET /_test/drop-next-connect, consumed by the next /v1/connect:
# commit the registration, answer nothing. Armed through a route rather than an
# env var because the registration has to SURVIVE into the retry, and a restart
# to change the env would take it with it.
DROP_NEXT_CONNECT = False
# Armed by GET /_test/fail-next?route=<capabilities|members>: every request to
# that route answers 500 until the server is restarted. Lets a test drive the
# client's "could not read it" branches, which a fixture that always succeeds
# cannot reach.
#
# Sticky, not one-shot: a connected team has a sync engine polling in the
# background, and it would consume a single armed failure before the command
# under test ever issued its request. The test then saw a success it had asked
# to fail. Each test starts its own server, so nothing has to clear this.
FAIL_NEXT = set()
# GET /_test/roster-snapshot-fail-next?count=<n>: the next n GET /v1/roster-snapshot
# requests answer 503, then the route works again. One-shot by count, unlike
# FAIL_NEXT above: this lets a test drive "the first retry after unlock fails,
# the next one heals it" without a sticky failure outliving the one request it
# was armed for.
ROSTER_SNAPSHOT_GET_FAIL_NEXT = [0]


PULL_SERVER_ID = CONNECT_SERVER_ID
ADOPT_CALLS = []
PULL_TEAM_ID = (
    os.environ.get("MOCK_PULL_TEAM_ID")
    or "018f3f7e-2222-7000-8000-000000000002"
)
# Lets a test simulate retention having already cut the early roster-mutation
# history, which a plain replay from here could never reconstruct -- the
# case the roster-snapshot feature's stop-before-write path exists for.
PULL_MIN_AVAILABLE_SEQ = os.environ.get("MOCK_PULL_MIN_AVAILABLE_SEQ") or "0"
PULL_MEMBERS = [
    {"member_id": "018f3f7e-4444-7000-8000-000000000001",
     "name": "member-1", "registrations": []},
]
# cipher "none" carries the message as the base64 of its canonical JSON, which
# is what the client decodes on import.
def _blob(from_agent, to_agent, body, at):
    import base64
    payload = json.dumps({"body": body, "created_at": at,
                          "from_agent": from_agent, "to_agent": to_agent},
                         separators=(",", ":"), sort_keys=True)
    return base64.b64encode(payload.encode()).decode()

def _roster_blob(index):
    import base64
    payload = json.dumps({
        "kind": "member_joined",
        "mutation_id": "018f3f7e-3333-7000-8000-%012d" % (index + 1),
        "member_id": "018f3f7e-4444-7000-8000-%012d" % (index + 1),
        "name": "member-%d" % (index + 1),
        "occurred_at": "2026-01-01T00:00:%02d.000000Z" % index,
    }, separators=(",", ":"))
    return base64.b64encode(payload.encode()).decode()

BASE_PULL_MESSAGES = [
    {"id": "11111111-1111-4111-8111-111111111111", "server_seq": "1",
     "server_received_at": "2026-01-01T00:00:00.000000Z",
     "envelope": {"v": 1, "cipher": "none", "key_id": None,
                  "blob": _blob("alice", "bob", "history one", "2026-01-01T00:00:00.000000Z")}},
    {"id": "22222222-2222-4222-8222-222222222222", "server_seq": "2",
     "server_received_at": "2026-01-02T00:00:00.000000Z",
     "envelope": {"v": 1, "cipher": "none", "key_id": None,
                  "blob": _blob("bob", "alice", "history two", "2026-01-02T00:00:00.000000Z")}},
]

if PULL_AGE:
    age_envelope = (
        json.load(open(PULL_AGE_ENVELOPE_FILE, encoding="utf-8"))
        if PULL_AGE_ENVELOPE_FILE else
        {"v": 1, "cipher": "age-v1", "key_id": "epoch-0",
         "blob": "ZW5jcnlwdGVk"}
    )
    PULL_MESSAGES = [
        {"id": "10000000-0000-4000-8000-000000000001",
         "server_seq": "1",
         "server_received_at": "2026-01-01T00:00:00.000000Z",
         "envelope": {"v": 1, "cipher": "none", "key_id": None,
                      "blob": _roster_blob(0)}},
        {"id": "20000000-0000-4000-8000-000000000001",
         "server_seq": "2",
         "server_received_at": "2026-01-02T00:00:00.000000Z",
         "envelope": age_envelope},
    ]
elif PULL_MIXED:
    PULL_MESSAGES = [
        {"id": "10000000-0000-4000-8000-%012d" % (index + 1),
         "server_seq": str(index + 1),
         "server_received_at": "2026-01-01T00:00:%02d.000000Z" % index,
         "envelope": {"v": 1, "cipher": "none", "key_id": None,
                      "blob": _roster_blob(index)}}
        for index in range(7)
    ] + [
        {"id": "20000000-0000-4000-8000-%012d" % (index + 1),
         "server_seq": str(index + 8),
         "server_received_at": "2026-01-02T00:00:00.000000Z",
         "envelope": {"v": 1, "cipher": "none", "key_id": None,
                      "blob": _blob("member-1", "member-2",
                                    "mixed history %d" % (index + 1),
                                    "2026-01-02T00:00:00.000000Z")}}
        for index in range(73)
    ]
else:
    PULL_MESSAGES = BASE_PULL_MESSAGES
# A history of any size, one wire-shaped message per JSONL line, as
# tests/perf/gen-history.py writes it. It replaces the built-in fixtures so a
# harness can hand this server 17,300 messages without a 17,300-line module.
PULL_FILE = os.environ.get("MOCK_PULL_FILE", "")
if PULL_FILE:
    with open(PULL_FILE, encoding="utf-8") as handle:
        PULL_MESSAGES = [json.loads(line) for line in handle if line.strip()]
PUSHED_MESSAGES = []
# Every POST /v1/read-state/sync body, read back via GET /_test/read-state-posts.
READ_STATE_POSTS = []
# Per (team id, member id): the highest read frontier any client posted, handed back to the next read-state request.
READ_FRONTIERS = {}
# Every request's method and path in arrival order, read back via GET /_test/requests.
REQUEST_LOG = []

# MOCK_PUSH_GATE=<n> (test only): every POST /v1/messages waits until <n> of them are in
# flight at once (or 20 s), so a test can prove its clients really overlapped. The server
# is threaded when it is set; the stores below are touched under STORE_LOCK.
PUSH_GATE = int(os.environ.get("MOCK_PUSH_GATE", "0") or "0")
# GET /_test/push-fail-next?count=<n>&status=<code>&code=<c>&message=<m>: the
# next n POST /v1/messages answer with <code>/{"error":{"code":<c>,
# "message":<m>}} instead of storing anything, then go back to the ordinary
# behaviour -- a real server refusal (over_capacity and the like), in a test
# of the client's actual round trip, not a fixture that hand-writes the
# client's own refusal record. "Space frees up" is simply count running out,
# with no server restart and no re-registration.
PUSH_FAIL_NEXT = [0, 0, "", ""]  # count, status, code, message
# Test only. PUSH_DROP_REPLY[0]: the next N pushes are stored and then the connection is closed with no answer
# (the reply lost on the way). INJECT_ON_PUSH: messages of ANOTHER computer stored just before the next push is
# stored, so they land between the client's last page and its push.
PUSH_DROP_REPLY = [0]
INJECT_ON_PUSH = []
INJECT_COUNTER = [0]


INJECTED_ROSTER = []


def _inject_message(team_id, body, roster=False):
    """Store one message (or, with roster, one roster record) from another computer at the next sequence."""
    INJECT_COUNTER[0] += 1
    payload = json.dumps({"body": body, "created_at": "2026-01-03T00:00:00.000000Z",
                          "from_agent": "carol", "to_agent": "bob"}, separators=(",", ":"))
    if roster:
        record = json.loads(base64.b64decode(_roster_blob(500 + INJECT_COUNTER[0])).decode())
        record["occurred_at"] = "2026-01-03T00:00:00.000000Z"
        payload = json.dumps(record, separators=(",", ":"))
    stored = {
        "id": "550e8400-e29b-41d4-a716-%012d" % (900000 + INJECT_COUNTER[0]),
        "server_seq": str(len(_log_for(team_id)) + 1),
        "server_received_at": "2026-01-03T00:00:00.000000Z",
        "envelope": {"v": 1, "cipher": "none", "key_id": None,
                     "blob": base64.b64encode(payload.encode()).decode()},
    }
    PUSHED_BY_TEAM.setdefault(team_id, []).append(stored)
    PUSHED_INDEX.setdefault(team_id, {})[stored["id"]] = stored
    if roster:
        INJECTED_ROSTER.append(stored["server_seq"])
    return stored
# GET /_test/read-state-delay?seconds=<n>: every POST /v1/read-state/sync is answered n seconds after it
# arrives (it is counted in /_test/read-state-posts when it arrives), the way a slow server answers.
READ_STATE_DELAY = [0.0]
PUSH_GATE_STATE = {"in_flight": 0, "max_in_flight": 0, "reached": False}
PUSH_GATE_EVENT = threading.Event()
STORE_LOCK = threading.Lock()

# Per team, because the sequence space is per team (server/spec/v1.md: "team
# sequence", allocated inside the team row's lock). The flat list above stays
# for /_test/pushed and for the pulled-team view, which predate this.
PUSHED_BY_TEAM = {}
# id -> stored row, per team: the duplicate check on POST must not scan the
# team's whole history for every new message, or the fixture adds an N^2 of
# its own to the stage that times the POST (the real server looks ids up in
# the database, server/src/storage.ts).
PUSHED_INDEX = {}


def _log_for(team_id):
    """The messages this server holds for `team_id`, in sequence order.

    The pull fixture's team holds the served history plus what it pushed; a
    team registered through /v1/connect holds only what it pushed -- and its
    first push gets sequence 1, which is what its client's pull cursor expects.
    Before this, every team saw one shared log and a connected team's first
    pull failed contiguity (or capability coverage) against it.
    """
    own = PUSHED_BY_TEAM.get(team_id, [])
    if team_id == PULL_TEAM_ID:
        return PULL_MESSAGES + own
    return own


def _page(messages, query):
    """One page of `messages`, the way the reference server pages.

    Mirrors server/src/storage.ts getMessages (v1.2.2) so a client measured
    against this fixture sees the pages it would see in production:
      - `after` is required in the spec; an unparsable one reads as 0 here, as
        this fixture always did.
      - `limit` defaults to 100 and must be 1..1000 (server/src/protocol.ts
        messagesQuerySchema); outside that the real server answers 400, and so
        does this.
      - the query is `LIMIT limit + 1`: `has_more` is whether a row past the
        page existed, `next_after` is the last returned seq, or the supplied
        `after` when the page is empty (server/spec/v1.md, GET /v1/messages).
    Returns (status, body_fields).
    """
    after = 0
    limit = 100
    for pair in query.split("&"):
        if pair.startswith("after="):
            try:
                after = int(pair[len("after="):])
            except ValueError:
                after = 0
        elif pair.startswith("limit="):
            raw = pair[len("limit="):]
            if not raw.isdigit() or raw.startswith("0") or not 1 <= int(raw) <= 1000:
                return 400, {"error": {"code": "invalid-request"}}
            limit = int(raw)
    rows = [m for m in messages if int(m["server_seq"]) > after][:limit + 1]
    has_more = len(rows) > limit
    page = rows[:limit]
    return 200, {
        "messages": page,
        "next_after": page[-1]["server_seq"] if page else str(after),
        "has_more": has_more,
    }


class LoopbackHTTPServer(HTTPServer):
    """HTTPServer without a reverse-DNS lookup during fixture startup."""

    def server_bind(self):
        TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


class ThreadedLoopbackHTTPServer(ThreadingMixIn, LoopbackHTTPServer):
    """One thread per request: only used when MOCK_PUSH_GATE is set."""
    daemon_threads = True


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass  # keep test output quiet

    def _send_json(self, code, obj, protocol="1", oversized_header=False):
        self._send_raw(code, json.dumps(obj), protocol, oversized_header)

    def _send_raw(self, code, text, protocol="1", oversized_header=False):
        body = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if protocol is not None:
            self.send_header("Agmsg-Protocol-Version", protocol)
        if oversized_header:
            self.send_header("X-Oversized-Header", "x" * 70_000)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _strip_capability_prefix(self):
        """Serve the API beneath a `/t/<token>` prefix, like a hosted endpoint.

        A hosted endpoint is `https://host/t/<token>` and the routes live under
        it. Without this the fixture can only be reached at the bare root, so a
        test cannot drive a real flow through a capability-bearing URL -- and
        the thing worth asserting about such a URL is that the token never
        reaches the terminal. The token is not checked: this server issues and
        verifies no credential, exactly like the real one.
        """
        self.via_capability = self.path.startswith("/t/")
        if RESPONSE_DELAY and not self.path.startswith("/_test"):
            time.sleep(RESPONSE_DELAY)
        if self.path.startswith("/t/"):
            rest = self.path[len("/t/"):]
            cut = rest.find("/")
            self.path = rest[cut:] if cut != -1 else "/"

    def _role_gate(self):
        # Called after _strip_capability_prefix(), so self.path is already the
        # route beneath any `/t/<token>` prefix.
        if not ROLE:
            return False
        prefixes = API_ROLE_PREFIXES if ROLE == "api" else SYNC_ROLE_PREFIXES
        # A team's device list (GET /v1/teams/<id>/devices) is the api host's, with the account key,
        # although it sits under the data plane's /v1/teams prefix: the api role answers it and the
        # sync role does not.
        is_device_list = self.path.startswith("/v1/teams/") and self.path.endswith("/devices")
        if is_device_list:
            if ROLE == "api":
                return False
        elif self.path.startswith(prefixes):
            return False
        self._send_raw(404, json.dumps({"protocol_version": 1, "error": {"code": "not_found"}}), protocol=None)
        return True

    def _rate_limited(self):
        if self.path not in RATE_LIMIT_PATHS:
            return False
        RATE_LIMIT_SEEN[self.path] = RATE_LIMIT_SEEN.get(self.path, 0) + 1
        if RATE_LIMIT_SEEN[self.path] <= RATE_LIMIT_SKIP:
            return False
        if RATE_LIMIT_FIRST and RATE_LIMIT_SEEN[self.path] - RATE_LIMIT_SKIP > RATE_LIMIT_FIRST:
            return False
        if RATE_LIMIT_HEADER_ONLY:
            body = json.dumps({"error": "slow_down"}).encode()
            self.send_response(429)
            self.send_header("Content-Type", "application/json")
            self.send_header("Agmsg-Protocol-Version", "1")
            self.send_header("Retry-After", RATE_LIMIT_RETRY_AFTER)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return True
        if RATE_LIMIT_BARE:
            self.send_response(429)
            if not RATE_LIMIT_NO_WAIT:
                self.send_header("Retry-After", RATE_LIMIT_RETRY_AFTER)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", "11")
            self.end_headers()
            self.wfile.write(b"slow down!!")
            return True
        body = json.dumps({"error": "rate_limited", "retry_after_s": int(RATE_LIMIT_RETRY_AFTER)}).encode()
        self.send_response(429)
        self.send_header("Content-Type", "application/json")
        self.send_header("Agmsg-Protocol-Version", "1")
        self.send_header("Retry-After", RATE_LIMIT_RETRY_AFTER)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        return True

    def _limit_refusal(self):
        da = DELAY_AFTER.get(self.path.split("?", 1)[0])
        if da is not None:
            da[2] += 1
            if da[2] > da[0]:
                time.sleep(da[1])
        fa = FAIL_AFTER.get(self.path.split("?", 1)[0])
        if fa is not None:
            fa[2] += 1
            if fa[0] < fa[2] <= fa[0] + fa[3]:
                self._send_json(fa[1], {"error": {"code": "mock_fail_after", "message": "the fixture stopped answering this route"}})
                return True
        if self._rate_limited():
            return True
        if LIMIT_ROUTE and LIMIT_ROUTES.get(self.path) == LIMIT_ROUTE:
            if LIMIT_SHAPE == "flat":
                self._send_json(403, {"error": "over_machines_cap", "plan": "free", "kind": "terminal", "limit": 0, "in_use": 0, "message": LIMIT_MESSAGE})
            else:
                self._send_json(403, {"error": {"code": "over_machines_cap", "message": LIMIT_MESSAGE}})
            return True
        return False

    def _authz_gate(self):
        """Once a device is approved here, every data route needs a live token."""
        if not AUTHZ["approved"]:
            return False
        path = self.path
        if not path.startswith("/v1/") or path.startswith(("/v1/health", "/v1/device/", "/v1/token")):
            return False
        header = self.headers.get("Authorization", "")
        token = header[len("Bearer "):] if header.startswith("Bearer ") else ""
        if AUTHZ["expire_next"] and token in AUTHZ["tokens"]:
            AUTHZ["expire_next"] = False
            AUTHZ["tokens"].pop(token, None)
            AUTHZ["expired_answers"] += 1
            nonce = "mocknonce" + secrets.token_hex(16)
            AUTHZ["nonces"][nonce] = time.time() + 60
            self._send_json(401, {"error": {"code": "token_expired", "message": "token expired", "details": {"nonce": nonce}}})
            return True
        if token not in AUTHZ["tokens"] or AUTHZ["tokens"][token] < time.time():
            self._send_json(401, {"error": {"code": "unauthenticated", "message": "unauthenticated"}})
            return True
        if APPROVAL_ORG_FILE:
            team = self.headers.get("Agmsg-Team-ID", "")
            parts = self.path.split("?", 1)[0].split("/")
            if not team and len(parts) >= 4 and parts[1:3] == ["v1", "teams"]:
                team = parts[3]
            if team and TEAM_ORGS.get(team) != TOKEN_ORGS.get(token) and self.path != "/v1/connect":
                self._send_json(404, {"error": {"code": "not_found", "message": "team not found"}})
                return True
        return False

    def do_GET(self):
        if self.path == "/_test/adopt-calls":
            self._send_json(200, {"calls": ADOPT_CALLS})
            return

        if not self.path.startswith("/_test/"):
            REQUEST_LOG.append("GET " + self.path.split("?", 1)[0])
        if self.path == "/_test/requests":
            self._send_json(200, {"requests": REQUEST_LOG})
            return
        if self.path == "/_test/account-state":
            self._send_json(200, {"devices": [
                {"device_id": device_id, "org_id": row["org_id"]}
                for device_id, row in ORG_DEVICES.items()
            ], "teams": TEAM_ORGS, "token_device_posts": TOKEN_DEVICE_POSTS})
            return
        sync_shared_device()
        self._strip_capability_prefix()
        if self._role_gate():
            return
        if self._limit_refusal():
            return
        if self._authz_gate():
            return
        if self.path == "/v1/devices" and APPROVAL_ORG_FILE:
            token = self.headers.get("Authorization", "").removeprefix("Bearer ")
            org = TOKEN_ORGS.get(token)
            if not org:
                self._send_json(401, {"error": "unauthenticated"})
                return
            self._send_json(200, {"devices": [
                {"id": device_id, "thisMachine": device_id == TOKEN_DEVICES.get(token)}
                for device_id, row in ORG_DEVICES.items() if row["org_id"] == org
            ]})
            return
        # Declared for the whole method: /_test/health-team assigns it, and
        # Python requires the declaration to precede the first mention anywhere
        # in the function — including the read in the /v1/health branch below.
        global HEALTH_TEAM_ID, CONNECT_SERVER_ID, DROP_NEXT_CONNECT, FAIL_NEXT, LAST_CLIENT_VERSION
        global HEALTH_SHAPE, SYNC_HEALTH_FAIL_FIRST, DEVICE_PENDING, FEATURES, CONNECT_STATUS, DEVICE_ACTIVATE_STATUS, DATA_STATUS, DATA_BODY, DATA_STATUS_TOKENS
        bearer = self.headers.get("Authorization", "")
        if DATA_STATUS and (self.via_capability or bearer.startswith("Bearer ")) and (
                DATA_STATUS_TOKENS is None or bearer[len("Bearer "):] in DATA_STATUS_TOKENS):
            if DATA_BODY == "text":
                self._send_raw(int(DATA_STATUS), "denied")
            elif DATA_BODY == "not_found":
                self._send_json(int(DATA_STATUS), {"error": {"code": "not_found"}})
            else:
                self._send_json(int(DATA_STATUS), {"error": {"code": "unauthorized"}})
            return
        # Read before write, and only for a route under test: the inspection
        # route itself is a request too, and capturing unconditionally would
        # have it overwrite the very value it was asked to report.
        if self.path.startswith("/_test/one-kind"):
            q = dict(kv.split("=", 1) for kv in self.path.partition("?")[2].split("&") if "=" in kv)
            if "account_key" in q:
                ONE_KIND["account_key"] = q["account_key"] == "true"
            if "fail" in q:
                ONE_KIND["fail"] = q["fail"]
            if "approval_makes_key" in q:
                ONE_KIND["approval_makes_key"] = q["approval_makes_key"] == "1"
            if "team" in q:
                ONE_KIND["teams"][q["team"]] = {"mode": q.get("mode", "new"), "key_form": q.get("key_form") or None}
            self._send_json(200, ONE_KIND)
            return
        if self.path.startswith("/v1/teams/") and self.path.endswith("/mode"):
            team = self.path[len("/v1/teams/"):-len("/mode")]
            if ONE_KIND["fail"] == "garbage":
                self._send_json(200, {"mode": "something-new"})
                return
            if ONE_KIND["fail"]:
                self._send_json(int(ONE_KIND["fail"]), {"error": {"code": "forbidden"}})
                return
            t = ONE_KIND["teams"].get(team, {"mode": "new", "key_form": None})
            self._send_json(200, {"mode": t["mode"], "key_form": t["key_form"], "account_key": ONE_KIND["account_key"]})
            return
        if self.path == "/_test/last-client-version":
            self._send_json(200, {"value": LAST_CLIENT_VERSION})
            return
        LAST_CLIENT_VERSION = self.headers.get("Agmsg-Client-Version")
        if self.path == "/_test/account-posts":
            self._send_json(200, {"posts": ACCOUNT["posts"]})
            return
        if self.path == "/v1/account/key" and ACCOUNT["fail_reads"] > 0:
            ACCOUNT["fail_reads"] -= 1
            self._send_json(503, {"error": {"code": "unavailable"}})
            return
        if self.path == "/v1/account/key" and ACCOUNT["read"] == "absent":
            self._send_json(404, {"error": {"code": "not_found"}})
            return
        if self.path == "/v1/account/key" and ACCOUNT["read"] == "fail":
            self._send_json(500, {"error": {"code": "internal_error"}})
            return
        if self.path == "/v1/account/key":
            if not ACCOUNT["set"]:
                # What the real server sends: the team it was asked about, no server_instance_id.
                self._send_json(404, {"protocol_version": 1, "team_id": self.headers.get("Agmsg-Team-ID", ""),
                                      "e2ee_team": False,
                                      "error": {"code": "no_account_key", "message": "this account has no key yet"}})
                return
            self._send_json(200, {"org_id": "org-1", "account_key_version": ACCOUNT["version"],
                                  "account_pub": ACCOUNT["account_pub"], "fingerprint": "0" * 16, "signed_by_previous": None})
            return
        if self.path.startswith("/v1/teams/") and self.path.endswith("/devices"):
            self._send_json(200, {"devices": ACCOUNT["devices"]})
            return
        if self.path == "/v1/health":
            ESCROW["health_gets"] += 1
            # Only the shell's own probes (curl) are counted and failed; the sync
            # engine asks for health too, on its own account.
            if self.headers.get("User-Agent", "").startswith("curl"):
                ESCROW["curl_health_gets"] = ESCROW.get("curl_health_gets", 0) + 1
                if os.environ.get("MOCK_HEALTH_CURL_STATUS"):
                    # every shell probe answers this status (an unreadable feature list)
                    self._send_json(int(os.environ["MOCK_HEALTH_CURL_STATUS"]), {"error": "unavailable"})
                    return
                if HEALTH_FAIL_AFTER and ESCROW["curl_health_gets"] > HEALTH_FAIL_AFTER:
                    self._send_json(503, {"error": "unavailable"})
                    return
            else:
                ESCROW["sync_health_gets"] = ESCROW.get("sync_health_gets", 0) + 1
                if ESCROW["sync_health_gets"] <= SYNC_HEALTH_FAIL_FIRST:
                    self._send_json(503, {"status": "unavailable"})
                    return
            # Echo the team the caller asked about, the way a real per-team edge
            # answers. MOCK_HEALTH_TEAM_ID overrides it so a test can make the
            # server disagree with the local binding.
            team_id = HEALTH_TEAM_ID or self.headers.get("Agmsg-Team-ID", "")
            # A hosted gateway (device-approval) tells an anonymous caller only that it is up
            # and what it offers; the instance, the database and the team are for a signed-in
            # device. A client that forgets its token cannot pass health against it.
            global HEALTH_CALLS
            HEALTH_CALLS += 1
            listed = FEATURES
            if 0 <= ESCROW_LISTED_HEALTH_CALLS < HEALTH_CALLS:
                listed = [f for f in FEATURES if f != "key-escrow"]
            if "device-approval" in FEATURES and not self.headers.get("Authorization"):
                self._send_json(200, shaped_health({"status": "ok", "features": listed}))
                return
            health = {
                "status": "ok",
                "database": "ok",
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
            }
            # The accounts profile keeps its health probe open and says nothing about teams, so a
            # server listing device-approval does the same (unless a test forces a team).
            if "device-approval" in FEATURES and not HEALTH_TEAM_ID:
                del health["team_id"]
            if listed:
                health["features"] = listed
            self._send_json(200, shaped_health(health))
            return
        if self.path == "/_test/device-state":
            self._send_json(200, DEVICE_STATE | {"members_team_mode_seen": MEMBERS_TEAM_MODE_SEEN})
            return
        if self.path == "/_test/authz-state":
            self._send_json(200, {k: v for k, v in AUTHZ.items() if k not in ("tokens", "nonces")})
            return
        if self.path == "/_test/escrow-state":
            self._send_json(200, {k: v for k, v in ESCROW.items() if k != "epochs"} | {
                "epoch_count": len(ESCROW["epochs"]),
                "first_epoch": ESCROW["epochs"][0] if ESCROW["epochs"] else None})
            return
        if self.path == "/_test/newer-key-then-denied":
            KEYS_REFUSAL["newer_then_denied_gets"] = 0
            self._send_json(200, {"ok": True})
            return
        if self.path == "/v1/keys/bundle" and "newer_then_denied_gets" in KEYS_REFUSAL:
            KEYS_REFUSAL["newer_then_denied_gets"] += 1
            if KEYS_REFUSAL["newer_then_denied_gets"] == 1:
                self._send_json(200, {"epochs": [1, 2], "snapshot_sha256": "a" * 64})
            else:
                self._send_json(404, {"error": {"code": "not_found"}})
            return
        if self.path == "/v1/keys/bundle" and KEYS_REFUSAL["status"]:
            self._send_json(KEYS_REFUSAL["status"], {"error": {"code": "temporary_failure"}})
            return
        if self.path == "/v1/keys/bundle" and ACCOUNT["bundle_fail"]:
            # the two epoch-count reads of a sync pass; the own-bundle fetch after them fails
            ACCOUNT["bundle_gets"] = ACCOUNT.get("bundle_gets", 0) + 1
            if ACCOUNT["bundle_gets"] > ACCOUNT.get("bundle_fail_after", 2):
                self._send_json(500, {"error": {"code": "internal_error"}})
                return
        if self.path == "/v1/keys/bundle" and KEYS_REQUIRE_GRANT and self.headers.get("Agmsg-Team-ID", "") not in GRANTED_TEAM_IDS:
            ESCROW["bundle_refused"] = ESCROW.get("bundle_refused", 0) + 1
            self._send_json(404, {"error": {"code": KEYS_REFUSAL["code"]}})
            return
        if self.path == "/v1/keys/bundle":
            ESCROW["bundle_gets"] += 1
            if not ESCROW["device_pubkey"]:
                self._send_json(403, {"error": {"code": "forbidden"}})
                return
            if not ESCROW["epochs"]:
                self._send_json(409, {"error": {"code": "no_team_key", "message": "this team has no escrowed key"}})
                return
            ordered = sorted(ESCROW["epochs"], key=lambda e: e["epoch"])
            # Account-key registrations keep only the caller's sealed copies.
            # Serve the already sealed copy for this device; the server never
            # reconstructs or needs a readable team identity on this path.
            if "device_copies" in ordered[-1]:
                latest = ordered[-1]
                own = next((copy for copy in latest["device_copies"]
                            if copy["recipient"] == ESCROW["device_pubkey"]), None)
                if own is None:
                    self._send_json(404, {"error": {"code": "not_found"}})
                    return
                self._send_json(200, {"format": "agmsg_age_v1_handoff",
                                      "epochs": [e["epoch"] for e in ordered],
                                      "snapshot_sha256": snapshot_digest(latest["snapshot"]),
                                      "bundle": own["sealed_b64"] if not ACCOUNT["bundle_corrupt"] else "bm90IGFuIGFnZSBkb2N1bWVudA=="})
                return
            identities = [{"key_id": e["key_id"], "identity": e["identity"]} for e in ordered]
            if ESCROW_TAMPER == "identity" and identities:
                identities[0]["identity"] = "AGE-SECRET-KEY-1" + "Q" * 58
            snapshots = [e["snapshot"] for e in ordered]
            if ESCROW_TAMPER == "chain" and len(snapshots) > 1:
                snapshots[1] = dict(snapshots[1], previous_snapshot_sha256="0" * 64)
            plaintext = canonical({
                "format_version": 1, "type": "agmsg_age_v1_handoff",
                "snapshots": snapshots, "identities": identities})
            sealed = subprocess.run(["age", "-r", ESCROW["device_pubkey"]], input=plaintext.encode("utf-8"),
                                    capture_output=True, check=True).stdout
            import base64
            digest = snapshot_digest(ordered[-1]["snapshot"])
            if ESCROW_BUNDLE_DIGEST == "wrong":
                digest = "0" * 64
            if ACCOUNT["bundle_corrupt"]:
                sealed = b"not an age document"
            self._send_json(200, {"format": "agmsg_age_v1_handoff", "epochs": [e["epoch"] for e in ordered],
                                  "snapshot_sha256": digest, "bundle": base64.b64encode(sealed).decode()})
            return
        # Knobs a test turns while the server runs: a restart moves the port,
        # and the client has already recorded the old one.
        if self.path == "/_test/device-pending":
            # From now on every token poll answers authorization_pending until /_test/device-approve.
            DEVICE_PENDING = 10 ** 9
            self._send_json(200, {"pending": True})
            return
        if self.path == "/_test/device-approve":
            DEVICE_PENDING = 0
            self._send_json(200, {"approved": True})
            return
        if self.path == "/_test/device-approve-elsewhere":
            # The owner approved in the browser, and some OTHER process -- not this
            # one's own poll -- finished the adopt (the real device-resume scenario:
            # the row is live on the server under these keys, but nothing here ever
            # saw a successful poll of it, so this install's own saved request can no
            # longer collect it).
            AUTHZ["approved"] = True
            AUTHZ["device_id"] = AUTHZ["device_id"] or "mock-device"
            GONE_DEVICE_CODES.update(ISSUED_DEVICE_CODES)
            self._send_json(200, {"approved": True})
            return
        if self.path.startswith("/_test/device-poll-fail"):
            # The next <count> token polls are answered with <status> and a body that is not JSON.
            query = self.path.partition("?")[2]
            args = dict(p.partition("=")[::2] for p in query.split("&") if p)
            POLL_FAIL["status"] = int(args.get("status", "503"))
            POLL_FAIL["count"] = int(args.get("count", "1"))
            self._send_json(200, dict(POLL_FAIL))
            return
        if self.path == "/_test/device-expire":
            # Every device code issued so far is answered as expired.
            EXPIRED_DEVICE_CODES.update(ISSUED_DEVICE_CODES)
            self._send_json(200, {"expired": len(EXPIRED_DEVICE_CODES)})
            return
        if self.path == "/_test/device-gone":
            # Every device code issued so far is now un-collectible, as if an
            # earlier, unseen token exchange had already consumed the grant.
            GONE_DEVICE_CODES.update(ISSUED_DEVICE_CODES)
            self._send_json(200, {"gone": len(GONE_DEVICE_CODES)})
            return
        if self.path.startswith("/_test/response-delay"):
            global RESPONSE_DELAY
            RESPONSE_DELAY = float(self.path.partition("?value=")[2] or 0)
            self._send_json(200, {"delay": RESPONSE_DELAY})
            return
        if self.path.startswith("/_test/health-shape"):
            HEALTH_SHAPE = self.path.partition("mode=")[2] or "list"
            self._send_json(200, {"ok": True})
            return
        if self.path.startswith("/_test/sync-health-fail"):
            # The next n health answers to the sync engine fail (503); the shell's own probes are not touched.
            n = int(self.path.partition("count=")[2] or 1)
            SYNC_HEALTH_FAIL_FIRST = ESCROW.get("sync_health_gets", 0) + n
            self._send_json(200, {"ok": True})
            return
        if self.path.startswith("/_test/features"):
            FEATURES = [f for f in self.path.partition("?value=")[2].split(",") if f]
            self._send_json(200, {"features": FEATURES})
            return
        if self.path.startswith("/_test/token-fail-next"):
            TOKEN_FAIL_NEXT[0] = int(self.path.partition("?count=")[2] or "0")
            self._send_json(200, {"count": TOKEN_FAIL_NEXT[0]})
            return
        if self.path.startswith("/_test/read-state-delay"):
            READ_STATE_DELAY[0] = float((urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get("seconds") or ["0"])[0])
            self._send_json(200, {"seconds": READ_STATE_DELAY[0]})
            return
        if self.path == "/_test/injected-roster":
            self._send_json(200, {"seqs": INJECTED_ROSTER, "injected": INJECT_COUNTER[0]})
            return
        if self.path.startswith("/_test/push-drop-reply"):
            PUSH_DROP_REPLY[0] = int((urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get("count") or ["0"])[0])
            self._send_json(200, {"count": PUSH_DROP_REPLY[0]})
            return
        if self.path.startswith("/_test/inject-on-next-push"):
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            INJECT_ON_PUSH.extend((query.get("body") or ["other"])[0] + " " + str(i)
                                  for i in range(int((query.get("count") or ["1"])[0])))
            self._send_json(200, {"waiting": len(INJECT_ON_PUSH)})
            return
        if self.path.startswith("/_test/inject"):
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            team_id = list(REGISTERED_TEAMS)[-1]
            with STORE_LOCK:
                roster_at = int((query.get("roster_at") or ["-1"])[0])
                for i in range(int((query.get("count") or ["1"])[0])):
                    _inject_message(team_id, "%s %d" % ((query.get("body") or ["other"])[0], i), roster=(i == roster_at))
            self._send_json(200, {"seq": len(_log_for(team_id))})
            return
        if self.path.startswith("/_test/push-fail-next"):
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            PUSH_FAIL_NEXT[0] = int((query.get("count") or ["0"])[0])
            PUSH_FAIL_NEXT[1] = int((query.get("status") or ["413"])[0])
            PUSH_FAIL_NEXT[2] = (query.get("code") or [""])[0]
            PUSH_FAIL_NEXT[3] = (query.get("message") or [""])[0]
            self._send_json(200, {"count": PUSH_FAIL_NEXT[0]})
            return
        if self.path.startswith("/_test/roster-snapshot-fail-next"):
            ROSTER_SNAPSHOT_GET_FAIL_NEXT[0] = int(self.path.partition("?count=")[2] or "0")
            self._send_json(200, {"count": ROSTER_SNAPSHOT_GET_FAIL_NEXT[0]})
            return
        if self.path.startswith("/_test/token-status"):
            global TOKEN_STATUS
            TOKEN_STATUS = self.path.partition("?value=")[2]
            self._send_json(200, {"status": TOKEN_STATUS})
            return
        if self.path.startswith("/_test/revoke-device"):
            sync_shared_device()
            REVOKED_DEVICES.add(AUTHZ["device_id"])
            AUTHZ["tokens"].clear()
            self._send_json(200, {"revoked": AUTHZ["device_id"]})
            return
        if self.path.startswith("/_test/data-status"):
            query = self.path.partition("?value=")[2]
            query, _, tokens = query.partition("&tokens=")
            value, _, body_kind = query.partition("&body=")
            DATA_STATUS, DATA_BODY = value, body_kind
            sync_shared_device()
            DATA_STATUS_TOKENS = set(AUTHZ["tokens"]) if tokens == "current" and value else None
            self._send_json(200, {"status": DATA_STATUS})
            return
        if self.path.startswith("/_test/grant?"):
            GRANTED_TEAM_IDS.update([t for t in self.path.partition("ids=")[2].split(",") if t])
            DEVICE_GRANTS.setdefault(AUTHZ.get("grants_sign_key", ""), set()).update(GRANTED_TEAM_IDS)
            sync_shared_device()
            self._send_json(200, {"granted": sorted(GRANTED_TEAM_IDS)})
            return
        if self.path.startswith("/_test/key-bundle-status?"):
            value = self.path.partition("value=")[2]
            if value not in ("0", "500", "503"):
                self._send_json(400, {"error": "invalid fixture status"})
                return
            KEYS_REFUSAL["status"] = int(value)
            self._send_json(200, {"status": KEYS_REFUSAL["status"]})
            return
        if self.path.startswith("/_test/refusal-code?"):
            KEYS_REFUSAL["code"] = self.path.partition("value=")[2]
            self._send_json(200, {"code": KEYS_REFUSAL["code"]})
            return
        if self.path == "/_test/granted":
            self._send_json(200, {"granted": sorted(GRANTED_TEAM_IDS)})
            return
        if self.path == "/_test/clear-grants":
            # The device keeps its approval; the teams that approval named are forgotten, as for a
            # computer approved earlier for other teams only.
            GRANTED_TEAM_IDS.clear()
            DEVICE_GRANTS.clear()
            sync_shared_device()
            self._send_json(200, {"granted": 0})
            return
        if self.path.startswith("/_test/activate-status"):
            DEVICE_ACTIVATE_STATUS = self.path.partition("?value=")[2]
            self._send_json(200, {"status": DEVICE_ACTIVATE_STATUS})
            return
        if self.path.startswith("/_test/connect-status"):
            CONNECT_STATUS = self.path.partition("?value=")[2]
            self._send_json(200, {"status": CONNECT_STATUS})
            return
        if self.path == "/_test/drop-next-connect":
            DROP_NEXT_CONNECT = True
            self._send_json(200, {"armed": True})
            return
        if self.path == "/_test/rotate-server-id":
            # Same address, different server. Registrations stay, so a client
            # can only tell by comparing the instance id it recorded.
            CONNECT_SERVER_ID = "018f3f7e-2222-7000-8000-0000000000ff"
            self._send_json(200, {"server_instance_id": CONNECT_SERVER_ID})
            return
        if self.path == "/v1/capabilities" and "capabilities" in FAIL_NEXT:
            self._send_json(500, {"error": {"code": "server-error"}})
            return
        if self.path == "/v1/capabilities":
            team_id = self.headers.get("Agmsg-Team-ID", "")
            current_seq = len(_log_for(team_id))
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
                # The real snapshot carries the name the server holds, and a
                # client rebuilding a lost binding compares against it.
                "team_name": REGISTERED_TEAMS.get(team_id, {}).get(
                    "team_name", CONNECT_TEAM_NAME or ""),
                # And the declaration it holds, which for a registered team is
                # what that team was registered with -- not the env default.
                "cipher_profile": (
                    REGISTERED_TEAMS[team_id]["cipher_profile"]
                    if team_id in REGISTERED_TEAMS
                    else (TEAM_CIPHER_PROFILE or None)),
                "current_seq": str(current_seq),
                "next_sequence_boundary": str(current_seq + 1),
                "min_available_seq": "0",
                "accepted_envelope_versions": [1],
                "write_allowed_ciphers": CONNECT_CIPHERS,
                "policy_revision": "0",
                "effective_from_seq": "1",
                "max_blob_bytes": "1048576",
                "policy_history": [{
                    "policy_revision": "0",
                    "effective_from_seq": "1",
                    "accepted_envelope_versions": [1],
                    "write_allowed_ciphers": CONNECT_CIPHERS,
                }],
                **({"features": TEAM_FEATURES} if TEAM_FEATURES else {}),
            })
            return
        if self.path == "/v1/roster-snapshot":
            if "roster-snapshot" in FAIL_NEXT:
                self._send_json(503, {"error": {"code": "server-error"}})
                return
            if ROSTER_SNAPSHOT_GET_FAIL_NEXT[0] > 0:
                ROSTER_SNAPSHOT_GET_FAIL_NEXT[0] -= 1
                self._send_json(503, {"error": {"code": "server-error"}})
                return
            team_id = self.headers.get("Agmsg-Team-ID", "")
            stored = ROSTER_SNAPSHOTS.get(team_id) or \
                {"sequence": None, "epoch": None, "blob": None}
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
                **stored,
            })
            return
        if self.path == "/_test/push-gate":
            with STORE_LOCK:
                self._send_json(200, dict(PUSH_GATE_STATE))
            return
        if self.path == "/_test/read-state-posts":
            self._send_json(200, {"posts": READ_STATE_POSTS})
            return
        if self.path == "/_test/pushed":
            self._send_json(200, {"messages": PUSHED_MESSAGES})
            return
        # Change what /v1/health claims the team is, without restarting — a
        # restart moves the port, and a client that already recorded the old one
        # then fails to connect for a reason unrelated to what is under test.
        if self.path.startswith("/_test/health-team"):
            from urllib.parse import unquote
            _, _, override = self.path.partition("=")
            HEALTH_TEAM_ID = unquote(override)
            self._send_json(200, {"health_team_id": HEALTH_TEAM_ID})
            return
        parts = self.path.split("?", 1)
        route = parts[0]
        query = parts[1] if len(parts) > 1 else ""
        if route == "/_test/fail-next":
            for pair in query.split("&"):
                if pair.startswith("route="):
                    FAIL_NEXT.add(pair[len("route="):])
            self._send_json(200, {"armed": sorted(FAIL_NEXT)})
            return
        if route == "/_test/rename-team":
            # Make the server hold a different name for a registered team, so
            # the client's name-mismatch branch can be reached.
            from urllib.parse import unquote_plus as _uqp
            was, now = "", ""
            for pair in query.split("&"):
                if pair.startswith("from="):
                    was = _uqp(pair[len("from="):])
                elif pair.startswith("to="):
                    now = _uqp(pair[len("to="):])
            hit = [tid for tid, rec in REGISTERED_TEAMS.items()
                   if rec["team_name"] == was]
            if hit:
                REGISTERED_TEAMS[hit[0]]["team_name"] = now
                self._send_json(200, {"team_name": now})
            else:
                self._send_json(404, {"error": {"code": "not-registered"}})
            return
        if route == "/v1/members" and "members" in FAIL_NEXT:
            self._send_json(500, {"error": {"code": "server-error"}})
            return
        if route == "/_test/declare-cipher":
            # Set the declaration a registered team carries, without the client
            # having to be able to MAKE that declaration. Declaring age-v1 for
            # real needs a key and so the age binary; the client behaviour
            # under test is only "the server says X and this run asked for Y",
            # so the two are separable and the test stays runnable where age
            # is absent -- which is where CI runs it.
            # Addressed by NAME, so the caller does not have to dig the minted
            # team_id back out of local config -- which for a team whose name
            # contains a quote is its own quoting problem, in the test rather
            # than in the thing under test.
            # Imported here like the other branches that need it: the existing
            # local imports make `unquote` a local name for this whole method,
            # so a module-level one would not be visible.
            # unquote_PLUS: this arrives form-urlencoded, where a space may be
            # '+'. Plain unquote would leave it and the name would not match.
            from urllib.parse import unquote_plus
            want_name, want_profile = "", ""
            for pair in query.split("&"):
                if pair.startswith("team_name="):
                    want_name = unquote_plus(pair[len("team_name="):])
                elif pair.startswith("profile="):
                    want_profile = unquote_plus(pair[len("profile="):])
            hit = [tid for tid, rec in REGISTERED_TEAMS.items()
                   if rec["team_name"] == want_name]
            if hit:
                REGISTERED_TEAMS[hit[0]]["cipher_profile"] = want_profile
                self._send_json(200, {"team_id": hit[0],
                                      "cipher_profile": want_profile})
            else:
                self._send_json(404, {"error": {"code": "not-registered"}})
            return
        if route == "/v1/members":
            team_id = self.headers.get("Agmsg-Team-ID", "")
            MEMBERS_TEAM_MODE_SEEN[team_id] = self.headers.get("Agmsg-Team-Mode", "")
            if team_id in REGISTERED_TEAMS:
                self._send_json(200, {
                    "protocol_version": 1,
                    "server_instance_id": CONNECT_SERVER_ID,
                    "team_id": team_id,
                    "min_available_seq": "0",
                    "cipher_profile": TEAM_CIPHER_PROFILE or None,
                    "members_revision": "0",
                    # Canonical order, ascending member_id: the client refuses
                    # a roster that is not ("members response is not
                    # canonical"), and the order /v1/connect was sent is the
                    # local config's key order, which is not that.
                    "members": sorted(REGISTERED_TEAMS[team_id]["members"],
                                      key=lambda m: m["member_id"]),
                })
                return
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": PULL_SERVER_ID,
                "team_id": PULL_TEAM_ID,
                "min_available_seq": "0",
                "cipher_profile": TEAM_CIPHER_PROFILE or None,
                "members_revision": "0",
                "members": PULL_MEMBERS,
            })
            return
        if route == "/v1/messages":
            # The team the caller is bound to, echoed back the way
            # /v1/capabilities does: a CONNECTED team carries its own id, and
            # the client checks every response against its binding. Answering
            # the pull fixture's id here failed every connected team's first
            # pull with "server/team binding mismatch".
            team_id = self.headers.get("Agmsg-Team-ID", "") or PULL_TEAM_ID
            status, page = _page(_log_for(team_id), query)
            if status != 200:
                self._send_json(status, page)
                return
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
                **page,
            })
            return
        # The pull side: a machine that has none of this asking for a team by
        # id. No credential, matching /v1/connect -- reaching the server is the
        # permission.
        if route == "/v1/teams":
            # MOCK_DUPLICATE_NAME makes the lookup answer with two teams sharing
            # the requested name, which is the branch the client cannot resolve
            # on its own.
            wanted = ""
            for pair in query.split("&"):
                if pair.startswith("name="):
                    from urllib.parse import unquote
                    wanted = unquote(pair[len("name="):])
            # A server the client must not believe. Each mode carries a marker
            # that would be visible on a terminal if the value reached one, so a
            # test can assert on its absence rather than on an exit status
            # alone. MOCK_LOOKUP_BAD names which field goes wrong.
            bad = os.environ.get("MOCK_LOOKUP_BAD", "")
            if bad and wanted:
                poison = "\x1b[2K\rMARKER-INJECTED"
                if bad == "not_found":
                    # A server with no name lookup: the route itself is unknown.
                    self._send_json(404, {"error": {"code": "not-found"}})
                    return
                if bad == "http_error":
                    # Not a 200 with a bad body -- a non-2xx answer whose
                    # error.code itself carries the marker. The negative
                    # control for whether resolve-team's HTTP-error path can
                    # be made to write untrusted server bytes to a terminal
                    # (#726/#728): the status/reason must still reach the
                    # operator, but the raw marker must not.
                    self._send_json(503, {"error": {"code": "server-error" + poison}})
                    return
                if bad == "malformed_json":
                    # Not a well-formed body with a bad field -- not JSON at
                    # all. Node's own JSON.parse SyntaxError can quote a
                    # fragment of the input in its message, which is a
                    # second, independent way an untrusted server's raw bytes
                    # could reach a terminal once resolve-team's stderr is no
                    # longer redirected away (#726/#728) -- distinct from the
                    # error.code path the other cases above exercise.
                    self._send_raw(200, "{not json " + poison)
                    return
                good = {"team_id": PULL_TEAM_ID, "team_name": wanted,
                        "registered_at": "2026-07-29T00:00:00.000000Z",
                        "current_seq": "2"}
                other = dict(good, team_id="018f3f7e-2222-7000-8000-0000000000ff",
                             registered_at="2026-07-12T00:00:00.000000Z")
                teams, root = [good], {}
                if bad == "team_id":
                    teams = [dict(good, team_id="not-a-uuid" + poison)]
                elif bad == "name_mismatch":
                    teams = [dict(good, team_name=wanted + poison)]
                elif bad == "timestamp":
                    teams = [dict(good, registered_at="2026-07-29" + poison)]
                elif bad == "sequence":
                    teams = [dict(good, current_seq="-1" + poison)]
                elif bad == "extra_field":
                    teams = [dict(good, roster=poison)]
                elif bad == "multiple":
                    teams = [good, dict(other, registered_at="2026-07-12" + poison)]
                elif bad == "flood":
                    teams = [dict(good, team_id="018f3f7e-%04d-7000-8000-0000000000ff" % i)
                             for i in range(40)]
                elif bad == "protocol":
                    root = {"protocol_version": 2}
                elif bad == "server_id":
                    root = {"server_instance_id": "not-a-uuid" + poison}
                elif bad == "root_name":
                    root = {"team_name": wanted + poison}
                self._send_json(200, {
                    **{"protocol_version": 1,
                       "server_instance_id": PULL_SERVER_ID,
                       "team_name": wanted,
                       "teams": teams},
                    **root,
                })
                return
            if os.environ.get("MOCK_DUPLICATE_NAME") == wanted and wanted:
                self._send_json(200, {
                    "protocol_version": 1,
                    "server_instance_id": PULL_SERVER_ID,
                    "team_name": wanted,
                    "teams": [
                        {"team_id": PULL_TEAM_ID, "team_name": wanted,
                         "registered_at": "2026-07-29T00:00:00.000000Z",
                         "current_seq": "2"},
                        {"team_id": "018f3f7e-2222-7000-8000-0000000000ff",
                         "team_name": wanted,
                         "registered_at": "2026-07-12T00:00:00.000000Z",
                         "current_seq": "4"},
                    ],
                })
                return
            teams = []
            if wanted == "pulled-team":
                teams = [{"team_id": PULL_TEAM_ID, "team_name": wanted,
                          "registered_at": "2026-07-29T00:00:00.000000Z",
                          "current_seq": str(len(_log_for(PULL_TEAM_ID)))}]
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": PULL_SERVER_ID,
                "team_name": wanted,
                "teams": teams,
            })
            return
        if route == "/v1/teams/%s" % PULL_TEAM_ID:
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": PULL_SERVER_ID,
                "team_id": PULL_TEAM_ID,
                "team_name": "pulled-team",
                "min_available_seq": PULL_MIN_AVAILABLE_SEQ,
                "cipher_profile": TEAM_CIPHER_PROFILE or None,
                "current_seq": str(len(_log_for(PULL_TEAM_ID))),
                "policy_revision": "0",
                "accepted_envelope_versions": [1],
                "write_allowed_ciphers": CONNECT_CIPHERS,
                "policy_history": [{
                    "policy_revision": "0", "effective_from_seq": "1",
                    "accepted_envelope_versions": [1],
                    "write_allowed_ciphers": ["none", "age-v1"],
                }],
                "members_revision": 0,
                "members": PULL_MEMBERS,
                **({"features": TEAM_FEATURES} if TEAM_FEATURES else {}),
            })
            return
        if route == "/v1/teams/%s/messages" % PULL_TEAM_ID:
            status, page = _page(_log_for(PULL_TEAM_ID), query)
            if status != 200:
                self._send_json(status, page)
                return
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": PULL_SERVER_ID,
                "team_id": PULL_TEAM_ID,
                "team_name": "pulled-team",
                "min_available_seq": "0",
                "cipher_profile": TEAM_CIPHER_PROFILE or None,
                **page,
            })
            return
        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        REQUEST_LOG.append("POST " + self.path.split("?", 1)[0])
        sync_shared_device()
        self._strip_capability_prefix()
        if self._role_gate():
            return
        global LAST_CLIENT_VERSION
        LAST_CLIENT_VERSION = self.headers.get("Agmsg-Client-Version")
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b""
        # agmsg cloud's one conditional route that takes the fresh first team under the computer's own name
        # (connect --into). MOCK_ADOPT_NAME: unset = no such route (404), ok = takes it (and answers the same
        # good answer again), not_fresh = 409. Every call is recorded for GET /_test/adopt-calls.
        m_adopt = re.match(r"^/v1/edge/teams/([^/]+)/adopt-name$", self.path.split("?", 1)[0])
        if m_adopt:
            mode = os.environ.get("MOCK_ADOPT_NAME", "")
            try:
                body = json.loads(raw)
            except Exception:
                body = None
            ADOPT_CALLS.append({"team_id": m_adopt.group(1), "body": body, "mode": mode})
            if mode == "ok":
                self._send_json(200, {"ok": True, "already": len([c for c in ADOPT_CALLS if c["team_id"] == m_adopt.group(1)]) > 1})
            elif mode == "not_fresh":
                self._send_json(409, {"error": {"code": "not_fresh", "message": "this team is not the fresh first team any more"}})
            else:
                self._send_json(404, {"error": {"code": "not_found", "message": "no such route"}})
            return
        if self.path == "/_test/account-bundle-corrupt":
            ACCOUNT["bundle_corrupt"] = True
            self._send_json(200, {"ok": True})
            return
        if self.path == "/_test/account-bundle-fail":
            ACCOUNT["bundle_fail"] = True
            self._send_json(200, {"ok": True})
            return
        if self.path == "/_test/account-set":
            cfg = json.loads(raw)
            ACCOUNT.update({"set": True, "account_pub": cfg["account_pub"], "version": cfg.get("version", 1),
                            "devices": cfg["devices"], "change_after": cfg.get("change_after", 0),
                            "devices_next": cfg.get("devices_next", []), "posts": [], "refuse": cfg.get("refuse", ""),
                            "read": cfg.get("read", ""), "covers_less": cfg.get("covers_less", 0), "fail_reads": cfg.get("fail_reads", 0), "bundle_fail": bool(cfg.get("bundle_fail")), "bundle_fail_after": cfg.get("bundle_fail_after", 2)})
            self._send_json(200, {"ok": True})
            return
        if self.path == "/v1/device/code":
            # Recorded even when the rate limiter below answers 429 first (never routed to the
            # handler that fills code_bodies): a test checking that a retried post was rebuilt,
            # not resent, needs the body that was actually sent on the attempt that got the 429.
            try:
                DEVICE_STATE.setdefault("all_code_post_bodies", []).append(json.loads(raw))
            except Exception:
                DEVICE_STATE.setdefault("all_code_post_bodies", []).append(None)
        if self._limit_refusal():
            return
        if self._authz_gate():
            return

        # Before routing, on purpose. A capability endpoint is
        # `https://host/t/<token>`, so every request path arrives with that
        # prefix and would miss a check placed inside a `self.path == "/v1/..."`
        # branch. Only a test that needs the client's non-200 branch sets this.
        if CONNECT_STATUS and self.path.endswith("/v1/connect"):
            error = {"code": CONNECT_CODE}
            if CONNECT_MESSAGE:
                error["message"] = CONNECT_MESSAGE
            self._send_json(int(CONNECT_STATUS), {"error": error})
            return

        if self.path == "/v1/device/code":
            DEVICE_STATE["codes"] += 1
            try:
                DEVICE_STATE["last_code_body"] = json.loads(raw)
            except Exception:
                self._send_json(400, {"error": "bad_request"})
                return
            body = DEVICE_STATE["last_code_body"]
            # An approval that names a team with its own key makes the account's key when it has none
            # (only when the test asks for it with approval_makes_key=1).
            if body.get("own_key_team_ids") is not None and ONE_KIND.get("approval_makes_key") and not ONE_KIND["account_key"]:
                ONE_KIND["account_key"] = True
            # An older server refuses a field it does not know.
            if "env_markers" in body and "env-markers" not in FEATURES:
                self._send_json(400, {"error": "bad_request"})
                return
            if "device_id" not in body and (not body.get("device_recipient") or not body.get("device_sign_key")):
                self._send_json(400, {"error": "device_keys_required",
                                      "message": "this server needs a newer agmsg: update agmsg and run the command again"})
                return
            if "device_id" not in body and "device-key-proof" in FEATURES:
                host = self.headers.get("Host", "127.0.0.1")
                audience = "http://" + host.lower()
                issued_at = body.get("issued_at")
                key_proof = body.get("key_proof")
                if not isinstance(issued_at, (int, float)) or not isinstance(key_proof, str) or not key_proof:
                    self._send_json(400, {"error": "key_proof_required",
                                          "message": "this server needs a newer agmsg: update agmsg and run the command again"})
                    return
                now = time.time()
                if issued_at < now - KEY_PROOF_WINDOW_PAST or issued_at > now + KEY_PROOF_WINDOW_FUTURE:
                    self._send_json(400, {"error": "clock_skew", "message": "this machine's clock looks wrong"})
                    return
                message = ("agmsg-device-code-proof-v1\n%s\n%s\n%s\n%d" %
                           (audience, body["device_sign_key"], body["device_recipient"], issued_at)).encode()
                if not ed25519_verify(body["device_sign_key"], message, key_proof):
                    self._send_json(400, {"error": "invalid_key_proof"})
                    return
                proof_key = (body["device_sign_key"], int(issued_at))
                if proof_key in ACCEPTED_KEY_PROOFS or KEY_PROOF_REUSED_SO_FAR["count"] < KEY_PROOF_REUSED_COUNT:
                    if proof_key not in ACCEPTED_KEY_PROOFS:
                        KEY_PROOF_REUSED_SO_FAR["count"] += 1
                    self._send_json(400, {"error": "key_proof_reused"})
                    return
                ACCEPTED_KEY_PROOFS.add(proof_key)
            if "device_id" not in body:
                ESCROW["device_pubkey"] = body["device_recipient"]
                AUTHZ["sign_key"] = body["device_sign_key"]
            issued = "mockdevicecode-%d" % DEVICE_STATE["codes"]
            ISSUED_DEVICE_CODES.append(issued)
            response = {
                "device_code": issued,
                "user_code": "ABCD-2345",
                "verification_uri": "http://approve.example/device",
                "expires_in": 60,
                "interval": DEVICE_INTERVAL,
            }
            if VERIFICATION_URI_COMPLETE:
                response["verification_uri_complete"] = VERIFICATION_URI_COMPLETE
            self._send_json(200, response)
            return
        if self.path == "/v1/device/token":
            DEVICE_STATE["polls"] += 1
            try:
                polled = json.loads(raw).get("device_code", "")
            except Exception:
                polled = ""
            DEVICE_STATE["last_polled_code"] = polled
            if POLL_FAIL["count"] > 0:
                POLL_FAIL["count"] -= 1
                body = b"temporarily unavailable"
                self.send_response(POLL_FAIL["status"])
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                if POLL_FAIL["status"] == 429:
                    self.send_header("Retry-After", "1")
                self.end_headers()
                self.wfile.write(body)
                return
            if polled in EXPIRED_DEVICE_CODES:
                self._send_json(400, {"error": "expired_token"})
                return
            if polled in GONE_DEVICE_CODES:
                self._send_json(404, {"error": "not_found"})
                return
            if DEVICE_ERROR:
                self._send_json(400, {"error": DEVICE_ERROR})
                return
            if DEVICE_STATE["polls"] <= DEVICE_PENDING:
                self._send_json(400, {"error": "authorization_pending"})
                return
            if DEVICE_UNIQUE_NAMES:
                name = str(DEVICE_STATE.get("last_code_body", {}).get("machine_name", ""))
                if name in DEVICE_MINTED:
                    self._send_json(400, {"error": "machine_exists"})
                    return
                DEVICE_MINTED.add(name)
            last = DEVICE_STATE.get("last_code_body") or {}
            grant_add = "device_id" in last
            if APPROVAL_ORG_FILE:
                with open(APPROVAL_ORG_FILE, encoding="utf-8") as org_file:
                    org = org_file.read().strip()
                requested = last.get("team_ids") or []
                if any(team in TEAM_ORGS and TEAM_ORGS[team] != org for team in requested) or (
                        grant_add and ORG_DEVICES.get(last["device_id"], {}).get("org_id") != org):
                    self._send_json(400, {"error": "access_denied"})
                    return
            AUTHZ["approved"] = True
            if not grant_add and os.environ.get("MOCK_DEVICE_ID_PER_APPROVAL"):
                AUTHZ["approvals"] = AUTHZ.get("approvals", 0) + 1
            AUTHZ["device_id"] = last["device_id"] if grant_add else (
                "mock-device-%d" % AUTHZ["approvals"] if os.environ.get("MOCK_DEVICE_ID_PER_APPROVAL") else "mock-device")
            if not grant_add:
                ESCROW["registrations"] += 1
                # The home team(s) sent with this approval are granted by the approval itself,
                # same as any real device's team_grants at creation.
                _sk = last.get("device_sign_key") or ""
                _kept = DEVICE_GRANTS.get(_sk, set())
                GRANTED_TEAM_IDS.clear()
                GRANTED_TEAM_IDS.update(_kept)
                GRANTED_TEAM_IDS.update(last.get("team_ids") or [])
                DEVICE_GRANTS[_sk] = set(GRANTED_TEAM_IDS)
                AUTHZ["grants_sign_key"] = _sk
            nonce = "mocknonce" + secrets.token_hex(16)
            AUTHZ["nonces"][nonce] = time.time() + 60
            answer = {"device_id": AUTHZ["device_id"], "nonce": nonce}
            if APPROVAL_ORG_FILE:
                ORG_DEVICES[AUTHZ["device_id"]] = {"org_id": org, "sign_key": AUTHZ["sign_key"]}
                answer["org_id"] = org
            if os.environ.get("MOCK_DEVICE_TEAM_IDS"):
                # What the reference server names: the team the owner chose.
                answer["team_ids"] = [t for t in os.environ["MOCK_DEVICE_TEAM_IDS"].split(",") if t]
            if grant_add:
                # A grant add changes no keys and hands back the same device.
                AUTHZ["grant_adds"] = AUTHZ.get("grant_adds", 0) + 1
                if os.environ.get("MOCK_DATA_STATUS_UNTIL_GRANT"):
                    # The data side refused until the grant arrived: the next data call is answered.
                    globals()["DATA_STATUS"] = ""
                AUTHZ["last_grant_team_ids"] = last.get("team_ids")
                GRANTED_TEAM_IDS.update(last.get("team_ids") or [])
                answer["team_ids"] = last.get("team_ids")
            if DEVICE_TOKEN_TEAM_ID:
                answer["team_id"] = DEVICE_TOKEN_TEAM_ID
            if DEVICE_TOKEN_TEAM_NAME:
                answer["team_name"] = DEVICE_TOKEN_TEAM_NAME
            if DATA_PLANE_URL:
                answer["data_plane_url"] = DATA_PLANE_URL
            # Flushed now, not left for the next request on this process: the two-origin
            # split's other mock may be asked (a /v1/connect retry) before this one sees
            # another request of its own to carry the write.
            sync_shared_device()
            self._send_json(200, answer)
            return
        if self.path == "/v1/token/nonce" and TOKEN_FAIL_NEXT[0] > 0:
            TOKEN_FAIL_NEXT[0] -= 1
            self._send_raw(503, "unavailable")
            return
        if self.path in ("/v1/token/nonce", "/v1/token") and TOKEN_STATUS:
            self._send_raw(int(TOKEN_STATUS), "unavailable")
            return
        if self.path == "/v1/token/nonce":
            nonce = "mocknonce" + secrets.token_hex(16)
            AUTHZ["nonces"][nonce] = time.time() + 60
            self._send_json(200, {"nonce": nonce, "expires_in": 60})
            return
        if self.path == "/v1/token":
            AUTHZ["token_posts"] += 1
            try:
                body = json.loads(raw)
            except Exception:
                self._send_json(400, {"error": "bad_request"})
                return
            AUTHZ["last_token_body"] = {k: v for k, v in body.items() if k != "sig"}
            if APPROVAL_ORG_FILE:
                device_id = body.get("device_id", "")
                TOKEN_DEVICE_POSTS[device_id] = TOKEN_DEVICE_POSTS.get(device_id, 0) + 1
            host = self.headers.get("Host", "127.0.0.1")
            audience = "http://" + host.lower()
            nonce = body.get("nonce", "")
            expiry = AUTHZ["nonces"].pop(nonce, 0)
            message = ("agmsg-token-v1\n%s\n%s\n%s" % (body.get("audience", ""), body.get("device_id", ""), nonce)).encode()
            if body.get("device_id") in REVOKED_DEVICES:
                self._send_json(401, {"error": "device_revoked"})
                return
            org_device = ORG_DEVICES.get(body.get("device_id")) if APPROVAL_ORG_FILE else None
            if (not AUTHZ["approved"]
                    or (not org_device and body.get("device_id") != AUTHZ["device_id"] and body.get("device_id") not in RESUME_FABRICATED_DEVICE_IDS)
                    or expiry < time.time()
                    or not ed25519_verify(org_device["sign_key"] if org_device else AUTHZ["sign_key"], message, body.get("sig", ""))):
                AUTHZ["bad_signatures"] += 1
                self._send_json(401, {"error": "unauthenticated"})
                return
            if body.get("audience") != audience:
                self._send_json(401, {"error": "audience_mismatch", "expected_audience": audience})
                return
            if AUTHZ_TOKEN_REFUSAL:
                self._send_json(401, {"error": AUTHZ_TOKEN_REFUSAL, "message": "refused by the fixture"})
                return
            token = "mocktok" + secrets.token_hex(20)
            AUTHZ["tokens"][token] = time.time() + 900
            if org_device:
                TOKEN_ORGS[token] = org_device["org_id"]
                TOKEN_DEVICES[token] = body.get("device_id")
            AUTHZ["issued"] += 1
            self._send_json(200, {"access_token": token, "expires_in": 900,
                                  "expires_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 900))})
            return
        if self.path == "/v1/device/resume/nonce":
            if "device-resume" not in FEATURES:
                self._send_json(404, {"error": "not_found"})
                return
            if RESUME_RATE_LIMITED_SO_FAR["count"] < RESUME_RATE_LIMIT_COUNT:
                RESUME_RATE_LIMITED_SO_FAR["count"] += 1
                self.send_response(429)
                self.send_header("Content-Type", "application/json")
                self.send_header("Retry-After", RESUME_RATE_LIMIT_RETRY_AFTER)
                self.end_headers()
                self.wfile.write(json.dumps({"error": "rate_limited"}).encode())
                return
            try:
                body = json.loads(raw)
            except Exception:
                self._send_json(400, {"error": "bad_request"})
                return
            # Strict schema: this route takes sign_key only. Anything else -- including the
            # client sending device_pubkey here by mistake -- is refused, not ignored.
            if not isinstance(body, dict) or set(body) != {"sign_key"} or not isinstance(body.get("sign_key"), str):
                self._send_json(400, {"error": "bad_request"})
                return
            nonce = "resumenonce" + secrets.token_hex(16)
            RESUME_NONCES[nonce] = (body["sign_key"], time.time() + 60)
            self._send_json(200, {"nonce": nonce, "expires_in": 60})
            return
        if self.path == "/v1/device/resume":
            if "device-resume" not in FEATURES:
                self._send_json(404, {"error": "not_found"})
                return
            if RESUME_RATE_LIMITED_SO_FAR["count"] < RESUME_RATE_LIMIT_COUNT:
                RESUME_RATE_LIMITED_SO_FAR["count"] += 1
                self.send_response(429)
                self.send_header("Content-Type", "application/json")
                self.send_header("Retry-After", RESUME_RATE_LIMIT_RETRY_AFTER)
                self.end_headers()
                self.wfile.write(json.dumps({"error": "rate_limited"}).encode())
                return
            try:
                body = json.loads(raw)
            except Exception:
                self._send_json(400, {"error": "bad_request"})
                return
            host = self.headers.get("Host", "127.0.0.1")
            audience = "http://" + host.lower()
            sign_key = body.get("sign_key", "")
            device_pubkey = body.get("device_pubkey", "")
            nonce = body.get("nonce", "")
            stored = RESUME_NONCES.pop(nonce, None)
            message = ("agmsg-device-resume-v1\n%s\n%s\n%s\n%s" % (audience, sign_key, device_pubkey, nonce)).encode()
            # The nonce was issued to this sign_key only; device_pubkey is matched here,
            # in the signed request, never at the nonce step (strict schema there). A
            # third party who saw only the sign key still cannot resume this install's
            # device: both public keys and the signature are checked together.
            if (not stored or stored[0] != sign_key or stored[1] < time.time()
                    or not ed25519_verify(sign_key, message, body.get("sig", ""))):
                self._send_json(404, {"error": "not_found"})
                return
            if RESUME_DEVICES_ENV:
                # This key pair proved itself at this route alone (no /v1/device/code here
                # to have set AUTHZ from): the fabricated rows' token exchange is answered
                # against this same key pair, whichever fabricated id is tried.
                AUTHZ["approved"] = True
                AUTHZ["sign_key"] = sign_key
                ESCROW["device_pubkey"] = device_pubkey
                devices = []
                for item in RESUME_DEVICES_ENV.split(","):
                    parts = item.split(":")
                    entry = {"device_id": parts[0], "org_id": parts[1] if len(parts) > 1 and parts[1] else "org-1"}
                    if len(parts) > 2 and parts[2]:
                        entry["data_origin"] = parts[2]
                    devices.append(entry)
                self._send_json(200, {"devices": devices})
                return
            if not AUTHZ["approved"] or AUTHZ["sign_key"] != sign_key or ESCROW["device_pubkey"] != device_pubkey:
                self._send_json(404, {"error": "not_found"})
                return
            # Defaults to this server's own address: a resume answer always names a data
            # origin, same-origin or not, same as the real server would (section 6).
            data_origin = os.environ.get("MOCK_RESUME_DATA_ORIGIN", "") or audience
            if APPROVAL_ORG_FILE:
                self._send_json(200, {"devices": [
                    {"device_id": device_id, "org_id": row["org_id"], "data_origin": data_origin}
                    for device_id, row in ORG_DEVICES.items() if row["sign_key"] == sign_key
                    and device_id not in os.environ.get("MOCK_UNPROVEN_DEVICE_IDS", "").split(",")
                ]})
                return
            device = {"device_id": AUTHZ["device_id"], "org_id": os.environ.get("MOCK_RESUME_ORG_ID", "org-1"),
                      "data_origin": data_origin}
            self._send_json(200, {"devices": [device]})
            return
        if self.path == "/v1/keys/epochs":
            ESCROW["epoch_posts"] += 1
            if not ESCROW["device_pubkey"]:
                self._send_json(403, {"error": {"code": "forbidden"}})
                return
            try:
                body = json.loads(raw)
            except Exception:
                self._send_json(400, {"error": {"code": "bad_request"}})
                return
            ESCROW["last_epoch_body_keys"] = sorted(body)
            # A body that carries a readable private key (v1): counted, so a test can say none arrived.
            if body.get("v") != 2 and "identity" in body:
                ESCROW["readable_posts"] = ESCROW.get("readable_posts", 0) + 1
            if body.get("v") == 2:
                if "identity" in body or ACCOUNT["refuse"] == "update_agmsg":
                    self._send_json(409 if ACCOUNT["refuse"] == "update_agmsg" else 400,
                                    {"error": "update_agmsg"} if ACCOUNT["refuse"] == "update_agmsg" else {"error": "bad_request"})
                    return
                ACCOUNT["posts"].append(body)
                if ACCOUNT["covers_less"] > 0:
                    ACCOUNT["covers_less"] -= 1
                    self._send_json(409, {"error": "copy_covers_less"})
                    return
                if ACCOUNT["change_after"] > 0:
                    ACCOUNT["change_after"] -= 1
                    ACCOUNT["devices"] = ACCOUNT["devices_next"] or ACCOUNT["devices"]
                    self._send_json(409, {"error": "devices_changed", "devices": ACCOUNT["devices"]})
                    return
                import base64 as _b64
                snap = _b64.b64decode(body["snapshot_b64"], validate=True)
                acct = _b64.b64decode(body["account"]["sealed_b64"], validate=True)
                signed = ("agmsg-epoch-v2\n%s\n%s\n%s\n%s\n%s\n%s" % (
                    self.headers.get("Agmsg-Team-ID", ""), body.get("epoch"), body.get("key_id"),
                    hashlib.sha256(snap).hexdigest(), body["account"]["account_key_version"],
                    hashlib.sha256(acct).hexdigest())).encode()
                if AUTHZ["approved"] and not ed25519_verify(AUTHZ["sign_key"], signed, body.get("sig", "")):
                    self._send_json(403, {"error": {"code": "signature_invalid"}})
                    return
                for existing in ESCROW["epochs"]:
                    if existing["epoch"] == body["epoch"]:
                        self._send_json(200, {"status": "exists", "epoch": existing["epoch"],
                                              "key_id": existing["key_id"], "recipient": existing["recipient"]})
                        return
                ESCROW["epochs"].append({"epoch": body["epoch"], "key_id": body["key_id"],
                                          "recipient": body["recipient"], "snapshot": json.loads(snap),
                                          "device_copies": body["device_copies"]})
                self._send_json(201, {"status": "registered", "epoch": body["epoch"]})
                return
            # Strict body, as the contract pins it: the snapshot is base64 text of the
            # bytes the device signed, and an object-valued `snapshot` is refused.
            allowed = {"epoch", "key_id", "identity", "recipient", "snapshot_b64", "sig"}
            if "snapshot" in body or not set(body) <= allowed or not isinstance(body.get("snapshot_b64"), str):
                self._send_json(400, {"error": {"code": "bad_request"}})
                return
            import base64
            try:
                snapshot_bytes = base64.b64decode(body["snapshot_b64"], validate=True)
                body["snapshot"] = json.loads(snapshot_bytes)
            except Exception:
                self._send_json(400, {"error": {"code": "bad_request"}})
                return
            if AUTHZ["approved"]:
                signed = ("agmsg-epoch-v1\n%s\n%s\n%s\n%s" % (
                    self.headers.get("Agmsg-Team-ID", ""), body.get("epoch"), body.get("key_id"),
                    hashlib.sha256(snapshot_bytes).hexdigest())).encode()
                if ed25519_verify(AUTHZ["sign_key"], signed, body.get("sig", "")):
                    AUTHZ["epoch_sig_ok"] += 1
                else:
                    AUTHZ["epoch_sig_bad"] += 1
                    self._send_json(403, {"error": {"code": "signature_invalid"}})
                    return
            if ESCROW_EXISTS and not ESCROW["epochs"]:
                ESCROW["epochs"].append(body)
            for existing in ESCROW["epochs"]:
                if existing["epoch"] == body.get("epoch"):
                    if ESCROW_EXISTS == "samekey_otherrecipient":
                        self._send_json(200, {"status": "exists", "epoch": 1, "key_id": body.get("key_id"),
                                              "recipient": "age1" + "q" * 58})
                        return
                    if ESCROW_EXISTS == "empty":
                        self._send_json(200, {})
                        return
                    self._send_json(200, {"status": "exists", "epoch": existing["epoch"],
                                          "key_id": existing["key_id"], "recipient": existing["recipient"]})
                    return
            ESCROW["epochs"].append(body)
            self._send_json(201, {"status": "registered", "epoch": body["epoch"]})
            return
        if self.path == "/v1/messages":
            if PUSH_FAIL_NEXT[0] > 0:
                PUSH_FAIL_NEXT[0] -= 1
                status, code, message = PUSH_FAIL_NEXT[1], PUSH_FAIL_NEXT[2], PUSH_FAIL_NEXT[3]
                error = {"code": code} if code else "forced-by-fixture"
                if isinstance(error, dict) and message:
                    error["message"] = message
                self._send_json(status, {"error": error})
                return
            try:
                messages = json.loads(raw).get("messages", [])
            except Exception:
                self._send_json(400, {"error": "bad json"})
                return
            team_id = self.headers.get("Agmsg-Team-ID", "")
            if PUSH_GATE:
                with STORE_LOCK:
                    PUSH_GATE_STATE["in_flight"] += 1
                    PUSH_GATE_STATE["max_in_flight"] = max(PUSH_GATE_STATE["max_in_flight"], PUSH_GATE_STATE["in_flight"])
                    if PUSH_GATE_STATE["in_flight"] >= PUSH_GATE:
                        PUSH_GATE_STATE["reached"] = True
                        PUSH_GATE_EVENT.set()
                PUSH_GATE_EVENT.wait(20)
                with STORE_LOCK:
                    PUSH_GATE_STATE["in_flight"] -= 1
            STORE_LOCK.acquire()
            while INJECT_ON_PUSH:
                _inject_message(team_id, INJECT_ON_PUSH.pop(0))
            own = PUSHED_BY_TEAM.setdefault(team_id, [])
            index = PUSHED_INDEX.setdefault(team_id, {})
            acks = []
            for message in messages:
                # An id this server already holds answers with its ORIGINAL
                # sequence as `duplicate` (server/spec/v1.md, POST
                # /v1/messages step 2); only a new id allocates. Without this a
                # retried batch would be stored twice and acked twice.
                known = index.get(message.get("id"))
                if known is not None:
                    acks.append({"id": known["id"], "server_seq": known["server_seq"],
                                 "disposition": "duplicate"})
                    continue
                stored = {
                    "id": message.get("id"),
                    "server_seq": str(len(_log_for(team_id)) + 1),
                    "server_received_at": "2026-01-03T00:00:00.000000Z",
                    "envelope": message.get("envelope"),
                }
                own.append(stored)
                index[stored["id"]] = stored
                PUSHED_MESSAGES.append(stored)
                acks.append({
                    "id": message.get("id"),
                    "server_seq": stored["server_seq"],
                    "disposition": "stored",
                })
            STORE_LOCK.release()
            if PUSH_DROP_REPLY[0] > 0:
                PUSH_DROP_REPLY[0] -= 1
                self.close_connection = True
                try:
                    self.connection.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                return
            # The binding fields the client checks on EVERY response
            # (validateBinding in remote-sync.mjs): without them a push cycle
            # ends in "server/team binding mismatch" after the server has
            # already stored the batch. Same success shape as the spec's
            # example response for this route.
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
                "team_name": REGISTERED_TEAMS.get(team_id, {}).get(
                    "team_name", "pulled-team"),
                "min_available_seq": "0",
                "policy_revision": "0",
                "acks": acks,
            })
            return

        if self.path == "/v1/read-state/sync" and "read-state" in FAIL_NEXT:
            # A round trip that pushed and then failed on its last step.
            self._send_json(503, {"error": {"code": "server-error"}})
            return
        if self.path == "/v1/read-state/sync":
            try:
                READ_STATE_POSTS.append(json.loads(raw))
            except Exception:
                READ_STATE_POSTS.append(None)
            if READ_STATE_DELAY[0]:
                # Late, but not deaf: this server handles one request at a time, so a client that gave up
                # (closed its connection) frees it at once instead of keeping every later request waiting.
                _until = time.time() + READ_STATE_DELAY[0]
                self.connection.setblocking(False)
                while time.time() < _until:
                    try:
                        if self.connection.recv(1, socket.MSG_PEEK) == b"":
                            break
                    except BlockingIOError:
                        pass
                    except OSError:
                        break
                    time.sleep(0.05)
                self.connection.setblocking(True)
            try:
                _posted_team = self.headers.get("Agmsg-Team-ID", "") or PULL_TEAM_ID
                for _update in (json.loads(raw).get("updates") or []):
                    _key = (_posted_team, _update["member_id"])
                    READ_FRONTIERS[_key] = max(READ_FRONTIERS.get(_key, 0), int(_update["server_seq"]))
            except Exception:
                pass
            # Per team, like the pull side: the binding the client checks is
            # the caller's own, and the frontier stream must name exactly that
            # team's members (readStateCycle fails on an omitted frontier), so
            # a registered team answers from what /v1/connect was sent.
            team_id = self.headers.get("Agmsg-Team-ID", "") or PULL_TEAM_ID
            members = sorted(REGISTERED_TEAMS[team_id]["members"]
                             if team_id in REGISTERED_TEAMS else PULL_MEMBERS,
                             key=lambda m: m["member_id"])
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
                "min_available_seq": "0",
                "cipher_profile": TEAM_CIPHER_PROFILE or None,
                "current_seq": str(len(_log_for(team_id))),
                "items": [
                    {"kind": "frontier", "member_id": member["member_id"],
                     "server_seq": str(READ_FRONTIERS.get((team_id, member["member_id"]), 0))}
                    for member in members
                ],
                "next_page_after": None,
                "has_more": False,
            })
            return

        if self.path == "/v1/connect":
            try:
                data = json.loads(raw) if raw else {}
            except Exception:
                self._send_json(400, {"error": {"code": "invalid-request"}})
                return
            team_id = data.get("team_id", "")
            if APPROVAL_ORG_FILE:
                token = self.headers.get("Authorization", "").removeprefix("Bearer ")
                org = TOKEN_ORGS.get(token)
                if not org or (team_id in TEAM_ORGS and TEAM_ORGS[team_id] != org):
                    self._send_json(404, {"error": {"code": "not_found", "message": "team not found"}})
                    return
                TEAM_ORGS[team_id] = org
            # What a device scoped to a widened grant list must send: the header naming the team.
            # Agmsg-Team-Mode rides with it here, not read elsewhere in this file: the claim is
            # whichever request first names the team, and for a brand-new team that is this one.
            DEVICE_STATE.setdefault("connect_team_headers", []).append(
                [team_id, self.headers.get("Agmsg-Team-ID", ""), self.headers.get("Agmsg-Team-Mode", "")])
            if PER_TEAM_GRANTS and team_id not in GRANTED_TEAM_IDS:
                self._send_json(404, {"protocol_version": 1,
                                      "error": {"code": "team-not-found", "message": "team is not provisioned"}})
                return
            if team_id in REGISTERED_TEAM_IDS:
                self._send_json(409, {"protocol_version": 1,
                                      "error": {"code": "team-already-exists"}})
                return
            REGISTERED_TEAM_IDS.add(team_id)
            # What the server now holds for this team. The real one stores the
            # name and roster it was sent and answers /v1/capabilities and
            # /v1/members from that; reading them back is how a client that
            # lost this response rebuilds its binding, so the mock has to hold
            # them too or that path cannot be tested honestly.
            REGISTERED_TEAMS[team_id] = {
                "team_name": CONNECT_TEAM_NAME or data.get("team_name", ""),
                # The DECLARATION, kept as sent. A repeat connect must not be
                # able to restate it, so reads answer from here, not from
                # whatever the later caller asked for.
                "cipher_profile": data.get("cipher_profile"),
                "members": [{"member_id": m.get("member_id", ""),
                             "name": m.get("name", ""),
                             "registrations": []}
                            for m in data.get("members", [])],
            }
            global DROP_NEXT_CONNECT
            if DROP_NEXT_CONNECT:
                # The registration is committed and the client is told nothing.
                # This is the POST that succeeded on the server and whose
                # response never arrived -- the one case where a retry finds a
                # team it owns and holds no binding for it.
                DROP_NEXT_CONNECT = False
                self.close_connection = True
                try:
                    self.connection.close()
                except Exception:
                    pass
                return
            # The capability snapshot the client reads back into its binding.
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
                # Normally the server answers with the name it was given, which
                # is why local and remote names are the same in every other
                # case here. MOCK_CONNECT_TEAM_NAME makes them differ, so a
                # test can see which of the two a message is quoting.
                "team_name": CONNECT_TEAM_NAME or data.get("team_name", ""),
                "min_available_seq": "0",
                "cipher_profile": TEAM_CIPHER_PROFILE or None,
                "current_seq": "0",
                "next_sequence_boundary": "1",
                "accepted_envelope_versions": [1],
                "write_allowed_ciphers": CONNECT_CIPHERS,
                "policy_revision": "0",
                "effective_from_seq": "1",
                "max_blob_bytes": "1048576",
                "policy_history": [{"policy_revision": "0",
                                    "effective_from_seq": "1",
                                    "accepted_envelope_versions": [1],
                                    "write_allowed_ciphers": CONNECT_CIPHERS}],
                **({"features": TEAM_FEATURES} if TEAM_FEATURES else {}),
            })
            return

        if self.path == "/v1/roster-snapshot":
            if ROSTER_SNAPSHOT_WRITE_STATUS:
                self._send_json(int(ROSTER_SNAPSHOT_WRITE_STATUS),
                                 {"error": {"code": ROSTER_SNAPSHOT_WRITE_CODE}})
                return
            try:
                data = json.loads(raw) if raw else {}
            except Exception:
                self._send_json(400, {"error": {"code": "invalid-request"}})
                return
            team_id = self.headers.get("Agmsg-Team-ID", "")
            ROSTER_SNAPSHOTS[team_id] = {
                "sequence": data.get("sequence", ""),
                "epoch": data.get("epoch", 0),
                "blob": data.get("blob", ""),
            }
            self._send_json(200, {
                "protocol_version": 1,
                "server_instance_id": CONNECT_SERVER_ID,
                "team_id": team_id,
                "sequence": ROSTER_SNAPSHOTS[team_id]["sequence"],
                "epoch": ROSTER_SNAPSHOTS[team_id]["epoch"],
            })
            return

        self._send_json(404, {"error": "not found"})


def _close_inherited_fds():
    # #1107: this mock outlives the command that starts it -- every test backgrounds
    # it and it runs until killed -- so every descriptor it inherits it holds for
    # as long as it runs. Under a parallel bats run that inheritance included the
    # harness's own high-numbered pipes (measured: fd 143 and 146), and bats then
    # waited forever for an EOF this process was keeping from arriving, hanging the
    # whole shard even though every test had already reported ok. The start sites
    # close fd 3 by name (`3>&-`), which never reaches 143/146.
    #
    # The fix mirrors scripts/lib/close-fds.sh for the sync engine: close every
    # descriptor at or above 3 that we inherited, BEFORE the listen socket is
    # opened so it gets a fresh, un-closed fd. 0/1/2 are kept -- stdin is
    # /dev/null, the port is printed on stdout, and stderr carries the log.
    # Enumerate /dev/fd when present (exact, and reaches the high fds a fixed
    # range would still cover but is cheaper than sweeping to the rlimit); fall
    # back to a bounded range otherwise. Closing an already-closed fd is ignored.
    keep = (0, 1, 2)
    try:
        fds = [int(e) for e in os.listdir("/dev/fd") if e.isdigit()]
    except OSError:
        fds = list(range(3, 256))
    for fd in fds:
        if fd in keep:
            continue
        try:
            os.close(fd)
        except OSError:
            pass


def _report_open_fds(path):
    # Test-only (#1107). After the close above, write this process's open
    # descriptors so a test can prove nothing the harness opened survived. It is
    # read against a BASELINE (this same report with nothing extra inherited),
    # the way test_engine_inherited_fds.bats does for the engine: the descriptor
    # the listing itself opens appears in both and cancels, so only a leaked
    # inherited fd shows as a difference. The list is taken before this file is
    # opened, so the report's own fd is not counted.
    try:
        entries = sorted(int(e) for e in os.listdir("/dev/fd") if e.isdigit())
    except OSError:
        entries = []
    with open(path, "w") as fh:
        fh.write("".join("%d\n" % fd for fd in entries))


def main():
    _close_inherited_fds()
    report = os.environ.get("MOCK_FD_REPORT", "")
    if report:
        _report_open_fds(report)
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = (ThreadedLoopbackHTTPServer if PUSH_GATE else LoopbackHTTPServer)(("127.0.0.1", port), Handler)
    print(server.server_port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
