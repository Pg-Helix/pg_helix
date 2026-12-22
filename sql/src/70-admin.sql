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
        SELECT r.oid, r.rolname, r.rolsuper, r.rolbypassrls, r.rolcanlogin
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
    -- 0.3.0: more about the owner. Logging in as it, or acting as it through
    -- a membership, bypasses helix's tenant and worker checks; a role it is
    -- a member of lends helix's functions its privileges.
    SELECT format('helix_ai is owned by %s, which can log in: a session logged in as it passes every tenant and worker check; ALTER ROLE %s NOLOGIN', o.rolname, o.rolname)
    FROM owner o WHERE o.rolcanlogin AND NOT o.rolsuper
    UNION ALL
    SELECT format('helix_ai''s owner %s has the privileges of %s: helix''s functions run with them too', o.rolname, r.rolname)
    FROM owner o, pg_catalog.pg_roles r
    WHERE r.oid <> o.oid AND pg_catalog.pg_has_role(o.oid, r.oid, 'USAGE')
    UNION ALL
    SELECT format('%s is a member of helix_ai''s owner %s: it can act as the owner, past tenant and worker checks', r.rolname, o.rolname)
    FROM owner o, pg_catalog.pg_roles r
    WHERE r.oid <> o.oid AND NOT r.rolsuper AND pg_catalog.pg_has_role(r.oid, o.oid, 'MEMBER')
    UNION ALL
    SELECT format('event trigger %s is %s: schema changes to registered tables are not checked', e.name,
                  CASE WHEN t.oid IS NULL THEN 'missing' WHEN t.evtfoid <> e.fn THEN 'not helix''s' ELSE 'disabled' END)
    FROM (VALUES ('helix_ai_guard_ddl', 'helix_ai._guard_ddl()'::regprocedure),
                 ('helix_ai_guard_drop', 'helix_ai._guard_drop()'::regprocedure),
                 ('helix_ai_guard_rewrite', 'helix_ai._guard_rewrite()'::regprocedure)) AS e(name, fn)
    LEFT JOIN pg_catalog.pg_event_trigger t ON t.evtname = e.name
    WHERE t.oid IS NULL OR t.evtenabled NOT IN ('O', 'A') OR t.evtfoid <> e.fn
    UNION ALL
    SELECT DISTINCT format('%s has no %s privilege on %s (source %s, registered)', o.rolname, p.priv, t.relid::regclass, t.id)
    FROM tables t, owner o, (VALUES ('SELECT'), ('TRIGGER')) AS p(priv)
    WHERE NOT pg_catalog.has_table_privilege(o.oid, t.relid, p.priv)
    UNION ALL
    SELECT DISTINCT format('%s has no USAGE privilege on schema %I (source %s, registered)', o.rolname, r.schema_name, r.id)
    FROM registered r, owner o
    WHERE r.relid IS NOT NULL AND NOT pg_catalog.has_schema_privilege(o.oid, r.schema_name, 'USAGE')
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
    -- 0.3.0: no record of the columns it covers (restored from an older
    -- dump, say), so the schema-change guard cannot check them.
    SELECT format('registered table %I.%I (source %s) has no record of the columns it covers: run helix_post_install_ownership.sql again', s.schema_name, s.table_name, s.id)
    FROM helix_ai.source s JOIN registered r ON r.id = s.id
    WHERE r.relid IS NOT NULL AND s.columns_signature IS NULL
    UNION ALL
    -- 0.3.1: a record from before 0.3.1, which lacks column names.
    SELECT format('registered table %I.%I (source %s) has a record of its columns from an older version: run helix_post_install_ownership.sql again', s.schema_name, s.table_name, s.id)
    FROM helix_ai.source s JOIN registered r ON r.id = s.id
    WHERE r.relid IS NOT NULL AND NOT (s.columns_signature::jsonb -> 0) ? 'name'
    UNION ALL
    -- 0.3.1: what capture cannot follow, and code helix would run as its owner.
    SELECT format('registered table %s (source %s): %s', r.relid::regclass, s.id, helix_ai._table_problem(r.relid, s.key_columns, s.tracked_columns))
    FROM helix_ai.source s JOIN registered r ON r.id = s.id
    WHERE r.relid IS NOT NULL AND helix_ai._table_problem(r.relid, s.key_columns, s.tracked_columns) IS NOT NULL
    UNION ALL
    SELECT format('registered table %s (source %s): %s; helix runs it as its owner, which acts for every tenant', r.relid::regclass, r.id, helix_ai._code_problem(ARRAY[r.relid]))
    FROM registered r
    WHERE r.relid IS NOT NULL AND helix_ai._code_problem(ARRAY[r.relid]) IS NOT NULL
    UNION ALL
    -- Rows that admit every role (0.3.0): an upgrade from 0.1.0 adds them so
    -- that nothing stops working; they should be replaced.
    SELECT format('tenant %L admits every role (a helix_ai.tenant_member row with no member): add the roles that act for it, then delete that row', m.tenant)
    FROM helix_ai.tenant_member m WHERE m.member IS NULL
    UNION ALL
    SELECT format('every role may work the jobs of %s %s (a helix_ai.worker_grant row with no member): grant your worker roles, then delete that row',
                  CASE WHEN g.tenant IS NULL THEN 'every tenant' ELSE format('tenant %L', g.tenant) END,
                  CASE WHEN g.target_model IS NULL THEN 'for every model' ELSE format('for model %L', g.target_model) END)
    FROM helix_ai.worker_grant g WHERE g.member IS NULL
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
    -- 0.4.0: helix's capture trigger on a table no registration finds by
    -- name: left by unregister_source (marked: it does nothing, at a cost
    -- per write), or on a table renamed while event triggers were off
    -- (unmarked: every write fails).
    SELECT format('table %s has helix''s triggers but no registration: %s; its owner can drop them (DROP TRIGGER helix_ai_capture ON %s, and helix_ai_no_truncate on it and its partitions)',
                  c.oid::regclass, CASE WHEN x.tgnargs > 0 THEN 'they do nothing' ELSE 'its writes fail' END, c.oid::regclass)
    FROM pg_catalog.pg_trigger x
    JOIN pg_catalog.pg_class c ON c.oid = x.tgrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE x.tgname = 'helix_ai_capture' AND x.tgparentid = 0 AND x.tgfoid = 'helix_ai._capture_change()'::regprocedure
      -- Unmarked: only a caller who sees every tenant's registrations.
      AND (x.tgnargs > 0 OR (SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = current_user)
           OR current_user = (SELECT o.rolname FROM owner o))
      AND NOT EXISTS (SELECT 1 FROM helix_ai.source s WHERE s.schema_name = n.nspname AND s.table_name = c.relname)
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

-- requeue_waiting (0.3.0): values left pending or stale with no open job,
-- which nothing would ever compute (check_consistency lists them), get a
-- job for their row as it is now; one whose row is gone is marked deleted.
-- Each is locked and checked again first. A key that no longer reads as
-- its column's type is skipped with a NOTICE. Fixes up to p_batch per
-- call and returns how many: call it until it returns 0. Reads all of the
-- registration's values. Not granted to PUBLIC: the extension owner and
-- superusers run it, and only for a table whose every row they can read.
CREATE OR REPLACE FUNCTION helix_ai.requeue_waiting(p_source_id bigint, p_batch integer DEFAULT 1000)
RETURNS integer
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_source     helix_ai.source%ROWTYPE;
    v_relid      oid;
    v_lookup     text;
    v_key        jsonb;
    v_status     helix_ai.pseudo_column_status;
    v_generation bigint;
    v_digest     text;
    v_row_key    jsonb;
    v_count      integer := 0;
    v_batch      integer := least(greatest(coalesce(p_batch, 1000), 1), 100000);
    v_tenant     text := current_setting('helix.tenant', true);
BEGIN
    SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id;
    IF v_source.id IS NULL THEN
        RAISE EXCEPTION 'helix: source % not registered', p_source_id;
    END IF;
    SELECT c.oid INTO v_relid
    FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = v_source.schema_name AND c.relname = v_source.table_name AND c.relkind IN ('r', 'p');
    IF v_relid IS NULL THEN
        RAISE EXCEPTION 'helix: the table of source % no longer exists', p_source_id;
    END IF;
    PERFORM helix_ai._check_reads(v_relid);
    -- A row it cannot see would look gone.
    IF NOT helix_ai._reads_all_rows(v_relid) THEN
        RAISE EXCEPTION 'helix: % cannot read every row of %', current_user, v_relid::regclass;
    END IF;
    v_lookup := helix_ai._row_lookup_sql(v_source, v_relid, helix_ai._key_types(v_relid, v_source.key_columns));
    -- derived_value's row-level security: act as the registration's tenant.
    PERFORM set_config('helix.tenant', v_source.tenant, true);

    FOR v_key IN
        SELECT dv.source_key FROM helix_ai.derived_value dv
        WHERE dv.source_id = v_source.id AND dv.status IN ('pending', 'stale')
          AND NOT EXISTS (SELECT 1 FROM helix_ai.job j
                          WHERE j.source_id = dv.source_id AND j.source_key = dv.source_key
                            AND j.completed_at IS NULL AND NOT j.dead_letter)
    LOOP
        SELECT status, generation INTO v_status, v_generation FROM helix_ai.derived_value
        WHERE source_id = v_source.id AND source_key_text = v_key::text
        FOR UPDATE;
        CONTINUE WHEN NOT FOUND OR v_status NOT IN ('pending', 'stale')
            OR EXISTS (SELECT 1 FROM helix_ai.job j
                       WHERE j.source_id = v_source.id AND j.source_key = v_key
                         AND j.completed_at IS NULL AND NOT j.dead_letter);
        BEGIN
            EXECUTE v_lookup INTO v_digest, v_row_key USING v_source.key_columns, v_key;
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'helix: value % of source % not requeued: %', v_key, v_source.id, SQLERRM;
            CONTINUE;
        END;
        IF v_digest IS NULL THEN
            PERFORM helix_ai._tombstone_key(v_source.id, v_source.tenant, v_key);
        ELSIF v_row_key IS DISTINCT FROM v_key THEN
            -- The key matched a row whose own key prints otherwise (1 and
            -- 1.0, a case-insensitive type): not this value's row as stored.
            RAISE NOTICE 'helix: value % of source % not requeued: its row''s key is now %', v_key, v_source.id, v_row_key;
            CONTINUE;
        ELSE
            UPDATE helix_ai.derived_value SET source_digest = v_digest
            WHERE source_id = v_source.id AND source_key_text = v_key::text;
            PERFORM helix_ai._enqueue(v_source, v_key, v_digest, v_generation, false);
        END IF;
        v_count := v_count + 1;
        EXIT WHEN v_count >= v_batch;
    END LOOP;
    PERFORM set_config('helix.tenant', coalesce(v_tenant, ''), true);
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.requeue_waiting(bigint, integer) FROM PUBLIC;
