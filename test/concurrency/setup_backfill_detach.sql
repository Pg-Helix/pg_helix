\ir _install.sql

-- Rows from before register_source in two partitions.
CREATE TABLE public.cc_bfp (id bigint PRIMARY KEY, body text) PARTITION BY RANGE (id);
CREATE TABLE public.cc_bfp_1 PARTITION OF public.cc_bfp FOR VALUES FROM (0) TO (10);
CREATE TABLE public.cc_bfp_2 PARTITION OF public.cc_bfp FOR VALUES FROM (10) TO (20);
INSERT INTO public.cc_bfp VALUES (1, 'leaves'), (11, 'stays');
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_bfp', 'embed-v1', 'cc-bfp-rev', 'pipeline-v1');
