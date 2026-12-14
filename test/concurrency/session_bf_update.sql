-- The WRITER: changes the row backfill's scan read. Holds its transaction open until backfill waits on it.
SET helix.tenant = 'cc-tenant';
BEGIN;
UPDATE public.cc_bf SET body = 'new' WHERE id = 1;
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
