\ir _install.sql

CREATE TABLE public.cc_ur (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_ur', 'embed-v1', 'cc-ur-rev', 'pipeline-v1');
INSERT INTO public.cc_ur VALUES (1, 'old');
CREATE TABLE public.cc_ur_results (session text PRIMARY KEY, outcome text NOT NULL);
