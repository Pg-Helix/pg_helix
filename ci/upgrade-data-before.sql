-- Seeds a 0.1.0 install with the states the 0.2.0 upgrade must repair.
-- Run by ci/upgrade-check.sh as a superuser; its output, followed by
-- upgrade-data-after.sql's, must equal ci/upgrade-data.out.
\set ECHO all
\set ON_ERROR_STOP 1
GRANT CREATE ON SCHEMA public TO helix_owner;
ALTER DEFAULT PRIVILEGES GRANT SELECT, TRIGGER ON TABLES TO helix_owner;
SET helix.tenant = 'up';

-- Integer keys: row 1 published, row 2 refreshed with a numeric key (a
-- second identity in 0.1.0), row 3 deleted.
CREATE TABLE public.up_docs (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'up_docs', 'up-model', 'rev1', 'pipeline-v1') AS docs_id \gset
INSERT INTO public.up_docs VALUES (1, 'one');
INSERT INTO public.up_docs VALUES (2, 'two');
INSERT INTO public.up_docs VALUES (3, 'three');
SELECT j.* FROM helix_ai.claim_job('up-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"v1"') AS publish_row_1;
SELECT helix_ai.request_refresh(:docs_id, '{"id": 2}') IS NOT NULL AS refreshed_with_numeric_key;
DELETE FROM public.up_docs WHERE id = 3;

-- timestamptz keys: rows a and c published in UTC; then, from another time
-- zone, row b inserted, row a deleted (the delete tombstoned a second key
-- and left a's value 'ready') and row c changed (a second key, 'pending',
-- next to c's 'ready' one).
CREATE TABLE public.up_events (ts timestamptz PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'up_events', 'up-tz-model', 'rev1', 'pipeline-v1') AS events_id \gset
SET TimeZone = 'UTC';
INSERT INTO public.up_events VALUES ('2026-01-01 00:00:00+00', 'a');
SELECT j.* FROM helix_ai.claim_job('up-tz-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"a"') AS publish_row_a;
INSERT INTO public.up_events VALUES ('2026-01-03 00:00:00+00', 'c');
SELECT j.* FROM helix_ai.claim_job('up-tz-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"c"') AS publish_row_c;
SET TimeZone = 'Asia/Karachi';
INSERT INTO public.up_events VALUES ('2026-01-02 00:00:00+00', 'b');
DELETE FROM public.up_events WHERE ts = '2026-01-01 00:00:00+00';
UPDATE public.up_events SET body = 'c2' WHERE ts = '2026-01-03 00:00:00+00';
RESET TimeZone;

-- date keys written under another DateStyle: '01/02/2026' (1 February,
-- DMY) cannot be told apart from 2 January, so the upgrade must not guess.
CREATE TABLE public.up_days (d date PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'up_days', 'up-day-model', 'rev1', 'pipeline-v1') AS days_id \gset
SET DateStyle = 'SQL, DMY';
INSERT INTO public.up_days VALUES ('2026-02-01', 'feb');
INSERT INTO public.up_days VALUES ('2026-01-02', 'jan');
SELECT j.* FROM helix_ai.claim_job('up-day-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"feb"') AS publish_feb;
RESET DateStyle;

-- char(3)[] keys: read as bpchar[], not character(1)[], so nothing is cut.
CREATE TABLE public.up_tags (tags char(3)[] PRIMARY KEY);
SELECT helix_ai.register_source('public', 'up_tags', 'up-tag-model', 'rev1', 'pipeline-v1') AS tags_id \gset
INSERT INTO public.up_tags VALUES ('{abc,abd}');
SELECT j.* FROM helix_ai.claim_job('up-tag-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"tags"') AS publish_tags;

-- float8 keys written with extra_float_digits = 0: '0.333333333333333' is
-- not the stored double, so the key no longer finds its row and the row
-- is queued again rather than left without a value.
CREATE TABLE public.up_ratios (r float8 PRIMARY KEY);
SELECT helix_ai.register_source('public', 'up_ratios', 'up-ratio-model', 'rev1', 'pipeline-v1') AS ratios_id \gset
SET extra_float_digits = 0;
INSERT INTO public.up_ratios VALUES (1.0 / 3);
SELECT j.* FROM helix_ai.claim_job('up-ratio-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"third"') AS publish_third;
RESET extra_float_digits;

-- A partitioned table: 0.1.0 refused every write to it, and did not
-- guard TRUNCATE on its partitions.
CREATE TABLE public.up_parts (id int PRIMARY KEY, body text) PARTITION BY RANGE (id);
CREATE TABLE public.up_parts_1 PARTITION OF public.up_parts FOR VALUES FROM (0) TO (100);
SELECT helix_ai.register_source('public', 'up_parts', 'up-part-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_parts;
-- One of its partitions registered as well, after it.
SELECT helix_ai.register_source('public', 'up_parts_1', 'up-part-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_part_too;

-- A partition registered on its own: in 0.1.0 the only way writes to a
-- partitioned table were captured.
CREATE TABLE public.up_old (id int PRIMARY KEY, body text) PARTITION BY RANGE (id);
CREATE TABLE public.up_old_1 PARTITION OF public.up_old FOR VALUES FROM (0) TO (100);
SELECT helix_ai.register_source('public', 'up_old_1', 'up-old-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_old;
INSERT INTO public.up_old VALUES (1, 'x');

-- Duplicate open jobs (R5): 0.1.0 added one per write. Here also for a
-- registration whose table was dropped, which the migration leaves as it is.
UPDATE public.up_docs SET body = 'one v2' WHERE id = 1;
UPDATE public.up_docs SET body = 'one v3' WHERE id = 1;
CREATE TABLE public.up_gone (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'up_gone', 'up-gone-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_gone;
INSERT INTO public.up_gone VALUES (1, 'a');
UPDATE public.up_gone SET body = 'b';
DROP TABLE public.up_gone CASCADE;

-- A worker holds a lease across the upgrade.
CREATE TABLE public.up_lease AS SELECT * FROM helix_ai.claim_job('up-day-model:rev1', 3600);
SELECT count(*) AS leased FROM public.up_lease;

-- A capture trigger someone disabled and never enabled again: the upgrade
-- reports it rather than stopping.
CREATE TABLE public.up_off (id int PRIMARY KEY);
SELECT helix_ai.register_source('public', 'up_off', 'up-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_off;
ALTER TABLE public.up_off DISABLE TRIGGER helix_ai_capture;

-- An embedding binding whose worker stored something that is not a vector:
-- 0.2.0 refuses such results, so the upgrade warns.
CREATE TABLE public.up_vec (id int PRIMARY KEY);
SELECT helix_ai.register_source('public', 'up_vec', 'up-vec-model', 'rev1', 'pipeline-v1', 2) IS NOT NULL AS registered_vec;
INSERT INTO public.up_vec VALUES (1);
SELECT j.* FROM helix_ai.claim_job('up-vec-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"x"') AS publish_not_a_vector;

-- A value stored for older content than its row has: the row changed with
-- no trigger firing (as a refresh racing a write could leave it in 0.1.0).
-- The upgrade cannot show this value is current, so it becomes stale.
CREATE TABLE public.up_race (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'up_race', 'up-race-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_race;
INSERT INTO public.up_race VALUES (1, 'old');
SELECT j.* FROM helix_ai.claim_job('up-race-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"for old"') AS publish_race;
SET session_replication_role = replica;
UPDATE public.up_race SET body = 'new' WHERE id = 1;
RESET session_replication_role;

-- State before the upgrade.
SELECT s.table_name, dv.source_key, dv.status, dv.value
FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
ORDER BY 1, 2;
SELECT s.table_name, j.source_key
FROM helix_ai.job j JOIN helix_ai.source s ON s.id = j.source_id
WHERE j.completed_at IS NULL AND NOT j.dead_letter
ORDER BY 1, 2;
