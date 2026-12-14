-- Leases (0.3.0). A lease is live only while its deadline is ahead of the
-- real time (clock_timestamp(), not the transaction's start), and only for
-- the role that claimed it. In 0.2.0 fail_job moved the deadline to the
-- retry time and bumped the epoch, so epoch N+1, which nobody claimed,
-- published for the whole retry window.
CREATE TABLE public.k13_docs (id int PRIMARY KEY, body text);
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k13', NULL);
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('helix_worker', 'k13', NULL);
CREATE ROLE k13_other NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO k13_other;
GRANT EXECUTE ON FUNCTION helix_ai.claim_job(text, integer, integer), helix_ai.get_job_input(uuid, integer),
    helix_ai.publish_result(uuid, integer, text, text, text, jsonb), helix_ai.fail_job(uuid, integer, text, integer) TO k13_other;
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('k13_other', 'k13', NULL);
SET helix.tenant = 'k13';
SELECT helix_ai.register_source('public', 'k13_docs', 'k13-model', 'rev1', 'pipeline-v1') AS k13_id \gset
INSERT INTO public.k13_docs VALUES (1, 'one');
RESET helix.tenant;

-- 1. fail_job, then the next epoch: nobody claimed it, so it is no lease.
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k13-model:rev1', 300) AS j \gset
SELECT helix_ai.fail_job(:'job_id', :lease_epoch, 'model down', 60) AS failed;
SELECT :lease_epoch + 1 AS next_epoch \gset
SELECT helix_ai.publish_result(:'job_id', :next_epoch, :'source_digest', :'target_model', :'pipeline_version', '"v"') AS publish_next_epoch;
SELECT helix_ai.fail_job(:'job_id', :next_epoch, 'again', 0) AS fail_next_epoch;
SELECT set_config('k13.job', :'job_id', false) IS NOT NULL AND set_config('k13.epoch', :'next_epoch', false) IS NOT NULL AS noted;
DO $$ BEGIN
    PERFORM helix_ai.get_job_input(current_setting('k13.job')::uuid, current_setting('k13.epoch')::int);
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'get_job_input next epoch: %', SQLERRM;
END $$;
-- Not claimable before its retry time.
SELECT helix_ai.claim_job('k13-model:rev1', 300) IS NULL AS not_claimable_during_retry_delay;
RESET ROLE;

-- Retry time reached (made so here): claimable again, at a new epoch.
UPDATE helix_ai.job SET available_at = clock_timestamp() - interval '1 second', deadline = clock_timestamp() - interval '1 second'
WHERE job_id = :'job_id';
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k13-model:rev1', 300) AS j \gset
SELECT :lease_epoch AS epoch_after_retry;

-- 2. Another granted role cannot use this worker's lease.
RESET ROLE;
SET ROLE k13_other;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"v"') AS publish_by_other_role;
SELECT helix_ai.fail_job(:'job_id', :lease_epoch, 'not mine', 0) AS fail_by_other_role;
RESET ROLE;
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"v"') AS publish_by_holder;
RESET ROLE;

-- 3. A lease that expired and was claimed again: the first worker is out.
SET helix.tenant = 'k13';
UPDATE public.k13_docs SET body = 'two' WHERE id = 1;
RESET helix.tenant;
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k13-model:rev1', 1) AS j \gset first_
SELECT pg_sleep(1.2);
RESET ROLE;
SET ROLE k13_other;
SELECT j.* FROM helix_ai.claim_job('k13-model:rev1', 300) AS j \gset second_
SELECT :second_lease_epoch > :first_lease_epoch AS reclaimed;
RESET ROLE;
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'first_job_id', :first_lease_epoch, :'first_source_digest', :'first_target_model', :'first_pipeline_version', '"late"') AS publish_by_first_worker;
RESET ROLE;

-- 4. claim_job dead-letters an exhausted job and goes on to the next one
-- (0.2.0 returned NULL, so a worker stopping on NULL stopped early).
SET ROLE k13_other;
SELECT helix_ai.fail_job(:'second_job_id', :second_lease_epoch, 'gave up', 0) AS released;
RESET ROLE;
SET helix.tenant = 'k13';
INSERT INTO public.k13_docs VALUES (2, 'next');
RESET helix.tenant;
SET ROLE helix_worker;
-- In a transaction whose tenant is another one: the dead-lettering must
-- not leave the job's tenant set for the rest of it.
BEGIN;
SET LOCAL helix.tenant = 'caller-tenant';
SELECT j.* FROM helix_ai.claim_job('k13-model:rev1', 300, 2) AS j \gset d_
SELECT :'d_source_key'::jsonb ->> 'id' AS claimed_after_dead_letter, current_setting('helix.tenant') AS tenant_after_claim;
COMMIT;
RESET ROLE;

-- 5. Why a job closed is told only to its holder.
SET helix.tenant = 'k13';
UPDATE public.k13_docs SET body = 'changed' WHERE id = 2;
RESET helix.tenant;
SELECT set_config('k13.job', :'d_job_id', false) IS NOT NULL AND set_config('k13.epoch', :'d_lease_epoch', false) IS NOT NULL AS noted;
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'d_job_id', :d_lease_epoch, :'d_source_digest', :'d_target_model', :'d_pipeline_version', '"v"') AS publish_superseded_by_holder;
DO $$ BEGIN
    PERFORM helix_ai.get_job_input(current_setting('k13.job')::uuid, current_setting('k13.epoch')::int);
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'holder: %', SQLERRM;
END $$;
RESET ROLE;
SET ROLE k13_other;
SELECT helix_ai.publish_result(:'d_job_id', :d_lease_epoch, :'d_source_digest', :'d_target_model', :'d_pipeline_version', '"v"') AS publish_superseded_by_other_role;
DO $$ BEGIN
    PERFORM helix_ai.get_job_input(current_setting('k13.job')::uuid, current_setting('k13.epoch')::int);
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'other role: %', SQLERRM;
END $$;
RESET ROLE;
SELECT source_key ->> 'id' AS id, dead_letter, completed_at IS NOT NULL AS closed
FROM helix_ai.job WHERE source_id = :k13_id AND (dead_letter OR completed_at IS NULL) ORDER BY 1;

DROP TABLE public.k13_docs CASCADE;
DELETE FROM helix_ai.worker_grant WHERE tenant = 'k13';
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k13';
DROP OWNED BY k13_other;
DROP ROLE k13_other;
