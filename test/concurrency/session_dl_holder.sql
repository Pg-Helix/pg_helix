-- The HOLDER: locks the row's value without changing it (as a reader, a
-- worker's publish or backfill may), and keeps it until the claim is done.
-- In 0.2.0 claim_job then dead-lettered the job but skipped the locked
-- value, which stayed pending with no job, never to be computed.
SET helix.tenant = 'cc-tenant';
BEGIN;
SELECT count(*) AS locked FROM (SELECT 1 FROM helix_ai.derived_value FOR UPDATE) AS v;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
BEGIN
    FOR i IN 1..400 LOOP
        EXIT WHEN EXISTS (SELECT 1 FROM public.cc_dl_results WHERE session = 'claim');
        PERFORM pg_sleep(0.02);
    END LOOP;
END $$;
COMMIT;
