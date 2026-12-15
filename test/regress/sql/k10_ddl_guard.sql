-- Schema changes to a registered table (0.2.0). In 0.1.0 each of these
-- succeeded and capture then went silently wrong: keys built from columns
-- that changed, a renamed table no longer found, rows leaving with their
-- values still 'ready'.
SET helix.tenant = 'k4-tenant';
CREATE TABLE public.k10_docs (id int PRIMARY KEY, body text, note text);
SELECT helix_ai.register_source('public', 'k10_docs', 'k10-model', 'rev1', 'pipeline-v1', p_columns => '{body}') AS k10_source_id \gset

-- Refused: the key, a key column's name, a tracked column, the table's name.
ALTER TABLE public.k10_docs DROP CONSTRAINT k10_docs_pkey;
ALTER TABLE public.k10_docs RENAME COLUMN id TO doc_id;
ALTER TABLE public.k10_docs RENAME COLUMN body TO content;
ALTER TABLE public.k10_docs DROP COLUMN body CASCADE;
ALTER TABLE public.k10_docs RENAME TO k10_documents;
CREATE SCHEMA k10_other;
ALTER TABLE public.k10_docs SET SCHEMA k10_other;
-- Disabling or dropping helix's triggers would let changes through.
ALTER TABLE public.k10_docs DISABLE TRIGGER helix_ai_capture;
ALTER TABLE public.k10_docs DISABLE TRIGGER ALL;
DROP TRIGGER helix_ai_capture ON public.k10_docs;
DROP TRIGGER helix_ai_no_truncate ON public.k10_docs;
-- Refused by PostgreSQL itself: the <table>_ai view uses every column.
ALTER TABLE public.k10_docs ALTER COLUMN id TYPE bigint;
-- Allowed: changes that leave the key and tracked columns alone.
ALTER TABLE public.k10_docs ADD COLUMN extra text;
ALTER TABLE public.k10_docs RENAME COLUMN note TO remark;
INSERT INTO public.k10_docs (id, body) VALUES (1, 'still captured');
SELECT status FROM helix_ai.derived_value WHERE source_id = :k10_source_id;

-- Another tenant cannot register the same table, and this tenant's source
-- id is "not registered" to it.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k10-b', 'helix_app');
SET helix.tenant = 'k10-b';
SELECT helix_ai.register_source('public', 'k10_docs', 'k10-model', 'rev1', 'pipeline-v1', p_columns => '{body}');
SELECT set_config('k10.source_id', :'k10_source_id', false) IS NOT NULL AS noted;
DO $$
BEGIN
    PERFORM helix_ai.request_refresh(current_setting('k10.source_id')::bigint, '{"id": 1}');
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'refresh: %', regexp_replace(SQLERRM, 'source \d+', 'source <id>');
END $$;
DO $$
BEGIN
    PERFORM helix_ai.backfill(current_setting('k10.source_id')::bigint);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'backfill: %', regexp_replace(SQLERRM, 'source \d+', 'source <id>');
END $$;
SET helix.tenant = 'k4-tenant';

-- Dropping a registered table removes every tenant's registration of it.
DROP TABLE public.k10_docs CASCADE;
SELECT count(*) AS registrations_left FROM helix_ai.source WHERE table_name = 'k10_docs';

-- Partitions follow their registered table.
CREATE TABLE public.k10_pt (id int PRIMARY KEY, body text) PARTITION BY RANGE (id);
CREATE TABLE public.k10_pt_1 PARTITION OF public.k10_pt FOR VALUES FROM (0) TO (10);
SELECT helix_ai.register_source('public', 'k10_pt', 'k10-model', 'rev1', 'pipeline-v1') AS k10_pt_source_id \gset
-- Created later: guarded at once (no second register_source needed).
CREATE TABLE public.k10_pt_2 PARTITION OF public.k10_pt FOR VALUES FROM (10) TO (20);
TRUNCATE public.k10_pt_2;
-- Attached with rows: guarded, and the rows to backfill are pointed out.
CREATE TABLE public.k10_pt_3 (id int PRIMARY KEY, body text);
INSERT INTO public.k10_pt_3 VALUES (25, 'before attach');
ALTER TABLE public.k10_pt ATTACH PARTITION public.k10_pt_3 FOR VALUES FROM (20) TO (30);
TRUNCATE public.k10_pt_3;
SELECT helix_ai.backfill(:k10_pt_source_id) AS backfilled;
-- Detaching a partition takes its rows out of the registered table with
-- no row trigger firing: their values are marked deleted (and their jobs
-- closed), and the detached table may then be truncated.
ALTER TABLE public.k10_pt DETACH PARTITION public.k10_pt_3;
SELECT status FROM helix_ai.derived_value WHERE source_id = :k10_pt_source_id AND source_key = '{"id": "25"}';
TRUNCATE public.k10_pt_3;
-- So does dropping a partition that has rows.
INSERT INTO public.k10_pt VALUES (5, 'in partition 1');
DROP TABLE public.k10_pt_1;
SELECT status FROM helix_ai.derived_value WHERE source_id = :k10_pt_source_id AND source_key = '{"id": "5"}';
-- Attached again with a row: backfill brings its value back to life.
INSERT INTO public.k10_pt_3 VALUES (25, 'back');
ALTER TABLE public.k10_pt ATTACH PARTITION public.k10_pt_3 FOR VALUES FROM (20) TO (30);
SELECT helix_ai.backfill(:k10_pt_source_id) AS backfilled;
SELECT status, generation FROM helix_ai.derived_value WHERE source_id = :k10_pt_source_id AND source_key = '{"id": "25"}';
-- A partition detached deeper in the tree counts too.
CREATE TABLE public.k10_pt_4 PARTITION OF public.k10_pt FOR VALUES FROM (30) TO (40) PARTITION BY RANGE (id);
CREATE TABLE public.k10_pt_4a PARTITION OF public.k10_pt_4 FOR VALUES FROM (30) TO (35);
INSERT INTO public.k10_pt VALUES (31, 'deep');
ALTER TABLE public.k10_pt_4 DETACH PARTITION public.k10_pt_4a;
SELECT status FROM helix_ai.derived_value WHERE source_id = :k10_pt_source_id AND source_key = '{"id": "31"}';
-- Unrelated changes leave the values alone (no reconciliation runs).
ALTER TABLE public.k10_pt ALTER COLUMN body SET DEFAULT 'none';
DROP TABLE public.k10_pt_4a;

-- Renaming the schema of a registered table is refused too.
CREATE SCHEMA k10_s;
GRANT USAGE, CREATE ON SCHEMA k10_s TO helix_owner;
CREATE TABLE k10_s.t (id int PRIMARY KEY);
SELECT helix_ai.register_source('k10_s', 't', 'k10-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
ALTER SCHEMA k10_s RENAME TO k10_s2;
REVOKE ALL ON SCHEMA k10_s FROM helix_owner;
DROP SCHEMA k10_s CASCADE;

-- A role with no access to helix_ai runs DDL as usual: the guard runs as
-- the extension owner.
CREATE ROLE k10_plain NOLOGIN;
GRANT CREATE ON SCHEMA public TO k10_plain;
SET ROLE k10_plain;
CREATE TABLE public.k10_plain (id int PRIMARY KEY);
ALTER TABLE public.k10_plain ADD COLUMN body text;
DROP TABLE public.k10_plain;
RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM k10_plain;
DROP ROLE k10_plain;

RESET helix.tenant;
DROP TABLE public.k10_pt CASCADE;
SELECT count(*) AS registrations_left FROM helix_ai.source WHERE table_name = 'k10_pt';
DROP SCHEMA k10_other;
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k10-b';
