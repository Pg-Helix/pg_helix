-- The CLAIM: dead-letters the exhausted job while the writer holds the row.
SET ROLE helix_worker;
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
INSERT INTO public.cc_dw_results
SELECT 'claim', CASE WHEN helix_ai.claim_job('embed-v1:cc-dw-rev', 30, 1) IS NULL THEN 'none' ELSE 'claimed' END;
