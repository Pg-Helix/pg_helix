-- Partitioned tables: unsafe set-ups are refused, not warned about (0.3.0).
-- In 0.2.0 each went through with a WARNING: a partition left without its
-- TRUNCATE guard, or rows that left a table with row-level security kept
-- their values.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k17', NULL);
SET helix.tenant = 'k17';

-- 1. The caller may not add a trigger to one of the partitions.
CREATE TABLE public.k17_a (id int PRIMARY KEY) PARTITION BY RANGE (id);
CREATE TABLE public.k17_a_1 PARTITION OF public.k17_a FOR VALUES FROM (0) TO (10);
CREATE ROLE k17_app NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO k17_app;
GRANT SELECT, TRIGGER ON public.k17_a TO k17_app;
SET ROLE k17_app;
SELECT helix_ai.register_source('public', 'k17_a', 'k17-model', 'rev1', 'pipeline-v1');
RESET ROLE;
SELECT count(*) AS registrations FROM helix_ai.source WHERE table_name = 'k17_a';

-- 2. helix_owner may not add a trigger to a partition being attached.
CREATE TABLE public.k17_b (id int PRIMARY KEY) PARTITION BY RANGE (id);
SELECT helix_ai.register_source('public', 'k17_b', 'k17-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
CREATE TABLE public.k17_b_1 (id int PRIMARY KEY);
REVOKE TRIGGER ON public.k17_b_1 FROM helix_owner;
ALTER TABLE public.k17_b ATTACH PARTITION public.k17_b_1 FOR VALUES FROM (0) TO (10);
SELECT count(*) AS partitions FROM pg_inherits WHERE inhparent = 'public.k17_b'::regclass;

-- 3. Row-level security on the table hides rows from helix_owner, so the
-- rows a detached partition took along cannot be told: refused.
CREATE TABLE public.k17_c (id int PRIMARY KEY, body text) PARTITION BY RANGE (id);
CREATE TABLE public.k17_c_1 PARTITION OF public.k17_c FOR VALUES FROM (0) TO (10);
SELECT helix_ai.register_source('public', 'k17_c', 'k17-model', 'rev1', 'pipeline-v1') AS k17_c_id \gset
INSERT INTO public.k17_c VALUES (1, 'one');
ALTER TABLE public.k17_c ENABLE ROW LEVEL SECURITY;
CREATE POLICY k17_c_mine ON public.k17_c USING (body = 'mine');
ALTER TABLE public.k17_c DETACH PARTITION public.k17_c_1;
SELECT count(*) AS partitions FROM pg_inherits WHERE inhparent = 'public.k17_c'::regclass;
-- With row-level security off for the change, in one transaction, it
-- goes through and the row's value is marked deleted.
BEGIN;
ALTER TABLE public.k17_c DISABLE ROW LEVEL SECURITY;
ALTER TABLE public.k17_c DETACH PARTITION public.k17_c_1;
ALTER TABLE public.k17_c ENABLE ROW LEVEL SECURITY;
COMMIT;
SELECT status FROM helix_ai.derived_value WHERE source_id = :k17_c_id;
-- With no live value there is nothing to tell: allowed even with
-- row-level security on.
CREATE TABLE public.k17_c_2 PARTITION OF public.k17_c FOR VALUES FROM (10) TO (20);
DROP TABLE public.k17_c_2;
RESET helix.tenant;

DROP TABLE public.k17_a, public.k17_b, public.k17_b_1, public.k17_c, public.k17_c_1 CASCADE;
DROP OWNED BY k17_app;
DROP ROLE k17_app;
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k17';
