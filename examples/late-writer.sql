-- The late-writer race, first with a plain queue table, then with helix.
-- Two workers, one slow and one fast, are simulated step by step in one
-- session, so the interleaving is exact and needs no sleeps.
-- Run from the repo root on a fresh database:
--   createdb helix_late_writer
--   psql -X -v ON_ERROR_STOP=1 -d helix_late_writer -f examples/late-writer.sql
-- Expected output: examples/late-writer.out (checked in CI).
\set ECHO all
\ir setup.sql

-- 1. Naive: a queue table, and workers that write back by primary key.
CREATE TABLE public.naive_docs (id bigint PRIMARY KEY, body text, embedding text);
CREATE TABLE public.naive_queue (doc_id bigint, body_seen text);

INSERT INTO public.naive_docs (id, body) VALUES (1, 'v1');
-- Slow worker A takes the job and reads v1.
INSERT INTO public.naive_queue SELECT id, body FROM public.naive_docs WHERE id = 1;
-- The row changes to v2. Fast worker B reads v2.
UPDATE public.naive_docs SET body = 'v2' WHERE id = 1;
INSERT INTO public.naive_queue SELECT id, body FROM public.naive_docs WHERE id = 1;
-- B finishes first and writes the embedding of v2.
UPDATE public.naive_docs SET embedding = 'embedding(v2)' WHERE id = 1;
-- A finishes later and writes the embedding of v1 over it.
UPDATE public.naive_docs SET embedding = 'embedding(v1)' WHERE id = 1;
-- The row says v2, its embedding is for v1, and nothing reports an error.
SELECT id, body, embedding FROM public.naive_docs;

-- 2. The same sequence through helix.
SET helix.tenant = 'demo';
CREATE TABLE public.docs (id bigint PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'docs', 'embed-demo', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;

INSERT INTO public.docs VALUES (1, 'v1');
-- Slow worker A claims the job for v1.
SET ROLE helix_worker;
SELECT job_id AS a_job, lease_epoch AS a_epoch, source_digest AS a_digest, target_model AS a_model, pipeline_version AS a_pipeline
FROM helix_ai.claim_job('embed-demo:rev1', 300) \gset
RESET ROLE;
-- The row changes to v2. Fast worker B claims the job for v2.
UPDATE public.docs SET body = 'v2' WHERE id = 1;
SET ROLE helix_worker;
SELECT job_id AS b_job, lease_epoch AS b_epoch, source_digest AS b_digest, target_model AS b_model, pipeline_version AS b_pipeline
FROM helix_ai.claim_job('embed-demo:rev1', 300) \gset
-- B publishes first.
SELECT helix_ai.publish_result(:'b_job', :b_epoch, :'b_digest', :'b_model', :'b_pipeline', '"embedding(v2)"') AS worker_b;
-- A publishes later, and is rejected.
SELECT helix_ai.publish_result(:'a_job', :a_epoch, :'a_digest', :'a_model', :'a_pipeline', '"embedding(v1)"') AS worker_a;
RESET ROLE;
SELECT id, body, ai_status, ai_value FROM public.docs_ai;
