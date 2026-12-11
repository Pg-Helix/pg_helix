-- The WRITER: a no-op write locks the row's derived_value row before the
-- gate. It waits (bounded) until the claim session has either finished or
-- is blocked on this transaction, then makes a real change, which closes
-- the job. Before the fix claim_job held the job's lock while waiting for
-- the derived_value row, and this second UPDATE deadlocked with it.
SET helix.tenant = 'cc-tenant';
BEGIN;
UPDATE public.cc_dw SET body = body WHERE id = 1;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
BEGIN
    FOR i IN 1..400 LOOP
        IF EXISTS (SELECT 1 FROM public.cc_dw_results WHERE session = 'claim')
           OR EXISTS (SELECT 1 FROM pg_stat_activity
                      WHERE datname = current_database() AND pg_backend_pid() = ANY (pg_blocking_pids(pid))) THEN
            RETURN;
        END IF;
        PERFORM pg_sleep(0.05);
    END LOOP;
    RAISE EXCEPTION 'claim session neither finished nor blocked';
END $$;
UPDATE public.cc_dw SET body = 'new' WHERE id = 1;
COMMIT;
INSERT INTO public.cc_dw_results VALUES ('writer', 'committed');
