-- The WORKER: claims with a 2-second lease, waits until the holder has the
-- job's row locked, then publishes, still inside its lease.
SET ROLE helix_worker;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
SELECT j.* FROM helix_ai.claim_job('embed-v1:cc-lw-rev', 2) AS j \gset
DO $$
BEGIN
    FOR i IN 1..400 LOOP
        EXIT WHEN EXISTS (SELECT 1 FROM pg_locks l
                          WHERE l.relation = 'helix_ai.job'::regclass AND l.mode = 'RowShareLock'
                            AND l.granted AND l.pid <> pg_backend_pid());
        PERFORM pg_sleep(0.02);
    END LOOP;
END $$;
-- Proof the publish starts inside the lease (else 0.2.0 refused it too).
INSERT INTO public.cc_lw_results VALUES ('worker_started_in_lease', (clock_timestamp() < :'deadline'::timestamptz)::text);
INSERT INTO public.cc_lw_results
VALUES ('worker', helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"late"')::text);
