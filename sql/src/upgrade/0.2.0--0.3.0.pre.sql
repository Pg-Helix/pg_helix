-- Upgrade 0.2.0 -> 0.3.0, part 1: changes to tables, types and other
-- objects, made before the functions below are replaced. ci/upgrade-check.sh
-- fails if an upgraded install's catalog differs from a fresh install.

-- Leases (0.3.0): a job's retry time is kept apart from its lease's end,
-- and a lease records the role holding it. 0.2.0 kept the retry time in
-- deadline; open jobs become claimable at that time, and leases held while
-- upgrading end (their workers get stale_lease).
ALTER TABLE helix_ai.job ADD COLUMN available_at timestamptz, ADD COLUMN leased_by oid;
UPDATE helix_ai.job SET available_at = deadline, deadline = NULL
WHERE completed_at IS NULL AND NOT dead_letter AND deadline IS NOT NULL;
