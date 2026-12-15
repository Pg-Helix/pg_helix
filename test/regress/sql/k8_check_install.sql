-- check_install() lists what is wrong with an install (0.2.0), and
-- register_source no longer trusts a trigger just because it has helix's
-- name. The regression database still holds registrations whose tables
-- earlier tests dropped, so each check here looks at its own table.
CREATE TABLE public.k8_docs (id int PRIMARY KEY, body text);
SET helix.tenant = 'k4-tenant';
SELECT helix_ai.register_source('public', 'k8_docs', 'k8-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_docs%';

-- The schema-change guard refuses tampering with helix's triggers
-- (k10_ddl_guard); turned off here to make each problem check_install
-- reports, as a superuser could, or as installs before 0.2.0 may have.
ALTER EVENT TRIGGER helix_ai_guard_ddl DISABLE;
ALTER EVENT TRIGGER helix_ai_guard_drop DISABLE;

-- A disabled capture trigger: reported, and register_source refuses to
-- treat the table as registered.
ALTER TABLE public.k8_docs DISABLE TRIGGER helix_ai_capture;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_docs%';
SELECT helix_ai.register_source('public', 'k8_docs', 'k8-model', 'rev1', 'pipeline-v1');
ALTER TABLE public.k8_docs ENABLE TRIGGER helix_ai_capture;

-- A trigger with helix's name that calls something else.
CREATE FUNCTION public.k8_noop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
DROP TRIGGER helix_ai_capture ON public.k8_docs;
CREATE TRIGGER helix_ai_capture AFTER INSERT OR UPDATE OR DELETE ON public.k8_docs FOR EACH ROW EXECUTE FUNCTION public.k8_noop();
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_docs%';
SELECT helix_ai.register_source('public', 'k8_docs', 'k8-model', 'rev1', 'pipeline-v1');
DROP TRIGGER helix_ai_capture ON public.k8_docs;
SELECT helix_ai.register_source('public', 'k8_docs', 'k8-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_again;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_docs%';

-- A capture trigger that fires on INSERT only misses updates and deletes.
DROP TRIGGER helix_ai_capture ON public.k8_docs;
CREATE TRIGGER helix_ai_capture AFTER INSERT ON public.k8_docs FOR EACH ROW EXECUTE FUNCTION helix_ai._capture_change();
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_docs%';
DROP TRIGGER helix_ai_capture ON public.k8_docs;
SELECT helix_ai.register_source('public', 'k8_docs', 'k8-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_again;

-- Partitions: a partition's copy of the capture trigger can be disabled on
-- its own, and a partition added later has no TRUNCATE guard until
-- register_source runs again.
CREATE TABLE public.k8_pt (id int PRIMARY KEY) PARTITION BY RANGE (id);
CREATE TABLE public.k8_pt_1 PARTITION OF public.k8_pt FOR VALUES FROM (0) TO (10);
SELECT helix_ai.register_source('public', 'k8_pt', 'k8-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
ALTER TABLE public.k8_pt_1 DISABLE TRIGGER helix_ai_capture;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_pt%';
SELECT helix_ai.register_source('public', 'k8_pt', 'k8-model', 'rev1', 'pipeline-v1');
ALTER TABLE public.k8_pt_1 ENABLE TRIGGER helix_ai_capture;
ALTER EVENT TRIGGER helix_ai_guard_ddl ENABLE;
ALTER EVENT TRIGGER helix_ai_guard_drop ENABLE;
-- (Created with the schema-change guard off: it guards new partitions.)
ALTER EVENT TRIGGER helix_ai_guard_ddl DISABLE;
CREATE TABLE public.k8_pt_2 PARTITION OF public.k8_pt FOR VALUES FROM (10) TO (20);
ALTER EVENT TRIGGER helix_ai_guard_ddl ENABLE;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_pt%';
SELECT helix_ai.register_source('public', 'k8_pt', 'k8-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered_again;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_pt%';

-- A tenant whose registrations have no member left (for example a restore
-- that could not load tenant_member).
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k8-lonely', 'helix_app');
SET helix.tenant = 'k8-lonely';
CREATE TABLE public.k8_lonely (id int PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k8_lonely', 'k8-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k8-lonely';
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE '%k8-lonely%';
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k8-lonely', 'helix_app');
SET helix.tenant = 'k4-tenant';

-- Rows that admit every role (an upgrade from 0.1.0 adds them) are
-- reported, so they get replaced with real roles (0.3.0).
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k8-open', NULL);
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES (NULL, 'k8-open', NULL), (NULL, NULL, 'k8-model:rev1');
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE '%k8-open%' OR problem LIKE '%k8-model%' ORDER BY 1;
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k8-open';
DELETE FROM helix_ai.worker_grant WHERE member IS NULL AND (tenant = 'k8-open' OR target_model = 'k8-model:rev1');

-- An internal function made executable by PUBLIC, and an owner that
-- row-level security does not apply to.
GRANT EXECUTE ON FUNCTION helix_ai._tombstone_key(bigint, text, jsonb) TO PUBLIC;
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE 'internal%';
REVOKE EXECUTE ON FUNCTION helix_ai._tombstone_key(bigint, text, jsonb) FROM PUBLIC;
BEGIN;
ALTER ROLE helix_owner BYPASSRLS;
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE 'helix_ai is owned%';
ROLLBACK;

-- More about the owner (0.3.0): it can log in, roles act as it, it has
-- someone else's privileges; helix's event triggers off; no privilege on
-- a registered table.
BEGIN;
ALTER ROLE helix_owner LOGIN;
CREATE ROLE k8_as_owner NOLOGIN;
GRANT helix_owner TO k8_as_owner;
CREATE ROLE k8_lender NOLOGIN;
GRANT k8_lender TO helix_owner;
ALTER EVENT TRIGGER helix_ai_guard_rewrite DISABLE;
SELECT problem FROM helix_ai.check_install()
WHERE problem LIKE 'helix_ai is owned by helix_owner, which can log in%' OR problem LIKE '%k8_as_owner%'
   OR problem LIKE '%k8_lender%' OR problem LIKE 'event trigger%' ORDER BY 1;
ROLLBACK;
CREATE TABLE public.k8_noread (id int PRIMARY KEY);
SET helix.tenant = 'k4-tenant';
SELECT helix_ai.register_source('public', 'k8_noread', 'k8-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
REVOKE SELECT ON public.k8_noread FROM helix_owner;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k8_noread%';
DROP TABLE public.k8_noread CASCADE;

-- The owner sees every tenant's registrations, with or without a tenant
-- set, so it has no such note to make.
SET ROLE helix_owner;
RESET helix.tenant;
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE 'registered tables%';
RESET ROLE;
SET helix.tenant = 'k4-tenant';

-- Only the owner and superusers may run it.
SET ROLE helix_worker;
SELECT * FROM helix_ai.check_install();
RESET ROLE;
RESET helix.tenant;

DROP TABLE public.k8_docs CASCADE;
DROP TABLE public.k8_pt CASCADE;
DROP TABLE public.k8_lonely CASCADE;
DROP FUNCTION public.k8_noop();
