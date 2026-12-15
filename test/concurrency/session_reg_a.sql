-- Tenant A registers the table and keeps its transaction open until B's
-- registration waits on it.
SET helix.tenant = 'cc-a';
BEGIN;
SELECT helix_ai.register_source('public', 'cc_reg', 'cc-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
BEGIN
    FOR i IN 1..400 LOOP
        IF EXISTS (SELECT 1 FROM pg_stat_activity
                   WHERE datname = current_database() AND pg_backend_pid() = ANY (pg_blocking_pids(pid))) THEN
            RETURN;
        END IF;
        PERFORM pg_sleep(0.05);
    END LOOP;
    RAISE EXCEPTION 'tenant B never waited on tenant A';
END $$;
COMMIT;
INSERT INTO public.cc_reg_results VALUES ('a', 'registered');
