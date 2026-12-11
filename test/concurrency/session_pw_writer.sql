-- The WRITER: a write that leaves the row's content unchanged locks its
-- derived_value row (capture's upsert) before the gate. Once the worker's
-- publish_result is blocked on this transaction, a real change closes the
-- worker's job as superseded. In 0.2.0 before this fix publish_result held
-- the job's lock while waiting for the derived_value row: a deadlock.
SET helix.tenant = 'cc-tenant';
BEGIN;
UPDATE public.cc_pw SET body = body WHERE id = 1;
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
    RAISE EXCEPTION 'publish_result session never blocked on the writer';
END $$;
UPDATE public.cc_pw SET body = 'new' WHERE id = 1;
COMMIT;
INSERT INTO public.cc_pw_results VALUES ('writer', 'committed');
