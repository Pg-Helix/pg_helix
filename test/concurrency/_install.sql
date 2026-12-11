-- Shared by every scenario's setup.sql: install the extension with the
-- same ownership hardening as test/regress/sql/setup.sql (ADR-0006).
-- Idempotent role creation since helix_owner/helix_worker are cluster-wide
-- and may already exist from an earlier pg_regress run in this cluster.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'helix_owner') THEN
        CREATE ROLE helix_owner NOLOGIN NOSUPERUSER NOBYPASSRLS;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'helix_worker') THEN
        CREATE ROLE helix_worker NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'helix_app') THEN
        CREATE ROLE helix_app NOLOGIN;
    END IF;
END $$;

CREATE EXTENSION helix;

-- Single canonical ownership-reassignment script (ADR-0006 decision 1),
-- not a hand-maintained copy of the same object list -- see
-- sql/helix_post_install_ownership.sql.
\ir ../../sql/helix_post_install_ownership.sql

GRANT CREATE ON SCHEMA public TO helix_owner;
ALTER DEFAULT PRIVILEGES GRANT SELECT, TRIGGER ON TABLES TO helix_owner;

GRANT USAGE ON SCHEMA helix_ai TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.claim_job(text, integer, integer) TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.publish_result(uuid, integer, text, text, text, jsonb) TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.fail_job(uuid, integer, text, integer) TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.get_job_input(uuid, integer) TO helix_worker;

INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('cc-tenant', 'helix_app');
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('helix_worker', NULL, NULL);
