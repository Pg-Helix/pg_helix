-- Whatever earlier tests left registered must still be consistent (0.3.0).
-- The rows listed are fixtures those tests wrote into helix_ai.derived_value
-- by hand, with made-up digests and no jobs (register_basic, sources 1-2;
-- register_composite_key; status_view, source 5; k3_model_revision_identity,
-- source 18). Any other row is a bug.
SELECT source_id, source_key, problem FROM helix_ai.check_consistency() ORDER BY 1, source_key::text, 3;

-- Enriched views live in the registered table's own schema (public), not in
-- the extension, so they are not extension members -- CASCADE is required
-- and expected, the same as dropping any table other objects depend on.
-- Extension-owned objects (helix_ai itself and everything in it) are still
-- removed cleanly.
DROP EXTENSION helix CASCADE;
SELECT count(*) AS leftover_schema FROM pg_namespace WHERE nspname = 'helix_ai';
