-- The CLAIM, while the value is locked: the exhausted job is due to be
-- dead-lettered.
SET ROLE helix_worker;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
INSERT INTO public.cc_dl_results
SELECT 'claim', CASE WHEN helix_ai.claim_job('embed-v1:cc-dl-rev', 30, 1) IS NULL THEN 'none' ELSE 'claimed' END;
