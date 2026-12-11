-- The WRITER: its UPDATE (and the capture trigger's lock on the sidecar
-- row) is taken BEFORE it reaches the gate, so once the gate opens the
-- other session's request_refresh always starts while this UPDATE is
-- still uncommitted -- the R6 interleaving. It then commits only after
-- pg_locks shows the refresh session blocked on this transaction: a
-- bounded wait on a condition, not a sleep that hopes the other session
-- got far enough.
SET helix.tenant = 'cc-tenant';
BEGIN;
UPDATE public.cc_refresh SET body = 'new' WHERE id = 1;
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
    RAISE EXCEPTION 'request_refresh session never blocked on the writer';
END $$;
COMMIT;
