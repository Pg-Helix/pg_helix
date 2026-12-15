-- A registered partitioned table: every write is captured, whichever
-- partition the row is in. In 0.1.0 the capture trigger matched only the
-- partition's own name, so every write failed with "change not captured".
SET helix.tenant = 'k4-tenant';
CREATE TABLE public.k4_pt (id int PRIMARY KEY, body text) PARTITION BY RANGE (id);
CREATE TABLE public.k4_pt_1 PARTITION OF public.k4_pt FOR VALUES FROM (0) TO (100);
-- Columns in another order than the parent's: its rows' own text differs.
CREATE TABLE public.k4_pt_2 (body text, id int NOT NULL);
ALTER TABLE public.k4_pt ATTACH PARTITION public.k4_pt_2 FOR VALUES FROM (100) TO (200);

SELECT helix_ai.register_source('public', 'k4_pt', 'k4-part-model', 'rev1', 'pipeline-v1') AS k4_pt_source_id \gset

-- A partition cannot be registered on its own.
SELECT helix_ai.register_source('public', 'k4_pt_1', 'k4-part-model', 'rev1', 'pipeline-v1');
-- A role that may not register it (here not even a tenant member) learns
-- nothing about the table.
SET ROLE helix_worker;
SELECT helix_ai.register_source('public', 'k4_pt_1', 'k4-part-model', 'rev1', 'pipeline-v1');
RESET ROLE;

-- A row in the reordered partition: the worker gets its input (the digest
-- is of the row as the parent returns it) and publishes it.
INSERT INTO public.k4_pt VALUES (150, 'b');
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k4-part-model:rev1', 300) AS j \gset
SELECT helix_ai.get_job_input(:'job_id', :lease_epoch) AS input;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[1]') AS publish;
RESET ROLE;

-- Through the parent and straight into a partition.
INSERT INTO public.k4_pt VALUES (1, 'a');
INSERT INTO public.k4_pt_1 VALUES (2, 'c');
UPDATE public.k4_pt SET body = 'b2' WHERE id = 150;
-- Moving a row to another partition changes its key: the old key is
-- tombstoned and the new one queued.
UPDATE public.k4_pt SET id = 120 WHERE id = 1;
DELETE FROM public.k4_pt WHERE id = 2;
-- A partition created after registration is captured too.
CREATE TABLE public.k4_pt_3 PARTITION OF public.k4_pt FOR VALUES FROM (200) TO (300);
INSERT INTO public.k4_pt VALUES (250, 'd');

-- Every stored digest is the digest request_refresh and get_job_input compute.
SELECT dv.source_key, dv.status,
       dv.source_digest IS NOT DISTINCT FROM (SELECT helix_ai._row_digest(t) FROM public.k4_pt t WHERE t.id = (dv.source_key ->> 'id')::int) AS digest_matches
FROM helix_ai.derived_value dv WHERE dv.source_id = :k4_pt_source_id ORDER BY (dv.source_key ->> 'id')::int;

SELECT helix_ai.request_refresh(:k4_pt_source_id, '{"id": 150}') IS NOT NULL AS refreshed;
SELECT id, body, ai_status FROM public.k4_pt_ai ORDER BY id;

-- TRUNCATE is refused on the parent and on each partition.
TRUNCATE public.k4_pt;
TRUNCATE public.k4_pt_1;
TRUNCATE public.k4_pt_2;
-- A partition created later is guarded once register_source runs again.
SELECT helix_ai.register_source('public', 'k4_pt', 'k4-part-model', 'rev1', 'pipeline-v1') = :k4_pt_source_id AS same_source;
TRUNCATE public.k4_pt_3;
-- A partition helix_owner cannot add a trigger to is refused, since it
-- could be truncated with no row trigger firing (0.3.0; 0.2.0 attached it
-- with a WARNING and no guard).
CREATE TABLE public.k4_pt_4 (id int PRIMARY KEY, body text);
REVOKE TRIGGER ON public.k4_pt_4 FROM helix_owner;
ALTER TABLE public.k4_pt ATTACH PARTITION public.k4_pt_4 FOR VALUES FROM (300) TO (400);
-- Attached behind the guard's back (as 0.2.0 allowed): register_source
-- refuses it too.
ALTER EVENT TRIGGER helix_ai_guard_ddl DISABLE;
ALTER TABLE public.k4_pt ATTACH PARTITION public.k4_pt_4 FOR VALUES FROM (300) TO (400);
ALTER EVENT TRIGGER helix_ai_guard_ddl ENABLE;
SELECT helix_ai.register_source('public', 'k4_pt', 'k4-part-model', 'rev1', 'pipeline-v1') = :k4_pt_source_id AS same_source;
-- A caller with TRIGGER on the table but not on a partition cannot
-- register it (0.3.0; 0.2.0 registered it and left the partition unguarded).
CREATE ROLE k4_part_app;
GRANT helix_app TO k4_part_app;
GRANT USAGE ON SCHEMA helix_ai TO k4_part_app;
GRANT TRIGGER ON public.k4_pt TO k4_part_app;
-- (Created with the schema-change guard off, as before 0.2.0.)
ALTER EVENT TRIGGER helix_ai_guard_ddl DISABLE;
CREATE TABLE public.k4_pt_5 PARTITION OF public.k4_pt FOR VALUES FROM (400) TO (500);
ALTER EVENT TRIGGER helix_ai_guard_ddl ENABLE;
GRANT TRIGGER ON public.k4_pt_4 TO helix_owner;
SET ROLE k4_part_app;
SELECT helix_ai.register_source('public', 'k4_pt', 'k4-part-model', 'rev1', 'pipeline-v1') = :k4_pt_source_id AS same_source;
RESET ROLE;
SELECT c.relname, count(g.tgname) AS truncate_guards
FROM pg_partition_tree('public.k4_pt') t JOIN pg_class c ON c.oid = t.relid
LEFT JOIN pg_trigger g ON g.tgrelid = t.relid AND g.tgname = 'helix_ai_no_truncate'
GROUP BY c.relname ORDER BY 1;

-- A write the trigger cannot capture names the table written to.
RESET helix.tenant;
INSERT INTO public.k4_pt VALUES (5, 'z');
DROP TABLE public.k4_pt CASCADE;
DROP OWNED BY k4_part_app;
DROP ROLE k4_part_app;
