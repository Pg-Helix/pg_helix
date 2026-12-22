\ir _install.sql
-- A table with one registration (rev A); register_source adds rev B below.
CREATE TABLE public.cc_rw (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_rw', 'embed-v1', 'cc-rev-a', 'pipeline-v1') IS NOT NULL;
INSERT INTO public.cc_rw VALUES (1, 'old');
CREATE TABLE public.cc_rw_results (session text PRIMARY KEY, outcome text NOT NULL);
