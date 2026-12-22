-- register_source (a second registration) and backfill while the writer's
-- update is uncommitted.
SET helix.tenant = 'cc-tenant';
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
SELECT helix_ai.register_source('public', 'cc_rw', 'embed-v1', 'cc-rev-b', 'pipeline-v1') IS NOT NULL;
SELECT helix_ai.backfill(s.id) FROM helix_ai.source s WHERE s.table_name = 'cc_rw' AND s.model_revision = 'cc-rev-b';
INSERT INTO public.cc_rw_results VALUES ('register', 'done');
