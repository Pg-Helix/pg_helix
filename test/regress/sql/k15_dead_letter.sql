-- Dead-lettering keeps a value consistent with its jobs (0.3.0): a value
-- whose job is dead-lettered becomes failed, a stale one keeping its old
-- value (in 0.2.0 it stayed stale with no job, never to be computed).
CREATE TABLE public.k15_docs (id int PRIMARY KEY, body text);
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k15', NULL);
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('helix_worker', 'k15', NULL);
SET helix.tenant = 'k15';
SELECT helix_ai.register_source('public', 'k15_docs', 'k15-model', 'rev1', 'pipeline-v1') AS k15_id \gset
INSERT INTO public.k15_docs VALUES (1, 'one'), (2, 'two');
-- Row 1 gets a value, then changes: stale.
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k15-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"first value"') AS published;
RESET ROLE;
UPDATE public.k15_docs SET body = 'one, changed' WHERE id = 1;
-- Both jobs run out of attempts: claimed once each, given back, then the
-- next claim (allowing one attempt) dead-letters them.
SET ROLE helix_worker;
DO $$
DECLARE
    j1 helix_ai.job := helix_ai.claim_job('k15-model:rev1', 300);
    j2 helix_ai.job := helix_ai.claim_job('k15-model:rev1', 300);
BEGIN
    PERFORM helix_ai.fail_job(j1.job_id, j1.lease_epoch, 'model down', 0);
    PERFORM helix_ai.fail_job(j2.job_id, j2.lease_epoch, 'model down', 0);
END $$;
SELECT helix_ai.claim_job('k15-model:rev1', 300, 1) IS NULL AS nothing_left_to_claim;
RESET ROLE;
SELECT source_key ->> 'id' AS id, status, value FROM helix_ai.derived_value WHERE source_id = :k15_id ORDER BY 1;
SELECT count(*) AS problems FROM helix_ai.check_consistency(:k15_id);
-- A failed value that has a value is stale on the next change (it has a
-- value, for older content); one with none is pending.
UPDATE public.k15_docs SET body = body || '!';
SELECT source_key ->> 'id' AS id, status, value FROM helix_ai.derived_value WHERE source_id = :k15_id ORDER BY 1;

-- requeue_waiting: values left pending or stale with no open job (made by
-- hand here) get a job, or are marked deleted if their row is gone.
INSERT INTO public.k15_docs VALUES (3, 'three'), (4, 'four');
UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'superseded'
WHERE source_id = :k15_id AND completed_at IS NULL;
SET session_replication_role = replica;
DELETE FROM public.k15_docs WHERE id = 4;
RESET session_replication_role;
SELECT problem, count(*) FROM helix_ai.check_consistency(:k15_id) GROUP BY 1 ORDER BY 1;
-- Only the owner and superusers may run it.
SET ROLE helix_worker;
SELECT helix_ai.requeue_waiting(:k15_id);
RESET ROLE;
SET ROLE helix_owner;
SELECT helix_ai.requeue_waiting(:k15_id, 1) AS fixed, helix_ai.requeue_waiting(:k15_id) AS fixed_rest, helix_ai.requeue_waiting(:k15_id) AS then_none;
RESET ROLE;
SELECT source_key ->> 'id' AS id, status FROM helix_ai.derived_value WHERE source_id = :k15_id AND source_key ->> 'id' IN ('3', '4') ORDER BY 1;
SELECT count(*) AS problems FROM helix_ai.check_consistency(:k15_id);

-- A stored key that finds a row whose own key prints otherwise (numeric 1
-- and 1.0) is not that value's row: skipped, never marked deleted.
CREATE TABLE public.k15_num (n numeric PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k15_num', 'k15-model', 'rev1', 'pipeline-v1') AS k15_num_id \gset
SET session_replication_role = replica;
INSERT INTO public.k15_num VALUES (1.0);
RESET session_replication_role;
INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status) VALUES (:k15_num_id, 'k15', '{"n": "1"}', 'pending');
SET client_min_messages = warning;  -- its NOTICE names the source id
SELECT helix_ai.requeue_waiting(:k15_num_id) AS requeued;
RESET client_min_messages;
SELECT source_key, status FROM helix_ai.derived_value WHERE source_id = :k15_num_id;
DROP TABLE public.k15_num CASCADE;
RESET helix.tenant;

DROP TABLE public.k15_docs CASCADE;
DELETE FROM helix_ai.worker_grant WHERE tenant = 'k15';
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k15';
