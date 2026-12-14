-- The WRITER: deletes the row and inserts it again (a new incarnation). Holds its transaction open until backfill waits on it.
SET helix.tenant = 'cc-tenant';
BEGIN;
DELETE FROM public.cc_bf WHERE id = 1;
INSERT INTO public.cc_bf VALUES (1, 'again');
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
    RAISE EXCEPTION 'backfill never waited on the writer';
END $$;
COMMIT;
