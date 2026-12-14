-- The HOLDER: once the worker holds a 2-second lease, locks the job's row
-- and keeps it until the worker's publish_result is waiting on it and the
-- lease has run out. In 0.2.0 publish_result compared the deadline with
-- now(), the time its statement started, so a publish that began inside
-- the lease and got the lock after it was accepted.
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
BEGIN
    FOR i IN 1..400 LOOP
        EXIT WHEN EXISTS (SELECT 1 FROM helix_ai.job WHERE lease_epoch > 0);
        PERFORM pg_sleep(0.02);
    END LOOP;
END $$;
BEGIN;
SELECT count(*) AS locked FROM (SELECT 1 FROM helix_ai.job FOR UPDATE) AS j;
DO $$
BEGIN
    FOR i IN 1..400 LOOP
        IF EXISTS (SELECT 1 FROM pg_stat_activity
                   WHERE datname = current_database() AND pg_backend_pid() = ANY (pg_blocking_pids(pid))) THEN
            -- The worker waits on this lock; hold it past the lease's end.
            PERFORM pg_sleep(greatest(0, extract(epoch FROM (SELECT max(deadline) FROM helix_ai.job) - clock_timestamp())) + 0.3);
            RETURN;
        END IF;
        PERFORM pg_sleep(0.02);
    END LOOP;
    RAISE EXCEPTION 'publish_result never waited on the job lock';
END $$;
COMMIT;
INSERT INTO public.cc_lw_results VALUES ('holder', 'committed');
