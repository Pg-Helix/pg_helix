-- The WRITER: an update whose trigger found no registration, not yet
-- committed when register_source starts; it commits once register_source
-- waits for it (0.4.0; before, register_source reused the trigger without
-- waiting, and backfill queued the old content).
SET helix.tenant = 'cc-tenant';
BEGIN;
UPDATE public.cc_rw SET body = 'new' WHERE id = 1;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
BEGIN
    FOR i IN 1..400 LOOP
        IF EXISTS (
            SELECT 1 FROM pg_stat_activity
            WHERE datname = current_database()
              AND pg_backend_pid() = ANY (pg_blocking_pids(pid))
        ) THEN
            RETURN;
        END IF;
        PERFORM pg_sleep(0.05);
    END LOOP;
    RAISE EXCEPTION 'register_source session never blocked on the writer';
END $$;
COMMIT;
INSERT INTO public.cc_rw_results VALUES ('writer', 'committed');
