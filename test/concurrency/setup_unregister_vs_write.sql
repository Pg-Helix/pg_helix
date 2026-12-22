\ir _install.sql

CREATE TABLE public.cc_uw (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_uw', 'embed-v1', 'cc-uw-rev', 'pipeline-v1');
INSERT INTO public.cc_uw VALUES (1, 'old');
CREATE TABLE public.cc_uw_results (session text PRIMARY KEY, outcome text NOT NULL);
