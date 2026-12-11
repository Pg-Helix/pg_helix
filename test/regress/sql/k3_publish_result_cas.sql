CREATE TABLE public.k3_docs (id bigint PRIMARY KEY, body text);

SET helix.tenant = 'k3-tenant';
SELECT helix_ai.register_source('public', 'k3_docs', 'embed-v1', 'rev1', 'pipeline-v1') AS k3_docs_source_id \gset

INSERT INTO public.k3_docs VALUES (1, 'alpha');

SELECT j.* FROM helix_ai.claim_job('embed-v1:rev1') AS j \gset

-- A valid publish, exactly matching what claim_job returned.
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"alpha embedding"');
SELECT ai_value, ai_status FROM public.k3_docs_ai WHERE id = 1;

-- Duplicate delivery of the SAME publish is harmless: the job is already
-- completed, so this is rejected rather than re-applied or erroring.
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"a different value"');
SELECT ai_value, ai_status FROM public.k3_docs_ai WHERE id = 1;

-- A registration's model/pipeline changing after the job was issued is
-- caught even though the job's own recorded expectation still matches what
-- the (honest) caller passes -- the check is against the CURRENT
-- registration, not the job's frozen copy.
INSERT INTO public.k3_docs VALUES (2, 'beta');
SELECT j.* FROM helix_ai.claim_job('embed-v1:rev1') AS j \gset
UPDATE helix_ai.source SET model_revision = 'rev2' WHERE id = :k3_docs_source_id;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"beta embedding"');
UPDATE helix_ai.source SET model_revision = 'rev1' WHERE id = :k3_docs_source_id;

-- The refused job is closed (0.2.0), and the row got a job for the
-- registration as it was at that moment. Back on the original one, a
-- refresh replaces that job, and the row is processed.
SELECT target_model, pipeline_version FROM helix_ai.job
WHERE source_id = :k3_docs_source_id AND source_key = '{"id": "2"}' AND completed_at IS NULL;
SELECT helix_ai.request_refresh(:k3_docs_source_id, '{"id": 2}') IS NOT NULL AS requeued;
SELECT j.* FROM helix_ai.claim_job('embed-v1:rev1') AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"beta embedding"') AS republished;

INSERT INTO public.k3_docs VALUES (3, 'gamma');
SELECT j.* FROM helix_ai.claim_job('embed-v1:rev1') AS j \gset
UPDATE helix_ai.source SET pipeline_version = 'pipeline-v2' WHERE id = :k3_docs_source_id;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"gamma embedding"');
UPDATE helix_ai.source SET pipeline_version = 'pipeline-v1' WHERE id = :k3_docs_source_id;

-- The refused job is closed (0.2.0), and the row got a job for the
-- registration as it was at that moment. Back on the original one, a
-- refresh replaces that job, and the row is processed.
SELECT target_model, pipeline_version FROM helix_ai.job
WHERE source_id = :k3_docs_source_id AND source_key = '{"id": "3"}' AND completed_at IS NULL;
SELECT helix_ai.request_refresh(:k3_docs_source_id, '{"id": 3}') IS NOT NULL AS requeued;
SELECT j.* FROM helix_ai.claim_job('embed-v1:rev1') AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"gamma embedding"') AS republished;

-- Calling publish_result with expected_* values that do not match the
-- job's own recorded ones at all is a caller bug, not a soft outcome.
INSERT INTO public.k3_docs VALUES (4, 'delta');
SELECT j.* FROM helix_ai.claim_job('embed-v1:rev1') AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, 'wrong-digest', :'target_model', :'pipeline_version', '"x"');
