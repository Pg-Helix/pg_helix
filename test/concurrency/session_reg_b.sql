-- Tenant B registers the same table meanwhile; its outcome is recorded.
SET helix.tenant = 'cc-b';
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
BEGIN
    PERFORM helix_ai.register_source('public', 'cc_reg', 'cc-model', 'rev1', 'pipeline-v1');
    INSERT INTO public.cc_reg_results VALUES ('b', 'registered');
EXCEPTION WHEN OTHERS THEN
    INSERT INTO public.cc_reg_results VALUES ('b', SQLERRM);
END $$;
