\ir _install.sql

CREATE TABLE public.cc_pw (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_pw', 'embed-v1', 'cc-pw-rev', 'pipeline-v1');
INSERT INTO public.cc_pw VALUES (1, 'old');

-- The worker's leased job, handed to session_pw_worker.sql.
CREATE TABLE public.cc_pw_job AS SELECT * FROM helix_ai.claim_job('embed-v1:cc-pw-rev', 300);
GRANT SELECT ON public.cc_pw_job TO helix_worker;
CREATE TABLE public.cc_pw_results (session text PRIMARY KEY, outcome text NOT NULL);
GRANT SELECT, INSERT ON public.cc_pw_results TO helix_worker;
