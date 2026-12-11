-- One-time setup for a fresh database, run as a superuser from the repo
-- root (included by quickstart.sql and late-writer.sql).
-- helix_owner ends up owning the extension; helix_worker is the only role
-- a worker process needs.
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

-- Move ownership off the superuser so row-level security applies
-- (also installed at $(pg_config --sharedir)/extension/).
\set ECHO none
\ir ../sql/helix_post_install_ownership.sql
\set ECHO all

GRANT USAGE ON SCHEMA helix_ai TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.claim_job(text, integer, integer) TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.publish_result(uuid, integer, text, text, text, jsonb) TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.fail_job(uuid, integer, text, integer) TO helix_worker;
GRANT EXECUTE ON FUNCTION helix_ai.get_job_input(uuid, integer) TO helix_worker;

-- helix_owner creates the <table>_ai view and capture trigger, and reads
-- registered tables.
GRANT CREATE ON SCHEMA public TO helix_owner;
ALTER DEFAULT PRIVILEGES GRANT SELECT, TRIGGER ON TABLES TO helix_owner;

-- An application role calls helix_ai's functions and reads <table>_ai
-- (which runs with the reader's privileges).
GRANT USAGE ON SCHEMA helix_ai TO helix_app;
GRANT SELECT ON helix_ai.derived_value, helix_ai.source, helix_ai.status TO helix_app;

-- Tenant membership: members of helix_app may act for tenant 'demo' (grant
-- helix_app to your application's login role). A superuser is a member of
-- every role, so the examples need no further grant.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('demo', 'helix_app');

-- Worker grants: helix_worker may work tenant 'demo''s jobs for any model.
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('helix_worker', 'demo', NULL);
