-- request_refresh must never create a second identity for a row. In 0.1.0
-- it stored the caller's jsonb as given, so {"id": 1} (a number) lived next
-- to the trigger's {"id": "1"}; a DELETE tombstoned only the latter and a
-- late result for the former published 'ok'.
CREATE TABLE public.k4_docs (id int PRIMARY KEY, body text);
SET helix.tenant = 'k4-tenant';
SELECT helix_ai.register_source('public', 'k4_docs', 'k4-key-model', 'rev1', 'pipeline-v1') AS k4_key_source_id \gset
INSERT INTO public.k4_docs VALUES (1, 'x');

-- A numeric key refreshes the same row under the trigger's key (and gets
-- the INSERT's open job back, not a second one).
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"id": 1}') IS NOT NULL AS refreshed;
SELECT source_key, status FROM helix_ai.derived_value WHERE source_id = :k4_key_source_id;
SELECT source_key, count(*) AS jobs FROM helix_ai.job WHERE source_id = :k4_key_source_id GROUP BY 1;

-- Keys of the wrong shape are rejected.
SELECT helix_ai.request_refresh(:k4_key_source_id, '[1]');
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"id": 1, "extra": 2}');
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"ID": 1}');
SELECT helix_ai.request_refresh(:k4_key_source_id, '{"id": "one"}');

-- A worker holding the row's job cannot publish after a DELETE.
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k4-key-model:rev1', 300) AS j \gset
RESET ROLE;
DELETE FROM public.k4_docs;
SET ROLE helix_worker;
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', '"late"') AS outcome;
RESET ROLE;
SELECT source_key, status, value FROM helix_ai.derived_value WHERE source_id = :k4_key_source_id;

-- Values that compare equal but print differently: the stored key is built
-- from the row found, so numeric 1 refreshes the row stored as 1.0 under
-- that row's own key.
CREATE TABLE public.k4_amounts (id numeric PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'k4_amounts', 'k4-key-model', 'rev1', 'pipeline-v1') AS k4_amounts_source_id \gset
INSERT INTO public.k4_amounts VALUES (1.0, 'x');
SELECT helix_ai.request_refresh(:k4_amounts_source_id, '{"id": 1}') IS NOT NULL AS refreshed;
SELECT source_key FROM helix_ai.derived_value WHERE source_id = :k4_amounts_source_id;

-- A too-long value matches nothing; it is not truncated to another row's key.
CREATE TABLE public.k4_codes (code varchar(3) PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k4_codes', 'k4-key-model', 'rev1', 'pipeline-v1') AS k4_codes_source_id \gset
INSERT INTO public.k4_codes VALUES ('abc');
SELECT helix_ai.request_refresh(:k4_codes_source_id, '{"code": "abcdef"}');

-- A domain-typed key: lookups use the base type, so the domain's CHECK
-- (which could call any function) never runs inside helix's functions.
CREATE DOMAIN public.k4_positive AS int CHECK (VALUE > 0);
CREATE TABLE public.k4_dom (id public.k4_positive PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k4_dom', 'k4-key-model', 'rev1', 'pipeline-v1') AS k4_dom_source_id \gset
INSERT INTO public.k4_dom VALUES (1);
SELECT helix_ai.request_refresh(:k4_dom_source_id, '{"id": -1}');
SELECT helix_ai.request_refresh(:k4_dom_source_id, '{"id": 1}') IS NOT NULL AS refreshed;
-- An array of a domain would run the domain's CHECK whenever a key is
-- parsed, so such a key is rejected at registration.
CREATE TABLE public.k4_tags (tags public.k4_positive[] PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k4_tags', 'k4-key-model', 'rev1', 'pipeline-v1');
DROP TABLE public.k4_tags;
RESET helix.tenant;

DROP TABLE public.k4_docs CASCADE;
DROP TABLE public.k4_amounts CASCADE;
DROP TABLE public.k4_codes CASCADE;
DROP TABLE public.k4_dom CASCADE;
DROP DOMAIN public.k4_positive;
