-- pg_helix#17: the two internal key helpers are no longer executable by
-- PUBLIC (0.1.0 missed them; every other internal function already was).
SELECT has_function_privilege('public', 'helix_ai._source_key_expr(name[], name)', 'EXECUTE') AS public_can_run_source_key_expr,
       has_function_privilege('public', 'helix_ai._row_key_jsonb(name[], record)', 'EXECUTE') AS public_can_run_row_key_jsonb;

-- The extension's own callers run them as the owner, so registering (which
-- builds the enriched view with _source_key_expr) and capturing a write
-- (which builds the row key with _row_key_jsonb) still work.
CREATE TABLE public.revoked_items (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'revoked-tenant';
SELECT helix_ai.register_source('public', 'revoked_items', 'revoked-model', 'rev1', 'pipeline-v1') AS revoked_source_id \gset
INSERT INTO public.revoked_items VALUES (1, 'hello');
SELECT source_key, status FROM helix_ai.derived_value WHERE source_id = :revoked_source_id;
SELECT id, ai_status FROM public.revoked_items_ai;
RESET helix.tenant;
-- Drop this file's table so teardown's cascade list is unchanged.
DROP TABLE public.revoked_items CASCADE;
