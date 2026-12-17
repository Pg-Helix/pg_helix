-- Ownership hardening (ADR-0006 decision 1, helix-atlas): CREATE
-- EXTENSION must run as a privileged installer, but nothing requires
-- that installer to keep ownership -- and nothing should: FORCE ROW
-- LEVEL SECURITY on helix_ai.source/derived_value is a no-op for a
-- superuser owner (superusers bypass RLS unconditionally, FORCE
-- notwithstanding), so every SECURITY DEFINER function in this
-- extension runs with RLS silently disabled until ownership moves to a
-- NOSUPERUSER NOBYPASSRLS role.
--
-- A single canonical script, not three hand-maintained copies: every
-- table/view/type/function currently in helix_ai is discovered from the
-- catalog and reassigned, so a newly added SECURITY DEFINER function
-- can never silently retain the installer's ownership just because
-- someone forgot to add it to a list in helix-kernel's test fixtures
-- and helix-foundry's deployment init script separately. Included via
-- \ir (helix-kernel's own test/regress/sql/setup.sql,
-- test/concurrency/_install.sql) or copied into the image and run
-- directly (helix-foundry's compose/initdb) -- same file, same source
-- of truth, every time.
--
-- Run this AFTER `CREATE EXTENSION helix;` and after creating the
-- helix_owner role (NOLOGIN NOSUPERUSER NOBYPASSRLS).
DO $$
DECLARE
    r record;
BEGIN
    -- Row-level security never applies to a superuser or a BYPASSRLS role:
    -- owned by one, helix's SECURITY DEFINER functions would see every
    -- tenant's rows. Refuse rather than install that silently (0.2.0).
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles
                   WHERE rolname = 'helix_owner' AND NOT rolsuper AND NOT rolbypassrls) THEN
        RAISE EXCEPTION 'helix: role helix_owner must exist and be NOSUPERUSER NOBYPASSRLS'
            USING HINT = 'CREATE ROLE helix_owner NOLOGIN NOSUPERUSER NOBYPASSRLS; (or ALTER ROLE helix_owner NOSUPERUSER NOBYPASSRLS;), then run this script again.';
    END IF;

    EXECUTE 'ALTER SCHEMA helix_ai OWNER TO helix_owner';

    FOR r IN
        SELECT c.relkind, c.relname
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'helix_ai' AND c.relkind IN ('r', 'v', 'p')
    LOOP
        IF r.relkind = 'v' THEN
            EXECUTE format('ALTER VIEW helix_ai.%I OWNER TO helix_owner', r.relname);
        ELSE
            EXECUTE format('ALTER TABLE helix_ai.%I OWNER TO helix_owner', r.relname);
        END IF;
    END LOOP;

    FOR r IN
        SELECT t.typname
        FROM pg_catalog.pg_type t
        JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname = 'helix_ai' AND t.typtype = 'e'
    LOOP
        EXECUTE format('ALTER TYPE helix_ai.%I OWNER TO helix_owner', r.typname);
    END LOOP;

    -- The schema-change guard's functions last: each ALTER FUNCTION below
    -- fires the guard, which runs as its function's owner and calls other
    -- helix functions, so it must keep running as the superuser until
    -- those are helix_owner's too.
    FOR r IN
        SELECT p.oid::regprocedure::text AS sig
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'helix_ai'
        ORDER BY p.proname LIKE '\_guard\_%', p.oid
    LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO helix_owner', r.sig);
    END LOOP;
END $$;

-- helix_owner (now NOSUPERUSER) runs register_source's/request_refresh's/
-- get_job_input's own DDL/DML (CREATE TRIGGER, CREATE VIEW, SELECT on
-- application tables) as itself, not as whoever called them -- that
-- needs helix_owner's own privilege on the target table/schema
-- regardless of the caller-side has_table_privilege checks those
-- functions perform. A real deployment grants this per schema it
-- manages, scoped to the specific application role(s) that will create
-- registered tables (see ADR-0006's note on ALTER DEFAULT PRIVILEGES
-- needing FOR ROLE <app role>, not the installer's own role).

-- What each registration covers (0.3.0 on), stored again: a dump and
-- restore gives types new OIDs, and an older dump has no record of it.
DO $$
BEGIN
    IF to_regprocedure('helix_ai._columns_signature(oid, name[], name[])') IS NOT NULL THEN
        EXECUTE $q$
            UPDATE helix_ai.source s
            SET columns_signature = helix_ai._columns_signature(c.oid, s.key_columns, s.tracked_columns)
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = s.schema_name AND c.relname = s.table_name AND c.relkind IN ('r', 'p')
              AND s.columns_signature IS DISTINCT FROM helix_ai._columns_signature(c.oid, s.key_columns, s.tracked_columns)
        $q$;
    END IF;
END $$;
