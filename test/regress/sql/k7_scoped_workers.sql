-- Scoped workers and tracked columns (0.2.0). In 0.1.0 any role that could
-- execute claim_job claimed any tenant's jobs for any model and received
-- the whole row, including columns the model never needs (R8).
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k7-a', 'helix_app'), ('k7-b', 'helix_app');
CREATE ROLE k7_worker NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO k7_worker;
GRANT EXECUTE ON FUNCTION helix_ai.claim_job(text, integer, integer) TO k7_worker;
GRANT EXECUTE ON FUNCTION helix_ai.get_job_input(uuid, integer) TO k7_worker;
GRANT EXECUTE ON FUNCTION helix_ai.publish_result(uuid, integer, text, text, text, jsonb) TO k7_worker;
GRANT EXECUTE ON FUNCTION helix_ai.fail_job(uuid, integer, text, integer) TO k7_worker;

-- Tenant k7-b's people table: the model needs only the body.
CREATE TABLE public.k7_people (id int PRIMARY KEY, ssn text, body text);
SET helix.tenant = 'k7-b';
SELECT helix_ai.register_source('public', 'k7_people', 'k7-model', 'rev1', 'pipeline-v1', p_columns => '{body, id}') AS k7_b_source_id \gset
SELECT tracked_columns FROM helix_ai.source WHERE id = :k7_b_source_id;
INSERT INTO public.k7_people VALUES (1, '123-45-6789', 'hi');
RESET helix.tenant;

-- Tenant k7-a's notes table, whole row.
CREATE TABLE public.k7_notes (id int PRIMARY KEY, body text);
SET helix.tenant = 'k7-a';
SELECT helix_ai.register_source('public', 'k7_notes', 'k7-model', 'rev1', 'pipeline-v1') AS k7_a_source_id \gset
INSERT INTO public.k7_notes VALUES (1, 'note');
RESET helix.tenant;

-- No grant: nothing to claim.
SET ROLE k7_worker;
SELECT helix_ai.claim_job('k7-model:rev1', 300) IS NULL AS nothing_without_grant;
RESET ROLE;

-- Granted tenant k7-a only: it gets k7-a's job, never k7-b's.
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('k7_worker', 'k7-a', 'k7-model:rev1');
SET ROLE k7_worker;
SELECT j.* FROM helix_ai.claim_job('k7-model:rev1', 300) AS j \gset
SELECT :'tenant' AS claimed_tenant;
SELECT helix_ai.claim_job('k7-model:rev1', 300) IS NULL AS k7_b_job_not_claimed;
RESET ROLE;

-- A k7-b job id it learned some other way is refused too.
SELECT j.* FROM helix_ai.claim_job('k7-model:rev1', 300) AS j \gset b_
SET ROLE k7_worker;
SELECT helix_ai.get_job_input(:'b_job_id', :b_lease_epoch);
SELECT helix_ai.publish_result(:'b_job_id', :b_lease_epoch, :'b_source_digest', :'b_target_model', :'b_pipeline_version', '"x"');
-- Refused before anything else, so a guessed digest is neither confirmed
-- nor denied.
SELECT helix_ai.publish_result(:'b_job_id', :b_lease_epoch, 'guessed-digest', :'b_target_model', :'b_pipeline_version', '"x"');
SELECT helix_ai.fail_job(:'b_job_id', :b_lease_epoch, 'x', 0) AS failed;
RESET ROLE;

-- A grant for one model gives nothing for another.
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('k7_worker', 'k7-b', 'k7-other-model:rev1');
SET ROLE k7_worker;
SELECT helix_ai.claim_job('k7-model:rev1', 300) IS NULL AS other_model_grant_claims_nothing;
SELECT helix_ai.get_job_input(:'b_job_id', :b_lease_epoch);
RESET ROLE;
DELETE FROM helix_ai.worker_grant WHERE member = 'k7_worker'::regrole AND target_model = 'k7-other-model:rev1';

-- Granted k7-b for any model: it now receives the key and tracked column
-- only, never the ssn. (The lease above is the superuser's, who claimed
-- it (0.3.0): handed back, then claimed by k7_worker itself.)
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('k7_worker', 'k7-b', NULL);
SELECT helix_ai.fail_job(:'b_job_id', :b_lease_epoch, 'handed over', 0) AS handed_over;
SET ROLE k7_worker;
SELECT j.* FROM helix_ai.claim_job('k7-model:rev1', 300) AS j \gset b_
SELECT helix_ai.get_job_input(:'b_job_id', :b_lease_epoch) AS input;
SELECT helix_ai.publish_result(:'b_job_id', :b_lease_epoch, :'b_source_digest', :'b_target_model', :'b_pipeline_version', '"v1"') AS publish;
RESET ROLE;

-- A change to an untracked column queues nothing and keeps the value
-- ready; a change to a tracked one makes it stale.
SET helix.tenant = 'k7-b';
UPDATE public.k7_people SET ssn = '987-65-4321' WHERE id = 1;
SELECT status, (SELECT count(*) FROM helix_ai.job WHERE source_id = :k7_b_source_id AND completed_at IS NULL) AS open_jobs
FROM helix_ai.derived_value WHERE source_id = :k7_b_source_id;
UPDATE public.k7_people SET body = 'hello' WHERE id = 1;
SELECT status, (SELECT count(*) FROM helix_ai.job WHERE source_id = :k7_b_source_id AND completed_at IS NULL) AS open_jobs
FROM helix_ai.derived_value WHERE source_id = :k7_b_source_id;
-- request_refresh computes the same digest the capture trigger stored.
SELECT helix_ai.request_refresh(:k7_b_source_id, '{"id": 1}') = job_id AS refresh_reuses_job
FROM helix_ai.job WHERE source_id = :k7_b_source_id AND completed_at IS NULL;

-- Tracked columns must exist, and a repeat registration must agree.
SELECT helix_ai.register_source('public', 'k7_people', 'k7-model', 'rev2', 'pipeline-v1', p_columns => '{nope}');
SELECT helix_ai.register_source('public', 'k7_people', 'k7-model', 'rev1', 'pipeline-v1', p_columns => '{ssn}');
SELECT helix_ai.register_source('public', 'k7_people', 'k7-model', 'rev1', 'pipeline-v1', p_columns => '{body}') = :k7_b_source_id AS same_source;
-- The key alone never changes, so it cannot be the only thing tracked.
SELECT helix_ai.register_source('public', 'k7_people', 'k7-model', 'rev3', 'pipeline-v1', p_columns => '{id}');

-- Many tracked columns: the worker's input has all of them.
DO $$
BEGIN
    EXECUTE 'CREATE TABLE public.k7_wide (id int PRIMARY KEY, '
        || (SELECT string_agg(format('c%s text', g), ', ') FROM generate_series(1, 60) g) || ', secret text)';
END $$;
SELECT helix_ai.register_source('public', 'k7_wide', 'k7-wide-model', 'rev1', 'pipeline-v1',
    p_columns => (SELECT array_agg(format('c%s', g)::name) FROM generate_series(1, 60) g)) IS NOT NULL AS registered;
INSERT INTO public.k7_wide (id, c1, c60, secret) VALUES (1, 'first', 'last', 'hidden');
SELECT j.* FROM helix_ai.claim_job('k7-wide-model:rev1', 300) AS j \gset w_
SELECT (SELECT count(*) FROM jsonb_object_keys(i)) AS keys, i ->> 'c60' AS c60, i ? 'secret' AS has_secret
FROM helix_ai.get_job_input(:'w_job_id', :w_lease_epoch) AS i;
RESET helix.tenant;

DROP TABLE public.k7_people CASCADE;
DROP TABLE public.k7_notes CASCADE;
DROP TABLE public.k7_wide CASCADE;
DELETE FROM helix_ai.worker_grant WHERE member = 'k7_worker'::regrole;
DELETE FROM helix_ai.tenant_member WHERE tenant LIKE 'k7-%';
DROP OWNED BY k7_worker;
DROP ROLE k7_worker;
