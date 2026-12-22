-- unregister_source while the writer's capture is uncommitted.
SET helix.tenant = 'cc-tenant';
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
SELECT helix_ai.unregister_source(s.id) FROM helix_ai.source s WHERE s.table_name = 'cc_uw';
INSERT INTO public.cc_uw_results VALUES ('unregister', 'done');
