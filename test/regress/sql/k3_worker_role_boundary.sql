-- Demonstrates the credential boundary a real deployment's worker role must
-- have: EXECUTE on claim_job/publish_result only, nothing else -- no direct
-- table access to helix_ai, and (the actual point of the test) no access
-- whatsoever to an application table, even one it could trivially identify
-- from the job it just claimed.
CREATE TABLE public.k3_secrets (id bigint PRIMARY KEY, confidential text);

SET helix.tenant = 'k3-tenant';
SELECT helix_ai.register_source('public', 'k3_secrets', 'embed-v1', 'rev1', 'pipeline-v1') AS k3_secrets_source_id \gset
INSERT INTO public.k3_secrets VALUES (1, 'classified');

CREATE ROLE helix_test_worker NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO helix_test_worker;
GRANT EXECUTE ON FUNCTION helix_ai.claim_job(text, integer, integer) TO helix_test_worker;
GRANT EXECUTE ON FUNCTION helix_ai.publish_result(uuid, integer, text, text, text, jsonb) TO helix_test_worker;
GRANT EXECUTE ON FUNCTION helix_ai.get_job_input(uuid, integer) TO helix_test_worker;
-- 0.2.0: a worker role works only the jobs it is granted.
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('helix_test_worker', NULL, NULL);

SET ROLE helix_test_worker;

-- The worker CAN do its actual job end to end, including fetching its
-- bounded authorized input (ADR-0006 decision 7) without any direct grant
-- on the application table below...
SELECT j.* FROM helix_ai.claim_job('embed-v1:rev1') AS j \gset
SELECT helix_ai.get_job_input(:'job_id', :lease_epoch) AS fetched_input \gset
SELECT :'fetched_input'::jsonb ->> 'confidential' AS worker_saw_confidential_via_get_job_input;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"classified embedding"');

-- ...but cannot write to helix_ai's own tables directly (no table grants,
-- only the two functions above), ...
INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status, value)
VALUES (:k3_secrets_source_id, 'k3-tenant', jsonb_build_object('id', '1'), 'ready', '"forged"');

-- ...cannot even read them directly, ...
SELECT * FROM helix_ai.derived_value;

-- ...and -- the actual point -- has no privilege at all on the application
-- table whose row it just helped process.
SELECT * FROM public.k3_secrets;
UPDATE public.k3_secrets SET confidential = 'tampered' WHERE id = 1;

RESET ROLE;
REVOKE ALL ON FUNCTION helix_ai.claim_job(text, integer, integer) FROM helix_test_worker;
REVOKE ALL ON FUNCTION helix_ai.publish_result(uuid, integer, text, text, text, jsonb) FROM helix_test_worker;
REVOKE ALL ON FUNCTION helix_ai.get_job_input(uuid, integer) FROM helix_test_worker;
REVOKE USAGE ON SCHEMA helix_ai FROM helix_test_worker;
DELETE FROM helix_ai.worker_grant WHERE member = 'helix_test_worker'::regrole;
DROP ROLE helix_test_worker;
