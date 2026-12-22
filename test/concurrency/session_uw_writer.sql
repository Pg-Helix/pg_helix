-- The WRITER: an insert captured (its value row references the
-- registration) but not committed when unregister_source starts; it
-- commits once unregister_source waits for it.
SET helix.tenant = 'cc-tenant';
BEGIN;
INSERT INTO public.cc_uw VALUES (2, 'new');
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
    RAISE EXCEPTION 'unregister_source session never blocked on the writer';
END $$;
COMMIT;
INSERT INTO public.cc_uw_results VALUES ('writer', 'committed');
