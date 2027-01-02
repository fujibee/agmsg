-- Read state as covered ranges of server_seq per member (feature
-- read-state-ranges). One row per range; lo..hi are inclusive sequences of the
-- team stream. member_id is opaque, with no foreign key to members, the same
-- way read_frontiers and read_exact have been since 003 (late joiners).
--
-- This migration only adds. read_frontiers and read_exact stay, so an older
-- server image can still run on this database after a rollback. Their facts
-- are unioned into read_ranges by the server on every start, not here, so
-- reads an older image wrote in between are picked up when the newer image
-- returns.
--
-- Idempotent.
CREATE TABLE IF NOT EXISTS read_ranges (
  team_id UUID NOT NULL,
  member_id UUID NOT NULL,
  lo BIGINT NOT NULL CHECK (lo >= 0),
  hi BIGINT NOT NULL,
  PRIMARY KEY (team_id, member_id, lo),
  CHECK (hi >= lo)
);
