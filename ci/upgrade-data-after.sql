-- After ALTER EXTENSION helix UPDATE: one canonical key per row, statuses
-- that match the table, one open job per row that needs one.
\set ECHO all
\set ON_ERROR_STOP 1
SELECT helix_ai.version();
SELECT s.table_name, dv.source_key, dv.status, dv.value
FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
ORDER BY 1, 2::text;
SELECT s.table_name, j.source_key
FROM helix_ai.job j JOIN helix_ai.source s ON s.id = j.source_id
WHERE j.completed_at IS NULL AND NOT j.dead_letter
ORDER BY 1, 2::text;

-- A worker in yet another time zone reads and publishes the migrated jobs.
SET TimeZone = 'America/New_York';
CREATE TEMP TABLE claimed AS SELECT * FROM helix_ai.claim_job('up-tz-model:rev1', 300);
INSERT INTO claimed SELECT * FROM helix_ai.claim_job('up-tz-model:rev1', 300);
SELECT helix_ai.get_job_input(job_id, lease_epoch) AS input FROM claimed ORDER BY source_key::text;
SELECT source_key, helix_ai.publish_result(job_id, lease_epoch, source_digest, target_model, pipeline_version, '"new"') AS publish
FROM claimed ORDER BY source_key::text;

-- The views join on the canonical key from any session.
SELECT ts, body, ai_status, ai_value FROM public.up_events_ai ORDER BY ts;
SELECT id, body, ai_status, ai_value FROM public.up_docs_ai ORDER BY id;
RESET TimeZone;

-- The views were replaced in place: still not extension members, still
-- readable by PUBLIC.
SELECT count(*) AS views_in_extension
FROM pg_depend
WHERE refclassid = 'pg_extension'::regclass AND deptype = 'e' AND classid = 'pg_class'::regclass
  AND objid IN ('public.up_docs_ai'::regclass, 'public.up_events_ai'::regclass);
SELECT relname, pg_get_userbyid(relowner) AS owner, has_table_privilege('public', oid, 'SELECT') AS public_can_select
FROM pg_class WHERE oid IN ('public.up_docs_ai'::regclass, 'public.up_events_ai'::regclass) ORDER BY 1;
