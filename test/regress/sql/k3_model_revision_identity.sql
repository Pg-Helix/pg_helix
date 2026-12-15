-- A changed model_revision, under the SAME model_id/pipeline/dims, must
-- register as a genuinely distinct source -- never silently reuse the
-- old source_id (which would make a real-provider revision cutover
-- compare new query vectors against old document vectors). The
-- uniqueness constraint on helix_ai.source previously omitted
-- model_revision entirely, so a second register_source call here used
-- to raise a unique_violation instead of creating a new row.
CREATE TABLE public.revcheck (id bigint PRIMARY KEY, body text);
INSERT INTO public.revcheck VALUES (1, 'hello');

SET helix.tenant = 'revcheck-tenant';
SELECT helix_ai.register_source('public', 'revcheck', 'embed-v1', 'rev1', 'pipeline-v1', 4, 'cosine') AS rev1_source_id \gset
SELECT helix_ai.register_source('public', 'revcheck', 'embed-v1', 'rev2', 'pipeline-v1', 4, 'cosine') AS rev2_source_id \gset

-- Two distinct source rows, same model_id/pipeline/dims/tenant/table,
-- differing only in model_revision.
SELECT :rev1_source_id <> :rev2_source_id AS distinct_source_ids;

SELECT model_id, model_revision, dims, pipeline_version
FROM helix_ai.source WHERE id IN (:rev1_source_id, :rev2_source_id)
ORDER BY model_revision;

-- Each binding has its own independent derived_value namespace for the
-- same row key: publishing a value under rev1 must not appear as a
-- result for rev2's source_id, and vice versa.
INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, source_digest, status, value, generated_at)
VALUES (:rev1_source_id, 'revcheck-tenant', jsonb_build_object('id', '1'), 'digest-1', 'ready', '"rev1 vector"', now());

SELECT source_id = :rev1_source_id AS is_rev1, status, value FROM helix_ai.derived_value
WHERE source_id = :rev1_source_id AND source_key = jsonb_build_object('id', '1');
SELECT count(*) AS rev2_has_no_row_yet FROM helix_ai.derived_value
WHERE source_id = :rev2_source_id AND source_key = jsonb_build_object('id', '1');

-- A request_refresh against the NEW (rev2) source for the same row key
-- is exactly the backfill primitive a revision cutover uses -- it must
-- succeed independently of rev1's already-published value.
SELECT helix_ai.request_refresh(:rev2_source_id, jsonb_build_object('id', '1')) IS NOT NULL AS backfill_job_created;

-- An identical repeat call returns the existing binding (idempotent).
SELECT helix_ai.register_source('public', 'revcheck', 'embed-v1', 'rev1', 'pipeline-v1', 4, 'cosine') = :rev1_source_id AS repeat_call_same_id;

-- A repeat call that disagrees on dims/metric is rejected, never silently
-- handed the old binding.
SELECT helix_ai.register_source('public', 'revcheck', 'embed-v1', 'rev1', 'pipeline-v1', 768, 'l2');

-- revcheck_ai belongs to the first binding (rev1) and is never repointed
-- by later registrations: it still shows rev1's published value.
SELECT ai_status, ai_value FROM public.revcheck_ai WHERE id = 1;

-- Adding a column to a table registered for the whole row is refused
-- (0.3.0: it changes every row's content).
ALTER TABLE public.revcheck ADD COLUMN lang text;
-- A column added after the first registration must not break a later
-- binding for the same table (here registered with tracked columns, which
-- lets a column be added).
CREATE TABLE public.revcheck_tracked (id bigint PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'revcheck_tracked', 'embed-v1', 'rev1', 'pipeline-v1', p_columns => '{body}') IS NOT NULL AS tracked_rev1;
ALTER TABLE public.revcheck_tracked ADD COLUMN lang text;
SELECT helix_ai.register_source('public', 'revcheck_tracked', 'embed-v1', 'rev3', 'pipeline-v1', p_columns => '{body}') IS NOT NULL AS rev3_registered_after_column_add;
DROP TABLE public.revcheck_tracked CASCADE;

-- A model is named model_id:model_revision, so a ':' in model_id would
-- make that name ambiguous ('a:b' revision 'c' and 'a' revision 'b:c'):
-- refused (0.3.0). One in the revision is fine.
SELECT helix_ai.register_source('public', 'revcheck', 'embed:v1', 'rev1', 'pipeline-v1', 4, 'cosine');
SELECT helix_ai.register_source('public', 'revcheck', 'embed-v1', 'rev:4', 'pipeline-v1', 4, 'cosine') IS NOT NULL AS colon_in_revision;

-- One table = one tenant's registration: a second tenant registering the
-- same table fails loudly instead of repointing revcheck_ai at its own
-- source (whose rows RLS would hide from the first tenant). Terse, so the
-- expected output pins the exact error, not PL/pgSQL line numbers.
SET helix.tenant = 'revcheck-other-tenant';
\set VERBOSITY terse
SELECT helix_ai.register_source('public', 'revcheck', 'embed-v1', 'rev1', 'pipeline-v1', 4, 'cosine');
\set VERBOSITY default
-- The failed call left no source row behind...
SELECT count(*) AS other_tenant_sources FROM helix_ai.source WHERE tenant = 'revcheck-other-tenant';
-- ...and the first tenant's view is untouched.
SET helix.tenant = 'revcheck-tenant';
SELECT ai_status, ai_value FROM public.revcheck_ai WHERE id = 1;
