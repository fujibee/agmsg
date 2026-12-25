-- Accounts profile: the token contract (#604 Part 2). Idempotent like every
-- migration here; created in every profile and used only when
-- AGMSG_PROFILE=accounts.

-- The device's Ed25519 signing key. The long-lived credential: a 15-minute
-- access token is minted only against a fresh signature from this key, so a
-- copied token alone cannot mint another one.
ALTER TABLE devices ADD COLUMN IF NOT EXISTS device_sign_key TEXT;
DO $$ BEGIN
  ALTER TABLE devices ADD CONSTRAINT devices_sign_key_shape
    CHECK (device_sign_key IS NULL OR device_sign_key ~ '^[A-Za-z0-9_-]{43}$');
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

-- The capability secret is gone from the token contract: a device is bound
-- with its keys at approval and never gets a secret. Existing rows (the
-- capability-URL contract, still read until both servers have moved) keep
-- theirs; new rows leave both columns null. UNIQUE allows any number of nulls.
ALTER TABLE devices ALTER COLUMN secret_prefix DROP NOT NULL;
ALTER TABLE devices ALTER COLUMN secret_hash DROP NOT NULL;

-- The device's team grants. NULL means "all of the org's teams" (the
-- re-plan, 2026-12-02: one owner account today, so grants start as "all").
-- A non-null array is the device's own team set once per-device grants narrow it.
ALTER TABLE devices ADD COLUMN IF NOT EXISTS team_grants UUID[];

-- The last time this device was issued an access token. Idle expiry (90 days
-- unused) reads this, not created_at or activated_at: a device used
-- yesterday and approved a year ago must not expire.
ALTER TABLE devices ADD COLUMN IF NOT EXISTS last_token_at TIMESTAMPTZ;

-- A server-issued nonce a device signs to prove possession of its signing key.
-- Single use (deleted on consumption) and short-lived (60s); stored as a
-- digest so a database read never yields a usable nonce. device_id is NOT a
-- foreign key: /v1/token/nonce must answer any device id, known or not, with
-- no existence oracle, and an unknown device's nonce simply never verifies.
CREATE TABLE IF NOT EXISTS device_nonces (
  nonce_hash BYTEA PRIMARY KEY CHECK (octet_length(nonce_hash) = 32),
  device_id TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  expires_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX IF NOT EXISTS device_nonces_device ON device_nonces (device_id);

-- An issued access token. Independent of every other token for the same
-- device: issuing one never revokes another, so
-- the engine, `once`, escrow-install and status can each hold their own.
-- Opaque, 256-bit, stored only as sha256; 15-minute lifetime from expires_at.
CREATE TABLE IF NOT EXISTS access_tokens (
  token_hash BYTEA PRIMARY KEY CHECK (octet_length(token_hash) = 32),
  device_id UUID NOT NULL REFERENCES devices (device_id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  expires_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX IF NOT EXISTS access_tokens_device ON access_tokens (device_id);

-- The keys a machine sends at /v1/device/code travel with the grant until
-- approval binds them into the device row in the same transaction (closes
-- the old "empty key slot" gap: no device row, hence no secret or token, ever
-- exists without both keys).
ALTER TABLE device_grants ADD COLUMN IF NOT EXISTS device_recipient TEXT;
ALTER TABLE device_grants ADD COLUMN IF NOT EXISTS device_sign_key TEXT;
