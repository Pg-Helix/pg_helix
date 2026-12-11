\ir _install.sql

CREATE TABLE public.cc_dw (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_dw', 'embed-v1', 'cc-dw-rev', 'pipeline-v1');
INSERT INTO public.cc_dw VALUES (1, 'old');

-- A job with its one attempt used and its lease expired: the next claim
-- dead-letters it.
SELECT job_id FROM helix_ai.claim_job('embed-v1:cc-dw-rev', 30, 1) AS j \gset
UPDATE helix_ai.job SET deadline = now() - interval '1 second' WHERE job_id = :'job_id';
CREATE TABLE public.cc_dw_results (session text PRIMARY KEY, outcome text NOT NULL);
GRANT SELECT, INSERT ON public.cc_dw_results TO helix_worker;
