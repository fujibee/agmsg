-- The snapshot bytes exactly as a device signed and sent them, kept for audit beside the parsed
-- snapshot the handoff is built from. Null for epochs registered before signed epochs existed.
ALTER TABLE team_key_epochs ADD COLUMN IF NOT EXISTS snapshot_bytes BYTEA;
