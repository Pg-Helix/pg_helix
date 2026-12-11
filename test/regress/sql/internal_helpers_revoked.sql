-- pg_helix#17: the two internal key helpers are no longer executable by
-- PUBLIC (0.1.0 missed them; every other internal function already was).
SELECT has_function_privilege('public', 'helix_ai._source_key_expr(oid, name[], name)', 'EXECUTE') AS public_can_run_source_key_expr,
       has_function_privilege('public', 'helix_ai._row_key_jsonb(name[], record)', 'EXECUTE') AS public_can_run_row_key_jsonb;

-- An ordinary application role (not a superuser, which would pass every
-- privilege check) can still register, write and read: the extension's own
-- functions run the helpers as the owner.
CREATE TABLE public.revoked_items (id bigint PRIMARY KEY, body text);
CREATE ROLE helix_test_revoked_app NOLOGIN;
-- A member of the tenants the tests use (0.2.0 tenant membership).
GRANT helix_app TO helix_test_revoked_app;
GRANT USAGE ON SCHEMA helix_ai TO helix_test_revoked_app;
GRANT SELECT, INSERT, TRIGGER ON public.revoked_items TO helix_test_revoked_app;
GRANT SELECT ON helix_ai.derived_value TO helix_test_revoked_app;
SET helix.tenant = 'revoked-tenant';
SET ROLE helix_test_revoked_app;
SELECT helix_ai.register_source('public', 'revoked_items', 'revoked-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
INSERT INTO public.revoked_items VALUES (1, 'hello');
SELECT id, ai_status FROM public.revoked_items_ai;
-- ...and cannot call the helpers directly.
SELECT helix_ai._row_key_jsonb(ARRAY['id']::name[], ROW(1));
RESET ROLE;
RESET helix.tenant;

-- Clean up, so teardown's cascade list is unchanged.
DROP TABLE public.revoked_items CASCADE;
REVOKE SELECT ON helix_ai.derived_value FROM helix_test_revoked_app;
REVOKE USAGE ON SCHEMA helix_ai FROM helix_test_revoked_app;
DROP ROLE helix_test_revoked_app;
