-- A row's digest and a worker's input must not depend on session settings.
-- In 0.1.0 a worker whose TimeZone differed from the writer's always got
-- stale_source from get_job_input, and a no-op UPDATE from another session
-- re-queued the row.
CREATE TABLE public.k4_measures (id int PRIMARY KEY, at timestamptz, ratio float8, span interval, raw bytea);
SET helix.tenant = 'k4-tenant';
SELECT helix_ai.register_source('public', 'k4_measures', 'k4-digest-model', 'rev1', 'pipeline-v1') AS k4_digest_source_id \gset

SET TimeZone = 'UTC';
SET DateStyle = 'ISO, MDY';
SET extra_float_digits = 0;
SET IntervalStyle = 'postgres';
SET bytea_output = 'hex';
INSERT INTO public.k4_measures VALUES (1, '2026-01-01 00:00:00+00', 0.1, '1 day 2 hours', '\x01');

-- The worker's session differs in every setting the row's text depends on.
SET ROLE helix_worker;
SET TimeZone = 'America/New_York';
SET DateStyle = 'SQL, DMY';
SET extra_float_digits = -3;
SET IntervalStyle = 'iso_8601';
SET bytea_output = 'escape';
SELECT j.* FROM helix_ai.claim_job('k4-digest-model:rev1', 300) AS j \gset
SELECT helix_ai.get_job_input(:'job_id', :lease_epoch) AS input;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[1, 2, 3]') AS publish;
RESET ROLE;

-- A no-op UPDATE from that session keeps the value ready and queues nothing.
UPDATE public.k4_measures SET ratio = ratio;
SELECT status FROM helix_ai.derived_value WHERE source_id = :k4_digest_source_id;
SELECT count(*) AS open_jobs FROM helix_ai.job WHERE source_id = :k4_digest_source_id AND completed_at IS NULL;

RESET TimeZone;
RESET DateStyle;
RESET extra_float_digits;
RESET IntervalStyle;
RESET bytea_output;
RESET helix.tenant;

DROP TABLE public.k4_measures CASCADE;
