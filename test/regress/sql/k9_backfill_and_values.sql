-- backfill (0.2.0): rows a table held before register_source get queued in
-- batches. 0.1.0 queued nothing for them (R7).
CREATE TABLE public.k9_old (id int PRIMARY KEY, body text);
INSERT INTO public.k9_old SELECT g, 'row ' || g FROM generate_series(1, 100) g;
SET helix.tenant = 'k4-tenant';
SELECT helix_ai.register_source('public', 'k9_old', 'k9-model', 'rev1', 'pipeline-v1', 3) AS k9_source_id \gset
SELECT count(*) AS sidecar_rows_before FROM helix_ai.derived_value WHERE source_id = :k9_source_id;

SELECT helix_ai.backfill(:k9_source_id, 30) AS first_batch;
-- Written meanwhile: queued by the capture trigger, skipped by backfill.
UPDATE public.k9_old SET body = 'changed' WHERE id = 50;
INSERT INTO public.k9_old VALUES (101, 'new');
SELECT helix_ai.backfill(:k9_source_id, 30) AS second_batch;
SELECT helix_ai.backfill(:k9_source_id, 30) AS third_batch;
SELECT helix_ai.backfill(:k9_source_id, 30) AS fourth_batch;
SELECT helix_ai.backfill(:k9_source_id, 30) AS done;
SELECT count(*) AS sidecar_rows, count(DISTINCT source_key) AS keys,
       (SELECT count(*) FROM helix_ai.job WHERE source_id = :k9_source_id AND completed_at IS NULL) AS open_jobs
FROM helix_ai.derived_value WHERE source_id = :k9_source_id;
-- The digests backfill stored are the ones the trigger and refresh compute.
SELECT helix_ai.request_refresh(:k9_source_id, '{"id": 7}') = job_id AS refresh_reuses_backfilled_job
FROM helix_ai.job WHERE source_id = :k9_source_id AND source_key = '{"id": "7"}' AND completed_at IS NULL;

-- Same checks as request_refresh: a role that may not read the table, or
-- is not a member of the tenant, cannot backfill it.
SET ROLE helix_worker;
SELECT helix_ai.backfill(:k9_source_id);
RESET ROLE;
CREATE ROLE k9_member NOLOGIN;
GRANT helix_app TO k9_member;
GRANT USAGE ON SCHEMA helix_ai TO k9_member;
SELECT set_config('k9.source_id', :'k9_source_id', false) IS NOT NULL AS noted;
SET ROLE k9_member;
DO $$
BEGIN
    PERFORM helix_ai.backfill(current_setting('k9.source_id')::bigint);
EXCEPTION WHEN OTHERS THEN
    -- The source id depends on how many tests ran before this one.
    RAISE NOTICE '%', regexp_replace(SQLERRM, 'source \d+', 'source <id>');
END $$;
RESET ROLE;

-- Result validation: this binding has dims = 3, so a value must be a JSON
-- array of 3 numbers. A bad one is raised; the job stays leased, to be
-- retried (and dead-lettered if it keeps failing).
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k9-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"v"');
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[1, 2]');
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[1, "2", 3]');
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', NULL);
RESET ROLE;
SELECT completed_at IS NULL AS still_open, lease_epoch = :lease_epoch AS still_leased FROM helix_ai.job WHERE job_id = :'job_id';
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[0.1, 2, -3e2]') AS publish;
RESET ROLE;

-- No value could ever fit a registration with dims <= 0.
SELECT helix_ai.register_source('public', 'k9_old', 'k9-model', 'rev2', 'pipeline-v1', 0);
RESET helix.tenant;

DROP TABLE public.k9_old CASCADE;
DROP OWNED BY k9_member;
DROP ROLE k9_member;
