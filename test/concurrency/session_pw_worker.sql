-- The WORKER: publishes its leased job while the writer holds the row.
SET ROLE helix_worker;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
INSERT INTO public.cc_pw_results
SELECT 'worker', helix_ai.publish_result(job_id, lease_epoch, source_digest, target_model, pipeline_version, '"late"')::text
FROM public.cc_pw_job;
