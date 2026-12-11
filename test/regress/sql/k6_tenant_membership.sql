-- helix.tenant is a setting any session can change. In 0.1.0 a role could
-- name any tenant and register, refresh, write and read as it. 0.2.0 lets a
-- role act for a tenant only if helix_ai.tenant_member says it may.
CREATE ROLE k6_app NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO k6_app;
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k6-a', 'k6_app');

-- k6-b's table, registered by a superuser (a member of every role).
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k6-b', 'helix_app');
CREATE TABLE public.k6_b_docs (id int PRIMARY KEY, body text);
SET helix.tenant = 'k6-b';
SELECT helix_ai.register_source('public', 'k6_b_docs', 'k6-model', 'rev1', 'pipeline-v1') AS k6_b_source_id \gset
INSERT INTO public.k6_b_docs VALUES (1, 'b secret');
RESET helix.tenant;

-- k6_app's own table, and the grants an application role typically has.
CREATE TABLE public.k6_a_docs (id int PRIMARY KEY, body text);
ALTER TABLE public.k6_a_docs OWNER TO k6_app;
GRANT SELECT, INSERT ON public.k6_b_docs TO k6_app;
GRANT SELECT ON helix_ai.source, helix_ai.derived_value, helix_ai.status TO k6_app;

-- As k6_app, naming k6-b: every path is refused, and reads show nothing.
SET ROLE k6_app;
SET helix.tenant = 'k6-b';
SELECT helix_ai.register_source('public', 'k6_a_docs', 'k6-model', 'rev1', 'pipeline-v1');
SELECT helix_ai.request_refresh(:k6_b_source_id, '{"id": 1}');
INSERT INTO public.k6_b_docs VALUES (2, 'b2');
SELECT count(*) AS sources_seen FROM helix_ai.source;
SELECT count(*) AS values_seen FROM helix_ai.derived_value;
SELECT id, ai_status FROM public.k6_b_docs_ai;

-- Naming its own tenant, k6_app registers, writes and reads as before.
SET helix.tenant = 'k6-a';
SELECT helix_ai.register_source('public', 'k6_a_docs', 'k6-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
INSERT INTO public.k6_a_docs VALUES (1, 'a');
SELECT id, ai_status FROM public.k6_a_docs_ai;
SELECT table_name FROM helix_ai.status ORDER BY 1;
-- A temporary table named like a built-in type does not shadow it inside
-- helix's functions (pg_temp is searched last).
CREATE TEMP TABLE text (x int);
INSERT INTO public.k6_a_docs VALUES (2, 'b');
DROP TABLE pg_temp.text;
RESET helix.tenant;
RESET ROLE;

-- Membership adds no table privileges: a member without TRIGGER cannot
-- register a table, and one without SELECT cannot refresh it.
CREATE TABLE public.k6_a_admin (id int PRIMARY KEY);
SET helix.tenant = 'k6-a';
SELECT helix_ai.register_source('public', 'k6_a_admin', 'k6-model', 'rev1', 'pipeline-v1') AS k6_admin_source_id \gset
INSERT INTO public.k6_a_admin VALUES (1);
SET ROLE k6_app;
SELECT helix_ai.register_source('public', 'k6_a_admin', 'k6-model', 'rev2', 'pipeline-v1');
SELECT set_config('k6.admin_source_id', :'k6_admin_source_id', false) IS NOT NULL AS noted;
DO $$
BEGIN
    PERFORM helix_ai.request_refresh(current_setting('k6.admin_source_id')::bigint, '{"id": 1}');
EXCEPTION WHEN OTHERS THEN
    -- The source id depends on how many tests ran before this one.
    RAISE NOTICE '%', regexp_replace(SQLERRM, 'source \d+', 'source <id>');
END $$;
RESET ROLE;
RESET helix.tenant;

-- A grant that gives none of the role's privileges (INHERIT FALSE, SET
-- FALSE) does not make a member.
CREATE ROLE k6_admin_only NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO k6_admin_only;
GRANT k6_app TO k6_admin_only WITH INHERIT FALSE, SET FALSE;
SET ROLE k6_admin_only;
SELECT helix_ai._is_member('k6-a') AS member_without_privileges;
RESET ROLE;
REVOKE USAGE ON SCHEMA helix_ai FROM k6_admin_only;
DROP ROLE k6_admin_only;

-- Membership follows the role, not its name.
ALTER ROLE k6_app RENAME TO k6_app_renamed;
SET ROLE k6_app_renamed;
SELECT helix_ai._is_member('k6-a') AS member_after_rename;
RESET ROLE;
ALTER ROLE k6_app_renamed RENAME TO k6_app;

-- A superuser is a member of every role, but a tenant needs a row: with
-- none, nothing is a member of it.
SET helix.tenant = 'k6-nobody';
CREATE TABLE public.k6_none (id int PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k6_none', 'k6-model', 'rev1', 'pipeline-v1');

-- A NULL member lets every role act for a tenant (what the 0.1.0 upgrade
-- keeps); a role that does not exist is refused when added.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k6-nobody', NULL);
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k6-nobody', 'no_such_role');
SET ROLE k6_app;
SELECT helix_ai._is_member('k6-nobody') AS member_through_null;
RESET ROLE;
RESET helix.tenant;

DROP TABLE public.k6_a_docs CASCADE;
DROP TABLE public.k6_b_docs CASCADE;
DROP TABLE public.k6_none;
DROP TABLE public.k6_a_admin CASCADE;
DELETE FROM helix_ai.tenant_member WHERE tenant LIKE 'k6-%';
REVOKE ALL ON helix_ai.source, helix_ai.derived_value, helix_ai.status FROM k6_app;
REVOKE USAGE ON SCHEMA helix_ai FROM k6_app;
DROP ROLE k6_app;
