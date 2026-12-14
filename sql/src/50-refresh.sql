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

-- backfill (0.2.0): queue existing rows of a registered table. A table's
-- rows from before register_source have no sidecar row and no job (0.1.0
-- queued nothing for them). Each call queues up to p_batch (1..100000)
-- rows that have no sidecar row yet, in key order, and returns how many:
-- call it until it returns 0. The same tenant and privilege checks as
-- request_refresh. Rows written meanwhile are queued by the capture
-- trigger and skipped here.
CREATE OR REPLACE FUNCTION helix_ai.backfill(p_source_id bigint, p_batch integer DEFAULT 1000)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_source     helix_ai.source%ROWTYPE;
    v_relid      oid;
    v_generation bigint;
    v_count      integer := 0;
    r            record;
    v_queued     jsonb[];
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
        RAISE EXCEPTION 'helix: insufficient privilege on source % to backfill it', p_source_id;
    END IF;
    PERFORM helix_ai._key_types(v_relid, v_source.key_columns);

    -- The keys already queued, read once: under derived_value's row-level
    -- security a key lookup cannot use the index (jsonb = is not
    -- leakproof), so probing it per table row would scan them all each time.
    SELECT coalesce(array_agg(source_key), '{}') INTO v_queued
    FROM helix_ai.derived_value WHERE source_id = v_source.id AND status <> 'deleted';

    -- Rows in key order (the primary key index) whose key is not queued,
    -- built with the same SQL key expression the <table>_ai view joins on
    -- (the <> ALL is hashed); key and digest only for the rows returned.
    -- ponytail: holds every queued key of the source in memory, and walks
    -- past the rows already queued; resume from the last key if needed.
    FOR r IN EXECUTE format(
        'SELECT helix_ai._row_key_jsonb($1, x.r) AS k, %s AS d
         FROM (SELECT t AS r FROM %I.%I AS t WHERE %s <> ALL ($2) ORDER BY %s LIMIT $3) AS x',
        helix_ai._digest_sql(v_source.key_columns, v_source.tracked_columns, v_relid, '(x.r)'),
        v_source.schema_name, v_source.table_name,
        helix_ai._source_key_expr(v_relid, v_source.key_columns, 't'),
        (SELECT string_agg(format('t.%I', c), ', ') FROM unnest(v_source.key_columns) AS c))
        USING v_source.key_columns, v_queued, least(greatest(coalesce(p_batch, 1000), 1), 100000)
    LOOP
        -- A row whose value was marked deleted (its partition detached,
        -- then attached again) comes back as a new incarnation, as on an
        -- INSERT. A writer may have queued the row since: skip it then.
        INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status, source_digest)
        VALUES (v_source.id, v_source.tenant, r.k, 'pending', r.d)
        ON CONFLICT (source_id, source_key) DO UPDATE
            SET status = 'pending', value = NULL, source_digest = EXCLUDED.source_digest,
                generation = helix_ai.derived_value.generation + 1
            WHERE helix_ai.derived_value.status = 'deleted'
        RETURNING generation INTO v_generation;
        IF FOUND THEN
            PERFORM helix_ai._enqueue(v_source, r.k, r.d, v_generation, false);
            v_count := v_count + 1;
        END IF;
    END LOOP;
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.backfill(bigint, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.backfill(bigint, integer) TO PUBLIC;
