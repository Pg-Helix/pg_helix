-- _sync_partitions: bring the record for registered table p_root in line
-- with its partition tree. Partitions gone (detached or dropped, at any
-- level) took their rows along with no row trigger firing: their values
-- are marked deleted. Partitions new (created or attached) get the
-- TRUNCATE guard, and rows they already hold are pointed out for backfill.
-- Nothing to do, nothing done: an unrelated ALTER TABLE costs a tree scan.
CREATE OR REPLACE FUNCTION helix_ai._sync_partitions(p_root regclass)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_part   regclass;
    v_rows   boolean;
    v_id     bigint;
    v_count  bigint;
    v_src    record;
    v_tenant text := current_setting('helix.tenant', true);
BEGIN
    IF EXISTS (SELECT 1 FROM helix_ai.partition p
               WHERE p.root = p_root
                 AND (to_regclass(p.part::text) IS NULL
                      OR p.part NOT IN (SELECT relid FROM pg_catalog.pg_partition_tree(p_root) WHERE level > 0))) THEN
        DELETE FROM helix_ai.partition p
        WHERE p.root = p_root AND p.part NOT IN (SELECT relid FROM pg_catalog.pg_partition_tree(p_root) WHERE level > 0);
        FOR v_id IN
            SELECT src.id FROM helix_ai.source src
            WHERE to_regclass(format('%I.%I', src.schema_name, src.table_name)) = p_root ORDER BY src.id
        LOOP
            v_count := helix_ai._reconcile(v_id);
            IF v_count > 0 THEN
                RAISE NOTICE 'helix: % value(s) of % whose rows left the table were marked deleted', v_count, p_root;
            END IF;
        END LOOP;
    END IF;

    FOR v_part IN
        SELECT t.relid FROM pg_catalog.pg_partition_tree(p_root) t
        JOIN pg_catalog.pg_class pc ON pc.oid = t.relid
        WHERE t.level > 0 AND pc.relkind IN ('r', 'p')
          AND NOT EXISTS (SELECT 1 FROM helix_ai.partition p WHERE p.part = t.relid)
    LOOP
        INSERT INTO helix_ai.partition (part, root) VALUES (v_part, p_root);
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger g WHERE g.tgrelid = v_part AND g.tgname = 'helix_ai_no_truncate') THEN
            BEGIN
                EXECUTE format('CREATE TRIGGER helix_ai_no_truncate BEFORE TRUNCATE ON %s
                     FOR EACH STATEMENT EXECUTE FUNCTION helix_ai._reject_truncate()', v_part);
            EXCEPTION WHEN insufficient_privilege THEN
                -- Refused, not warned about (0.3.0): the partition could be
                -- truncated with no row trigger firing.
                RAISE EXCEPTION 'helix: TRUNCATE on partition % of registered table % could not be refused: %', v_part, p_root, SQLERRM
                    USING HINT = 'Grant helix_owner TRIGGER on the partition (and USAGE on its schema), then create or attach it again.';
            END;
        END IF;
        PERFORM helix_ai._check_reads(p_root);
        BEGIN
            EXECUTE format('SELECT EXISTS (SELECT 1 FROM %s)', v_part) INTO v_rows;
        EXCEPTION WHEN insufficient_privilege THEN
            v_rows := true;
        END;
        IF v_rows THEN
            -- Its rows are behind any backfill walk already done: start a new one.
            FOR v_src IN SELECT src.id, src.tenant FROM helix_ai.source src
                         WHERE to_regclass(format('%I.%I', src.schema_name, src.table_name)) = p_root LOOP
                PERFORM set_config('helix.tenant', v_src.tenant, true);
                UPDATE helix_ai.source SET backfill_after = NULL WHERE id = v_src.id;
            END LOOP;
            PERFORM set_config('helix.tenant', coalesce(v_tenant, ''), true);
            RAISE WARNING 'helix: rows already in partition % were not queued', v_part
                USING HINT = format('Call helix_ai.backfill() for %s (as a member of its tenant) until it returns 0.', p_root);
        END IF;
    END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._sync_partitions(regclass) FROM PUBLIC;

-- _reconcile: mark deleted every value of a registration whose row is no
-- longer in its table, and close those keys' jobs. Rows leave a registered
-- table without a row trigger firing when a partition is detached or
-- dropped; this tombstones them afterwards (0.2.0).
-- ponytail: an anti-join over the registration's values, once per such DDL.
CREATE OR REPLACE FUNCTION helix_ai._reconcile(p_source_id bigint)
RETURNS bigint
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_source helix_ai.source%ROWTYPE;
    v_relid  regclass;
    v_tenant text := current_setting('helix.tenant', true);
    v_count  bigint;
BEGIN
    SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id;
    v_relid := to_regclass(format('%I.%I', v_source.schema_name, v_source.table_name));
    IF v_relid IS NULL THEN
        RETURN 0;
    END IF;
    PERFORM helix_ai._check_reads(v_relid);
    -- Rows hidden from helix_owner would look gone, so the rows that left
    -- cannot be told: refuse the change (0.3.0; 0.2.0 warned and left their
    -- values in place).
    IF NOT helix_ai._reads_all_rows(v_relid) THEN
        -- Nothing to tell if no value is live.
        PERFORM set_config('helix.tenant', v_source.tenant, true);
        IF NOT EXISTS (SELECT 1 FROM helix_ai.derived_value dv WHERE dv.source_id = p_source_id AND dv.status <> 'deleted') THEN
            PERFORM set_config('helix.tenant', coalesce(v_tenant, ''), true);
            RETURN 0;
        END IF;
        RAISE EXCEPTION 'helix: rows left % (a partition was detached or dropped), but % cannot read all of its rows to tell which', v_relid, current_user
            USING HINT = 'helix cannot tell whether a row-level security policy shows it every row. Make the change with row-level security off, in one transaction: BEGIN; ALTER TABLE ... DISABLE ROW LEVEL SECURITY; (the DETACH or DROP); ALTER TABLE ... ENABLE ROW LEVEL SECURITY; COMMIT. helix_owner also needs SELECT on the table.';
    END IF;
    -- derived_value's row-level security: act as the registration's tenant.
    PERFORM set_config('helix.tenant', v_source.tenant, true);
    EXECUTE format(
        'WITH gone AS (
             UPDATE helix_ai.derived_value dv
             SET status = ''deleted'', value = NULL, source_digest = NULL, generated_at = now()
             WHERE dv.source_id = $1 AND dv.status <> ''deleted''
               AND NOT EXISTS (SELECT 1 FROM %s AS t WHERE %s = dv.source_key)
             RETURNING dv.source_key),
         closed AS (
             UPDATE helix_ai.job j SET completed_at = now(), closed_reason = ''tombstoned''
             FROM gone WHERE j.source_id = $1 AND j.source_key = gone.source_key
               AND j.completed_at IS NULL AND NOT j.dead_letter)
         SELECT count(*) FROM gone',
        v_relid, helix_ai._source_key_expr(v_relid, v_source.key_columns, 't'))
    INTO v_count USING p_source_id;
    PERFORM set_config('helix.tenant', coalesce(v_tenant, ''), true);
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._reconcile(bigint) FROM PUBLIC;

-- Schema-change guard (0.2.0). DDL that would make capture silently wrong
-- is refused, and partitions follow their registered table. Only tables
-- that already carry helix's own capture trigger are checked, so a restore
-- (which creates tables before their constraints and triggers) is not.
CREATE OR REPLACE FUNCTION helix_ai._guard_ddl()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    c       record;
    s       record;
    v_pk      name[];
    v_gone    name[];
    v_tenant  text;
    v_part    regclass;
    v_problem text;
    v_relids  oid[];
    v_cmd     oid[];
    cp        record;
BEGIN
    FOR c IN
        SELECT DISTINCT d.command_tag, d.object_type, d.objid FROM pg_catalog.pg_event_trigger_ddl_commands() d
        WHERE d.object_type IN ('table', 'table column', 'schema', 'trigger', 'type', 'composite type', 'composite type column', 'domain')
    LOOP
        -- A type's change (an enum label renamed, say) can change the text
        -- of rows that use it with no row trigger firing (0.3.0): check
        -- every registration's covered columns.
        IF c.object_type IN ('type', 'composite type', 'composite type column', 'domain')
           -- A table whose row type a column or domain uses (0.3.1).
           OR (c.object_type IN ('table', 'table column') AND EXISTS (
                   SELECT 1 FROM pg_catalog.pg_class t JOIN pg_catalog.pg_depend dep
                       ON dep.refclassid = 'pg_catalog.pg_type'::regclass
                      AND dep.refobjid IN (t.reltype, (SELECT a.typarray FROM pg_catalog.pg_type a WHERE a.oid = t.reltype))
                      AND dep.deptype = 'n' AND dep.classid IN ('pg_catalog.pg_class'::regclass, 'pg_catalog.pg_type'::regclass)
                   WHERE t.oid = c.objid)) THEN
            SELECT format('%I.%I', src.schema_name, src.table_name) INTO v_problem
            FROM helix_ai.source src
            JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
            JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name AND rel.relkind IN ('r', 'p')
            WHERE src.columns_signature IS NOT NULL
              AND NOT helix_ai._columns_unchanged(src.columns_signature, rel.oid, src.key_columns, src.tracked_columns)
            LIMIT 1;
            IF v_problem IS NOT NULL THEN
                RAISE EXCEPTION 'helix: % is registered and uses %: this change would change its rows'' content (or a worker''s input) with no row trigger firing',
                    v_problem, CASE WHEN c.object_type IN ('table', 'table column') THEN format('the row type of %s', c.objid::regclass)
                                    -- A composite type's commands name its pg_class row.
                                    WHEN c.object_type LIKE 'composite type%' THEN format('type %s', (SELECT t.reltype FROM pg_catalog.pg_class t WHERE t.oid = c.objid)::regtype)
                                    ELSE format('type %s', c.objid::regtype) END
                    USING HINT = 'Adding an enum label or renaming a type is fine; renaming a label of an enum, or changing a composite type, that a registered table uses is not supported.';
            END IF;
            -- A table goes on to the checks below.
            CONTINUE WHEN c.object_type NOT IN ('table', 'table column');
        END IF;
        -- helix's triggers keep their names (0.3.0): the guards find them by
        -- name, and one renamed could later be dropped unnoticed.
        IF c.object_type = 'trigger' THEN
            SELECT format('%s on %s', t.tgname, t.tgrelid::regclass) INTO v_problem
            FROM pg_catalog.pg_trigger t
            WHERE t.oid = c.objid
              AND ((t.tgfoid = 'helix_ai._capture_change()'::regprocedure AND t.tgname <> 'helix_ai_capture')
                   OR (t.tgfoid = 'helix_ai._reject_truncate()'::regprocedure AND t.tgname <> 'helix_ai_no_truncate'));
            IF v_problem IS NOT NULL THEN
                RAISE EXCEPTION 'helix: trigger % is one of helix''s: it cannot be renamed', v_problem;
            END IF;
            -- CREATE OR REPLACE TRIGGER changes one in place (0.3.1).
            SELECT format('%s on %s %s', t.tgname, t.tgrelid::regclass, helix_ai._trigger_problem(t)) INTO v_problem
            FROM pg_catalog.pg_trigger t
            WHERE t.oid = c.objid AND t.tgname IN ('helix_ai_capture', 'helix_ai_no_truncate')
              AND helix_ai._trigger_problem(t) IS NOT NULL
              AND EXISTS (SELECT 1 FROM helix_ai.source src
                          JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
                          JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name
                          WHERE rel.oid = t.tgrelid OR rel.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(t.tgrelid)));
            IF v_problem IS NOT NULL THEN
                RAISE EXCEPTION 'helix: trigger %: helix''s triggers must stay as helix made them while a table is registered', v_problem;
            END IF;
            CONTINUE;
        END IF;
        -- A table with helix's own capture trigger that no registration
        -- finds by its current name was renamed or moved: capture would
        -- stop. (For ALTER SCHEMA, every such table in the schema.) Not a
        -- trigger unregister_source marked (0.4.0): it does nothing.
        SELECT rel.oid::regclass INTO v_part
        FROM pg_catalog.pg_class rel
        JOIN pg_catalog.pg_namespace n ON n.oid = rel.relnamespace
        JOIN pg_catalog.pg_trigger t ON t.tgrelid = rel.oid AND t.tgname = 'helix_ai_capture' AND t.tgparentid = 0
             AND t.tgfoid = 'helix_ai._capture_change()'::regprocedure AND t.tgnargs = 0
        WHERE CASE WHEN c.object_type = 'schema' THEN rel.relnamespace = c.objid ELSE rel.oid = c.objid END
          AND NOT EXISTS (SELECT 1 FROM helix_ai.source src WHERE src.schema_name = n.nspname AND src.table_name = rel.relname)
        LIMIT 1;
        IF v_part IS NOT NULL THEN
            RAISE EXCEPTION 'helix: % is registered under another name: renaming or moving a registered table, or renaming its schema, is not supported', v_part;
        END IF;
        CONTINUE WHEN c.object_type = 'schema';

        -- Registrations of this table, or of a table it is a partition of,
        -- whose table still has helix's own capture trigger.
        FOR s IN
            SELECT src.id, src.tenant, src.schema_name, src.table_name, src.key_columns, src.tracked_columns, src.columns_signature,
                   rel.oid AS relid, rel.relkind
            FROM helix_ai.source src
            JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
            JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name
            WHERE (rel.oid = c.objid
                   OR rel.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(c.objid))
                   OR rel.oid IN (SELECT relid FROM pg_catalog.pg_partition_tree(c.objid))
                   -- A table made to inherit from a registered one (0.3.1).
                   OR rel.oid IN (SELECT i.inhparent FROM pg_catalog.pg_inherits i WHERE i.inhrelid = c.objid))
              AND EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                          WHERE t.tgrelid = rel.oid AND t.tgname = 'helix_ai_capture' AND t.tgparentid = 0)
            ORDER BY src.id
        LOOP
            -- Keys are built from the primary key's columns by name.
            SELECT array_agg(a.attname ORDER BY k.ord) INTO v_pk
            FROM pg_catalog.pg_constraint con
            CROSS JOIN LATERAL unnest(con.conkey) WITH ORDINALITY AS k(attnum, ord)
            JOIN pg_catalog.pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.attnum
            WHERE con.conrelid = s.relid AND con.contype = 'p';
            IF v_pk IS DISTINCT FROM s.key_columns THEN
                RAISE EXCEPTION 'helix: %.% is registered: its primary key must stay (%)', s.schema_name, s.table_name, s.key_columns
                    USING HINT = 'Changing a registered table''s key, or renaming a key column, is not supported.';
            END IF;
            SELECT array_agg(col) INTO v_gone FROM unnest(s.tracked_columns) AS col
            WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
                              WHERE a.attrelid = s.relid AND a.attname = col AND a.attnum > 0 AND NOT a.attisdropped);
            IF v_gone IS NOT NULL THEN
                RAISE EXCEPTION 'helix: %.% is registered: tracked column(s) % must stay', s.schema_name, s.table_name, v_gone
                    USING HINT = 'Renaming or dropping a tracked column is not supported.';
            END IF;
            PERFORM helix_ai._key_types(s.relid, s.key_columns);
            -- What the digest covers must not change under existing rows
            -- (0.3.0): a column added to or dropped from a whole-row
            -- registration, or a covered column's type or generation
            -- expression changed, would leave every value computed from
            -- other content, with no row trigger firing.
            IF s.columns_signature IS NULL THEN
                -- No record yet (restored from an older dump, say): take the
                -- columns as they are now.
                v_tenant := current_setting('helix.tenant', true);
                PERFORM set_config('helix.tenant', s.tenant, true);
                UPDATE helix_ai.source SET columns_signature = helix_ai._columns_signature(s.relid, s.key_columns, s.tracked_columns)
                WHERE id = s.id;
                PERFORM set_config('helix.tenant', coalesce(v_tenant, ''), true);
            ELSIF NOT helix_ai._columns_unchanged(s.columns_signature, s.relid, s.key_columns, s.tracked_columns) THEN
                RAISE EXCEPTION 'helix: %.% is registered: the columns its values are computed from must stay as they are (%)',
                    s.schema_name, s.table_name, CASE WHEN s.tracked_columns IS NULL THEN 'the whole row' ELSE 'the key and tracked columns' END
                    USING HINT = CASE WHEN s.tracked_columns IS NULL
                                      THEN 'Adding or dropping a column changes every row of a registration of the whole row, and renaming one changes the input its worker is given (the row with its column names). To track only some columns, register the table again with p_columns, replacing that registration in one transaction: BEGIN; SELECT helix_ai.unregister_source(<its id>); SELECT helix_ai.register_source(...); COMMIT. Its values and jobs go with the old registration.'
                                      ELSE 'Changing the type or generation expression of a key or tracked column is not supported.' END;
            END IF;
            -- What capture cannot follow (0.3.1): see _table_problem.
            v_problem := helix_ai._table_problem(s.relid, s.key_columns, s.tracked_columns);
            IF v_problem IS NOT NULL THEN
                RAISE EXCEPTION 'helix: %.% is registered: %', s.schema_name, s.table_name, v_problem;
            END IF;
            -- Permanent tables only (0.3.0): see register_source.
            IF EXISTS (SELECT 1 FROM pg_catalog.pg_class pc
                       WHERE pc.oid IN (SELECT s.relid UNION SELECT relid FROM pg_catalog.pg_partition_tree(s.relid))
                         AND (pc.relpersistence <> 'p' OR pc.relkind = 'f')) THEN
                RAISE EXCEPTION 'helix: %.% is registered: it and its partitions must stay permanent tables (not unlogged or foreign)', s.schema_name, s.table_name;
            END IF;
            -- ALTER TABLE ... DISABLE TRIGGER (or a replica-only or changed
            -- helix trigger) would let changes through uncaptured.
            SELECT format('%s on %s %s', t.tgname, t.tgrelid::regclass, helix_ai._trigger_problem(t)) INTO v_problem
            FROM pg_catalog.pg_trigger t
            WHERE t.tgname IN ('helix_ai_capture', 'helix_ai_no_truncate')
              AND (t.tgrelid = s.relid OR t.tgrelid IN (SELECT relid FROM pg_catalog.pg_partition_tree(s.relid)))
              AND helix_ai._trigger_problem(t) IS NOT NULL
            ORDER BY t.tgrelid = s.relid DESC, t.tgname, t.tgrelid
            LIMIT 1;
            IF v_problem IS NOT NULL THEN
                RAISE EXCEPTION 'helix: %.% is registered: trigger %', s.schema_name, s.table_name, v_problem
                    USING HINT = 'helix''s triggers must stay enabled and unchanged while a table is registered.';
            END IF;

            -- Partitions added under it, or gone from it, at any level.
            IF s.relkind = 'p' THEN
                PERFORM helix_ai._sync_partitions(s.relid::regclass);
            END IF;
        END LOOP;
    END LOOP;

    -- Code helix would run as its owner (0.3.1): a policy, index, view,
    -- cast, ... anywhere helix's reads of a registered table reach (see
    -- _code_problems). Checked after every guarded command, since the
    -- object changed may be far from the table; refused if this command
    -- touched it, else (it came some other way, which helix's reads refuse
    -- too: _check_reads) a WARNING. Named only to a superuser or a member of
    -- the table's tenant.
    SELECT array_agg(rel.oid) INTO v_relids
    FROM helix_ai.source src
    JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
    JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name AND rel.relkind IN ('r', 'p');
    -- A command that only made functions nothing uses yet (CREATE
    -- EXTENSION makes many) cannot have: skip the walk.
    IF v_relids IS NOT NULL AND EXISTS (
           SELECT 1 FROM pg_catalog.pg_event_trigger_ddl_commands() d
           WHERE d.classid <> 'pg_catalog.pg_proc'::regclass
              OR EXISTS (SELECT 1 FROM pg_catalog.pg_depend dep
                         WHERE dep.refclassid = 'pg_catalog.pg_proc'::regclass AND dep.refobjid = d.objid))
       AND helix_ai._code_problem(v_relids) IS NOT NULL THEN
        SELECT array_agg(d.objid) INTO v_cmd FROM pg_catalog.pg_event_trigger_ddl_commands() d;
        FOR s IN
            SELECT src.id, src.tenant, rel.oid AS relid
            FROM helix_ai.source src
            JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
            JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name AND rel.relkind IN ('r', 'p')
            ORDER BY src.id
        LOOP
            FOR cp IN SELECT * FROM helix_ai._code_problems(ARRAY[s.relid]) LOOP
                v_problem := CASE WHEN (SELECT r.rolsuper FROM pg_catalog.pg_roles r WHERE r.rolname = helix_ai._caller())
                                       OR helix_ai._is_member(s.tenant)
                                  THEN format('%s is registered: %s', s.relid::regclass, cp.problem)
                                  ELSE 'a table registered by another tenant has code that is not trusted (check_install() names it)' END;
                IF cp.touches && v_cmd THEN
                    RAISE EXCEPTION 'helix: % (helix would run it as its owner, which acts for every tenant)', v_problem
                        USING HINT = 'Only functions owned by a superuser or by helix_ai''s owner may run when helix reads a registered table. Give row-level security policies that call your own functions TO your application roles (not PUBLIC), and give helix_owner a policy of its own, such as USING (true).';
                END IF;
                RAISE WARNING 'helix: % (helix reads none of its rows until that is fixed)', v_problem;
            END LOOP;
        END LOOP;
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._guard_ddl() FROM PUBLIC;

-- _guard_rewrite (0.3.0): an ALTER that rewrites a registered table (a
-- generated column's new expression, a column added with a volatile
-- default, a type change, ...) can change rows with no row trigger firing,
-- so it is refused. Fired once per table rewritten.
CREATE OR REPLACE FUNCTION helix_ai._guard_rewrite()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_table regclass := pg_catalog.pg_event_trigger_table_rewrite_oid();
    v_registered regclass;
BEGIN
    SELECT rel.oid::regclass INTO v_registered
    FROM helix_ai.source src
    JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
    JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name
    WHERE (rel.oid = v_table OR rel.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(v_table)))
      AND EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                  WHERE t.tgrelid = rel.oid AND t.tgname = 'helix_ai_capture' AND t.tgparentid = 0)
    LIMIT 1;
    -- SET LOGGED keeps every row's content (reason 1 alone: persistence;
    -- SET UNLOGGED is refused after the command, in _guard_ddl).
    IF v_registered IS NOT NULL AND pg_catalog.pg_event_trigger_table_rewrite_reason() <> 1 THEN
        RAISE EXCEPTION 'helix: % is registered: a change that rewrites the table (%) is not supported', v_registered, v_table
            USING HINT = 'Rewriting a table can change its rows with no row trigger firing (a generated column''s expression, a column added with a volatile default, a type change).';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._guard_rewrite() FROM PUBLIC;

-- Dropping a registered table removes its registrations (with their values
-- and jobs). Dropping a partition of one marks its rows' values deleted.
CREATE OR REPLACE FUNCTION helix_ai._guard_drop()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_root  regclass;
    v_table regclass;
BEGIN
    -- DROP EXTENSION helix takes the triggers along: nothing to guard.
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_event_trigger_dropped_objects() o
               WHERE o.object_type = 'extension' AND o.object_identity = 'helix') THEN
        RETURN;
    END IF;
    -- Dropping helix's trigger from a table that stays registered (or a
    -- partition of one) would stop capture without a word.
    SELECT to_regclass(format('%I.%I', o.address_names[1], o.address_names[2])) INTO v_table
    FROM pg_catalog.pg_event_trigger_dropped_objects() o
    WHERE o.object_type = 'trigger' AND o.address_names[3] IN ('helix_ai_capture', 'helix_ai_no_truncate')
      AND to_regclass(format('%I.%I', o.address_names[1], o.address_names[2])) IS NOT NULL
      AND EXISTS (SELECT 1 FROM helix_ai.source src
                  JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
                  JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name
                  WHERE rel.oid = to_regclass(format('%I.%I', o.address_names[1], o.address_names[2]))
                     OR rel.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(
                                        to_regclass(format('%I.%I', o.address_names[1], o.address_names[2])))))
    LIMIT 1;
    IF v_table IS NOT NULL THEN
        RAISE EXCEPTION 'helix: % is registered: its helix triggers cannot be dropped', v_table
            USING HINT = 'helix''s triggers must stay while a table is registered.';
    END IF;

    DELETE FROM helix_ai.source src
    USING pg_catalog.pg_event_trigger_dropped_objects() t
    WHERE t.object_type = 'table' AND t.schema_name = src.schema_name AND t.object_name = src.table_name;

    -- Dropped partitions: their registered tables' rows went with them.
    FOR v_root IN
        SELECT DISTINCT p.root FROM helix_ai.partition p
        WHERE p.part IN (SELECT t.objid FROM pg_catalog.pg_event_trigger_dropped_objects() t WHERE t.object_type = 'table')
          AND to_regclass(p.root::text) IS NOT NULL
    LOOP
        PERFORM helix_ai._sync_partitions(v_root);
    END LOOP;
    DELETE FROM helix_ai.partition p
    WHERE p.part IN (SELECT t.objid FROM pg_catalog.pg_event_trigger_dropped_objects() t WHERE t.object_type = 'table')
       OR p.root IN (SELECT t.objid FROM pg_catalog.pg_event_trigger_dropped_objects() t WHERE t.object_type = 'table');
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._guard_drop() FROM PUBLIC;
