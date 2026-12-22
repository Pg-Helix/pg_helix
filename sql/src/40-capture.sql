-- _row_key_jsonb builds the same {column: value::text} shape
-- _source_key_expr builds for the enriched view's join predicate, but from
-- an actual composite row value (a trigger's NEW/OLD) instead of SQL text --
-- there is no FROM-clause alias to join against inside a trigger. Both
-- encode RFC-0003's source_key contract and must stay in the same shape;
-- row_value is declared `record` (PL/pgSQL-only) since a trigger's NEW/OLD
-- has no fixed, statically-known type.
CREATE OR REPLACE FUNCTION helix_ai._row_key_jsonb(key_columns name[], row_value record)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_key jsonb := '{}'::jsonb;
    v_col name;
    v_val text;
BEGIN
    FOREACH v_col IN ARRAY key_columns LOOP
        EXECUTE format('SELECT ($1).%I::text', v_col) INTO v_val USING row_value;
        v_key := v_key || jsonb_build_object(v_col, v_val);
    END LOOP;
    RETURN v_key;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._row_key_jsonb(name[], record) FROM PUBLIC;

-- _canon_key turns a caller-supplied key into canonical form without the
-- row: each value is parsed as its column's (base) type in the caller's
-- own settings, like the lookup it stands in for, and printed back through
-- _canon_text. Only used to name a key whose row was not found
-- (request_refresh's error path): a found row's key is always built from
-- the row itself, since values that compare equal can print differently
-- (numeric 1 and 1.0, citext 'ABC' and 'abc').
CREATE OR REPLACE FUNCTION helix_ai._canon_key(p_relid oid, p_key_columns name[], p_key jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_expr text;
    v_key  jsonb;
BEGIN
    PERFORM helix_ai._check_key(p_key_columns, p_key);
    SELECT 'SELECT jsonb_build_object(' || string_agg(
               format('%L, helix_ai._canon_text(($1 ->> %L)::%s)', k.col, k.col, k.typ), ', ' ORDER BY k.ord) || ')'
    INTO v_expr
    FROM unnest(p_key_columns, helix_ai._key_types(p_relid, p_key_columns)) WITH ORDINALITY AS k(col, typ, ord);
    EXECUTE v_expr INTO v_key USING p_key;
    RETURN v_key;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._canon_key(oid, name[], jsonb) FROM PUBLIC;

-- _tombstone_key marks one (source_id, source_key) 'deleted' -- shared by
-- _capture_change's DELETE branch and its UPDATE-with-key-change branch
-- below, so both go through exactly one tombstoning path. Does not touch
-- generation: generation only moves forward on reactivation (the upsert
-- below), not on tombstoning itself -- publish_result's own status='deleted'
-- check is what rejects a late publish against a currently-tombstoned key.
CREATE OR REPLACE FUNCTION helix_ai._tombstone_key(p_source_id bigint, p_tenant text, p_key jsonb)
RETURNS void
LANGUAGE sql
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status, value, source_digest, generated_at)
    VALUES (p_source_id, p_tenant, p_key, 'deleted', NULL, NULL, now())
    ON CONFLICT (source_id, source_key) DO UPDATE
        SET status = 'deleted', value = NULL, source_digest = NULL, generated_at = now();
    -- Its open job can never publish; close it so it is not claimed again.
    UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'tombstoned'
    WHERE source_id = p_source_id AND source_key = p_key AND completed_at IS NULL AND NOT dead_letter;
$$;

REVOKE ALL ON FUNCTION helix_ai._tombstone_key(bigint, text, jsonb) FROM PUBLIC;

-- _enqueue: the one place a job is created. Keeps at most one open job per
-- key: an open job that still fits is returned (a worker may hold it), any
-- other open job is closed as superseded. Callers hold the key's
-- derived_value row lock, which serializes this per key, and take it
-- before any job row lock (publish_result does the same).
CREATE OR REPLACE FUNCTION helix_ai._enqueue(p_source helix_ai.source, p_key jsonb, p_digest text, p_generation bigint, p_fresh boolean)
RETURNS uuid
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_job_id uuid;
BEGIN
    -- Reuse the open job only if it is for this exact content, model and
    -- pipeline; with p_fresh (request_refresh: try again now), only if no
    -- worker has claimed it yet.
    SELECT job_id INTO v_job_id FROM helix_ai.job
    WHERE source_id = p_source.id AND source_key = p_key AND completed_at IS NULL AND NOT dead_letter
      AND source_digest = p_digest AND source_generation = p_generation
      AND target_model = p_source.model_id || ':' || p_source.model_revision
      AND pipeline_version = p_source.pipeline_version
      AND (NOT p_fresh OR attempts = 0);
    IF v_job_id IS NOT NULL THEN
        RETURN v_job_id;
    END IF;

    UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'superseded'
    WHERE source_id = p_source.id AND source_key = p_key AND completed_at IS NULL AND NOT dead_letter;

    INSERT INTO helix_ai.job (tenant, source_id, source_key, source_digest, source_generation, target_model, pipeline_version)
    VALUES (p_source.tenant, p_source.id, p_key, p_digest, p_generation, p_source.model_id || ':' || p_source.model_revision, p_source.pipeline_version)
    RETURNING job_id INTO v_job_id;
    RETURN v_job_id;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._enqueue(helix_ai.source, jsonb, text, bigint, boolean) FROM PUBLIC;

-- _capture_change is installed by register_source as an AFTER INSERT OR
-- UPDATE OR DELETE trigger on every registered table. One table can carry
-- more than one registration (different model/pipeline); this fires once
-- per row change and fans out to every matching helix_ai.source row, so
-- only one trigger per table is ever created (see _ensure_capture_trigger).
--
-- Row digest is over the whole row (md5(row::text)), not a per-registration
-- feature mapping of specific tracked columns -- any column change marks
-- every registration on this table stale, including ones logically
-- unrelated to the AI-derived value. A coarser, honest simplification for
-- K3; column-scoped digesting can follow once a workload shows the extra
-- staleness/recompute churn actually matters.
--
-- A primary-key-changing UPDATE (ADR-0006 decision 4) tombstones the OLD
-- key exactly like a DELETE would, then processes the NEW key exactly like
-- an INSERT -- the row's old incarnation ends and a new one begins, rather
-- than silently leaving the old key's sidecar/job alive under a key nothing
-- will ever match again.
CREATE OR REPLACE FUNCTION helix_ai._capture_change() RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_source     helix_ai.source%ROWTYPE;
    r            record;
    v_tenant     text;
    v_schema     name;
    v_table      name;
    v_old_key    jsonb;
    v_new_key    jsonb;
    v_digest     text;
    v_generation bigint;
BEGIN
    -- Left on a table whose registrations were all removed (0.4.0:
    -- unregister_source marks it so; the mark is in the trigger itself, so
    -- every writer sees it as it is now, whatever its snapshot).
    IF TG_NARGS > 0 AND TG_ARGV[0] = 'unregistered' THEN
        RETURN COALESCE(NEW, OLD);
    END IF;
    -- The writer must be a member of the tenant it set (0.2.0).
    -- ponytail: one membership lookup per row; a per-transaction cache
    -- would have to live somewhere the writer cannot set.
    v_tenant := helix_ai._tenant();
    -- On a partitioned table this trigger is a clone on the leaf partition
    -- the row is in, so TG_RELID is that partition: the registration is on
    -- one of its ancestors (pg_partition_ancestors returns nothing for a
    -- table that is not in a partition tree, hence the TG_RELID arm).
    FOR r IN
        SELECT s AS src, c.oid AS relid
        FROM helix_ai.source s
        JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
        JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = s.table_name
        WHERE (c.oid = TG_RELID OR c.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(TG_RELID)))
          AND s.tenant = v_tenant
        ORDER BY s.id
    LOOP
        v_source := r.src;
        IF TG_OP = 'DELETE' THEN
            v_old_key := helix_ai._row_key_jsonb(v_source.key_columns, OLD);
            -- Tombstone: publish_result rejects any later write to this key
            -- (status = 'deleted'), so a worker already in flight when the
            -- delete commits cannot resurrect it.
            PERFORM helix_ai._tombstone_key(v_source.id, v_source.tenant, v_old_key);
            CONTINUE;
        END IF;

        v_new_key := helix_ai._row_key_jsonb(v_source.key_columns, NEW);

        IF TG_OP = 'UPDATE' THEN
            v_old_key := helix_ai._row_key_jsonb(v_source.key_columns, OLD);
            IF v_old_key IS DISTINCT FROM v_new_key THEN
                PERFORM helix_ai._tombstone_key(v_source.id, v_source.tenant, v_old_key);
            END IF;
        END IF;

        IF r.relid = TG_RELID AND v_source.tracked_columns IS NULL THEN
            v_digest := helix_ai._row_digest(NEW);
        ELSE
            -- The digest is of the row as the registered table returns it
            -- (what request_refresh and get_job_input read): a partition's
            -- columns can be in another order, so NEW's own text differs;
            -- with tracked columns, it covers the key and those only.
            -- ponytail: catalog read + EXECUTE per row per registration;
            -- cache the expression if bulk loads need it.
            EXECUTE 'SELECT ' || helix_ai._digest_sql(v_source.key_columns, v_source.tracked_columns, r.relid, '($1)')
            INTO v_digest USING NEW;
        END IF;

        INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status, source_digest, generation)
        VALUES (v_source.id, v_source.tenant, v_new_key, 'pending', v_digest, 1)
        ON CONFLICT (source_id, source_key) DO UPDATE
            SET status = CASE
                    -- Reactivating a tombstoned key is always treated as a
                    -- change needing (re)processing, regardless of digest:
                    -- see the generation bump below for why digest equality
                    -- alone can't be trusted here.
                    WHEN helix_ai.derived_value.status = 'deleted' THEN 'pending'::helix_ai.pseudo_column_status
                    WHEN helix_ai.derived_value.source_digest IS DISTINCT FROM EXCLUDED.source_digest THEN
                        -- stale: there is a value, for older content (0.3.0:
                        -- also a stale or failed one that has a value; 0.2.0
                        -- made those pending, which means no value yet).
                        CASE WHEN helix_ai.derived_value.value IS NOT NULL THEN 'stale'::helix_ai.pseudo_column_status ELSE 'pending'::helix_ai.pseudo_column_status END
                    ELSE helix_ai.derived_value.status
                END,
                source_digest = EXCLUDED.source_digest,
                -- Row-incarnation fence (ADR-0006 decision 3): bump
                -- generation only when reactivating out of 'deleted', so a
                -- job frozen against the pre-delete incarnation can never
                -- CAS-publish against this one even if the digest happens
                -- to match again (delete, then an identical reinsert).
                generation = CASE WHEN helix_ai.derived_value.status = 'deleted' THEN helix_ai.derived_value.generation + 1 ELSE helix_ai.derived_value.generation END
        RETURNING generation INTO v_generation;

        -- Enqueue only when something actually needs (re)processing: first
        -- time seen, the digest just changed, or the key just reactivated.
        -- _enqueue keeps one open job per key (0.1.0 added one per write).
        IF NOT EXISTS (
            SELECT 1 FROM helix_ai.derived_value
            WHERE source_id = v_source.id AND source_key_text = v_new_key::text
              AND status = 'ready' AND source_digest = v_digest AND generation = v_generation
        ) THEN
            PERFORM helix_ai._enqueue(v_source, v_new_key, v_digest, v_generation, false);
        END IF;
    END LOOP;

    -- This trigger (unmarked) exists only on registered tables, so seeing no
    -- registration means row-level security hid it (helix.tenant is unset
    -- or names another tenant), or this transaction's snapshot predates the
    -- registration. Fail the write rather than lose the change.
    IF NOT FOUND THEN
        -- Name the table written to, not the partition the row landed in.
        SELECT n.nspname, c.relname INTO v_schema, v_table
        FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE c.oid = COALESCE(pg_catalog.pg_partition_root(TG_RELID), TG_RELID);
        RAISE EXCEPTION 'helix: write to %.% with helix.tenant %: change not captured; set helix.tenant to the registering tenant',
            v_schema, v_table,
            COALESCE(quote_literal(NULLIF(current_setting('helix.tenant', true), '')), '<unset>');
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._capture_change() FROM PUBLIC;

-- Row triggers do not fire on TRUNCATE, so it would empty a registered
-- table without tombstoning a single row. Refuse it.
CREATE OR REPLACE FUNCTION helix_ai._reject_truncate() RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
BEGIN
    -- A table detached from a registered table keeps this trigger, but is
    -- no longer registered or under a registered table: let it go (0.2.0).
    IF NOT EXISTS (SELECT 1 FROM helix_ai.source src
                   JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
                   JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = src.table_name
                   WHERE c.oid = TG_RELID OR c.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(TG_RELID))) THEN
        RETURN NULL;
    END IF;
    RAISE EXCEPTION 'helix: TRUNCATE on %.% is not captured; use DELETE', TG_TABLE_SCHEMA, TG_TABLE_NAME;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._reject_truncate() FROM PUBLIC;

-- _trigger_problem: what is wrong with one of helix's triggers, or NULL.
-- helix_ai_capture must be AFTER INSERT OR UPDATE OR DELETE FOR EACH ROW
-- (tgtype 29) calling _capture_change, helix_ai_no_truncate BEFORE
-- TRUNCATE FOR EACH STATEMENT (tgtype 34) calling _reject_truncate; both
-- enabled, with no WHEN clause or column list, or some changes go
-- uncaptured while the table looks registered.
CREATE OR REPLACE FUNCTION helix_ai._trigger_problem(t pg_catalog.pg_trigger)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN t.tgfoid <> CASE t.tgname WHEN 'helix_ai_capture' THEN 'helix_ai._capture_change()'::regprocedure
                                       ELSE 'helix_ai._reject_truncate()'::regprocedure END
            THEN 'calls another function'
        WHEN t.tgenabled NOT IN ('O', 'A') THEN 'is disabled'
        WHEN t.tgname = 'helix_ai_capture' AND t.tgnargs > 0 THEN 'is marked unregistered'
        WHEN t.tgtype <> CASE t.tgname WHEN 'helix_ai_capture' THEN 29 ELSE 34 END
             OR t.tgqual IS NOT NULL OR cardinality(t.tgattr::int2[]) > 0
            THEN 'does not fire on every change'
    END
$$;

REVOKE ALL ON FUNCTION helix_ai._trigger_problem(pg_catalog.pg_trigger) FROM PUBLIC;

CREATE OR REPLACE FUNCTION helix_ai._ensure_capture_trigger(p_schema name, p_table name)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_part    regclass;
    v_problem text;
BEGIN
    -- A trigger with helix's name, on the table or any of its partitions,
    -- that is disabled, calls another function or misses some changes
    -- would leave changes uncaptured while the table looks registered
    -- (0.1.0 trusted the name).
    SELECT format('%s on %s %s', t.tgname, t.tgrelid::regclass, helix_ai._trigger_problem(t)) INTO v_problem
    FROM pg_catalog.pg_trigger t
    WHERE t.tgname IN ('helix_ai_capture', 'helix_ai_no_truncate')
      AND t.tgrelid IN (SELECT format('%I.%I', p_schema, p_table)::regclass
                        UNION SELECT relid FROM pg_catalog.pg_partition_tree(format('%I.%I', p_schema, p_table)::regclass))
      AND helix_ai._trigger_problem(t) IS NOT NULL
      -- register_source replaces a trigger unregister_source marked.
      AND helix_ai._trigger_problem(t) <> 'is marked unregistered'
    ORDER BY 1
    LIMIT 1;
    IF v_problem IS NOT NULL THEN
        RAISE EXCEPTION 'helix: trigger %', v_problem
            USING HINT = 'Drop it (helix creates its own), or fix it, then call register_source again.';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_trigger t
        JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema AND c.relname = p_table AND t.tgname = 'helix_ai_capture'
    ) THEN
        EXECUTE format(
            'CREATE TRIGGER helix_ai_capture AFTER INSERT OR UPDATE OR DELETE ON %I.%I
             FOR EACH ROW EXECUTE FUNCTION helix_ai._capture_change()',
            p_schema, p_table
        );
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_trigger t
        JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema AND c.relname = p_table AND t.tgname = 'helix_ai_no_truncate'
    ) THEN
        EXECUTE format(
            'CREATE TRIGGER helix_ai_no_truncate BEFORE TRUNCATE ON %I.%I
             FOR EACH STATEMENT EXECUTE FUNCTION helix_ai._reject_truncate()',
            p_schema, p_table
        );
    END IF;
    -- The row trigger above is cloned onto every partition, including ones
    -- attached later; a statement trigger is not, and TRUNCATE of one
    -- partition fires only that partition's own. Partitions added later
    -- get one from the schema-change guard (_guard_ddl).
    FOR v_part IN
        SELECT t.relid FROM pg_catalog.pg_partition_tree(format('%I.%I', p_schema, p_table)::regclass) t
        JOIN pg_catalog.pg_class c ON c.oid = t.relid
        WHERE t.level > 0 AND c.relkind IN ('r', 'p')
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger g WHERE g.tgrelid = t.relid AND g.tgname = 'helix_ai_no_truncate')
    LOOP
        -- Only on partitions the caller could add a trigger to themselves.
        -- A partition left without the guard could be truncated with no row
        -- trigger firing: refuse to register (0.3.0; 0.2.0 only warned).
        IF NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_part, 'TRIGGER') THEN
            RAISE EXCEPTION 'helix: % has no TRIGGER privilege on partition %, so TRUNCATE on it could not be refused', helix_ai._caller(), v_part;
        END IF;
        BEGIN
            EXECUTE format('CREATE TRIGGER helix_ai_no_truncate BEFORE TRUNCATE ON %s
                 FOR EACH STATEMENT EXECUTE FUNCTION helix_ai._reject_truncate()', v_part);
        EXCEPTION WHEN insufficient_privilege THEN
            RAISE EXCEPTION 'helix: TRUNCATE on partition % could not be refused: %', v_part, SQLERRM
                USING HINT = 'Grant helix_owner TRIGGER on the partition and USAGE on its schema, then try again.';
        END;
    END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._ensure_capture_trigger(name, name) FROM PUBLIC;

-- _capture_root (0.4.0): the table whose helix_ai_capture trigger fires for
-- p_relid: p_relid, or the partitioned table its trigger is cloned from (a
-- partition registered on its own in 0.1.0).
CREATE OR REPLACE FUNCTION helix_ai._capture_root(p_relid regclass)
RETURNS regclass
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(
        (SELECT a.relid::regclass FROM pg_catalog.pg_partition_ancestors(p_relid) a
         JOIN pg_catalog.pg_trigger t ON t.tgrelid = a.relid AND t.tgname = 'helix_ai_capture' AND t.tgparentid = 0
         WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_trigger c WHERE c.tgrelid = p_relid AND c.tgname = 'helix_ai_capture' AND c.tgparentid <> 0)
         ORDER BY a.relid = p_relid LIMIT 1),
        p_relid)
$$;

REVOKE ALL ON FUNCTION helix_ai._capture_root(regclass) FROM PUBLIC;

-- _lock_writes (0.4.0): replace helix's capture trigger on p_relid's
-- capture root (see _capture_root) by itself, marked 'unregistered' (it
-- then does nothing) or not; its clones on partitions follow. CREATE
-- TRIGGER takes a lock that waits for writes in flight and holds off new
-- ones until the transaction ends, so a writer whose trigger read
-- helix_ai.source before a registration changed commits first (helix_owner
-- may not LOCK the table, but may create its trigger). Replacing a trigger
-- makes it, and its clones, fire on origin writes only: a trigger set to
-- ENABLE ALWAYS (only a table's owner can) is refused rather than reset.
CREATE OR REPLACE FUNCTION helix_ai._lock_writes(p_relid regclass, p_unregistered boolean)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_target regclass := helix_ai._capture_root(p_relid);
    v_always regclass[];
BEGIN
    SELECT array_agg(t.tgrelid::regclass ORDER BY t.tgrelid) INTO v_always
    FROM pg_catalog.pg_trigger t
    WHERE t.tgname = 'helix_ai_capture' AND t.tgenabled = 'A'
      AND t.tgrelid IN (SELECT v_target UNION SELECT relid FROM pg_catalog.pg_partition_tree(v_target));
    IF v_always IS NOT NULL THEN
        RAISE EXCEPTION 'helix: helix_ai_capture on % is ENABLE ALWAYS, which replacing it (to wait for writes in flight) would reset', array_to_string(v_always, ', ')
            USING HINT = format('As the table''s owner, in one transaction: ALTER TABLE %s ENABLE TRIGGER helix_ai_capture; the helix call; ALTER TABLE %s ENABLE ALWAYS TRIGGER helix_ai_capture;', v_always[1], v_always[1]);
    END IF;
    EXECUTE format('CREATE OR REPLACE TRIGGER helix_ai_capture AFTER INSERT OR UPDATE OR DELETE ON %s
                    FOR EACH ROW EXECUTE FUNCTION helix_ai._capture_change(%s)',
                   v_target, CASE WHEN p_unregistered THEN '''unregistered''' ELSE '' END);
EXCEPTION WHEN insufficient_privilege THEN
    RAISE EXCEPTION 'helix: % cannot (re)create its capture trigger on % or one of its partitions: %', current_user, v_target, SQLERRM
        USING HINT = 'Grant helix_owner TRIGGER on the table and each partition (and USAGE on their schemas), then try again.';
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._lock_writes(regclass, boolean) FROM PUBLIC;
