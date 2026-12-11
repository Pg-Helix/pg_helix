-- The WRITER, DELETE variant of session_refresh_update.sql: its DELETE
-- (and the capture trigger's tombstone lock on the sidecar row) is taken
-- before the gate, so request_refresh reads the row while the DELETE is
-- uncommitted. It commits only after pg_locks shows the refresh session
-- blocked on this transaction.
SET helix.tenant = 'cc-tenant';
BEGIN;
DELETE FROM public.cc_refresh WHERE id = 1;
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
