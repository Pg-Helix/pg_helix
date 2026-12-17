-- Reads under RLS need membership too. helix's own SECURITY DEFINER
-- functions run as the extension owner and pass: they checked the tenant
-- with _tenant() first, or (worker calls) took it from the job.
CREATE POLICY source_tenant_isolation ON helix_ai.source
    USING (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))))
    WITH CHECK (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))));

CREATE POLICY derived_value_tenant_isolation ON helix_ai.derived_value
    USING (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))))
    WITH CHECK (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))));

-- helix_ai.status: pending|ready|stale|failed|deleted per registered row.
-- security_invoker so a querying role's own RLS/grants apply -- not this
-- view's owner's -- on both helix_ai.source and helix_ai.derived_value.
CREATE VIEW helix_ai.status WITH (security_invoker = true) AS
SELECT
    s.id AS source_id,
    s.tenant,
    s.schema_name,
    s.table_name,
    dv.source_key,
    dv.status,
    dv.source_digest,
    dv.value,
    dv.generated_at
FROM helix_ai.source s
LEFT JOIN helix_ai.derived_value dv ON dv.source_id = s.id;

-- The extension owner reads (and deletes) every tenant's registrations
-- (0.2.0): the schema-change guard below must find a table's registrations
-- whoever runs the DDL, and check_install reports on all of them. helix's
-- functions that act for one tenant filter on it themselves.
CREATE POLICY source_owner_reads_all ON helix_ai.source FOR SELECT
    USING (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai'));

CREATE POLICY source_owner_deletes ON helix_ai.source FOR DELETE
    USING (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai'));

-- 0.3.1: CREATE TRIGGER (CREATE OR REPLACE TRIGGER), and the commands that
-- can add code helix's reads of a registered table would run (see
-- _code_problem).
CREATE EVENT TRIGGER helix_ai_guard_ddl ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE', 'CREATE TABLE', 'ALTER SCHEMA', 'ALTER TRIGGER', 'ALTER TYPE', 'CREATE TRIGGER',
                 'CREATE POLICY', 'ALTER POLICY', 'CREATE INDEX', 'CREATE STATISTICS', 'ALTER STATISTICS', 'CREATE CAST',
                 'CREATE VIEW', 'ALTER VIEW', 'ALTER DOMAIN', 'ALTER OPERATOR', 'CREATE FUNCTION', 'ALTER FUNCTION',
                 'CREATE RULE')
    EXECUTE FUNCTION helix_ai._guard_ddl();

CREATE EVENT TRIGGER helix_ai_guard_rewrite ON table_rewrite
    EXECUTE FUNCTION helix_ai._guard_rewrite();
CREATE EVENT TRIGGER helix_ai_guard_drop ON sql_drop
    EXECUTE FUNCTION helix_ai._guard_drop();

-- pg_dump (0.2.0): an extension's own tables are not dumped unless marked
-- as configuration. These hold the registrations, values, jobs, tenant
-- members and worker grants, so a dump without them restores an empty
-- helix. (pg_dump records no owners of extension objects: after a
-- restore, run helix_post_install_ownership.sql again; check_install()
-- reports it.)
SELECT pg_catalog.pg_extension_config_dump('helix_ai.source', '');

SELECT pg_catalog.pg_extension_config_dump('helix_ai.source_id_seq', '');

SELECT pg_catalog.pg_extension_config_dump('helix_ai.derived_value', '');

SELECT pg_catalog.pg_extension_config_dump('helix_ai.job', '');

SELECT pg_catalog.pg_extension_config_dump('helix_ai.tenant_member', '');

SELECT pg_catalog.pg_extension_config_dump('helix_ai.worker_grant', '');

SELECT pg_catalog.pg_extension_config_dump('helix_ai.partition', '');
