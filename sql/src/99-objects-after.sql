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

-- helix_ai.queue_status (0.4.0): per registration of the session's tenant
-- (helix.tenant, for its members): how many values are in each status,
-- and its open jobs: all, leased now, and waiting to be retried (given
-- back by fail_job), with the age of the oldest. Values that failed are
-- what retry_failed queues again. It reads helix_ai.job, which has no
-- row-level security, as its owner: the tenant and membership filters are
-- its own (security_barrier keeps a caller's functions from seeing rows
-- before them). ponytail: counts every value and open job of a
-- registration per read; keep counters if that gets slow.
CREATE VIEW helix_ai.queue_status WITH (security_barrier = true) AS
SELECT
    s.id AS source_id,
    s.tenant,
    s.schema_name,
    s.table_name,
    s.model_id || ':' || s.model_revision AS target_model,
    s.pipeline_version,
    v.pending,
    v.ready,
    v.stale,
    v.failed,
    v.deleted,
    j.open_jobs,
    j.leased_jobs,
    j.waiting_retry_jobs,
    j.oldest_open_job_age
FROM helix_ai.source s
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE dv.status = 'pending') AS pending,
           count(*) FILTER (WHERE dv.status = 'ready') AS ready,
           count(*) FILTER (WHERE dv.status = 'stale') AS stale,
           count(*) FILTER (WHERE dv.status = 'failed') AS failed,
           count(*) FILTER (WHERE dv.status = 'deleted') AS deleted
    FROM helix_ai.derived_value dv WHERE dv.source_id = s.id
) v
CROSS JOIN LATERAL (
    SELECT count(*) AS open_jobs,
           count(*) FILTER (WHERE jb.deadline >= now()) AS leased_jobs,
           count(*) FILTER (WHERE jb.deadline IS NULL AND jb.available_at > now()) AS waiting_retry_jobs,
           now() - min(jb.created_at) AS oldest_open_job_age
    FROM helix_ai.job jb
    WHERE jb.source_id = s.id AND jb.completed_at IS NULL AND NOT jb.dead_letter
) j
WHERE s.tenant = current_setting('helix.tenant', true)
  AND helix_ai._is_member(s.tenant);

GRANT SELECT ON helix_ai.queue_status TO PUBLIC;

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
