-- pg_helix quickstart. Run from the repo root on a fresh database:
--   createdb helix_quickstart
--   psql -X -v ON_ERROR_STOP=1 -d helix_quickstart -f examples/quickstart.sql
-- Expected output: examples/quickstart.out (checked in CI).
\set ECHO all
\ir setup.sql

-- Every session that registers or changes tables sets its tenant.
SET helix.tenant = 'demo';

CREATE TABLE public.docs (id bigint PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'docs', 'embed-demo', 'rev1', 'pipeline-v1', 3, 'cosine') IS NOT NULL AS registered;

-- The capture trigger queues a job for every changed row.
INSERT INTO public.docs VALUES (1, 'hello');
SELECT id, body, ai_status, ai_value FROM public.docs_ai;

-- A worker claims the job and starts computing an embedding for 'hello'.
-- The 300-second lease keeps this demo's interleaving stable however
-- slowly you run it (the default lease is 30 seconds).
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('embed-demo:rev1', 300) AS j \gset
-- The worker reads the row it is to process (it has no access to the
-- table itself).
SELECT helix_ai.get_job_input(:'job_id', :lease_epoch) AS input;
RESET ROLE;

-- Meanwhile the row changes.
UPDATE public.docs SET body = 'hello, world' WHERE id = 1;

-- The worker's result is for the old text, so it is rejected.
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[0.1, 0.2, 0.3]') AS late_publish;
RESET ROLE;
SELECT id, body, ai_status, ai_value FROM public.docs_ai;

-- The UPDATE queued a new job. Claim it, publish, and the row is ready.
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('embed-demo:rev1', 300) AS j \gset
SELECT helix_ai.get_job_input(:'job_id', :lease_epoch) AS input;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[0.4, 0.5, 0.6]') AS publish;
RESET ROLE;
SELECT id, body, ai_status, ai_value FROM public.docs_ai;

-- Another change, claimed by a worker, and then the row is deleted.
UPDATE public.docs SET body = 'goodbye' WHERE id = 1;
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('embed-demo:rev1', 300) AS j \gset
SELECT helix_ai.get_job_input(:'job_id', :lease_epoch) AS input;
RESET ROLE;
DELETE FROM public.docs WHERE id = 1;

-- The in-flight result cannot bring the deleted row's value back.
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '[0.7, 0.8, 0.9]') AS publish_after_delete;
RESET ROLE;
SELECT source_key, status, value FROM helix_ai.status;
