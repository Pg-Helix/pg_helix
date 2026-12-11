-- Dead-letter fencing (ADR-0006 decision 5, helix-atlas): a job that already
-- exhausted its retry budget must never publish 'ok', and an obsolete job
-- must never downgrade a newer, already-published 'ready' value back to
-- 'failed'. A dedicated model revision keeps this file's jobs
-- claim-isolated from every other k3_*.sql file.
CREATE TABLE public.k3_dl (id bigint PRIMARY KEY, body text);

SET helix.tenant = 'k3-tenant';
SELECT helix_ai.register_source('public', 'k3_dl', 'embed-v1', 'deadletter-rev', 'pipeline-v1') AS k3_dl_source_id \gset

INSERT INTO public.k3_dl VALUES (1, 'alpha');

-- Job A is leased, then the row changes: job B replaces it.
SELECT j.* FROM helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1) AS j \gset
\set job_a_id :job_id
\set job_a_epoch :lease_epoch
\set job_a_digest :source_digest
\set job_a_model :target_model
\set job_a_pipeline :pipeline_version

UPDATE public.k3_dl SET body = 'alpha v2' WHERE id = 1;

SELECT j.* FROM helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1) AS j \gset
\set job_b_id :job_id
\set job_b_epoch :lease_epoch
\set job_b_digest :source_digest
\set job_b_model :target_model
\set job_b_pipeline :pipeline_version

-- Job B's worker publishes successfully first.
SELECT helix_ai.publish_result(:'job_b_id', :job_b_epoch, :'job_b_digest', :'job_b_model', :'job_b_pipeline', '"alpha embedding"');
SELECT status, value FROM helix_ai.status WHERE source_id = :k3_dl_source_id AND source_key = jsonb_build_object('id', '1');

-- Job A's worker never publishes and its lease expires. A was superseded
-- (0.2.0), so it is never claimed again or dead-lettered, and cannot
-- downgrade the 'ready' value job B just published.
UPDATE helix_ai.job SET deadline = now() - interval '1 second' WHERE job_id = :'job_a_id';
SELECT helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1) IS NULL AS job_a_not_reclaimed;
SELECT dead_letter, attempts, closed_reason FROM helix_ai.job WHERE job_id = :'job_a_id';
SELECT status, value FROM helix_ai.status WHERE source_id = :k3_dl_source_id AND source_key = jsonb_build_object('id', '1');

-- Job A's worker tries to publish anyway: rejected, not ok.
SELECT helix_ai.publish_result(:'job_a_id', :job_a_epoch, :'job_a_digest', :'job_a_model', :'job_a_pipeline', '"from the abandoned worker"');
SELECT status, value FROM helix_ai.status WHERE source_id = :k3_dl_source_id AND source_key = jsonb_build_object('id', '1');

-- Even an obsolete job that does get dead-lettered (reopened by hand here:
-- 0.1.0 data, or any path that leaves one open) must not mark the newer
-- 'ready' value 'failed'.
UPDATE helix_ai.job SET completed_at = NULL, closed_reason = NULL, deadline = now() - interval '1 second' WHERE job_id = :'job_a_id';
SELECT helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1) IS NULL AS obsolete_job_dead_lettered;
SELECT dead_letter FROM helix_ai.job WHERE job_id = :'job_a_id';
SELECT status, value FROM helix_ai.status WHERE source_id = :k3_dl_source_id AND source_key = jsonb_build_object('id', '1');

-- A job that runs out of attempts is dead-lettered (max_attempts=1: the
-- first claim sets attempts=1, a re-claim pushes it to 2 > 1). Its row
-- becomes 'failed', and its worker gets dead_lettered, not ok, even
-- presenting the epoch it was leased at.
INSERT INTO public.k3_dl VALUES (3, 'gamma');
SELECT j.* FROM helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1) AS j \gset
UPDATE helix_ai.job SET deadline = now() - interval '1 second' WHERE job_id = :'job_id';
SELECT helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1) IS NULL AS exhausted_and_dead_lettered;
SELECT dead_letter, attempts FROM helix_ai.job WHERE job_id = :'job_id';
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"from the abandoned worker"');
SELECT status FROM helix_ai.status WHERE source_id = :k3_dl_source_id AND source_key = jsonb_build_object('id', '3');

-- A worker session normally has no helix.tenant. Dead-lettering must still
-- mark the row 'failed' under row-level security: claim_job takes the
-- tenant from the job itself.
INSERT INTO public.k3_dl VALUES (2, 'beta');
RESET helix.tenant;
SELECT (helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1)).job_id IS NOT NULL AS claimed_without_tenant;
UPDATE helix_ai.job SET deadline = now() - interval '1 second'
WHERE source_id = :k3_dl_source_id AND completed_at IS NULL AND NOT dead_letter;
SELECT helix_ai.claim_job('embed-v1:deadletter-rev', 30, 1) IS NULL AS dead_lettered_without_tenant;
SET helix.tenant = 'k3-tenant';
SELECT status FROM helix_ai.status WHERE source_id = :k3_dl_source_id AND source_key = jsonb_build_object('id', '2');
