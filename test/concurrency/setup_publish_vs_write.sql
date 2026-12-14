\ir _install.sql

CREATE TABLE public.cc_pw (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_pw', 'embed-v1', 'cc-pw-rev', 'pipeline-v1');
INSERT INTO public.cc_pw VALUES (1, 'old');

-- The worker's leased job, handed to session_pw_worker.sql. Claimed by
-- helix_worker itself: a lease is the claiming role's (0.3.0).
CREATE TABLE public.cc_pw_job (LIKE helix_ai.job);
GRANT SELECT, INSERT ON public.cc_pw_job TO helix_worker;
SET ROLE helix_worker;
INSERT INTO public.cc_pw_job SELECT * FROM helix_ai.claim_job('embed-v1:cc-pw-rev', 300);
RESET ROLE;
CREATE TABLE public.cc_pw_results (session text PRIMARY KEY, outcome text NOT NULL);
GRANT SELECT, INSERT ON public.cc_pw_results TO helix_worker;
