-- request_refresh re-reads the CURRENT row at p_source_key (not whatever
-- digest happened to be cached) and enqueues a job against it -- for a
-- retry after a dead-lettered job, or simply asking for (re)processing
-- without waiting on a row change. A tombstoned key cannot be refreshed:
-- its source row is gone: there is nothing to read.
--
-- Handoff-review finding #3 (2026-10-22): this was PUBLIC-executable with
-- no caller-side check at all, unlike register_source's has_table_privilege
-- gate -- a worker that can set helix.tenant to a value matching some
-- tenant's source (a writable GUC, not authentication) could mint a job
-- for any source/key it merely knows, then (before the get_job_input fix
-- below) read that tenant's row content without ever claiming anything.
-- The same has_table_privilege(caller, relid, 'SELECT') pattern
-- register_source uses closes this: only a caller who could already read
-- the application table directly may ask for it to be refreshed.
-- helix_worker never holds that grant by design (RFC-0003), so this
-- naturally excludes it without needing a role-specific REVOKE (which
-- would be a no-op against a PUBLIC grant anyway).
CREATE OR REPLACE FUNCTION helix_ai.request_refresh(p_source_id bigint, p_source_key jsonb)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_source     helix_ai.source%ROWTYPE;
    v_relid      oid;
    v_key        jsonb;
    v_digest     text;
    v_generation bigint;
    v_col        name;
    v_conds      text[] := '{}';
    v_lookup     text;
    v_lookup_key jsonb;
    v_status     helix_ai.pseudo_column_status;
    v_tenant     text;
BEGIN
    v_tenant := helix_ai._tenant();
    SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id AND tenant = v_tenant;
    IF v_source.id IS NULL THEN
        RAISE EXCEPTION 'helix: source % not registered', p_source_id;
    END IF;

    SELECT c.oid INTO v_relid
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = v_source.schema_name AND c.relname = v_source.table_name AND c.relkind IN ('r', 'p');

    IF v_relid IS NULL OR NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_relid, 'SELECT') THEN
        RAISE EXCEPTION 'helix: insufficient privilege on source % to request a refresh', p_source_id;
    END IF;
    PERFORM helix_ai._check_reads(v_relid);

    -- The caller's key finds the row (read in the caller's own settings,
    -- like any WHERE clause: an untyped literal takes the column's base
    -- type, so no domain CHECK runs and nothing is truncated). The key
    -- stored from here on is built from that row, never taken from the
    -- caller's jsonb: {"id": 1} and {"id": "1"} must not become two
    -- identities for one row (0.1.0 stored the caller's form, so a later
    -- DELETE, which tombstones the trigger's form, missed it).
    PERFORM helix_ai._key_types(v_relid, v_source.key_columns);
    PERFORM helix_ai._check_key(v_source.key_columns, p_source_key);
    FOREACH v_col IN ARRAY v_source.key_columns LOOP
        v_conds := v_conds || format('%I = %L', v_col, p_source_key ->> v_col);
    END LOOP;

    v_lookup := format('SELECT %s, helix_ai._row_key_jsonb($1, t) FROM %I.%I AS t WHERE %s',
        helix_ai._digest_sql(v_source.key_columns, v_source.tracked_columns, v_relid, 't'),
        v_source.schema_name, v_source.table_name, array_to_string(v_conds, ' AND '));

    EXECUTE v_lookup INTO v_digest, v_key USING v_source.key_columns;

    IF v_digest IS NULL THEN
        -- No row: say whether the key is a deleted one, if it parses.
        BEGIN
            v_key := helix_ai._canon_key(v_relid, v_source.key_columns, p_source_key);
        EXCEPTION WHEN OTHERS THEN
            v_key := NULL;
        END;
        IF EXISTS (
            SELECT 1 FROM helix_ai.derived_value
            WHERE source_id = p_source_id AND source_key_text = v_key::text AND status = 'deleted'
        ) THEN
            RAISE EXCEPTION 'helix: source key % is deleted; cannot request a refresh', v_key;
        END IF;
        RAISE EXCEPTION 'helix: no row matching % in %.%', p_source_key, v_source.schema_name, v_source.table_name;
    END IF;

    -- Lock the sidecar row BEFORE reading the digest we store. The read
    -- above ran in an older snapshot: a writer whose UPDATE was still
    -- uncommitted then holds this row's lock (its capture trigger upserted
    -- it), and 0.1.0 stored our older digest over its newer one once it
    -- committed. Now, either the writer committed before we got the lock
    -- (the re-read below is a new statement, so it sees the writer's row),
    -- or it commits after us (its trigger waits on our lock, then stores its
    -- newer digest). In REPEATABLE READ or SERIALIZABLE the FOR UPDATE
    -- raises a serialization failure instead of reading past a newer row.
    INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status)
    VALUES (v_source.id, v_source.tenant, v_key, 'pending')
    ON CONFLICT (source_id, source_key) DO NOTHING;

    SELECT status INTO v_status FROM helix_ai.derived_value
    WHERE source_id = v_source.id AND source_key_text = v_key::text
    FOR UPDATE;
    IF NOT FOUND THEN
        -- The registration was removed concurrently (its sidecar rows cascade).
        RAISE EXCEPTION 'helix: source % not registered', p_source_id;
    END IF;

    -- Never revive a tombstone here: only the capture trigger's INSERT path
    -- may reactivate a key (with a new generation). Checked under the lock,
    -- so a DELETE that committed before we got it is always seen.
    IF v_status = 'deleted' THEN
        RAISE EXCEPTION 'helix: source key % is deleted; cannot request a refresh', v_key;
    END IF;

    v_lookup_key := v_key;
    EXECUTE v_lookup INTO v_digest, v_key USING v_source.key_columns;
    IF v_key IS DISTINCT FROM v_lookup_key THEN
        -- Only reachable if the row changed under us without its key being
        -- tombstoned first; refuse rather than store a digest for another key.
        RAISE EXCEPTION 'helix: row % in %.% changed concurrently; retry the refresh', p_source_key, v_source.schema_name, v_source.table_name;
    END IF;

    -- The generation this key is already at is what the new job freezes.
    UPDATE helix_ai.derived_value SET status = 'pending', source_digest = v_digest
    WHERE source_id = v_source.id AND source_key_text = v_key::text
    RETURNING generation INTO v_generation;

    -- A job not yet claimed for this exact row is returned rather than
    -- duplicated; one a worker already tried is replaced by a fresh one.
    RETURN helix_ai._enqueue(v_source, v_key, v_digest, v_generation, true);
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.request_refresh(bigint, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.request_refresh(bigint, jsonb) TO PUBLIC;

-- _row_lookup_sql (0.3.0): SQL that finds one row of p_source's table by $2,
-- a stored key (its canonical text read back as each column's type, so run
-- it in the canonical settings), and returns the row's digest and key; $1
-- is the key columns.
CREATE OR REPLACE FUNCTION helix_ai._row_lookup_sql(p_source helix_ai.source, p_relid oid, p_types text[])
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    SELECT format('SELECT %s, helix_ai._row_key_jsonb($1, t) FROM %s AS t WHERE %s',
                  helix_ai._digest_sql(p_source.key_columns, p_source.tracked_columns, p_relid, 't'),
                  p_relid::regclass,
                  string_agg(format('t.%I = ($2 ->> %L)::%s', k.col, k.col, k.typ), ' AND ' ORDER BY k.ord))
    FROM unnest(p_source.key_columns, p_types) WITH ORDINALITY AS k(col, typ, ord)
$$;

REVOKE ALL ON FUNCTION helix_ai._row_lookup_sql(helix_ai.source, oid, text[]) FROM PUBLIC;

-- _backfill_one (0.3.0): queue one row for backfill, the way
-- request_refresh does: take the key's sidecar row lock first (adding a
-- placeholder if it has none), then read the row again in a new statement.
-- A writer that changed or deleted the row either committed before the lock
-- (the read sees it) or waits for it. So a row deleted after backfill's scan
-- read it is never revived (0.2.0 set its tombstone back to pending). True
-- if a job was queued. p_lookup finds the row by $2, the key, and returns
-- its digest and key.
CREATE OR REPLACE FUNCTION helix_ai._backfill_one(p_source helix_ai.source, p_lookup text, p_key jsonb)
RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_placeholder boolean;
    v_status      helix_ai.pseudo_column_status;
    v_generation  bigint;
    v_digest      text;
    v_key         jsonb;
BEGIN
    INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status)
    VALUES (p_source.id, p_source.tenant, p_key, 'pending')
    ON CONFLICT (source_id, source_key) DO NOTHING;
    v_placeholder := FOUND;
    SELECT status, generation INTO v_status, v_generation FROM helix_ai.derived_value
    WHERE source_id = p_source.id AND source_key_text = p_key::text
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN false;  -- the registration was removed concurrently
    END IF;

    EXECUTE p_lookup INTO v_digest, v_key USING p_source.key_columns, p_key;
    IF v_digest IS NULL OR v_key IS DISTINCT FROM p_key THEN
        -- The row is gone (its writer's trigger dealt with its value): drop
        -- our placeholder, if we added one.
        IF v_placeholder THEN
            DELETE FROM helix_ai.derived_value WHERE source_id = p_source.id AND source_key_text = p_key::text;
        END IF;
        RETURN false;
    END IF;

    IF v_status = 'deleted' THEN
        -- Back after leaving with no row trigger (a partition detached and
        -- attached again): a new incarnation, as on an INSERT.
        UPDATE helix_ai.derived_value
        SET status = 'pending', value = NULL, source_digest = v_digest, generation = generation + 1
        WHERE source_id = p_source.id AND source_key_text = p_key::text
        RETURNING generation INTO v_generation;
    ELSIF v_placeholder THEN
        -- No value yet: queue the row as it is now.
        UPDATE helix_ai.derived_value SET source_digest = v_digest
        WHERE source_id = p_source.id AND source_key_text = p_key::text;
    ELSE
        RETURN false;  -- queued meanwhile
    END IF;
    PERFORM helix_ai._enqueue(p_source, p_key, v_digest, v_generation, false);
    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._backfill_one(helix_ai.source, text, jsonb) FROM PUBLIC;

-- backfill: queue rows of a registered table that have no value (rows from
-- before register_source, or a partition attached later), or whose value
-- is marked deleted although the row is there. Each call queues up to
-- p_batch (1..100000) of them and returns how many: call it until it
-- returns 0. The same tenant and privilege checks as request_refresh. Rows
-- written meanwhile are queued by the capture trigger and skipped here.
-- 0.3.0: each row goes through _backfill_one (lock, then read again). The
-- table is walked in key order from where the last call stopped, kept in
-- source.backfill_after as {"key": ..., "types": [...]}, or {"done": true,
-- "types": [...]} once the walk reached the end: calls then return 0 at
-- once, until p_restart, attaching a partition with rows, or a change of
-- the key's types (stored for that) starts a new walk. A call that meets only rows
-- already queued walks on until it queues one or reaches the end.
CREATE OR REPLACE FUNCTION helix_ai.backfill(p_source_id bigint, p_batch integer DEFAULT 1000, p_restart boolean DEFAULT false)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_source  helix_ai.source%ROWTYPE;
    v_version xid;
    v_state   jsonb;
    v_window  integer;
    v_relid   oid;
    v_types   text[];
    v_batch   integer := least(greatest(coalesce(p_batch, 1000), 1), 100000);
    v_count   integer := 0;
    v_seen    integer;
    v_lookup  text;
    v_first   text;
    v_next    text;
    v_after   jsonb;
    v_done    boolean := false;
    v_key     jsonb;
    v_tenant  text;
BEGIN
    v_tenant := helix_ai._tenant();
    SELECT * INTO v_source FROM helix_ai.source s WHERE s.id = p_source_id AND s.tenant = v_tenant;
    IF v_source.id IS NULL THEN
        RAISE EXCEPTION 'helix: source % not registered', p_source_id;
    END IF;
    -- Registered in this REPEATABLE READ or SERIALIZABLE transaction (0.4.0):
    -- its snapshot misses writes register_source waited for.
    IF ',' || coalesce(current_setting('helix.registered_sources', true), '') LIKE '%,' || p_source_id || ',%' THEN
        RAISE EXCEPTION 'helix: backfill source % after the transaction that registered it commits: this % transaction''s snapshot predates writes register_source waited for', p_source_id, upper(current_setting('transaction_isolation'))
            USING ERRCODE = 'object_not_in_prerequisite_state';
    END IF;
    SELECT c.oid INTO v_relid
    FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = v_source.schema_name AND c.relname = v_source.table_name AND c.relkind IN ('r', 'p');
    IF v_relid IS NULL OR NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_relid, 'SELECT') THEN
        RAISE EXCEPTION 'helix: insufficient privilege on source % to backfill it', p_source_id;
    END IF;
    PERFORM helix_ai._check_reads(v_relid);
    v_types := helix_ai._key_types(v_relid, v_source.key_columns);

    -- Where the walk is, with the registration's row version read in the
    -- same statement (the UPDATE at the end checks it).
    SELECT s.xmin, s.backfill_after INTO v_version, v_state FROM helix_ai.source s WHERE s.id = v_source.id;
    IF NOT coalesce(p_restart, false) AND v_state -> 'types' = to_jsonb(v_types) THEN
        IF v_state ? 'done' THEN
            RETURN 0;  -- the walk is done
        END IF;
        v_after := v_state -> 'key';
    END IF;

    -- One row by key (the key's canonical text read back as its type, in
    -- the fixed settings above), and the next rows in the primary key's
    -- order, from the start or after a key.
    v_lookup := helix_ai._row_lookup_sql(v_source, v_relid, v_types);
    SELECT format('SELECT helix_ai._row_key_jsonb($1, t) FROM %s AS t ORDER BY %s LIMIT $3',
                  v_relid::regclass, string_agg(format('t.%I', k.col), ', ' ORDER BY k.ord)),
           format('SELECT helix_ai._row_key_jsonb($1, t) FROM %s AS t WHERE ROW(%s) > ROW(%s) ORDER BY %s LIMIT $3',
                  v_relid::regclass, string_agg(format('t.%I', k.col), ', ' ORDER BY k.ord),
                  string_agg(format('($2 ->> %L)::%s', k.col, k.typ), ', ' ORDER BY k.ord),
                  string_agg(format('t.%I', k.col), ', ' ORDER BY k.ord))
    INTO v_first, v_next
    FROM unnest(v_source.key_columns, v_types) WITH ORDINALITY AS k(col, typ, ord);

    -- A window of at least 1000 rows at a time. Each row's value is looked
    -- up on its own, by the indexed text copy of the key: a join against all
    -- of the registration's values let the planner scan them once per row.
    v_window := greatest(v_batch, 1000);
    WHILE v_count < v_batch LOOP
        v_seen := 0;
        FOR v_key IN EXECUTE CASE WHEN v_after IS NULL THEN v_first ELSE v_next END
            USING v_source.key_columns, v_after, v_window
        LOOP
            v_seen := v_seen + 1;
            v_after := v_key;
            CONTINUE WHEN EXISTS (SELECT 1 FROM helix_ai.derived_value dv
                                  WHERE dv.source_id = v_source.id AND dv.source_key_text = v_key::text
                                    AND dv.status <> 'deleted');
            IF helix_ai._backfill_one(v_source, v_lookup, v_key) THEN
                v_count := v_count + 1;
                EXIT WHEN v_count >= v_batch;
            END IF;
        END LOOP;
        v_done := v_seen < v_window AND v_count < v_batch;
        EXIT WHEN v_done;
    END LOOP;
    -- Only if no one changed the registration meanwhile (its row version):
    -- a partition attached during this call started a new walk, which must
    -- not be lost. (An ATTACH with rows, which resets the walk, waits for a
    -- transaction that called backfill to end.)
    UPDATE helix_ai.source s
    SET backfill_after = CASE WHEN v_done THEN jsonb_build_object('done', true, 'types', to_jsonb(v_types))
                              ELSE jsonb_build_object('key', v_after, 'types', to_jsonb(v_types)) END
    WHERE s.id = v_source.id AND s.xmin = v_version;
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.backfill(bigint, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.backfill(bigint, integer, boolean) TO PUBLIC;

-- retry_failed (0.4.0): values that failed (their job was dead-lettered)
-- get a new job for their row as it is now, as request_refresh would: up to
-- p_batch per call, returning how many; call it until it returns 0. Each is
-- locked and checked again first. One that keeps a value from before goes
-- back to stale, else to pending. A value whose row helix cannot find
-- (hidden by row-level security, or its key no longer reads as stored) is
-- skipped with a NOTICE; any other error stops the call. The caller needs what request_refresh needs:
-- membership of the tenant and SELECT on the table.
CREATE OR REPLACE FUNCTION helix_ai.retry_failed(p_source_id bigint, p_batch integer DEFAULT 1000)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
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
    v_tenant     text;
BEGIN
    v_tenant := helix_ai._tenant();
    SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id AND tenant = v_tenant;
    IF v_source.id IS NULL THEN
        RAISE EXCEPTION 'helix: source % not registered', p_source_id;
    END IF;
    SELECT c.oid INTO v_relid
    FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = v_source.schema_name AND c.relname = v_source.table_name AND c.relkind IN ('r', 'p');
    IF v_relid IS NULL OR NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_relid, 'SELECT') THEN
        RAISE EXCEPTION 'helix: insufficient privilege on source % to retry its failed values', p_source_id;
    END IF;
    PERFORM helix_ai._check_reads(v_relid);
    v_lookup := helix_ai._row_lookup_sql(v_source, v_relid, helix_ai._key_types(v_relid, v_source.key_columns));

    FOR v_key IN
        SELECT dv.source_key FROM helix_ai.derived_value dv
        WHERE dv.source_id = v_source.id AND dv.status = 'failed'
        ORDER BY dv.source_key_text
    LOOP
        SELECT status, generation INTO v_status, v_generation FROM helix_ai.derived_value
        WHERE source_id = v_source.id AND source_key_text = v_key::text
        FOR UPDATE;
        CONTINUE WHEN NOT FOUND OR v_status <> 'failed';
        BEGIN
            EXECUTE v_lookup INTO v_digest, v_row_key USING v_source.key_columns, v_key;
        -- Only a key that no longer reads as its column's type: an error
        -- for the whole table (privileges, a policy, a serialization
        -- failure) stops the call rather than skip every value.
        EXCEPTION WHEN data_exception THEN
            RAISE NOTICE 'helix: failed value % of source % not retried: %', v_key, v_source.id, SQLERRM;
            CONTINUE;
        END;
        IF v_digest IS NULL OR v_row_key IS DISTINCT FROM v_key THEN
            RAISE NOTICE 'helix: failed value % of source % not retried: its row is not found', v_key, v_source.id;
            CONTINUE;
        END IF;
        UPDATE helix_ai.derived_value
        SET status = CASE WHEN value IS NULL THEN 'pending' ELSE 'stale' END::helix_ai.pseudo_column_status,
            source_digest = v_digest
        WHERE source_id = v_source.id AND source_key_text = v_key::text;
        PERFORM helix_ai._enqueue(v_source, v_key, v_digest, v_generation, true);
        v_count := v_count + 1;
        EXIT WHEN v_count >= v_batch;
    END LOOP;
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.retry_failed(bigint, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.retry_failed(bigint, integer) TO PUBLIC;
