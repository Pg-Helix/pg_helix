-- _key_types: for each key column, the type to parse a key value as when
-- it must be parsed explicitly. A domain is replaced by its base type, so
-- the domain's CHECK constraints (which can call any function) never run
-- inside helix's own functions; for the same reason a key type must then
-- be a base or enum type, or an array of one (no array of a domain, no
-- composite or range type). No typmod is applied, so a too-long value fails
-- to match instead of being silently cut short: character and bit (and
-- their arrays) are spelled bpchar and varbit, because a bare `character`
-- or `bit` means length 1. Raises if a key column no longer exists (renamed or dropped
-- after registration) or has an unsupported type.
CREATE OR REPLACE FUNCTION helix_ai._key_types(p_relid oid, p_key_columns name[])
RETURNS text[]
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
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

-- _check_key: a caller-supplied key must be a JSON object with exactly the
-- table's key columns.
CREATE OR REPLACE FUNCTION helix_ai._check_key(p_key_columns name[], p_key jsonb)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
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

-- _table_problem (0.3.1): what makes table p_relid, registered with key
-- p_key and tracked columns p_tracked (NULL: the whole row), unfit for
-- capture, or NULL:
--   a table inheriting from it (INHERITS, not a partition): its rows are
--     read as the table's, but its writes fire no trigger of the table's;
--   a covered virtual generated column (PostgreSQL 18): a row trigger's NEW
--     does not hold it, so the trigger's digest never matches a read's;
--   a covered column of a reg* type (regclass, ...): its text names a
--     catalog object, so renaming that object changes the row's text with
--     no write.
CREATE OR REPLACE FUNCTION helix_ai._table_problem(p_relid oid, p_key name[], p_tracked name[])
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(
        (SELECT format('table %s inherits from it: its rows would be read as this table''s, but changes to them are not captured', c.oid::regclass)
         FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
         WHERE i.inhparent = p_relid AND NOT c.relispartition
         ORDER BY c.oid LIMIT 1),
        (SELECT format('column %I is a virtual generated column, which a row trigger does not see; leave it out with p_columns', a.attname)
         FROM pg_attribute a
         WHERE a.attrelid = p_relid AND a.attnum > 0 AND NOT a.attisdropped AND a.attgenerated = 'v'
           AND (p_tracked IS NULL OR a.attname = ANY (p_key || p_tracked))
         ORDER BY a.attnum LIMIT 1),
        (SELECT format('column %I holds a %s, whose text changes when the object it names is renamed; leave it out with p_columns', a.attname, tp.typ::regtype)
         FROM pg_attribute a, helix_ai._type_paths(a.atttypid) AS tp
         WHERE a.attrelid = p_relid AND a.attnum > 0 AND NOT a.attisdropped
           AND (p_tracked IS NULL OR a.attname = ANY (p_key || p_tracked))
           AND tp.typ IN ('regclass'::regtype, 'regtype'::regtype, 'regproc'::regtype, 'regprocedure'::regtype,
                          'regoper'::regtype, 'regoperator'::regtype, 'regnamespace'::regtype, 'regrole'::regtype,
                          'regconfig'::regtype, 'regdictionary'::regtype, 'regcollation'::regtype)
         ORDER BY a.attnum LIMIT 1))
$$;

REVOKE ALL ON FUNCTION helix_ai._table_problem(oid, name[], name[]) FROM PUBLIC;

-- _source_key_expr builds the SQL text of the jsonb object expression the
-- enriched view joins on, from the FROM-clause alias it reads columns from
-- (e.g. "src"). It must produce the same text _row_key_jsonb does. Key
-- types whose text never depends on session settings (integers, text,
-- uuid, ...) are cast directly, which keeps the join cheap; any other type
-- goes through _canon_text. Every identifier goes through format('%I').
CREATE OR REPLACE FUNCTION helix_ai._source_key_expr(p_relid oid, key_columns name[], alias name)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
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

-- _create_enriched_view builds <schema>.<table>_ai: every column of the
-- registered table, plus ai_value/ai_status/ai_generated_at from the one
-- sidecar row matching this registration's source_id and row key, and
-- ai_ready_value (0.4.0): ai_value when ai_status is 'ready', else NULL. A plain
-- SELECT against it only ever reads the stored sidecar value -- it does not
-- call a model or trigger processing (see RFC-0003; refresh is request_refresh,
-- added in K3). security_invoker so the view enforces the querying role's own
-- grants/RLS on both the base table and helix_ai.derived_value, not the
-- view owner's.
CREATE OR REPLACE FUNCTION helix_ai._create_enriched_view(p_source_id bigint)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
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
    -- by its own source_id. register_source refuses a second tenant
    -- registering the same table before it gets here.
    -- The key's text is computed in its own subquery (OFFSET 0 keeps it
    -- there) so the join compares two text columns: text = is leakproof,
    -- so under derived_value's row-level security a lookup of one row can
    -- still use derived_value_key_text_idx (0.2.0).
    EXECUTE format(
        'CREATE VIEW %I.%I WITH (security_invoker = true) AS
         SELECT src.*, dv.value AS ai_value, dv.status AS ai_status, dv.generated_at AS ai_generated_at,
                CASE WHEN dv.status = ''ready'' THEN dv.value END AS ai_ready_value
         FROM %I.%I AS src
         CROSS JOIN LATERAL (SELECT (%s)::text AS key OFFSET 0) AS k
         LEFT JOIN helix_ai.derived_value dv
           ON dv.source_id = %L AND dv.source_key_text = k.key',
        v_source.schema_name, v_source.table_name || '_ai',
        v_source.schema_name, v_source.table_name,
        helix_ai._source_key_expr(format('%I.%I', v_source.schema_name, v_source.table_name)::regclass, v_source.key_columns, 'src'),
        p_source_id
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

REVOKE ALL ON FUNCTION helix_ai._create_enriched_view(bigint) FROM PUBLIC;

-- register_source registers schema.table for AI-derived values and creates
-- its enriched view (schema.table_ai). tenant comes only from the session
-- (helix.tenant), never as an argument -- see the tenant-isolation note on
-- helix_ai.source above. The table's row key is auto-detected from its own
-- PRIMARY KEY (composite keys supported); a table with no primary key is
-- rejected rather than silently registered without a stable identity.
CREATE OR REPLACE FUNCTION helix_ai.register_source(
    p_schema           name,
    p_table            name,
    p_model_id         text,
    p_model_revision   text,
    p_pipeline_version text,
    p_dims             integer DEFAULT NULL,
    p_metric           text DEFAULT NULL,
    p_columns          name[] DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_tenant      text;
    v_relid       oid;
    v_key_columns name[];
    v_id          bigint;
    v_existing    helix_ai.source%ROWTYPE;
    v_part        regclass;
    v_tracked     name[];
    v_problem     text;
    v_col         name;
BEGIN
    IF p_dims IS NOT NULL AND p_dims <= 0 THEN
        -- publish_result takes exactly dims numbers: none would ever fit.
        RAISE EXCEPTION 'helix: p_dims must be positive, not %', p_dims;
    END IF;
    v_tenant := helix_ai._tenant();
    IF v_tenant IS NULL THEN
        RAISE EXCEPTION 'helix: helix.tenant is not set for this session; register_source needs a tenant context';
    END IF;
    -- Jobs, grants and claim_job name a model as model_id:model_revision:
    -- with no ':' in model_id, that name means one model only (0.3.0; 'a:b'
    -- revision 'c' and 'a' revision 'b:c' were the same 'a:b:c').
    IF position(':' in p_model_id) > 0 THEN
        RAISE EXCEPTION 'helix: p_model_id must not contain '':'' (got %)', quote_literal(p_model_id)
            USING HINT = 'A model is named model_id:model_revision; a '':'' in the revision is fine.';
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

    -- Only ordinary (permanent) tables (0.3.0): an unlogged table is
    -- emptied after a crash and a temporary one with its session, with no
    -- row trigger firing, while helix's values and jobs stay.
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_class c
               WHERE c.oid IN (SELECT v_relid UNION SELECT relid FROM pg_catalog.pg_partition_tree(v_relid))
                 AND (c.relpersistence <> 'p' OR c.relkind = 'f')) THEN
        RAISE EXCEPTION 'helix: %.% is unlogged or temporary (or has such a partition, or a foreign one): only permanent tables can be registered', p_schema, p_table;
    END IF;

    -- Register a partitioned table, not its partitions: the capture trigger
    -- is cloned onto every partition. A partition registered directly in
    -- 0.1.0 stays usable.
    IF (SELECT relispartition FROM pg_catalog.pg_class WHERE oid = v_relid)
       AND NOT EXISTS (SELECT 1 FROM helix_ai.source WHERE tenant = v_tenant AND schema_name = p_schema AND table_name = p_table) THEN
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

    -- One table, one tenant: <table>_ai shows one registration's values,
    -- which row-level security would hide from any other tenant. (0.1.0
    -- refused this only by failing to create the view a second time.)
    -- Registrations of one table wait for each other here (0.3.0), so the
    -- check sees one made at the same moment once it commits (an advisory
    -- lock: helix_owner may not LOCK the table itself).
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('helix_ai.register_source'), (v_relid::bigint - 2147483648)::integer);
    IF EXISTS (SELECT 1 FROM helix_ai.source WHERE schema_name = p_schema AND table_name = p_table AND tenant <> v_tenant) THEN
        RAISE EXCEPTION 'helix: %.% is registered by another tenant: a table can be registered by one tenant only', p_schema, p_table;
    END IF;

    -- Tracked columns (0.2.0): stored in column order, without the key
    -- columns (always part of the digest). Every name must be a column.
    IF p_columns IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM unnest(p_columns) AS c(col)
                   WHERE c.col IS NULL OR NOT EXISTS (
                       SELECT 1 FROM pg_catalog.pg_attribute a
                       WHERE a.attrelid = v_relid AND a.attname = c.col AND a.attnum > 0 AND NOT a.attisdropped)) THEN
            RAISE EXCEPTION 'helix: p_columns % names a column %.% does not have', p_columns, p_schema, p_table;
        END IF;
        SELECT COALESCE(array_agg(a.attname ORDER BY a.attnum), '{}') INTO v_tracked
        FROM pg_catalog.pg_attribute a
        WHERE a.attrelid = v_relid AND a.attnum > 0 AND NOT a.attisdropped
          AND a.attname = ANY (p_columns) AND NOT a.attname = ANY (v_key_columns);
        IF v_tracked = '{}' THEN
            -- The key alone never changes: the value would never go stale.
            RAISE EXCEPTION 'helix: p_columns must name at least one column of %.% besides its key', p_schema, p_table;
        END IF;
    END IF;

    -- What capture cannot follow, and code helix would run as its owner
    -- for every tenant (0.3.1).
    v_problem := helix_ai._table_problem(v_relid, v_key_columns, v_tracked);
    IF v_problem IS NOT NULL THEN
        RAISE EXCEPTION 'helix: %.% cannot be registered: %', p_schema, p_table, v_problem;
    END IF;
    v_problem := helix_ai._code_problem(ARRAY[v_relid]);
    IF v_problem IS NOT NULL THEN
        RAISE EXCEPTION 'helix: %.% cannot be registered: % (helix would run it as its owner, which acts for every tenant)', p_schema, p_table, v_problem
            USING HINT = 'Only functions owned by a superuser or by helix_ai''s owner may run when helix reads a registered table. Give row-level security policies that call your own functions TO your application roles (not PUBLIC), and give helix_owner a policy of its own, such as USING (true).';
    END IF;

    -- A registration that will create <table>_ai (0.3.1: refused up front
    -- when that view cannot be made; 0.4.0: also a later registration of a
    -- table whose view is gone).
    IF NOT EXISTS (SELECT 1 FROM helix_ai.source WHERE tenant = v_tenant AND schema_name = p_schema AND table_name = p_table)
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                      WHERE n.nspname = p_schema AND c.relname = (p_table || '_ai')::name) THEN
        IF octet_length(p_table) > 60 THEN
            RAISE EXCEPTION 'helix: the name of %.% is longer than 60 bytes, so its view %_ai would be cut short', p_schema, p_table, p_table;
        END IF;
        SELECT a.attname INTO v_col FROM pg_catalog.pg_attribute a
        WHERE a.attrelid = v_relid AND a.attnum > 0 AND NOT a.attisdropped AND a.attname IN ('ai_value', 'ai_status', 'ai_generated_at', 'ai_ready_value')
        ORDER BY a.attnum LIMIT 1;
        IF v_col IS NOT NULL THEN
            RAISE EXCEPTION 'helix: %.% has a column named %, which its view %_ai adds', p_schema, p_table, v_col, p_table
                USING HINT = 'The view adds ai_value, ai_status, ai_generated_at and ai_ready_value; rename that column first.';
        END IF;
    END IF;

    -- Idempotent under a concurrent duplicate call for the exact same
    -- binding: ON CONFLICT DO NOTHING + a fallback SELECT, rather than
    -- letting the unique_violation propagate. A caller that catches that
    -- error and immediately re-queries in the SAME transaction would hit
    -- "current transaction is aborted" instead of finding the row --
    -- fixed here, once, for every caller, rather than requiring a
    -- SAVEPOINT in each one.
    INSERT INTO helix_ai.source (tenant, schema_name, table_name, key_columns, model_id, model_revision, dims, metric, pipeline_version, tracked_columns, columns_signature)
    VALUES (v_tenant, p_schema, p_table, v_key_columns, p_model_id, p_model_revision, p_dims, p_metric, p_pipeline_version, v_tracked,
            helix_ai._columns_signature(v_relid, v_key_columns, v_tracked))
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
        IF (v_existing.dims, v_existing.metric, v_existing.key_columns, v_existing.tracked_columns)
           IS DISTINCT FROM (p_dims, p_metric, v_key_columns, v_tracked) THEN
            RAISE EXCEPTION 'helix: %.% is already registered for this model/revision/pipeline with different dims, metric, key columns or tracked columns',
                p_schema, p_table;
        END IF;
        v_id := v_existing.id;
    ELSIF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                      WHERE n.nspname = p_schema AND c.relname = (p_table || '_ai')::name)
          OR NOT EXISTS (SELECT 1 FROM helix_ai.source
                         WHERE tenant = v_tenant AND schema_name = p_schema AND table_name = p_table AND id <> v_id) THEN
        -- No <table>_ai (the catalog is read as it is now, also in
        -- REPEATABLE READ: 0.4.0, its registration may have been removed
        -- after this transaction's snapshot), or this is the table's first
        -- registration in this tenant: this one gets <table>_ai.
        -- Another tenant's registration of it, committed after this
        -- transaction's snapshot (REPEATABLE READ or SERIALIZABLE), made the
        -- view first: a retry sees it and gets the one-tenant refusal.
        BEGIN
            PERFORM helix_ai._create_enriched_view(v_id);
        EXCEPTION WHEN duplicate_table OR unique_violation THEN
            -- In READ COMMITTED the advisory lock above has already let a
            -- concurrent registration commit, and the check saw it: the view
            -- is one a removed registration left behind.
            IF current_setting('transaction_isolation') = 'read committed' THEN
                RAISE EXCEPTION '%', format('helix: %I.%I already exists, left by a registration that was removed', p_schema, p_table || '_ai')
                    USING HINT = 'Drop that view, then register again (in one transaction with the removal, so no write meets the table unregistered).';
            END IF;
            RAISE EXCEPTION USING ERRCODE = 'serialization_failure',
                MESSAGE = format('helix: %I.%I was registered at the same time by another transaction; retry', p_schema, p_table);
        END;
    END IF;

    PERFORM helix_ai._ensure_capture_trigger(p_schema, p_table);
    -- A new registration (0.4.0): writes in flight finish first, and later
    -- ones wait for this transaction, so each is either captured for it or
    -- committed before backfill reads the row. This also replaces a trigger
    -- unregister_source marked. (A repeat call changes nothing: no lock.)
    IF v_existing.id IS NULL
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                  WHERE t.tgrelid = helix_ai._capture_root(v_relid) AND t.tgname = 'helix_ai_capture' AND t.tgnargs > 0) THEN
        -- The trigger may be its partitioned table's (a partition registered
        -- on its own in 0.1.0): only a caller who could replace it there.
        IF NOT pg_catalog.has_table_privilege(helix_ai._caller(), helix_ai._capture_root(v_relid), 'TRIGGER') THEN
            RAISE EXCEPTION 'helix: insufficient privilege on % to register %.% (TRIGGER privilege required)', helix_ai._capture_root(v_relid), p_schema, p_table;
        END IF;
        PERFORM helix_ai._lock_writes(v_relid, false);
        -- A REPEATABLE READ or SERIALIZABLE snapshot was taken before that
        -- wait, so it misses what the writers waited for committed: backfill
        -- refuses this registration until this transaction ends.
        IF current_setting('transaction_isolation') <> 'read committed' THEN
            PERFORM set_config('helix.registered_sources', coalesce(current_setting('helix.registered_sources', true), '') || v_id || ',', true);
        END IF;
    END IF;
    -- Remember its partitions, so the schema-change guard sees changes.
    INSERT INTO helix_ai.partition (part, root)
    SELECT t.relid, v_relid FROM pg_catalog.pg_partition_tree(v_relid) t
    JOIN pg_catalog.pg_class pc ON pc.oid = t.relid
    WHERE t.level > 0 AND pc.relkind IN ('r', 'p')
    ON CONFLICT (part) DO NOTHING;

    RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.register_source(name, name, text, text, text, integer, text, name[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.register_source(name, name, text, text, text, integer, text, name[]) TO PUBLIC;

-- _view_source (0.4.0): the registration whose values view p_view shows,
-- read from its definition (_create_enriched_view's join on one
-- source_id), or NULL for any other view.
CREATE OR REPLACE FUNCTION helix_ai._view_source(p_view oid)
RETURNS bigint
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT (regexp_match(pg_catalog.pg_get_viewdef(c.oid), 'dv\.source_id = ''(\d+)''::bigint'))[1]::bigint
    FROM pg_catalog.pg_class c
    WHERE c.oid = p_view AND c.relkind = 'v'
      AND pg_catalog.pg_get_viewdef(c.oid) LIKE '%helix_ai.derived_value dv%'
$$;

REVOKE ALL ON FUNCTION helix_ai._view_source(oid) FROM PUBLIC;

-- unregister_source (0.4.0): remove a registration: its values and jobs,
-- and <table>_ai if it shows this registration's values. The same tenant
-- and privilege checks as register_source. A registration whose values
-- <table>_ai shows cannot be removed while the table has other
-- registrations: readers would silently see another one's values. With no
-- registration of the table left, helix forgets its partitions and marks
-- its capture trigger, which then does nothing (only the table's owner may
-- drop it; register_source replaces it). Writes to the table wait for it,
-- as for register_source.
CREATE OR REPLACE FUNCTION helix_ai.unregister_source(p_source_id bigint)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_tenant   helix_ai.source.tenant%TYPE;
    v_source   helix_ai.source%ROWTYPE;
    v_relid    oid;
    v_root     regclass;
    v_view     oid;
    v_others   bigint[];
    v_part     regclass;
    v_timeout  text := current_setting('lock_timeout');
    v_deadline timestamptz;
BEGIN
    v_tenant := helix_ai._tenant();
    IF v_tenant IS NULL THEN
        RAISE EXCEPTION 'helix: helix.tenant is not set for this session; unregister_source needs a tenant context';
    END IF;
    -- It decides from the table's other registrations, which a snapshot
    -- taken before the locks below could not show.
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'helix: unregister_source runs in READ COMMITTED only (this transaction is %)', current_setting('transaction_isolation');
    END IF;
    SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id AND tenant = v_tenant;
    IF v_source.id IS NULL THEN
        RAISE EXCEPTION 'helix: source % not registered', p_source_id;
    END IF;
    SELECT c.oid INTO v_relid
    FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = v_source.schema_name AND c.relname = v_source.table_name AND c.relkind IN ('r', 'p');
    -- As for register_source: only a caller who could add the trigger (on
    -- the table whose trigger it is, for a partition registered on its own
    -- in 0.1.0). A registration whose table is not found by its name
    -- (renamed while event triggers were off, say) only a superuser removes.
    IF v_relid IS NULL AND NOT (SELECT r.rolsuper FROM pg_catalog.pg_roles r WHERE r.rolname = helix_ai._caller()) THEN
        RAISE EXCEPTION 'helix: the table of source % (%.%) is not found: only a superuser can unregister it', p_source_id, v_source.schema_name, v_source.table_name;
    END IF;
    IF v_relid IS NOT NULL THEN
        v_root := helix_ai._capture_root(v_relid::regclass);
        IF NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_relid, 'TRIGGER')
           OR NOT pg_catalog.has_table_privilege(helix_ai._caller(), v_root, 'TRIGGER') THEN
            RAISE EXCEPTION 'helix: insufficient privilege on %.% to unregister it (TRIGGER privilege required)', v_source.schema_name, v_source.table_name;
        END IF;
        -- A partition of it registered on its own (0.1.0) shares its capture
        -- trigger, which would then fire for no registration on the others.
        SELECT t.relid::regclass INTO v_part
        FROM pg_catalog.pg_partition_tree(v_relid) t
        JOIN pg_catalog.pg_class c ON c.oid = t.relid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE t.level > 0 AND EXISTS (SELECT 1 FROM helix_ai.source s WHERE s.schema_name = n.nspname AND s.table_name = c.relname)
        LIMIT 1;
        IF v_part IS NOT NULL THEN
            RAISE EXCEPTION 'helix: partition % of %.% is registered on its own: unregister it first', v_part, v_source.schema_name, v_source.table_name;
        END IF;
    END IF;

    -- <table>_ai, if it shows this registration (a name over 60 bytes was
    -- cut short before 0.3.1, as PostgreSQL cuts any name).
    SELECT c.oid INTO v_view
    FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = v_source.schema_name AND c.relname = (v_source.table_name || '_ai')::name
      AND helix_ai._view_source(c.oid) = p_source_id;

    -- The locks: registrations of the table (see register_source), the
    -- table (writes in flight finish first, their values going below with
    -- the rest; later ones wait for this transaction; else a writer that
    -- read this registration would fail on its deleted row), and the view to
    -- drop. A transaction can hold one and want another: each is waited for
    -- only briefly, all given up to try again, so no side deadlocks, and
    -- writers wait at most that long at a time. The caller's lock_timeout,
    -- if any, bounds the whole wait.
    IF v_timeout NOT IN ('0', '0ms', '0s') THEN
        v_deadline := clock_timestamp() + v_timeout::interval;
    END IF;
    LOOP
        BEGIN
            PERFORM set_config('lock_timeout', '100ms', true);
            IF v_relid IS NOT NULL THEN
                PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('helix_ai.register_source'), (v_relid::bigint - 2147483648)::integer);
                IF EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t WHERE t.tgrelid = v_root AND t.tgname = 'helix_ai_capture') THEN
                    PERFORM helix_ai._lock_writes(v_root, false);
                END IF;
            END IF;
            -- Read again, now that nothing changes it: this is READ COMMITTED.
            SELECT * INTO v_source FROM helix_ai.source WHERE id = p_source_id AND tenant = v_tenant;
            IF v_source.id IS NULL THEN
                RAISE EXCEPTION 'helix: source % not registered', p_source_id;
            END IF;
            SELECT array_agg(s.id ORDER BY s.id) INTO v_others FROM helix_ai.source s
            WHERE s.schema_name = v_source.schema_name AND s.table_name = v_source.table_name AND s.id <> p_source_id;
            IF v_view IS NOT NULL AND v_others IS NOT NULL THEN
                RAISE EXCEPTION '%', format('helix: %s shows the values of source %s, and the table has other registrations (%s)',
                    v_view::regclass, p_source_id, array_to_string(v_others, ', '))
                    USING HINT = 'Unregister those first, or keep this one: <table>_ai would otherwise show another registration''s values.';
            END IF;
            IF v_view IS NOT NULL THEN
                EXECUTE format('DROP VIEW %s', v_view::regclass);
            END IF;
            PERFORM set_config('lock_timeout', v_timeout, true);
            EXIT;
        EXCEPTION WHEN lock_not_available THEN
            IF clock_timestamp() >= v_deadline THEN
                RAISE EXCEPTION USING ERRCODE = 'lock_not_available',
                    MESSAGE = format('helix: unregister_source could not lock %s.%s within lock_timeout', v_source.schema_name, v_source.table_name);
            END IF;
            PERFORM pg_catalog.pg_sleep(0.05);
        END;
    END LOOP;

    -- Its values and jobs go with it (ON DELETE CASCADE).
    DELETE FROM helix_ai.source WHERE id = p_source_id;
    IF v_relid IS NULL THEN
        RAISE WARNING 'helix: the registered table %.% was not found, so helix''s triggers on it, if it was renamed, are left as they were', v_source.schema_name, v_source.table_name
            USING HINT = 'check_install() lists tables with helix''s capture trigger and no registration: drop their triggers.';
    END IF;
    IF v_others IS NULL AND v_relid IS NOT NULL THEN
        DELETE FROM helix_ai.partition WHERE root = v_relid;
        -- The trigger is marked only if no table it fires for (its
        -- partitioned table's whole tree, for a partition registered on its
        -- own in 0.1.0) is still registered: it then does nothing.
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t WHERE t.tgrelid = v_root AND t.tgname = 'helix_ai_capture')
           AND NOT EXISTS (SELECT 1 FROM helix_ai.source s
                           JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
                           JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = s.table_name
                           WHERE c.oid IN (SELECT relid FROM pg_catalog.pg_partition_tree(v_root))) THEN
            PERFORM helix_ai._lock_writes(v_root, true);
            RAISE NOTICE 'helix: %.% has no registration left; its helix triggers now do nothing', v_source.schema_name, v_source.table_name
                USING HINT = format('Its owner can drop them: DROP TRIGGER helix_ai_capture ON %s; and helix_ai_no_truncate on it and each partition.', v_root);
        END IF;
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.unregister_source(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.unregister_source(bigint) TO PUBLIC;
