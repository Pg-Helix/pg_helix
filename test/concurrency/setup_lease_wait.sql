\ir _install.sql

CREATE TABLE public.cc_lw (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_lw', 'embed-v1', 'cc-lw-rev', 'pipeline-v1');
INSERT INTO public.cc_lw VALUES (1, 'only');
CREATE TABLE public.cc_lw_results (session text PRIMARY KEY, outcome text NOT NULL);
GRANT SELECT, INSERT ON public.cc_lw_results TO helix_worker;
