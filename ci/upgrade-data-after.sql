-- After ALTER EXTENSION helix UPDATE: one canonical key per row, statuses
-- that match the table, one open job per row that needs one.
\set ECHO all
\set ON_ERROR_STOP 1
SELECT helix_ai.version();
SELECT s.table_name, dv.source_key, dv.status, dv.value
FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
ORDER BY 1, 2;
SELECT s.table_name, j.source_key
FROM helix_ai.job j JOIN helix_ai.source s ON s.id = j.source_id
WHERE j.completed_at IS NULL AND NOT j.dead_letter
ORDER BY 1, 2;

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

-- The partitioned table: writes are captured, and its partition got the
-- TRUNCATE guard.
SET helix.tenant = 'up';
INSERT INTO public.up_parts VALUES (1, 'x');
SELECT dv.source_key, dv.status
FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
WHERE s.table_name = 'up_parts';
SELECT tgname FROM pg_trigger WHERE tgrelid = 'public.up_parts_1'::regclass AND NOT tgisinternal ORDER BY 1;
SELECT helix_ai.register_source('public', 'up_parts_1', 'up-part-model', 'rev1', 'pipeline-v1') IS NOT NULL AS reregistered_part;
-- 0.4.0: the partitioned table and its partition share one capture
-- trigger: the partitioned table's registration cannot be removed while
-- the partition's own remains.
CREATE TEMP TABLE unreg_parts (outcome text);
DO $$
BEGIN
    PERFORM helix_ai.unregister_source(s.id) FROM helix_ai.source s WHERE s.table_name = 'up_parts';
    INSERT INTO unreg_parts VALUES ('unregistered');
EXCEPTION WHEN OTHERS THEN
    INSERT INTO unreg_parts VALUES (SQLERRM);
END $$;
SELECT outcome AS unregister_up_parts FROM unreg_parts;
INSERT INTO public.up_parts_1 VALUES (7, 'after');
SELECT dv.source_key, dv.status
FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
WHERE s.table_name = 'up_parts_1' AND dv.source_key = '{"id": "7"}';

-- The partition registered on its own keeps working, and its parent cannot
-- be registered on top of it.
SELECT helix_ai.register_source('public', 'up_old_1', 'up-old-model', 'rev1', 'pipeline-v1') IS NOT NULL AS reregistered_old;
INSERT INTO public.up_old VALUES (2, 'y');
SELECT dv.source_key, dv.status
FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
WHERE s.table_name = 'up_old_1' ORDER BY 1;
CREATE TEMP TABLE old_parent (outcome text);
DO $$
BEGIN
    PERFORM helix_ai.register_source('public', 'up_old', 'up-old-model', 'rev1', 'pipeline-v1');
    INSERT INTO old_parent VALUES ('registered');
EXCEPTION WHEN OTHERS THEN
    INSERT INTO old_parent VALUES (SQLERRM);
END $$;
SELECT outcome AS register_old_parent FROM old_parent;
RESET helix.tenant;

-- The worker that held a lease across the upgrade: leases end in an
-- upgrade (0.3.0: no role holds one afterwards), so it gets stale_lease.
SELECT helix_ai.publish_result(job_id, lease_epoch, source_digest, target_model, pipeline_version, '"x"') AS leased_publish
FROM public.up_lease;

-- 0.1.0 had no tenant membership: each tenant with registrations got a
-- NULL member (every role), so the writes above still worked.
SELECT tenant, member FROM helix_ai.tenant_member ORDER BY 1, 2;
-- Nor were workers scoped: one grant for every role, tenant and model, so
-- the claims above still worked.
SELECT member, tenant, target_model FROM helix_ai.worker_grant;

-- The disabled trigger the upgrade warned about.
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%up_off%';
