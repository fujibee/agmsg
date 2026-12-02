-- Cutover (#604 Part 2): a device minted under the capability-URL contract
-- has no device_sign_key -- it never went through approval binding a key,
-- the token contract's only path to a live device now. It cannot
-- authenticate under the new contract (no key to sign a nonce with), but it
-- was never revoked by this migration's predecessors, so it still holds its
-- (team_id, name) slot: a machine running `remote.sh reapprove <team>` under
-- its old name gets refused with machine_exists, by a device that itself can
-- never again be reached. Matches the cutover design (every old credential
-- is revoked): mark every such row revoked here, once, so the name frees and
-- the device drops off the live list; idempotent like every migration here.
UPDATE devices SET revoked_at = clock_timestamp()
 WHERE revoked_at IS NULL AND device_sign_key IS NULL;
