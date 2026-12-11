-- request_refresh must never create a second identity for a row. In 0.1.0
-- it stored the caller's jsonb as given, so {"id": 1} (a number) lived next
-- to the trigger's {"id": "1"}; a DELETE tombstoned only the latter and a
-- late result for the former published 'ok'.
CREATE TABLE public.k4_docs (id int PRIMARY KEY, body text);
SET helix.tenant = 'k4-tenant';
SELECT helix_ai.register_source('public', 'k4_docs', 'k4-key-model', 'rev1', 'pipeline-v1') AS k4_key_source_id \gset
INSERT INTO public.k4_docs VALUES (1, 'x');

-- A numeric key refreshes the same row under the trigger's key.
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"id": 1}') IS NOT NULL AS refreshed;
SELECT source_key, status FROM helix_ai.derived_value WHERE source_id = :k4_key_source_id;
SELECT DISTINCT source_key FROM helix_ai.job WHERE source_id = :k4_key_source_id;

-- Keys of the wrong shape are rejected.
SELECT helix_ai.request_refresh(:k4_key_source_id, '[1]');
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"id": 1, "extra": 2}');
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"ID": 1}');
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"id": "one"}');

-- After a DELETE, neither job (the INSERT's, the refresh's) can publish.
DELETE FROM public.k4_docs;
SET ROLE helix_worker;
SELECT helix_ai.publish_result(j.job_id, j.lease_epoch, j.source_digest, j.target_model, j.pipeline_version, '"late"') AS outcome
FROM generate_series(1, 2) AS g, LATERAL helix_ai.claim_job('k4-key-model:rev1', 300) AS j;
RESET ROLE;
SELECT source_key, status, value FROM helix_ai.derived_value WHERE source_id = :k4_key_source_id;
RESET helix.tenant;

DROP TABLE public.k4_docs CASCADE;
