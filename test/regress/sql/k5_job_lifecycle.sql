-- Job lifecycle (0.2.0): one open job per row key, closed jobs are never
-- claimed again, workers can report failure, old jobs can be purged.
-- In 0.1.0 every write added a job, and a superseded or refused job stayed
-- open to be claimed again until it was dead-lettered.
SET helix.tenant = 'k5-tenant';
CREATE TABLE public.k5_docs (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'k5_docs', 'k5-model', 'rev1', 'pipeline-v1') AS k5_source_id \gset

-- A worker holds the first job while the row changes twice.
INSERT INTO public.k5_docs VALUES (1, 'a');
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k5-model:rev1', 1) AS j \gset old_
RESET ROLE;
UPDATE public.k5_docs SET body = 'b' WHERE id = 1;
UPDATE public.k5_docs SET body = 'c' WHERE id = 1;
SELECT closed_reason, count(*) FROM helix_ai.job WHERE source_id = :k5_source_id GROUP BY 1 ORDER BY 1;

-- The superseded job is stale for its worker, and never claimed again.
SET ROLE helix_worker;
SELECT helix_ai.get_job_input(:'old_job_id', :old_lease_epoch);
SELECT helix_ai.publish_result(:'old_job_id', :old_lease_epoch, :'old_source_digest', :'old_target_model', :'old_pipeline_version', '"old"') AS old_publish;
RESET ROLE;
UPDATE helix_ai.job SET deadline = now() - interval '1 second' WHERE job_id = :'old_job_id';
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k5-model:rev1', 300) AS j \gset
SELECT :'job_id' <> :'old_job_id' AS claimed_the_new_job;
RESET ROLE;

-- A write that does not change the row keeps the open job.
UPDATE public.k5_docs SET body = body WHERE id = 1;
SELECT job_id = :'job_id' AS same_open_job FROM helix_ai.job WHERE source_id = :k5_source_id AND completed_at IS NULL;

-- The backstop: a second open job for the key is refused.
\set VERBOSITY terse
INSERT INTO helix_ai.job (tenant, source_id, source_key, source_digest, source_generation, target_model, pipeline_version)
VALUES ('k5-tenant', :k5_source_id, '{"id": "1"}', 'x', 1, 'k5-model:rev1', 'pipeline-v1');
\set VERBOSITY default

-- fail_job: reports the error, ends the lease, and the job comes back.
SET ROLE helix_worker;
SELECT helix_ai.fail_job(:'job_id', :lease_epoch, 'model timed out', 0) AS failed;
SELECT helix_ai.fail_job(:'job_id', :lease_epoch, 'again', 0) AS failed_twice;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"late"') AS publish_after_fail;
SELECT j.job_id = :'job_id' AS same_job, j.attempts, j.last_error FROM helix_ai.claim_job('k5-model:rev1', 300) AS j \gset
SELECT :'same_job' AS same_job, :attempts AS attempts, :'last_error' AS last_error;
-- A retry budget of 0 is read as 1: the job, already tried twice, is
-- dead-lettered instead of claimed.
SELECT helix_ai.fail_job(:'job_id', :lease_epoch + 2, 'still failing', 0) AS failed_again;
SELECT helix_ai.claim_job('k5-model:rev1', 300, 0) IS NULL AS nothing_claimed;
RESET ROLE;
SELECT dead_letter, last_error FROM helix_ai.job WHERE job_id = :'job_id';
SELECT status FROM helix_ai.derived_value WHERE source_id = :k5_source_id;

-- A refused job is closed, not claimed again; a retried publish gets the
-- same answer; the row gets a job for the current pipeline.
INSERT INTO public.k5_docs VALUES (2, 'x');
-- A refresh of a job nobody has claimed yet returns it.
SELECT helix_ai.request_refresh(:k5_source_id, '{"id": 2}') = job_id AS refresh_returns_unclaimed_job
FROM helix_ai.job WHERE source_id = :k5_source_id AND source_key = '{"id": "2"}' AND completed_at IS NULL;
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k5-model:rev1', 1) AS j \gset
RESET ROLE;
UPDATE helix_ai.source SET pipeline_version = 'pipeline-v2' WHERE id = :k5_source_id;
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"x"') AS refused;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"x"') AS refused_again;
RESET ROLE;
SELECT closed_reason FROM helix_ai.job WHERE job_id = :'job_id';
SELECT pipeline_version, attempts FROM helix_ai.job
WHERE source_id = :k5_source_id AND source_key = '{"id": "2"}' AND completed_at IS NULL;
-- Back on pipeline-v1, a refresh replaces the job queued for pipeline-v2.
UPDATE helix_ai.source SET pipeline_version = 'pipeline-v1' WHERE id = :k5_source_id;
SELECT helix_ai.request_refresh(:k5_source_id, '{"id": 2}') IS NOT NULL AS refreshed;
SELECT pipeline_version, count(*) FROM helix_ai.job
WHERE source_id = :k5_source_id AND source_key = '{"id": "2"}' AND completed_at IS NULL GROUP BY 1;
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k5-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"x"') AS published;
RESET ROLE;

-- A deleted row closes its open job; its worker gets 'tombstoned'.
INSERT INTO public.k5_docs VALUES (3, 'y');
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k5-model:rev1', 300) AS j \gset
RESET ROLE;
DELETE FROM public.k5_docs WHERE id = 3;
SELECT closed_reason FROM helix_ai.job WHERE job_id = :'job_id';
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"y"') AS publish_after_delete;

-- Leases are clamped to 1..3600 seconds.
RESET ROLE;
INSERT INTO public.k5_docs VALUES (4, 'z');
SET ROLE helix_worker;
SELECT j.deadline > now() AS lease_at_least_1s, j.deadline <= clock_timestamp() + interval '3600 seconds' AS lease_at_most_1h
FROM helix_ai.claim_job('k5-model:rev1', 100000) AS j;
RESET ROLE;

-- A refresh of a job a worker already tried queues a fresh one: it may be
-- out of attempts, delayed by fail_job, or held by a dead worker.
SELECT helix_ai.request_refresh(:k5_source_id, '{"id": 4}') IS NOT NULL AS refreshed;
SELECT closed_reason, attempts FROM helix_ai.job
WHERE source_id = :k5_source_id AND source_key = '{"id": "4"}' ORDER BY created_at, attempts DESC;

-- A lease past its deadline is over even before anyone claims the job
-- again: its worker can neither read the input nor publish.
INSERT INTO public.k5_docs VALUES (5, 'expires');
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k5-model:rev1', 300) AS j \gset exp_
RESET ROLE;
UPDATE helix_ai.job SET deadline = now() - interval '1 second' WHERE job_id = :'exp_job_id';
SET ROLE helix_worker;
SELECT helix_ai.get_job_input(:'exp_job_id', :exp_lease_epoch);
SELECT helix_ai.publish_result(:'exp_job_id', :exp_lease_epoch, :'exp_source_digest', :'exp_target_model', :'exp_pipeline_version', '"late"') AS expired_publish;
SELECT helix_ai.fail_job(:'exp_job_id', :exp_lease_epoch, 'too late', 0) AS expired_fail;
RESET ROLE;

-- A write rolled back queues nothing: capture is part of its transaction.
BEGIN;
INSERT INTO public.k5_docs VALUES (6, 'rolled back');
ROLLBACK;
SELECT count(*) AS jobs_for_rolled_back_row FROM helix_ai.job WHERE source_id = :k5_source_id AND source_key = '{"id": "6"}';

-- purge_jobs: only the owner (no grant) removes closed and dead-lettered jobs.
SET ROLE helix_worker;
SELECT helix_ai.purge_jobs('0 seconds');
RESET ROLE;
SELECT helix_ai.purge_jobs('1 day') AS purged_none;
SELECT helix_ai.purge_jobs('0 seconds') > 0 AS purged_some;
SELECT count(*) FILTER (WHERE completed_at IS NOT NULL OR dead_letter) AS closed_left,
       count(*) FILTER (WHERE completed_at IS NULL AND NOT dead_letter) AS open_left
FROM helix_ai.job WHERE source_id = :k5_source_id;

RESET helix.tenant;
DROP TABLE public.k5_docs CASCADE;
