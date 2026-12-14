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

-- check_consistency (0.3.0): values and jobs that break helix's own
-- invariants, one row per problem; no rows means none found. Every
-- registration (or only p_source_id) whose table exists is checked:
--   a pending or stale value with no open job (nothing would ever compute it),
--   an open job with no value, for a deleted value, or for another digest or
--   generation than its value has,
--   a value whose row is no longer in the table,
--   a ready value computed from other content than the row has now,
--   a ready value that does not fit the registration's dims.
-- It reads every value and row of each table checked. Not granted to
-- PUBLIC: the extension owner and superusers run it. A table whose rows
-- the caller cannot all read is reported, not checked.
CREATE OR REPLACE FUNCTION helix_ai.check_consistency(p_source_id bigint DEFAULT NULL)
RETURNS TABLE (source_id bigint, source_key jsonb, problem text)
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    s        helix_ai.source%ROWTYPE;
    v_relid  regclass;
    v_tenant text := current_setting('helix.tenant', true);
BEGIN
    FOR s IN SELECT * FROM helix_ai.source src WHERE p_source_id IS NULL OR src.id = p_source_id ORDER BY src.id LOOP
        -- Not to_regclass: it raises if the caller lacks USAGE on the schema.
        SELECT c.oid INTO v_relid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = s.schema_name AND c.relname = s.table_name AND c.relkind IN ('r', 'p');
        CONTINUE WHEN v_relid IS NULL;  -- check_install reports it
        -- derived_value's row-level security: act as the registration's tenant.
        PERFORM set_config('helix.tenant', s.tenant, true);

        RETURN QUERY
        SELECT dv.source_id, dv.source_key, format('%s value has no open job', dv.status)
        FROM helix_ai.derived_value dv
        WHERE dv.source_id = s.id AND dv.status IN ('pending', 'stale')
          AND NOT EXISTS (SELECT 1 FROM helix_ai.job j
                          WHERE j.source_id = s.id AND j.source_key = dv.source_key
                            AND j.completed_at IS NULL AND NOT j.dead_letter);

        RETURN QUERY
        SELECT j.source_id, j.source_key,
               CASE WHEN dv.status IS NULL THEN 'open job has no value'
                    WHEN dv.status = 'deleted' THEN 'open job for a deleted value'
                    ELSE 'open job is for another digest or generation than its value' END
        FROM helix_ai.job j
        LEFT JOIN helix_ai.derived_value dv ON dv.source_id = j.source_id AND dv.source_key_text = j.source_key::text
        WHERE j.source_id = s.id AND j.completed_at IS NULL AND NOT j.dead_letter
          AND (dv.status IS NULL OR dv.status = 'deleted'
               OR dv.source_digest IS DISTINCT FROM j.source_digest OR dv.generation <> j.source_generation);

        IF s.dims IS NOT NULL THEN
            RETURN QUERY
            SELECT dv.source_id, dv.source_key, format('ready value is not a JSON array of %s numbers', s.dims)
            FROM helix_ai.derived_value dv
            WHERE dv.source_id = s.id AND dv.status = 'ready'
              AND NOT coalesce(jsonb_typeof(dv.value) = 'array' AND jsonb_array_length(dv.value) = s.dims
                               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(dv.value) AS e WHERE jsonb_typeof(e) <> 'number'), false);
        END IF;

        -- Against the table's rows: only if the caller can read them all.
        IF NOT helix_ai._reads_all_rows(v_relid) THEN
            RETURN QUERY SELECT s.id, NULL::jsonb, format('rows of %s not checked: %s cannot read all of them', v_relid, current_user);
            CONTINUE;
        END IF;
        RETURN QUERY EXECUTE format(
            'SELECT dv.source_id, dv.source_key,
                    CASE WHEN t.k IS NULL THEN ''value for a row that is no longer in the table''
                         ELSE ''ready value was computed from other content than the row has'' END
             FROM helix_ai.derived_value dv
             LEFT JOIN (SELECT (%s)::text AS k, %s AS d FROM %s AS t) AS t ON t.k = dv.source_key_text
             WHERE dv.source_id = $1 AND dv.status <> ''deleted''
               AND (t.k IS NULL OR (dv.status = ''ready'' AND dv.source_digest IS DISTINCT FROM t.d))',
            helix_ai._source_key_expr(v_relid, s.key_columns, 't'),
            helix_ai._digest_sql(s.key_columns, s.tracked_columns, v_relid, 't'),
            v_relid)
        USING s.id;
    END LOOP;
    PERFORM set_config('helix.tenant', coalesce(v_tenant, ''), true);
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.check_consistency(bigint) FROM PUBLIC;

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
