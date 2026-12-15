-- Tenant B, in REPEATABLE READ: its snapshot is taken before A commits, so
-- it cannot see A's registration; it must get a serialization failure to
-- retry, not an internal error.
SET helix.tenant = 'cc-b';
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) AS snapshot_taken FROM helix_ai.tenant_member;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
BEGIN
    PERFORM helix_ai.register_source('public', 'cc_reg', 'cc-model', 'rev1', 'pipeline-v1');
    INSERT INTO public.cc_reg_results VALUES ('b', 'registered');
EXCEPTION WHEN OTHERS THEN
    INSERT INTO public.cc_reg_results VALUES ('b', SQLSTATE || ' ' || SQLERRM);
END $$;
COMMIT;
