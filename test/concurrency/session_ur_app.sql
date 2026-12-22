-- The APP: reads <table>_ai, then (once unregister_source waits for it)
-- writes the table, in one transaction. With unregister_source holding
-- the table while waiting for the view, this was a deadlock.
SET helix.tenant = 'cc-tenant';
BEGIN;
SELECT count(*) FROM public.cc_ur_ai;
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
    RAISE EXCEPTION 'unregister_source session never blocked on the app';
END $$;
UPDATE public.cc_ur SET body = 'new' WHERE id = 1;
COMMIT;
INSERT INTO public.cc_ur_results VALUES ('app', 'committed');
