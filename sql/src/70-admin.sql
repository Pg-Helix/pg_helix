-- check_install (0.2.0): what is wrong with this install, one row per
-- problem; no rows means none found. Not SECURITY DEFINER and not granted
-- to PUBLIC: a superuser and the extension owner see every tenant's
-- registrations; a role granted it otherwise sees its tenant's only.
CREATE OR REPLACE FUNCTION helix_ai.check_install()
RETURNS TABLE (problem text)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    WITH owner AS (
        SELECT r.oid, r.rolname, r.rolsuper, r.rolbypassrls
        FROM pg_catalog.pg_namespace n JOIN pg_catalog.pg_roles r ON r.oid = n.nspowner
        WHERE n.nspname = 'helix_ai'
    ),
    registered AS (
        SELECT s.id, s.tenant, s.schema_name, s.table_name, c.oid AS relid
        FROM helix_ai.source s
        LEFT JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
        LEFT JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = s.table_name AND c.relkind IN ('r', 'p')
    ),
    tables AS (
        -- Each registered table, and each table under it if partitioned.
        SELECT r.id, r.relid AS top, r.relid FROM registered r WHERE r.relid IS NOT NULL
        UNION
        SELECT r.id, r.relid, t.relid FROM registered r, pg_catalog.pg_partition_tree(r.relid) t
        JOIN pg_catalog.pg_class c ON c.oid = t.relid
        WHERE r.relid IS NOT NULL AND t.level > 0 AND c.relkind IN ('r', 'p')
    )
    SELECT format('helix_ai is owned by %s, which %s: row-level security does not apply to helix''s own functions; %s',
                  o.rolname, CASE WHEN o.rolsuper THEN 'is a superuser' ELSE 'has BYPASSRLS' END,
                  CASE WHEN o.rolname = 'helix_owner' THEN 'ALTER ROLE helix_owner NOSUPERUSER NOBYPASSRLS'
                       ELSE 'run helix_post_install_ownership.sql' END)
    FROM owner o WHERE o.rolsuper OR o.rolbypassrls
    UNION ALL
    SELECT format('%s %s is owned by %s, not %s', CASE c.relkind WHEN 'v' THEN 'view' WHEN 'S' THEN 'sequence' ELSE 'table' END,
                  c.oid::regclass, pg_catalog.pg_get_userbyid(c.relowner), o.rolname)
    FROM pg_catalog.pg_class c, owner o
    WHERE c.relnamespace = 'helix_ai'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'S') AND c.relowner <> o.oid
    UNION ALL
    SELECT format('function %s is owned by %s, not %s', p.oid::regprocedure, pg_catalog.pg_get_userbyid(p.proowner), o.rolname)
    FROM pg_catalog.pg_proc p, owner o
    WHERE p.pronamespace = 'helix_ai'::regnamespace AND p.proowner <> o.oid
    UNION ALL
    SELECT format('internal function %s is executable by PUBLIC', p.oid::regprocedure)
    FROM pg_catalog.pg_proc p
    WHERE p.pronamespace = 'helix_ai'::regnamespace AND p.proname LIKE '\_%'
      AND p.proname NOT IN ('_canon_text', '_is_member')
      AND pg_catalog.has_function_privilege('public', p.oid, 'EXECUTE')
    UNION ALL
    SELECT 'registered tables were not checked: helix.tenant is not set, and row-level security hides every registration from a role that is not a superuser'
    WHERE NOT (SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = current_user)
      AND current_user <> (SELECT o.rolname FROM owner o)
      AND NULLIF(current_setting('helix.tenant', true), '') IS NULL
    UNION ALL
    SELECT format('registered table %I.%I (source %s) no longer exists', r.schema_name, r.table_name, r.id)
    FROM registered r WHERE r.relid IS NULL
    UNION ALL
    SELECT format('tenant %L has registrations but no members: no role may act for it (helix_ai.tenant_member)', r.tenant)
    FROM (SELECT DISTINCT tenant FROM registered) r
    WHERE NOT EXISTS (SELECT 1 FROM helix_ai.tenant_member m WHERE m.tenant = r.tenant)
    UNION ALL
    SELECT format('%s (source %s) has no %s trigger%s', t.relid::regclass, t.id, g.name,
                  CASE WHEN g.name = 'helix_ai_capture' THEN ': changes are not captured'
                       ELSE ': TRUNCATE is not refused; call register_source again' END)
    FROM tables t, (VALUES ('helix_ai_capture'), ('helix_ai_no_truncate')) AS g(name)
    WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger x WHERE x.tgrelid = t.relid AND x.tgname = g.name)
    UNION ALL
    SELECT format('trigger %s on %s (source %s) %s', x.tgname, t.relid::regclass, t.id, helix_ai._trigger_problem(x))
    FROM tables t JOIN pg_catalog.pg_trigger x ON x.tgrelid = t.relid AND x.tgname IN ('helix_ai_capture', 'helix_ai_no_truncate')
    WHERE helix_ai._trigger_problem(x) IS NOT NULL
    ORDER BY 1
$$;

REVOKE ALL ON FUNCTION helix_ai.check_install() FROM PUBLIC;

-- purge_jobs (0.2.0): deletes jobs closed (published, superseded, refused
-- or dead-lettered) longer than p_older_than ago. Not granted to anyone:
-- the owner, or a scheduled job it sets up, runs it.
CREATE OR REPLACE FUNCTION helix_ai.purge_jobs(p_older_than interval DEFAULT '7 days')
RETURNS bigint
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    WITH gone AS (
        DELETE FROM helix_ai.job
        WHERE completed_at < now() - p_older_than
        RETURNING 1
    )
    SELECT count(*) FROM gone;
$$;

REVOKE ALL ON FUNCTION helix_ai.purge_jobs(interval) FROM PUBLIC;
