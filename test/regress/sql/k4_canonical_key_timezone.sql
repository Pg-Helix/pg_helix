-- A row's key must not depend on the session's TimeZone. In 0.1.0 a
-- timestamptz key written in one time zone and deleted from another
-- tombstoned a different key, and an in-flight result then published 'ok'
-- for a row that no longer existed.
CREATE TABLE public.k4_events (ts timestamptz PRIMARY KEY, body text);
SET helix.tenant = 'k4-tenant';
SELECT helix_ai.register_source('public', 'k4_events', 'k4-tz-model', 'rev1', 'pipeline-v1') AS k4_tz_source_id \gset

SET TimeZone = 'UTC';
INSERT INTO public.k4_events VALUES ('2026-01-01 00:00:00+00', 'x');
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k4-tz-model:rev1', 300) AS j \gset
RESET ROLE;

-- Another time zone sees the same key: the enriched view still matches...
SET TimeZone = 'Asia/Karachi';
SELECT ts, ai_status FROM public.k4_events_ai;
-- A caller's key is read in the caller's own settings, like any WHERE
-- clause: local 05:00 in Karachi is the row stored at 00:00 UTC.
SELECT helix_ai.request_refresh(:k4_tz_source_id, '{"ts": "2026-01-01 05:00:00"}') IS NOT NULL AS refreshed_local_time;
-- ...and a DELETE tombstones that key, not a second one.
DELETE FROM public.k4_events;
SELECT source_key, status FROM helix_ai.derived_value WHERE source_id = :k4_tz_source_id;

-- So the in-flight result is refused.
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"late"') AS publish_after_delete;
RESET ROLE;
RESET TimeZone;
RESET helix.tenant;

DROP TABLE public.k4_events CASCADE;
