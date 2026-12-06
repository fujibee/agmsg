-- Claim-generation fence (expand only).
--
-- A gateway in front of this server may send the generation of the claim it
-- verified (header Agmsg-Claim-Generation). The generation is stored on the
-- team row the connect creates and compared on every later request that names
-- the team, so a request from an older claim of the same team id can never
-- write into a team a newer claim created.
--
-- NULL means the row was made without a generation (a direct client, or before
-- this migration). A request that carries a generation is accepted against such
-- a row, and a write on it (or a repeat connect) stores that generation, so the
-- row is held to that claim from then on; a request without one behaves
-- exactly as before.
ALTER TABLE teams ADD COLUMN IF NOT EXISTS claim_generation NUMERIC(20, 0);

-- One row per released team id: the highest generation ever released for it.
-- Written only by a release (recordRelease in src/claim-fence.ts, in the same
-- transaction as the purge), raised only by a later release, read by connect.
-- Kept: a release is rare and the row is two short columns. A connect that
-- carries a generation at or below it is refused, so a connect that was slow
-- enough to arrive after the release cannot create the team again.
CREATE TABLE IF NOT EXISTS team_release_tombstones (
  team_id UUID PRIMARY KEY,
  released_generation NUMERIC(20, 0) NOT NULL
);
