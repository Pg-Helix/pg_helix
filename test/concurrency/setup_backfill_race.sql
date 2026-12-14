\ir _install.sql

-- A row from before register_source: it has no value, so backfill queues it.
CREATE TABLE public.cc_bf (id bigint PRIMARY KEY, body text);
INSERT INTO public.cc_bf VALUES (1, 'old');
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_bf', 'embed-v1', 'cc-bf-rev', 'pipeline-v1');
