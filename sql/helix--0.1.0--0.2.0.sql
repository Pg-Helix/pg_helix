-- complain if script is sourced in psql, rather than via ALTER EXTENSION
\echo Use "ALTER EXTENSION helix UPDATE TO '0.2.0'" to load this file. \quit

-- Upgrade 0.1.0 -> 0.2.0. Every change here must also be in helix--0.2.0.sql:
-- ci/upgrade-check.sh fails if an upgraded install's catalog differs from a
-- fresh 0.2.0 install's.

CREATE OR REPLACE FUNCTION helix_ai.version() RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE RETURN '0.2.0';

-- pg_helix#17: internal helpers, missed by 0.1.0's REVOKEs.
REVOKE ALL ON FUNCTION helix_ai._source_key_expr(name[], name) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._row_key_jsonb(name[], record) FROM PUBLIC;

-- Session-independent keys and digests (R1, R2, R4 of the 0.1.0 review).
-- Function definitions below are copied verbatim from helix--0.2.0.sql;
-- ci/upgrade-check.sh fails if they drift.

DROP FUNCTION helix_ai._source_key_expr(name[], name);

CREATE FUNCTION helix_ai._canon_text(anyelement)
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path = pg_catalog
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$ SELECT $1::text $$;

REVOKE ALL ON FUNCTION helix_ai._canon_text(anyelement) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai._canon_text(anyelement) TO PUBLIC;

CREATE FUNCTION helix_ai._row_digest(row_value record)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
BEGIN
    RETURN md5(row_value::text);
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._row_digest(record) FROM PUBLIC;

CREATE FUNCTION helix_ai._caller()
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog
AS $$ SELECT CASE WHEN current_setting('role') = 'none' THEN session_user::text ELSE current_setting('role') END $$;

REVOKE ALL ON FUNCTION helix_ai._caller() FROM PUBLIC;

CREATE FUNCTION helix_ai._key_types(p_relid oid, p_key_columns name[])
RETURNS text[]
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v_types     text[];
    v_supported boolean;
BEGIN
    WITH RECURSIVE base(col, ord, typ) AS (
        SELECT k.col, k.ord, a.atttypid
        FROM unnest(p_key_columns) WITH ORDINALITY AS k(col, ord)
        JOIN pg_attribute a ON a.attrelid = p_relid AND a.attname = k.col AND a.attnum > 0 AND NOT a.attisdropped
        UNION ALL
        SELECT b.col, b.ord, t.typbasetype
        FROM base b JOIN pg_type t ON t.oid = b.typ
        WHERE t.typtype = 'd'
    )
    SELECT array_agg(CASE b.typ WHEN 'bpchar'::regtype THEN 'pg_catalog.bpchar'
                                WHEN 'bpchar[]'::regtype THEN 'pg_catalog.bpchar[]'
                                WHEN 'bit'::regtype THEN 'pg_catalog.varbit'
                                WHEN 'bit[]'::regtype THEN 'pg_catalog.varbit[]'
                                ELSE b.typ::regtype::text END ORDER BY b.ord),
           bool_and(t.typtype IN ('b', 'e') AND (t.typelem = 0 OR e.typtype IN ('b', 'e')))
    INTO v_types, v_supported
    FROM base b
    JOIN pg_type t ON t.oid = b.typ
    LEFT JOIN pg_type e ON e.oid = t.typelem
    WHERE t.typtype <> 'd';

    IF coalesce(array_length(v_types, 1), 0) <> array_length(p_key_columns, 1) THEN
        RAISE EXCEPTION 'helix: a key column of % (%) no longer exists', p_relid::regclass, p_key_columns;
    END IF;
    IF NOT v_supported THEN
        RAISE EXCEPTION 'helix: the key of % (%) has an unsupported type: a key column must be a base or enum type, or an array of one (a domain counts as its base type)',
            p_relid::regclass, p_key_columns;
    END IF;
    RETURN v_types;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._key_types(oid, name[]) FROM PUBLIC;

CREATE FUNCTION helix_ai._check_key(p_key_columns name[], p_key jsonb)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
AS $$
BEGIN
    IF p_key IS NULL OR jsonb_typeof(p_key) <> 'object' THEN
        RAISE EXCEPTION 'helix: source key % must be a JSON object with exactly the key columns %', p_key, p_key_columns;
    END IF;
    IF (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(p_key) AS k)
       IS DISTINCT FROM (SELECT array_agg(c::text ORDER BY c::text) FROM unnest(p_key_columns) AS c) THEN
        RAISE EXCEPTION 'helix: source key % must be a JSON object with exactly the key columns %', p_key, p_key_columns;
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._check_key(name[], jsonb) FROM PUBLIC;

CREATE FUNCTION helix_ai._source_key_expr(p_relid oid, key_columns name[], alias name)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog
AS $$
    SELECT 'jsonb_build_object(' || string_agg(
        CASE WHEN k.typ IN ('smallint', 'integer', 'bigint', 'numeric', 'text', 'character varying', 'pg_catalog.bpchar',
                            'name', 'uuid', 'boolean', 'oid')
             THEN format('%L, (%I.%I)::text', k.col, alias, k.col)
             ELSE format('%L, helix_ai._canon_text(%I.%I)', k.col, alias, k.col)
        END, ', ' ORDER BY k.ord) || ')'
    FROM unnest(key_columns, helix_ai._key_types(p_relid, key_columns)) WITH ORDINALITY AS k(col, typ, ord);
$$;

REVOKE ALL ON FUNCTION helix_ai._source_key_expr(oid, name[], name) FROM PUBLIC;

CREATE FUNCTION helix_ai._canon_key(p_relid oid, p_key_columns name[], p_key jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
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

CREATE OR REPLACE FUNCTION helix_ai._create_enriched_view(p_source_id bigint)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai
AS $$
DECLARE
    v_source helix_ai.source%ROWTYPE;
BEGIN
    SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id;

    -- Plain CREATE, never CREATE OR REPLACE: this view joins one fixed
    -- source_id, and register_source only calls this for a table's FIRST
    -- binding in a tenant. Replacing it would silently repoint existing
    -- readers at another binding (or another tenant's, whose rows RLS
    -- hides, turning every ai_value NULL). A later binding for the same
    -- table (e.g. a revision cutover) is read from helix_ai.derived_value
    -- by its own source_id. A second tenant registering the same table
    -- fails here with "relation already exists", loudly.
    EXECUTE format(
        'CREATE VIEW %I.%I WITH (security_invoker = true) AS
         SELECT src.*, dv.value AS ai_value, dv.status AS ai_status, dv.generated_at AS ai_generated_at
         FROM %I.%I AS src
         LEFT JOIN helix_ai.derived_value dv
           ON dv.source_id = %L AND %s',
        v_source.schema_name, v_source.table_name || '_ai',
        v_source.schema_name, v_source.table_name,
        p_source_id,
        helix_ai._source_key_expr(format('%I.%I', v_source.schema_name, v_source.table_name)::regclass, v_source.key_columns, 'src') || ' = dv.source_key'
    );

    -- A newly created object's privileges are private to its owner
    -- (helix_owner, since this function is SECURITY DEFINER) until
    -- granted -- without this, "a plain SELECT against the resulting
    -- enriched view reads the stored sidecar value" (the whole point of
    -- register_source being PUBLIC-executable) is false for every real
    -- caller, since none of them are helix_owner. Safe to grant broadly:
    -- security_invoker means the real access control is still the
    -- querying role's own privilege on the base table and
    -- helix_ai.derived_value (RLS'd), exactly like register_source itself
    -- being PUBLIC-executable doesn't bypass has_table_privilege.
    EXECUTE format('GRANT SELECT ON %I.%I TO PUBLIC', v_source.schema_name, v_source.table_name || '_ai');
END;
$$;

CREATE OR REPLACE FUNCTION helix_ai._row_key_jsonb(key_columns name[], row_value record)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog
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

CREATE OR REPLACE FUNCTION helix_ai._capture_change() RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_source     helix_ai.source%ROWTYPE;
    r            record;
    v_schema     name;
    v_table      name;
    v_old_key    jsonb;
    v_new_key    jsonb;
    v_digest     text;
    v_generation bigint;
BEGIN
    -- On a partitioned table this trigger is a clone on the leaf partition
    -- the row is in, so TG_RELID is that partition: the registration is on
    -- one of its ancestors (pg_partition_ancestors returns nothing for a
    -- table that is not in a partition tree, hence the TG_RELID arm).
    FOR r IN
        SELECT s AS src, c.oid AS relid
        FROM helix_ai.source s
        JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
        JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = s.table_name
        WHERE c.oid = TG_RELID OR c.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(TG_RELID))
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

        IF r.relid = TG_RELID THEN
            v_digest := helix_ai._row_digest(NEW);
        ELSE
            -- The digest is of the row as the registered table returns it
            -- (what request_refresh and get_job_input read): a partition's
            -- columns can be in another order, so NEW's own text differs.
            -- ponytail: catalog read + EXECUTE per row per registration on
            -- partitioned tables; cache the column list if bulk loads need it.
            EXECUTE format('SELECT helix_ai._row_digest(ROW(%s)::%s)',
                (SELECT string_agg(format('($1).%I', a.attname), ', ' ORDER BY a.attnum)
                 FROM pg_catalog.pg_attribute a
                 WHERE a.attrelid = r.relid AND a.attnum > 0 AND NOT a.attisdropped),
                r.relid::regclass)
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
                        CASE WHEN helix_ai.derived_value.status = 'ready' THEN 'stale'::helix_ai.pseudo_column_status ELSE 'pending'::helix_ai.pseudo_column_status END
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
        -- A row already 'pending' with the same digest/generation can still
        -- pick up a second job here (no dedup against outstanding jobs) --
        -- acceptable per RFC-0003's "duplicate delivery is harmless", which
        -- publish_result's CAS makes true rather than this trying to
        -- prevent duplicates from existing in the first place.
        IF NOT EXISTS (
            SELECT 1 FROM helix_ai.derived_value
            WHERE source_id = v_source.id AND source_key = v_new_key
              AND status = 'ready' AND source_digest = v_digest AND generation = v_generation
        ) THEN
            INSERT INTO helix_ai.job (tenant, source_id, source_key, source_digest, source_generation, target_model, pipeline_version)
            VALUES (v_source.tenant, v_source.id, v_new_key, v_digest, v_generation, v_source.model_id || ':' || v_source.model_revision, v_source.pipeline_version);
        END IF;
    END LOOP;

    -- This trigger exists only on registered tables, so seeing no
    -- registration means row-level security hid it: helix.tenant is unset
    -- or names another tenant. Fail the write rather than lose the change.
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

CREATE OR REPLACE FUNCTION helix_ai.register_source(
    p_schema           name,
    p_table            name,
    p_model_id         text,
    p_model_revision   text,
    p_pipeline_version text,
    p_dims             integer DEFAULT NULL,
    p_metric           text DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai
AS $$
DECLARE
    v_tenant      text;
    v_relid       oid;
    v_key_columns name[];
    v_id          bigint;
    v_existing    helix_ai.source%ROWTYPE;
    v_part        regclass;
BEGIN
    v_tenant := current_setting('helix.tenant', true);
    IF v_tenant IS NULL OR v_tenant = '' THEN
        RAISE EXCEPTION 'helix: helix.tenant is not set for this session; register_source needs a tenant context';
    END IF;

    SELECT c.oid INTO v_relid
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = p_schema AND c.relname = p_table AND c.relkind IN ('r', 'p');

    IF v_relid IS NULL THEN
        RAISE EXCEPTION 'helix: relation %.% not found', p_schema, p_table;
    END IF;

    -- ADR-0006 decision 2 (helix-atlas): register_source stays
    -- PUBLIC-executable, but a caller may only ask it to create a trigger
    -- and enriched view on a table the caller could already create a
    -- trigger on themselves -- otherwise this SECURITY DEFINER function
    -- would let any role attach a trigger to, and create a derived view
    -- over, any table in the database regardless of ownership.
    IF NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_relid, 'TRIGGER') THEN
        RAISE EXCEPTION 'helix: insufficient privilege on %.% to register it (TRIGGER privilege required)', p_schema, p_table;
    END IF;

    -- Register a partitioned table, not its partitions: the capture trigger
    -- is cloned onto every partition. A partition registered directly in
    -- 0.1.0 stays usable.
    IF (SELECT relispartition FROM pg_catalog.pg_class WHERE oid = v_relid)
       AND NOT EXISTS (SELECT 1 FROM helix_ai.source WHERE schema_name = p_schema AND table_name = p_table) THEN
        RAISE EXCEPTION 'helix: %.% is a partition; register its partitioned table instead', p_schema, p_table;
    END IF;
    -- Such a partition has its own capture trigger, which the parent's
    -- could not be cloned over.
    SELECT t.relid::regclass INTO v_part
    FROM pg_catalog.pg_partition_tree(v_relid) t
    JOIN pg_catalog.pg_trigger g ON g.tgrelid = t.relid
    WHERE t.level > 0 AND g.tgname = 'helix_ai_capture' AND g.tgparentid = 0
    LIMIT 1;
    IF v_part IS NOT NULL THEN
        RAISE EXCEPTION 'helix: partition % of %.% is registered on its own; keep using that registration', v_part, p_schema, p_table
            USING HINT = format('If it is no longer registered, DROP TRIGGER helix_ai_capture ON %s and helix_ai_no_truncate on it.', v_part);
    END IF;

    SELECT array_agg(a.attname ORDER BY k.ord) INTO v_key_columns
    FROM pg_catalog.pg_constraint con
    JOIN pg_catalog.unnest(con.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
    JOIN pg_catalog.pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.attnum
    WHERE con.conrelid = v_relid AND con.contype = 'p';

    IF v_key_columns IS NULL OR array_length(v_key_columns, 1) = 0 THEN
        RAISE EXCEPTION 'helix: table %.% has no primary key; register_source requires a stable row key', p_schema, p_table;
    END IF;
    PERFORM helix_ai._key_types(v_relid, v_key_columns);

    -- Idempotent under a concurrent duplicate call for the exact same
    -- binding: ON CONFLICT DO NOTHING + a fallback SELECT, rather than
    -- letting the unique_violation propagate. A caller that catches that
    -- error and immediately re-queries in the SAME transaction would hit
    -- "current transaction is aborted" instead of finding the row --
    -- fixed here, once, for every caller, rather than requiring a
    -- SAVEPOINT in each one.
    INSERT INTO helix_ai.source (tenant, schema_name, table_name, key_columns, model_id, model_revision, dims, metric, pipeline_version)
    VALUES (v_tenant, p_schema, p_table, v_key_columns, p_model_id, p_model_revision, p_dims, p_metric, p_pipeline_version)
    ON CONFLICT (tenant, schema_name, table_name, model_id, model_revision, pipeline_version) DO NOTHING
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
        -- Same binding already registered: return it, but only if the
        -- call agrees with what is stored. A repeat call with different
        -- dims/metric (or a changed primary key) must not silently get
        -- the old binding back.
        SELECT * INTO v_existing FROM helix_ai.source
        WHERE tenant = v_tenant AND schema_name = p_schema AND table_name = p_table
          AND model_id = p_model_id AND model_revision = p_model_revision AND pipeline_version = p_pipeline_version;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'helix: register_source for %.% conflicted with an existing binding that is not visible; retry', p_schema, p_table;
        END IF;
        IF (v_existing.dims, v_existing.metric, v_existing.key_columns) IS DISTINCT FROM (p_dims, p_metric, v_key_columns) THEN
            RAISE EXCEPTION 'helix: %.% is already registered for this model/revision/pipeline with different dims, metric or key columns',
                p_schema, p_table;
        END IF;
        v_id := v_existing.id;
    ELSIF NOT EXISTS (SELECT 1 FROM helix_ai.source
                      WHERE tenant = v_tenant AND schema_name = p_schema AND table_name = p_table AND id <> v_id) THEN
        -- First binding for this table in this tenant: it owns <table>_ai.
        PERFORM helix_ai._create_enriched_view(v_id);
    END IF;

    PERFORM helix_ai._ensure_capture_trigger(p_schema, p_table);

    RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION helix_ai._ensure_capture_trigger(p_schema name, p_table name)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai
AS $$
DECLARE
    v_part regclass;
BEGIN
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
    -- partition fires only that partition's own. Partitions attached after
    -- this call get one when register_source is called again.
    FOR v_part IN
        SELECT t.relid FROM pg_catalog.pg_partition_tree(format('%I.%I', p_schema, p_table)::regclass) t
        JOIN pg_catalog.pg_class c ON c.oid = t.relid
        WHERE t.level > 0 AND c.relkind IN ('r', 'p')
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger g WHERE g.tgrelid = t.relid AND g.tgname = 'helix_ai_no_truncate')
    LOOP
        -- Only on partitions the caller could add a trigger to themselves.
        IF NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_part, 'TRIGGER') THEN
            RAISE WARNING 'helix: TRUNCATE on partition % is not refused: % has no TRIGGER privilege on it', v_part, helix_ai._caller();
            CONTINUE;
        END IF;
        BEGIN
            EXECUTE format('CREATE TRIGGER helix_ai_no_truncate BEFORE TRUNCATE ON %s
                 FOR EACH STATEMENT EXECUTE FUNCTION helix_ai._reject_truncate()', v_part);
        EXCEPTION WHEN insufficient_privilege THEN
            RAISE WARNING 'helix: TRUNCATE on partition % is not refused: %', v_part, SQLERRM
                USING HINT = 'Grant helix_owner TRIGGER on the partition and USAGE on its schema, then call register_source again.';
        END;
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION helix_ai.request_refresh(p_source_id bigint, p_source_key jsonb)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai
AS $$
DECLARE
    v_source     helix_ai.source%ROWTYPE;
    v_relid      oid;
    v_key        jsonb;
    v_digest     text;
    v_generation bigint;
    v_job_id     uuid;
    v_col        name;
    v_conds      text[] := '{}';
    v_lookup     text;
    v_lookup_key jsonb;
    v_status     helix_ai.pseudo_column_status;
BEGIN
    SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id;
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

    v_lookup := format('SELECT helix_ai._row_digest(t), helix_ai._row_key_jsonb($1, t) FROM %I.%I AS t WHERE %s',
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
            WHERE source_id = p_source_id AND source_key = v_key AND status = 'deleted'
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
    WHERE source_id = v_source.id AND source_key = v_key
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
    WHERE source_id = v_source.id AND source_key = v_key
    RETURNING generation INTO v_generation;

    INSERT INTO helix_ai.job (tenant, source_id, source_key, source_digest, source_generation, target_model, pipeline_version)
    VALUES (v_source.tenant, v_source.id, v_key, v_digest, v_generation, v_source.model_id || ':' || v_source.model_revision, v_source.pipeline_version)
    RETURNING job_id INTO v_job_id;

    RETURN v_job_id;
END;
$$;

CREATE OR REPLACE FUNCTION helix_ai.get_job_input(p_job_id uuid, p_lease_epoch integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_job        helix_ai.job%ROWTYPE;
    v_source     helix_ai.source%ROWTYPE;
    v_dv_status  helix_ai.pseudo_column_status;
    v_generation bigint;
    v_col        name;
    v_conds      text[] := '{}';
    v_input      jsonb;
    v_digest     text;
BEGIN
    -- Job ids are random (gen_random_uuid()); deliberately not interpolated
    -- into these messages, same as publish_result's own errors -- a
    -- message that echoed it could never match a fixed expected-output
    -- fixture across runs.
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id;
    IF p_lease_epoch IS NULL OR p_lease_epoch <= 0
       OR v_job.job_id IS NULL OR v_job.completed_at IS NOT NULL OR v_job.dead_letter
       OR v_job.lease_epoch = 0 OR v_job.lease_epoch <> p_lease_epoch THEN
        RAISE EXCEPTION 'helix: lease_invalid: job is not currently leased at epoch %', p_lease_epoch;
    END IF;

    PERFORM set_config('helix.tenant', v_job.tenant, true);

    -- Lock the sidecar row for this key so a concurrent delete/reinsert
    -- (which tombstones, then reactivates with a bumped generation) can't
    -- commit between this check and the base-table read below.
    SELECT status, generation INTO v_dv_status, v_generation
    FROM helix_ai.derived_value
    WHERE source_id = v_job.source_id AND source_key = v_job.source_key
    FOR SHARE;

    IF v_dv_status IS NULL OR v_dv_status = 'deleted' OR v_generation <> v_job.source_generation THEN
        RAISE EXCEPTION 'helix: stale_source: this job''s source row has changed since it was issued';
    END IF;

    SELECT * INTO v_source FROM helix_ai.source WHERE id = v_job.source_id;
    PERFORM helix_ai._key_types(format('%I.%I', v_source.schema_name, v_source.table_name)::regclass, v_source.key_columns);

    FOREACH v_col IN ARRAY v_source.key_columns LOOP
        v_conds := v_conds || format('%I = %L', v_col, v_job.source_key ->> v_col);
    END LOOP;

    EXECUTE format('SELECT to_jsonb(t), helix_ai._row_digest(t) FROM %I.%I AS t WHERE %s',
        v_source.schema_name, v_source.table_name, array_to_string(v_conds, ' AND '))
    INTO v_input, v_digest;

    -- Defense in depth beyond the generation check above: an in-place
    -- UPDATE that doesn't change the key or go through a delete bumps no
    -- generation, but does change the digest -- the same staleness
    -- publish_result's CAS already rejects at write time, checked here
    -- too so a read can't hand out content a write could never have
    -- published against this job.
    IF v_input IS NULL OR v_digest IS DISTINCT FROM v_job.source_digest THEN
        RAISE EXCEPTION 'helix: stale_source: this job''s source row has changed since it was issued';
    END IF;

    IF pg_column_size(v_input) > 1048576 THEN
        RAISE EXCEPTION 'helix: input_too_large: source row for this job exceeds the 1 MiB bound';
    END IF;

    RETURN v_input;
END;
$$;

-- Data: re-encode every stored key and digest canonically. 0.1.0 built
-- them in whatever session settings the writer happened to have, and
-- request_refresh stored the caller's own jsonb, so one row could have
-- several keys and its digest could match no current reader. Runs once,
-- as the superuser running ALTER EXTENSION (row-level security does not
-- apply), under the canonical settings.
--   - Writes are stopped first: SHARE locks on every registered table
--     (waits for writers already in flight), then EXCLUSIVE locks on
--     helix_ai's tables. Run the upgrade when registered tables are quiet;
--     an application transaction holding locks in another order can make
--     it fail with a deadlock, and it can simply be run again.
--   - Each stored key is read as its columns' base types (no domain CHECK
--     runs) and looked up in the table by equality, so it lands on the
--     row it names, under that row's own canonical key. A value is only
--     read if its text cannot mean something else: a type whose text never
--     depends on settings (integers, text, uuid, ...), a timestamptz in
--     ISO form (its offset makes it exact), or text that prints back
--     exactly as stored under the canonical settings. Anything else (a
--     date written as 01/02/2026 under another DateStyle, a float written
--     with fewer digits) is ambiguous, and guessing could attach a value
--     to another row.
--   - Keys that land on the same key are merged: the best status wins
--     (ready > stale > pending > failed > deleted), with the group's
--     highest generation; a 'ready' value merged with a pending, stale or
--     failed change becomes 'stale', so the change is processed.
--   - A key with no row becomes 'deleted' (value cleared); a live key gets
--     the row's canonical digest; 'deleted' with a live row becomes
--     'pending' with a new generation, as on any reactivation.
--   - A key that cannot be read is removed. If any key that held anything
--     but a tombstone ends up with no row (unreadable, or its row is gone),
--     every row of that table with no stored value is queued (WARNING).
--   - A source whose table is gone, is no longer a table or lost a key
--     column is left as it is (WARNING). A source whose key type 0.2.0
--     does not support (see _key_types) stops the upgrade with a HINT.
--   - Open jobs were issued against old keys and digests and can never
--     publish: they are closed, and one new job is queued per pending or
--     stale row.
--   - Each <table>_ai view is re-pointed at the canonical join, keeping
--     its owner, grants and dependent objects. Its binding is read from
--     the view itself.
CREATE FUNCTION helix_ai._upgrade_0_2_0() RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    s        helix_ai.source%ROWTYPE;
    r        record;
    v_relid  oid;
    v_types  text[];
    v_valid  text;
    v_canon  text;
    v_conds  text;
    v_lost   boolean;
    v_queued bigint;
    v_view   regclass;
    v_def    text;
    v_id     bigint;
    v_sql    text;
    v_ok     bigint[] := '{}';
BEGIN
    -- Which sources can be migrated; lock their tables before helix_ai's.
    FOR s IN SELECT * FROM helix_ai.source ORDER BY id LOOP
        SELECT c.oid INTO v_relid
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = s.schema_name AND c.relname = s.table_name AND c.relkind IN ('r', 'p');
        IF v_relid IS NULL THEN
            RAISE WARNING 'helix upgrade: source % (%.%) left as it is: the table no longer exists', s.id, s.schema_name, s.table_name;
            CONTINUE;
        END IF;
        IF (SELECT count(*) FROM unnest(s.key_columns) AS k(col)
            JOIN pg_attribute a ON a.attrelid = v_relid AND a.attname = k.col AND a.attnum > 0 AND NOT a.attisdropped)
           <> array_length(s.key_columns, 1) THEN
            RAISE WARNING 'helix upgrade: source % (%.%) left as it is: a key column (%) no longer exists', s.id, s.schema_name, s.table_name, s.key_columns;
            CONTINUE;
        END IF;
        -- An unsupported key type would leave a registration whose every
        -- job fails in 0.2.0, so stop instead.
        BEGIN
            PERFORM helix_ai._key_types(v_relid, s.key_columns);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'helix upgrade: source % (%.%): %', s.id, s.schema_name, s.table_name, SQLERRM
                USING HINT = 'Remove that registration before upgrading: DROP VIEW <table>_ai (if it belongs to it), DROP TRIGGER helix_ai_capture and helix_ai_no_truncate on the table if no other registration uses it, and DELETE FROM helix_ai.source WHERE id = <id> (as a superuser).';
        END;
        EXECUTE format('LOCK TABLE %s IN SHARE MODE', v_relid::regclass);
        v_ok := v_ok || s.id;
    END LOOP;
    LOCK TABLE helix_ai.source, helix_ai.derived_value, helix_ai.job IN EXCLUSIVE MODE;

    FOR s IN SELECT * FROM helix_ai.source WHERE id = ANY (v_ok) ORDER BY id LOOP
        v_relid := format('%I.%I', s.schema_name, s.table_name)::regclass;
        v_types := helix_ai._key_types(v_relid, s.key_columns);
        SELECT string_agg(format('CASE WHEN pg_input_is_valid(dv.source_key ->> %1$L, %2$L) THEN %3$s ELSE false END', k.col, k.typ,
                   CASE WHEN k.typ IN ('smallint', 'integer', 'bigint', 'numeric', 'text', 'character varying', 'pg_catalog.bpchar',
                                       'name', 'uuid', 'boolean', 'oid')
                        THEN 'true'
                        WHEN k.typ = 'timestamp with time zone'
                        THEN format('(dv.source_key ->> %1$L ~ ''^[0-9]{4,}-'' OR dv.source_key ->> %1$L IN (''infinity'', ''-infinity''))', k.col)
                        ELSE format('((dv.source_key ->> %1$L)::%2$s)::text = dv.source_key ->> %1$L', k.col, k.typ)
                   END),
                   ' AND ' ORDER BY k.ord),
               'jsonb_build_object(' || string_agg(format('%L, ((dv.source_key ->> %L)::%s)::text', k.col, k.col, k.typ), ', ' ORDER BY k.ord) || ')',
               string_agg(format('t.%I = ((m.new_key ->> %L)::%s)', k.col, k.col, k.typ), ' AND ' ORDER BY k.ord)
        INTO v_valid, v_canon, v_conds
        FROM unnest(s.key_columns, v_types) WITH ORDINALITY AS k(col, typ, ord);

        -- rn > 1 rows come first, so a duplicate is deleted before the
        -- group's kept row takes over the group's key.
        v_lost := false;
        FOR r IN EXECUTE format(
            'WITH m AS (
                 SELECT dv.source_key AS old_key, dv.status, dv.generation,
                        CASE WHEN %s THEN %s END AS new_key
                 FROM helix_ai.derived_value dv WHERE dv.source_id = $1)
             SELECT m.old_key, m.new_key, m.status, cur.k AS row_key, cur.d AS cur_digest, cur.k IS NOT NULL AS live,
                    row_number() OVER w AS rn, max(m.generation) OVER w AS max_gen,
                    bool_or(m.status IN (''pending'', ''stale'', ''failed'')) OVER w AS group_open
             FROM m
             LEFT JOIN LATERAL (
                 SELECT helix_ai._row_key_jsonb($2, t) AS k, helix_ai._row_digest(t) AS d
                 FROM %I.%I AS t WHERE m.new_key IS NOT NULL AND %s) AS cur ON true
             WINDOW w AS (PARTITION BY coalesce(cur.k, m.new_key, m.old_key)
                          ORDER BY CASE m.status WHEN ''ready'' THEN 1 WHEN ''stale'' THEN 2 WHEN ''pending'' THEN 3
                                                 WHEN ''failed'' THEN 4 ELSE 5 END, m.old_key::text
                          ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
             ORDER BY rn DESC',
            v_valid, v_canon, s.schema_name, s.table_name, v_conds)
        USING s.id, s.key_columns
        LOOP
            -- A stored value whose key no longer finds a row is either a
            -- row that is really gone or a key that was misread; the two
            -- cannot be told apart, so the table's rows without a value
            -- are queued below.
            v_lost := v_lost OR (NOT r.live AND r.status <> 'deleted');
            IF r.rn > 1 OR r.new_key IS NULL THEN
                DELETE FROM helix_ai.derived_value WHERE source_id = s.id AND source_key = r.old_key;
            ELSE
                UPDATE helix_ai.derived_value
                SET source_key    = coalesce(r.row_key, r.new_key),
                    status        = CASE WHEN NOT r.live THEN 'deleted'
                                         WHEN r.status = 'deleted' THEN 'pending'
                                         WHEN r.status = 'ready' AND r.group_open THEN 'stale'
                                         ELSE r.status END,
                    value         = CASE WHEN r.live THEN value END,
                    source_digest = CASE WHEN r.live THEN r.cur_digest END,
                    generated_at  = CASE WHEN r.live THEN generated_at ELSE now() END,
                    generation    = CASE WHEN r.live AND r.status = 'deleted' THEN r.max_gen + 1 ELSE r.max_gen END
                WHERE source_id = s.id AND source_key = r.old_key;
            END IF;
        END LOOP;

        IF v_lost THEN
            EXECUTE format(
                'INSERT INTO helix_ai.derived_value (source_id, tenant, source_key, status, source_digest)
                 SELECT $1, $3, helix_ai._row_key_jsonb($2, t), ''pending'', helix_ai._row_digest(t) FROM %I.%I AS t
                 ON CONFLICT (source_id, source_key) DO NOTHING',
                s.schema_name, s.table_name)
            USING s.id, s.key_columns, s.tenant;
            GET DIAGNOSTICS v_queued = ROW_COUNT;
            IF v_queued > 0 THEN
                RAISE WARNING 'helix upgrade: source % (%.%): some stored values no longer match a row, so % row(s) with no stored value were queued',
                    s.id, s.schema_name, s.table_name, v_queued;
            END IF;
        END IF;

        -- 0.2.0 also guards TRUNCATE on each partition.
        PERFORM helix_ai._ensure_capture_trigger(s.schema_name, s.table_name);

        UPDATE helix_ai.job SET completed_at = now()
        WHERE source_id = s.id AND completed_at IS NULL AND NOT dead_letter;

        INSERT INTO helix_ai.job (tenant, source_id, source_key, source_digest, source_generation, target_model, pipeline_version)
        SELECT s.tenant, s.id, dv.source_key, dv.source_digest, dv.generation, s.model_id || ':' || s.model_revision, s.pipeline_version
        FROM helix_ai.derived_value dv
        WHERE dv.source_id = s.id AND dv.status IN ('pending', 'stale')
        ORDER BY dv.source_key;
    END LOOP;

    -- Views: not extension members, and an extension script may not CREATE
    -- OR REPLACE a non-member, so each one joins the extension just long
    -- enough to be replaced. The binding a view shows is the source_id in
    -- its own join, as _create_enriched_view wrote it.
    FOR s IN SELECT DISTINCT ON (schema_name, table_name) * FROM helix_ai.source WHERE id = ANY (v_ok)
             ORDER BY schema_name, table_name, id LOOP
        v_view := to_regclass(format('%I.%I', s.schema_name, s.table_name || '_ai'));
        CONTINUE WHEN v_view IS NULL;
        v_def := pg_get_viewdef(v_view);
        v_id := (regexp_match(v_def, 'dv\.source_id = ''(\d+)''::bigint'))[1]::bigint;
        IF v_id IS NULL OR NOT v_id = ANY (v_ok) THEN
            RAISE WARNING 'helix upgrade: view % left as it is: its binding (%) is not a migrated source', v_view, v_id;
            CONTINUE;
        END IF;
        SELECT * INTO s FROM helix_ai.source WHERE id = v_id;
        v_sql := format(
            'CREATE OR REPLACE VIEW %I.%I WITH (security_invoker = true) AS
             SELECT src.*, dv.value AS ai_value, dv.status AS ai_status, dv.generated_at AS ai_generated_at
             FROM %I.%I AS src
             LEFT JOIN helix_ai.derived_value dv
               ON dv.source_id = %L AND %s',
            s.schema_name, s.table_name || '_ai',
            s.schema_name, s.table_name,
            s.id,
            helix_ai._source_key_expr(format('%I.%I', s.schema_name, s.table_name)::regclass, s.key_columns, 'src') || ' = dv.source_key');
        BEGIN
            EXECUTE format('ALTER EXTENSION helix ADD VIEW %s', v_view);
            EXECUTE v_sql;
            EXECUTE format('ALTER EXTENSION helix DROP VIEW %s', v_view);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'helix upgrade: could not update view %: %', v_view, SQLERRM
                USING HINT = 'If the table''s columns changed since it was registered, CREATE OR REPLACE cannot keep the view''s column order. Recreate the view by hand with the same definition and the join helix_ai._source_key_expr now builds, then run the upgrade again.';
        END;
    END LOOP;
END;
$$;

SELECT helix_ai._upgrade_0_2_0();
DROP FUNCTION helix_ai._upgrade_0_2_0();
