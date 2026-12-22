\ir _install.sql

-- A table registered once and unregistered: helix's triggers are left on it.
CREATE TABLE public.cc_rw (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.unregister_source(helix_ai.register_source('public', 'cc_rw', 'embed-v1', 'cc-rw-rev', 'pipeline-v1'));
INSERT INTO public.cc_rw VALUES (1, 'old');
CREATE TABLE public.cc_rw_results (session text PRIMARY KEY, outcome text NOT NULL);
