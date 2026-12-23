-- queue_status and retry_failed (0.4.0).
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k20', NULL), ('k20-other', NULL);
SET helix.tenant = 'k20';
CREATE TABLE public.k20_docs (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'k20_docs', 'k20-model', 'rev1', 'pipeline-v1') AS k20_id \gset
-- One statement each: jobs are claimed in that order.
INSERT INTO public.k20_docs VALUES (1, 'v1');
INSERT INTO public.k20_docs VALUES (2, 'v2');
INSERT INTO public.k20_docs VALUES (3, 'v3');
INSERT INTO public.k20_docs VALUES (4, 'v4');
INSERT INTO public.k20_docs VALUES (5, 'v5');

-- Row 1 ready; row 2 leased; row 3 given back to be retried later; row 4
-- dead-lettered (one attempt allowed: claimed again after its lease ran
-- out), and the same claim leases row 5.
SELECT helix_ai.publish_result(j.job_id, j.lease_epoch, j.source_digest, j.target_model, j.pipeline_version, '"r1"') AS published
FROM helix_ai.claim_job('k20-model:rev1', 300) AS j;
SELECT j.source_key AS leased FROM helix_ai.claim_job('k20-model:rev1', 300) AS j;
SELECT helix_ai.fail_job(j.job_id, j.lease_epoch, 'model down', 600) AS given_back FROM helix_ai.claim_job('k20-model:rev1', 300) AS j;
SELECT j.job_id AS dl_job FROM helix_ai.claim_job('k20-model:rev1', 300, 1) AS j \gset
UPDATE helix_ai.job SET deadline = now() - interval '1 second' WHERE job_id = :'dl_job';
SELECT j.source_key AS leased_after_dead_letter FROM helix_ai.claim_job('k20-model:rev1', 300, 1) AS j;

SELECT tenant, schema_name, table_name, target_model, pipeline_version, pending, ready, stale, failed, deleted,
       open_jobs, leased_jobs, waiting_retry_jobs, oldest_open_job_age > interval '0' AS has_age
FROM helix_ai.queue_status WHERE source_id = :k20_id;

-- Only the session's tenant, and only for its members.
SET helix.tenant = 'k20-other';
SELECT count(*) AS other_tenant_sees FROM helix_ai.queue_status WHERE source_id = :k20_id;
SET helix.tenant = 'k20';
CREATE ROLE k20_member NOLOGIN;
CREATE ROLE k20_stranger NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO k20_member, k20_stranger;
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k20' AND member IS NULL;
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k20', 'k20_member');
SET ROLE k20_member;
SELECT count(*) AS member_sees FROM helix_ai.queue_status WHERE source_id = :k20_id;
RESET ROLE;
SET ROLE k20_stranger;
SELECT count(*) AS non_member_sees FROM helix_ai.queue_status WHERE source_id = :k20_id;
RESET ROLE;

-- retry_failed refuses a member without SELECT on the table, and another
-- tenant's source.
CREATE FUNCTION pg_temp.k20_try(p_id bigint) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN helix_ai.retry_failed(p_id)::text;
EXCEPTION WHEN OTHERS THEN
    RETURN regexp_replace(SQLERRM, 'source \d+', 'source <id>');
END $$;
SET ROLE k20_member;
SELECT pg_temp.k20_try(:k20_id) AS without_select;
RESET ROLE;
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k20' AND member = 'k20_member'::regrole;
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k20', NULL);
SET helix.tenant = 'k20-other';
SELECT pg_temp.k20_try(:k20_id) AS other_tenant;
SET helix.tenant = 'k20';

-- An error for the whole table stops the call: here helix_owner may not
-- read it (row 4's value is failed).
REVOKE SELECT ON public.k20_docs FROM helix_owner;
SELECT pg_temp.k20_try(:k20_id) AS owner_cannot_read;
GRANT SELECT ON public.k20_docs TO helix_owner;

-- Each failed value gets a job for its row as it is now; one that kept an
-- earlier value (a stale value whose job was dead-lettered: here row 1,
-- made so by hand) goes back to stale, the other to pending.
UPDATE public.k20_docs SET body = 'v1 changed' WHERE id = 1;
UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'dead_lettered', dead_letter = true
WHERE source_id = :k20_id AND source_key = '{"id": "1"}' AND completed_at IS NULL;
UPDATE helix_ai.derived_value SET status = 'failed' WHERE source_id = :k20_id AND source_key = '{"id": "1"}';
SELECT helix_ai.retry_failed(:k20_id, 1) AS retried;
SELECT helix_ai.retry_failed(:k20_id) AS retried;
SELECT helix_ai.retry_failed(:k20_id) AS retried_again;
SELECT dv.source_key ->> 'id' AS id, dv.status, dv.value,
       dv.source_digest = (SELECT helix_ai._row_digest(d) FROM public.k20_docs d WHERE d.id = (dv.source_key ->> 'id')::int) AS digest_current,
       (SELECT count(*) FROM helix_ai.job j WHERE j.source_id = dv.source_id AND j.source_key = dv.source_key
          AND j.completed_at IS NULL AND NOT j.dead_letter AND j.source_digest = dv.source_digest) AS open_jobs
FROM helix_ai.derived_value dv WHERE dv.source_id = :k20_id AND dv.source_key ->> 'id' IN ('1', '4') ORDER BY 1;
SELECT failed, open_jobs FROM helix_ai.queue_status WHERE source_id = :k20_id;
SELECT count(*) AS inconsistencies FROM helix_ai.check_consistency(:k20_id);
RESET helix.tenant;
