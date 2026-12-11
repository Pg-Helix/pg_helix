-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION helix" to load this file. \quit

-- Created here (not via control-file `schema`) so the schema is an extension member
-- and DROP EXTENSION removes it.
CREATE SCHEMA helix_ai;

CREATE FUNCTION helix_ai.version() RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE RETURN '0.2.0';

REVOKE ALL ON FUNCTION helix_ai.version() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.version() TO PUBLIC;

-- =============================================================================
-- K2: registration (RFC-0001 M2, RFC-0003 pseudo-column lifecycle)
--
-- No new roles are created here: a narrow worker role that can write only
-- AI sidecars arrives in K3, where something other than register_source
-- itself first needs to write to helix_ai.derived_value. Until then, every
-- function below executes as whichever role owns the extension (SECURITY
-- DEFINER, fixed search_path, EXECUTE open to PUBLIC like version()) so an
-- ordinary application role can call it without direct table grants.
-- =============================================================================

-- pending: enqueued/never produced a result yet.
-- ready: value reflects the current source row, model and pipeline.
-- stale: the source row changed since value was generated.
-- failed: a worker gave up (see RFC-0003 dead-letter / attempts cap).
-- deleted: tombstoned; publish_result (K3) must reject any later write here.
CREATE TYPE helix_ai.pseudo_column_status AS ENUM ('pending', 'ready', 'stale', 'failed', 'deleted');

-- One row per register_source call: which table, which row key, which model
-- and pipeline this registration's enriched view and sidecar values are for.
-- tenant is read from the session (see register_source), never trusted from
-- the caller as a separate argument, so a connection cannot register on
-- behalf of a tenant it has not been placed into.
CREATE TABLE helix_ai.source (
    id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tenant           text NOT NULL,
    schema_name      name NOT NULL,
    table_name       name NOT NULL,
    -- Composite primary keys are supported: this is the source table's own
    -- PRIMARY KEY column list, in key order, auto-detected by register_source
    -- (never caller-supplied) so it can never drift from the real key.
    key_columns      name[] NOT NULL,
    model_id         text NOT NULL,
    model_revision   text NOT NULL,
    -- dims/metric only apply to embedding bindings; NULL for other kinds
    -- (classification, summary, typed prediction).
    dims             integer,
    metric           text,
    pipeline_version text NOT NULL,
    created_at       timestamptz NOT NULL DEFAULT now(),
    -- model_revision is part of this binding's identity, not metadata on
    -- top of it: a changed revision under the SAME model_id/pipeline
    -- must register as a genuinely distinct source, or a real-provider
    -- revision cutover would silently compare new query vectors against
    -- old document vectors published under the old revision. Previously
    -- omitted here, which made a second register_source call for a new
    -- revision raise a unique_violation instead of creating a new row.
    UNIQUE (tenant, schema_name, table_name, model_id, model_revision, pipeline_version),
    -- Columns besides the key that the AI value depends on (0.2.0), in
    -- column order; NULL means the whole row. The digest, and what a
    -- worker receives, cover the key and these columns only, so a change
    -- to any other column queues nothing and reaches no worker.
    tracked_columns  name[]
);

ALTER TABLE helix_ai.source ENABLE ROW LEVEL SECURITY;
-- Forced so even the table owner (every helix_ai function runs SECURITY
-- DEFINER as that owner) only ever sees/writes its own tenant's rows; a
-- superuser connection in tests or operations still bypasses RLS, which is
-- PostgreSQL's own behaviour and out of scope for this policy to change.
ALTER TABLE helix_ai.source FORCE ROW LEVEL SECURITY;

CREATE POLICY source_tenant_isolation ON helix_ai.source
    USING (tenant = current_setting('helix.tenant', true))
    WITH CHECK (tenant = current_setting('helix.tenant', true));

-- The AI-derived sidecar (RFC-0003): one row per (source_id, source_key).
-- source_key is a jsonb object {column_name: column_value::text, ...} for
-- every column in helix_ai.source.key_columns, built the same way by every
-- reader and writer (see helix_ai._source_key_expr) -- this exact shape is
-- the contract K3's publish_result and C1's worker must also produce.
-- value/generated_at stay NULL until K3's publish_result (compare-and-set)
-- exists; K2 only establishes the schema, the enriched view and the status
-- view that read it.
CREATE TABLE helix_ai.derived_value (
    source_id     bigint NOT NULL REFERENCES helix_ai.source(id) ON DELETE CASCADE,
    tenant        text NOT NULL,
    source_key    jsonb NOT NULL,
    source_digest text,
    status        helix_ai.pseudo_column_status NOT NULL DEFAULT 'pending',
    value         jsonb,
    generated_at  timestamptz,
    -- Row-incarnation fence (ADR-0006 decision 3, helix-atlas, K3). Digest
    -- equality alone cannot tell a continuing row from a deleted-then-
    -- reinserted one that happens to land on the same key with the same
    -- content -- a job issued before the delete would otherwise pass
    -- publish_result's CAS against the reinserted row. Bumped only when a
    -- key reactivates out of 'deleted' (see _capture_change); a job freezes
    -- the generation it was issued against in helix_ai.job.source_generation.
    generation    bigint NOT NULL DEFAULT 1,
    PRIMARY KEY (source_id, source_key),
    -- A text copy of the key (0.2.0), indexed: under this table's row-level
    -- security a lookup by the jsonb key cannot use its index (jsonb = is
    -- not leakproof; text = is), so keyed lookups go through this.
    source_key_text text GENERATED ALWAYS AS (source_key::text) STORED
);

CREATE INDEX derived_value_key_text_idx ON helix_ai.derived_value (source_id, source_key_text);

ALTER TABLE helix_ai.derived_value ENABLE ROW LEVEL SECURITY;
ALTER TABLE helix_ai.derived_value FORCE ROW LEVEL SECURITY;

CREATE POLICY derived_value_tenant_isolation ON helix_ai.derived_value
    USING (tenant = current_setting('helix.tenant', true))
    WITH CHECK (tenant = current_setting('helix.tenant', true));

-- helix_ai.status: pending|ready|stale|failed|deleted per registered row.
-- security_invoker so a querying role's own RLS/grants apply -- not this
-- view's owner's -- on both helix_ai.source and helix_ai.derived_value.
CREATE VIEW helix_ai.status WITH (security_invoker = true) AS
SELECT
    s.id AS source_id,
    s.tenant,
    s.schema_name,
    s.table_name,
    dv.source_key,
    dv.status,
    dv.source_digest,
    dv.value,
    dv.generated_at
FROM helix_ai.source s
LEFT JOIN helix_ai.derived_value dv ON dv.source_id = s.id;

-- Canonical text (0.2.0): a row's key and digest are built from the text
-- form of its values, and that text depends on session settings (a
-- timestamptz prints in the session's TimeZone, floats follow
-- extra_float_digits, ...). Two sessions with different settings would
-- otherwise see two different identities for the same row. Every function
-- that builds a stored key or digest carries this exact SET list, so the
-- text is the same in every session:
--   SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
-- Looking a row up by a caller's key is different: that literal is read in
-- the caller's own settings, like any WHERE clause, and the stored key is
-- then built from the row it finds.
--
-- _canon_text is the one-value form, for SQL that runs in the caller's
-- session (the enriched view's join). It reads only its argument, so it
-- is safe to leave executable by PUBLIC, which the security_invoker view
-- needs.
CREATE FUNCTION helix_ai._canon_text(anyelement)
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$ SELECT $1::text $$;

REVOKE ALL ON FUNCTION helix_ai._canon_text(anyelement) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai._canon_text(anyelement) TO PUBLIC;

-- _row_digest: the canonical digest of a whole row. The one place that
-- defines it, for the capture trigger, request_refresh and get_job_input.
CREATE FUNCTION helix_ai._row_digest(row_value record)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
BEGIN
    RETURN md5(row_value::text);
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._row_digest(record) FROM PUBLIC;

-- _digest_sql: the SQL expression for a row's digest, where p_alias is the
-- row of registered table p_relid: over the whole row, or (tracked columns,
-- 0.2.0) over the key and tracked columns. Built from column names, so a
-- trigger's NEW from a partition with its columns in another order gives
-- the same digest as a read of the registered table.
CREATE FUNCTION helix_ai._digest_sql(p_key_columns name[], p_tracked name[], p_relid oid, p_alias text)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT format('helix_ai._row_digest(ROW(%s))', string_agg(format('%s.%I', p_alias, c.col), ', ' ORDER BY c.ord))
    FROM (
        SELECT a.attname AS col, a.attnum::bigint AS ord FROM pg_catalog.pg_attribute a
        WHERE p_tracked IS NULL AND a.attrelid = p_relid AND a.attnum > 0 AND NOT a.attisdropped
        UNION ALL
        SELECT k.col, k.ord FROM unnest(p_key_columns || p_tracked) WITH ORDINALITY AS k(col, ord)
        WHERE p_tracked IS NOT NULL
    ) c
$$;

REVOKE ALL ON FUNCTION helix_ai._digest_sql(name[], name[], oid, text) FROM PUBLIC;

-- _caller: the real caller's effective role, not current_user. Inside a
-- SECURITY DEFINER function current_user is already the function's owner
-- for the whole call, so has_table_privilege(current_user, ...) would check
-- the owner's privilege, not the caller's. The `role` GUC is unaffected by
-- that switch and reflects SET ROLE; 'none' means no SET ROLE was used, so
-- the caller's actual connection identity is session_user.
CREATE FUNCTION helix_ai._caller()
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$ SELECT CASE WHEN current_setting('role') = 'none' THEN session_user::text ELSE current_setting('role') END $$;

REVOKE ALL ON FUNCTION helix_ai._caller() FROM PUBLIC;

-- Tenant membership (0.2.0). helix.tenant is a setting any session can
-- change, so on its own it names a tenant without proving anything. A role
-- may act for a tenant (register, refresh, write a registered table, read
-- its rows through RLS) only if a row here names the tenant and a role
-- whose privileges it has (pg_has_role USAGE), or a NULL member (every
-- role). Roles are stored by OID: renaming one keeps its rows, and a role
-- dropped and created again under the same name gets none of them. The
-- role checked is the session's (login role, or SET ROLE), as in helix's
-- privilege checks, not the owner of an enclosing SECURITY DEFINER
-- function. Only the extension owner or a superuser edits this table.
CREATE TABLE helix_ai.tenant_member (
    tenant text NOT NULL,
    member regrole,
    UNIQUE NULLS NOT DISTINCT (tenant, member)
);

-- _is_member: may the session's role (see _caller) act for p_tenant?
-- SECURITY DEFINER so the RLS policies below can call it for any role
-- without that role reading tenant_member.
CREATE FUNCTION helix_ai._is_member(p_tenant text)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1 FROM helix_ai.tenant_member tm
        WHERE tm.tenant = p_tenant
          AND (tm.member IS NULL
               OR EXISTS (SELECT 1 FROM pg_catalog.pg_roles r
                          WHERE r.oid = tm.member
                            AND pg_catalog.pg_has_role(helix_ai._caller(), r.oid, 'USAGE')))
    )
$$;

REVOKE ALL ON FUNCTION helix_ai._is_member(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai._is_member(text) TO PUBLIC;

-- _tenant: the session's tenant, after checking the caller may act for it.
-- NULL when helix.tenant is unset (callers keep their own message for that).
CREATE FUNCTION helix_ai._tenant()
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_tenant text := NULLIF(current_setting('helix.tenant', true), '');
BEGIN
    IF v_tenant IS NOT NULL AND NOT helix_ai._is_member(v_tenant) THEN
        RAISE EXCEPTION 'helix: role % is not a member of tenant %', helix_ai._caller(), quote_literal(v_tenant)
            USING HINT = 'The extension owner or a superuser adds members: INSERT INTO helix_ai.tenant_member (tenant, member) VALUES (...).';
    END IF;
    RETURN v_tenant;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._tenant() FROM PUBLIC;

-- Reads under RLS need membership too. helix's own SECURITY DEFINER
-- functions run as the extension owner and pass: they checked the tenant
-- with _tenant() first, or (worker calls) took it from the job.
ALTER POLICY source_tenant_isolation ON helix_ai.source
    USING (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))))
    WITH CHECK (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))));
ALTER POLICY derived_value_tenant_isolation ON helix_ai.derived_value
    USING (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))))
    WITH CHECK (tenant = current_setting('helix.tenant', true)
           AND (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai')
                OR (SELECT helix_ai._is_member(current_setting('helix.tenant', true)))));

-- The extension owner reads (and deletes) every tenant's registrations
-- (0.2.0): the schema-change guard below must find a table's registrations
-- whoever runs the DDL, and check_install reports on all of them. helix's
-- functions that act for one tenant filter on it themselves.
CREATE POLICY source_owner_reads_all ON helix_ai.source FOR SELECT
    USING (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai'));
CREATE POLICY source_owner_deletes ON helix_ai.source FOR DELETE
    USING (current_user = (SELECT pg_catalog.pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai'));

-- Worker grants (0.2.0): which roles may work which tenant's jobs for
-- which model. A NULL column matches anything: (NULL, NULL, NULL) lets any
-- role that can execute claim_job work every job, as in 0.1.0. Roles are
-- stored by OID and checked as in tenant_member. Only the extension owner
-- or a superuser edits this table.
CREATE TABLE helix_ai.worker_grant (
    member       regrole,
    tenant       text,
    target_model text,
    UNIQUE NULLS NOT DISTINCT (member, tenant, target_model)
);

-- _may_work: may the session's role work a job of p_tenant for p_model?
CREATE FUNCTION helix_ai._may_work(p_tenant text, p_model text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1 FROM helix_ai.worker_grant g
        WHERE (g.tenant IS NULL OR g.tenant = p_tenant)
          AND (g.target_model IS NULL OR g.target_model = p_model)
          AND (g.member IS NULL
               OR EXISTS (SELECT 1 FROM pg_catalog.pg_roles r
                          WHERE r.oid = g.member
                            AND pg_catalog.pg_has_role(helix_ai._caller(), r.oid, 'USAGE')))
    )
$$;

REVOKE ALL ON FUNCTION helix_ai._may_work(text, text) FROM PUBLIC;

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
CREATE FUNCTION helix_ai._key_types(p_relid oid, p_key_columns name[])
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
CREATE FUNCTION helix_ai._check_key(p_key_columns name[], p_key jsonb)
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

-- _source_key_expr builds the SQL text of the jsonb object expression the
-- enriched view joins on, from the FROM-clause alias it reads columns from
-- (e.g. "src"). It must produce the same text _row_key_jsonb does. Key
-- types whose text never depends on session settings (integers, text,
-- uuid, ...) are cast directly, which keeps the join cheap; any other type
-- goes through _canon_text. Every identifier goes through format('%I').
CREATE FUNCTION helix_ai._source_key_expr(p_relid oid, key_columns name[], alias name)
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
-- sidecar row matching this registration's source_id and row key. A plain
-- SELECT against it only ever reads the stored sidecar value -- it does not
-- call a model or trigger processing (see RFC-0003; refresh is request_refresh,
-- added in K3). security_invoker so the view enforces the querying role's own
-- grants/RLS on both the base table and helix_ai.derived_value, not the
-- view owner's.
CREATE FUNCTION helix_ai._create_enriched_view(p_source_id bigint)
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
         SELECT src.*, dv.value AS ai_value, dv.status AS ai_status, dv.generated_at AS ai_generated_at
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
CREATE FUNCTION helix_ai.register_source(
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
BEGIN
    IF p_dims IS NOT NULL AND p_dims <= 0 THEN
        -- publish_result takes exactly dims numbers: none would ever fit.
        RAISE EXCEPTION 'helix: p_dims must be positive, not %', p_dims;
    END IF;
    v_tenant := helix_ai._tenant();
    IF v_tenant IS NULL THEN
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

    -- Idempotent under a concurrent duplicate call for the exact same
    -- binding: ON CONFLICT DO NOTHING + a fallback SELECT, rather than
    -- letting the unique_violation propagate. A caller that catches that
    -- error and immediately re-queries in the SAME transaction would hit
    -- "current transaction is aborted" instead of finding the row --
    -- fixed here, once, for every caller, rather than requiring a
    -- SAVEPOINT in each one.
    INSERT INTO helix_ai.source (tenant, schema_name, table_name, key_columns, model_id, model_revision, dims, metric, pipeline_version, tracked_columns)
    VALUES (v_tenant, p_schema, p_table, v_key_columns, p_model_id, p_model_revision, p_dims, p_metric, p_pipeline_version, v_tracked)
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
    ELSIF NOT EXISTS (SELECT 1 FROM helix_ai.source
                      WHERE tenant = v_tenant AND schema_name = p_schema AND table_name = p_table AND id <> v_id) THEN
        -- First binding for this table in this tenant: it owns <table>_ai.
        PERFORM helix_ai._create_enriched_view(v_id);
    END IF;

    PERFORM helix_ai._ensure_capture_trigger(p_schema, p_table);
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

-- =============================================================================
-- K3: refresh/publish (RFC-0001 M3, RFC-0003 job/worker protocol, ADR-0003)
--
-- Native capture mode only (ADR-0003): a row trigger writes the outbox job
-- in the same transaction as the source change. External-Go polling mode
-- (for deployments that cannot grant trigger-create privilege) is documented
-- in ADR-0003/ADR-0004 as a weaker fallback and is not implemented here.
--
-- Credential boundary: claim_job and publish_result are REVOKEd from PUBLIC
-- with no default grant (unlike register_source/request_refresh, which stay
-- open like version()) -- a deployment must explicitly GRANT EXECUTE to its
-- narrow worker role. Neither function, nor the role it is granted to,
-- needs or gets any privilege on application tables: both operate entirely
-- through helix_ai's own tables via SECURITY DEFINER.
-- =============================================================================

CREATE TYPE helix_ai.publish_outcome AS ENUM (
    'ok', 'stale_lease', 'stale_source', 'model_mismatch', 'pipeline_mismatch', 'tombstoned', 'dead_lettered'
);

-- helix_ai.job: the outbox (RFC-0003 job contract: tenant, immutable job_id,
-- source revision/digest, pipeline version, target model, deadline,
-- attempts, lease epoch, trace id). Not tenant-RLS'd: nothing ever queries
-- it directly -- app code only ever calls request_refresh, workers only
-- ever call claim_job/publish_result (both SECURITY DEFINER) -- so there is
-- no direct multi-tenant read path here for RLS to protect.
CREATE TABLE helix_ai.job (
    job_id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant           text NOT NULL,
    source_id        bigint NOT NULL REFERENCES helix_ai.source(id) ON DELETE CASCADE,
    source_key       jsonb NOT NULL,
    -- source_digest/target_model/pipeline_version are frozen at enqueue
    -- time: what this job was issued against. publish_result compares them
    -- against the CURRENT state (helix_ai.derived_value/helix_ai.source) to
    -- decide the five outcomes below -- comparing a job against itself
    -- would never catch anything, since nothing here ever changes post-insert
    -- except attempts/lease_epoch/completed_at/dead_letter.
    source_digest    text NOT NULL,
    -- Frozen like source_digest (ADR-0006 decision 3): the generation
    -- helix_ai.derived_value carried for this key at enqueue time.
    source_generation bigint NOT NULL,
    target_model     text NOT NULL,
    pipeline_version text NOT NULL,
    deadline         timestamptz,
    attempts         integer NOT NULL DEFAULT 0,
    lease_epoch      integer NOT NULL DEFAULT 0,
    trace_id         text NOT NULL DEFAULT gen_random_uuid()::text,
    completed_at     timestamptz,
    dead_letter      boolean NOT NULL DEFAULT false,
    created_at       timestamptz NOT NULL DEFAULT now(),
    -- Why completed_at was set (0.2.0): 'done' (published), 'superseded'
    -- (a newer job for the same key replaced it), 'tombstoned' (its row
    -- was deleted), 'dead_lettered', or the outcome publish_result refused
    -- it with ('stale_source', 'model_mismatch', 'pipeline_mismatch').
    closed_reason    text,
    -- The last error a worker reported through fail_job (0.2.0).
    last_error       text
);

CREATE INDEX job_claimable_idx ON helix_ai.job (target_model, created_at)
    WHERE completed_at IS NULL AND NOT dead_letter;

-- At most one open job per row key: enqueueing supersedes the open one.
CREATE UNIQUE INDEX job_one_open_per_key ON helix_ai.job (source_id, source_key)
    WHERE completed_at IS NULL AND NOT dead_letter;

-- _row_key_jsonb builds the same {column: value::text} shape
-- _source_key_expr builds for the enriched view's join predicate, but from
-- an actual composite row value (a trigger's NEW/OLD) instead of SQL text --
-- there is no FROM-clause alias to join against inside a trigger. Both
-- encode RFC-0003's source_key contract and must stay in the same shape;
-- row_value is declared `record` (PL/pgSQL-only) since a trigger's NEW/OLD
-- has no fixed, statically-known type.
CREATE FUNCTION helix_ai._row_key_jsonb(key_columns name[], row_value record)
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
CREATE FUNCTION helix_ai._canon_key(p_relid oid, p_key_columns name[], p_key jsonb)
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
CREATE FUNCTION helix_ai._tombstone_key(p_source_id bigint, p_tenant text, p_key jsonb)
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
CREATE FUNCTION helix_ai._enqueue(p_source helix_ai.source, p_key jsonb, p_digest text, p_generation bigint, p_fresh boolean)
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
CREATE FUNCTION helix_ai._capture_change() RETURNS trigger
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
        -- _enqueue keeps one open job per key (0.1.0 added one per write).
        IF NOT EXISTS (
            SELECT 1 FROM helix_ai.derived_value
            WHERE source_id = v_source.id AND source_key_text = v_new_key::text
              AND status = 'ready' AND source_digest = v_digest AND generation = v_generation
        ) THEN
            PERFORM helix_ai._enqueue(v_source, v_new_key, v_digest, v_generation, false);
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

REVOKE ALL ON FUNCTION helix_ai._capture_change() FROM PUBLIC;

-- Row triggers do not fire on TRUNCATE, so it would empty a registered
-- table without tombstoning a single row. Refuse it.
CREATE FUNCTION helix_ai._reject_truncate() RETURNS trigger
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
CREATE FUNCTION helix_ai._trigger_problem(t pg_catalog.pg_trigger)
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
        WHEN t.tgtype <> CASE t.tgname WHEN 'helix_ai_capture' THEN 29 ELSE 34 END
             OR t.tgqual IS NOT NULL OR cardinality(t.tgattr::int2[]) > 0
            THEN 'does not fire on every change'
    END
$$;

REVOKE ALL ON FUNCTION helix_ai._trigger_problem(pg_catalog.pg_trigger) FROM PUBLIC;

CREATE FUNCTION helix_ai._ensure_capture_trigger(p_schema name, p_table name)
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

REVOKE ALL ON FUNCTION helix_ai._ensure_capture_trigger(name, name) FROM PUBLIC;

-- check_install (0.2.0): what is wrong with this install, one row per
-- problem; no rows means none found. Not SECURITY DEFINER and not granted
-- to PUBLIC: a superuser and the extension owner see every tenant's
-- registrations; a role granted it otherwise sees its tenant's only.
CREATE FUNCTION helix_ai.check_install()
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
CREATE FUNCTION helix_ai.request_refresh(p_source_id bigint, p_source_key jsonb)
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
CREATE FUNCTION helix_ai.backfill(p_source_id bigint, p_batch integer DEFAULT 1000)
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

-- claim_job leases one claimable job for the model the caller declares
-- itself able to serve (p_target_model, required -- ADR-0006 decision 6: a
-- worker only ever claims jobs for its own declared model). FOR UPDATE SKIP
-- LOCKED: concurrent callers each get a different row, never the same one.
-- A job whose attempts just exceeded p_max_attempts is dead-lettered
-- instead: it stops being claimable, and its sidecar row is marked 'failed'
-- (RFC-0003 dead-letter) rather than re-leased forever -- but only if that
-- sidecar row is still in exactly the state this job was issued against
-- (ADR-0006 decision 5): an obsolete dead-lettering must never downgrade a
-- newer, already-published 'ready' value back to 'failed'.
CREATE FUNCTION helix_ai.claim_job(p_target_model text, p_lease_seconds integer DEFAULT 30, p_max_attempts integer DEFAULT 5)
RETURNS helix_ai.job
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_job_id      uuid;
    v_job         helix_ai.job%ROWTYPE;
    v_all_tenants boolean;
    v_tenants     text[];
BEGIN
    -- A lease of 0 or a huge one, or a retry budget of 0, is a caller bug
    -- that would make jobs unclaimable or stuck: clamp to sane bounds.
    p_lease_seconds := least(greatest(coalesce(p_lease_seconds, 30), 1), 3600);
    p_max_attempts := least(greatest(coalesce(p_max_attempts, 5), 1), 100);

    -- The tenants this role may work for this model, once per call rather
    -- than once per job scanned (same rule as _may_work).
    SELECT COALESCE(bool_or(g.tenant IS NULL), false), array_agg(g.tenant) FILTER (WHERE g.tenant IS NOT NULL)
    INTO v_all_tenants, v_tenants
    FROM helix_ai.worker_grant g
    WHERE (g.target_model IS NULL OR g.target_model = p_target_model)
      AND (g.member IS NULL
           OR EXISTS (SELECT 1 FROM pg_catalog.pg_roles r
                      WHERE r.oid = g.member AND pg_catalog.pg_has_role(helix_ai._caller(), r.oid, 'USAGE')));

    SELECT job_id INTO v_job_id
    FROM helix_ai.job
    WHERE completed_at IS NULL
      AND NOT dead_letter
      AND target_model = p_target_model
      AND (deadline IS NULL OR deadline < now())
      -- Only jobs of tenants this role is granted for this model (0.2.0).
      AND (v_all_tenants OR tenant = ANY (v_tenants))
    ORDER BY created_at
    FOR UPDATE SKIP LOCKED
    LIMIT 1;

    IF v_job_id IS NULL THEN
        RETURN NULL;
    END IF;

    UPDATE helix_ai.job SET attempts = attempts + 1 WHERE job_id = v_job_id
    RETURNING * INTO v_job;

    IF v_job.attempts > p_max_attempts THEN
        UPDATE helix_ai.job SET dead_letter = true, completed_at = now(), closed_reason = 'dead_lettered'
        WHERE job_id = v_job_id;
        -- helix_ai.derived_value is tenant-RLS'd and a worker session
        -- normally has no helix.tenant: take it from the job, as
        -- publish_result does, or this UPDATE silently matches no row.
        PERFORM set_config('helix.tenant', v_job.tenant, true);
        -- Writers lock this row before the job (which this call already
        -- holds): SKIP LOCKED, not wait, or the two could deadlock. A
        -- writer holding it is changing the row and queues a new job.
        UPDATE helix_ai.derived_value
        SET status = 'failed'
        WHERE (source_id, source_key) IN (
            SELECT source_id, source_key FROM helix_ai.derived_value
            WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text
              AND source_digest = v_job.source_digest AND generation = v_job.source_generation
              AND status = 'pending'
            FOR UPDATE SKIP LOCKED);
        RETURN NULL;
    END IF;

    UPDATE helix_ai.job
    SET lease_epoch = lease_epoch + 1, deadline = now() + make_interval(secs => p_lease_seconds)
    WHERE job_id = v_job_id
    RETURNING * INTO v_job;

    RETURN v_job;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.claim_job(text, integer, integer) FROM PUBLIC;

-- publish_result: the compare-and-set (RFC-0003). p_expected_* must equal
-- what claim_job returned for this job_id -- a mismatch is a caller bug
-- (RAISE EXCEPTION), not one of the six soft outcomes below, which compare
-- against *current* state instead:
--   stale_lease        job gone, already completed, or re-leased to a
--                       higher epoch
--   dead_lettered        job already exhausted its retry budget (ADR-0006
--                       decision 5) -- checked before the epoch comparison,
--                       since dead-lettering does not itself bump the epoch
--   tombstoned          the sidecar row is deleted
--   stale_source        the sidecar's live digest/generation no longer
--                       matches (source row changed, or was deleted and
--                       reinserted, since this job was issued -- ADR-0006
--                       decision 3)
--   model_mismatch       the registration's current model no longer matches
--   pipeline_mismatch    the registration's current pipeline no longer matches
-- The sidecar write itself is ONE atomic UPDATE ... WHERE (not a separate
-- read then write): a concurrent source change racing this publish cannot
-- be silently overwritten by a write that read stale state just before it.
CREATE FUNCTION helix_ai.publish_result(
    p_job_id            uuid,
    p_lease_epoch        integer,
    p_expected_digest    text,
    p_expected_model     text,
    p_expected_pipeline  text,
    p_value              jsonb
) RETURNS helix_ai.publish_outcome
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_job       helix_ai.job%ROWTYPE;
    v_source    helix_ai.source%ROWTYPE;
    v_dv_status helix_ai.pseudo_column_status;
    v_dv_digest text;
    v_dv_generation bigint;
    v_outcome   helix_ai.publish_outcome;
BEGIN
    -- First read without a lock, to find the key and check the lease.
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id;
    IF v_job.job_id IS NULL THEN
        RETURN 'stale_lease';
    END IF;
    -- First, before any answer that depends on the job's state (the
    -- expected_* check below would confirm a guessed digest).
    IF NOT helix_ai._may_work(v_job.tenant, v_job.target_model) THEN
        RAISE EXCEPTION 'helix: not_granted: % may not work this job (helix_ai.worker_grant)', helix_ai._caller();
    END IF;

    IF v_job.source_digest IS DISTINCT FROM p_expected_digest
       OR v_job.target_model IS DISTINCT FROM p_expected_model
       OR v_job.pipeline_version IS DISTINCT FROM p_expected_pipeline THEN
        RAISE EXCEPTION 'helix: expected_* parameters do not match the job identified by p_job_id; publish_result must be called with exactly what claim_job returned for this job';
    END IF;

    -- A dead-lettered job is refused first, even at its own epoch, since
    -- dead-lettering does not itself bump the epoch.
    IF v_job.dead_letter THEN
        RETURN 'dead_lettered';
    END IF;
    -- lease_epoch = 0 is the never-claimed default (claim_job always
    -- increments it to >= 1 before returning a job), not an acquired
    -- lease -- rejecting it here closes the same class of gap the
    -- handoff review's finding #3 reproduced against get_job_input:
    -- a caller presenting epoch 0 has not claimed anything, regardless
    -- of whether it happens to equal the job's own still-unclaimed epoch.
    IF p_lease_epoch IS NULL OR p_lease_epoch <= 0
       OR v_job.lease_epoch = 0 OR v_job.lease_epoch <> p_lease_epoch THEN
        RETURN 'stale_lease';
    END IF;

    -- Set tenant context from the job's own recorded tenant BEFORE any read
    -- of helix_ai.source or helix_ai.derived_value, which are tenant-RLS'd
    -- (ADR-0006 decision 1): under FORCE RLS they return no row otherwise.
    PERFORM set_config('helix.tenant', v_job.tenant, true);

    -- Lock the key's derived_value row, then the job: the order writers
    -- (capture, tombstone, request_refresh) take them in, so a publish and
    -- a concurrent write to the row cannot deadlock. The job lock makes
    -- two publishes of the SAME job (a crashed-and-retried worker racing
    -- its own earlier attempt) serialize; re-check the job under it.
    SELECT status, source_digest, generation INTO v_dv_status, v_dv_digest, v_dv_generation
    FROM helix_ai.derived_value
    WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text
    FOR UPDATE;
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id FOR UPDATE;
    IF v_job.job_id IS NULL THEN
        RETURN 'stale_lease';
    END IF;

    -- The same checks again, under the lock.
    IF v_job.dead_letter THEN
        RETURN 'dead_lettered';
    END IF;
    IF v_job.lease_epoch <> p_lease_epoch THEN
        RETURN 'stale_lease';
    END IF;
    -- A job closed under a valid lease says why (0.2.0): its row changed
    -- or was deleted, or publish_result already refused it. A job already
    -- published ('done') gets stale_lease, as in 0.1.0.
    IF v_job.completed_at IS NOT NULL THEN
        RETURN CASE
            WHEN v_job.closed_reason = 'superseded' THEN 'stale_source'
            WHEN v_job.closed_reason IN ('tombstoned', 'stale_source', 'model_mismatch', 'pipeline_mismatch')
                THEN v_job.closed_reason
            ELSE 'stale_lease' END::helix_ai.publish_outcome;
    END IF;
    -- A lease past its deadline is over even before another worker
    -- claims the job again (0.2.0; 0.1.0 accepted it until then).
    IF v_job.deadline < now() THEN
        RETURN 'stale_lease';
    END IF;

    SELECT * INTO v_source FROM helix_ai.source WHERE id = v_job.source_id;
    IF (v_source.model_id || ':' || v_source.model_revision) IS DISTINCT FROM p_expected_model THEN
        v_outcome := 'model_mismatch';
    ELSIF v_source.pipeline_version IS DISTINCT FROM p_expected_pipeline THEN
        v_outcome := 'pipeline_mismatch';
    ELSIF v_dv_status = 'deleted' THEN
        v_outcome := 'tombstoned';
    ELSIF v_dv_status IS NULL OR v_dv_digest IS DISTINCT FROM p_expected_digest OR v_dv_generation <> v_job.source_generation THEN
        v_outcome := 'stale_source';
    END IF;

    IF v_outcome IS NOT NULL THEN
        -- A refused job would be refused again: close it (0.1.0 left it
        -- open, to be claimed again until it was dead-lettered). A row
        -- still waiting for a value gets a job for its current content
        -- (and, after a model change, the current model).
        UPDATE helix_ai.job SET completed_at = now(), closed_reason = v_outcome::text WHERE job_id = p_job_id;
        IF v_dv_status IN ('pending', 'stale') AND v_source.id IS NOT NULL THEN
            PERFORM helix_ai._enqueue(v_source, v_job.source_key, v_dv_digest, v_dv_generation, false);
        END IF;
        RETURN v_outcome;
    END IF;

    -- An embedding binding (dims set) takes exactly dims numbers (0.2.0;
    -- 0.1.0 stored anything as 'ready'). Raised, not returned: the job
    -- stays leased, is retried, and is dead-lettered if it keeps failing.
    IF v_source.dims IS NOT NULL
       AND NOT coalesce(jsonb_typeof(p_value) = 'array' AND jsonb_array_length(p_value) = v_source.dims
                        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_value) AS e WHERE jsonb_typeof(e) <> 'number'), false) THEN
        RAISE EXCEPTION 'helix: invalid_value: this binding takes a JSON array of % numbers', v_source.dims;
    END IF;

    -- The sidecar row is locked and matches this job: store the value.
    UPDATE helix_ai.derived_value
    SET value = p_value, status = 'ready', generated_at = now()
    WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text;
    UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'done' WHERE job_id = p_job_id;

    RETURN 'ok';
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.publish_result(uuid, integer, text, text, text, jsonb) FROM PUBLIC;

-- fail_job (0.2.0): a worker that cannot process its leased job reports
-- why and gives the lease back. The job becomes claimable again after
-- p_retry_after_seconds (0 to 86400); claim_job dead-letters it once its
-- attempts run out. Returns false if the caller does not hold the lease.
CREATE FUNCTION helix_ai.fail_job(p_job_id uuid, p_lease_epoch integer, p_error text, p_retry_after_seconds integer DEFAULT 30)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
BEGIN
    UPDATE helix_ai.job
    SET last_error = left(p_error, 10000),
        -- Ends the failing worker's lease: its epoch no longer publishes.
        lease_epoch = lease_epoch + 1,
        deadline = now() + make_interval(secs => least(greatest(coalesce(p_retry_after_seconds, 30), 0), 86400))
    WHERE job_id = p_job_id AND completed_at IS NULL AND NOT dead_letter
      AND p_lease_epoch > 0 AND lease_epoch = p_lease_epoch AND deadline >= now()
      AND helix_ai._may_work(tenant, target_model);
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.fail_job(uuid, integer, text, integer) FROM PUBLIC;

-- purge_jobs (0.2.0): deletes jobs closed (published, superseded, refused
-- or dead-lettered) longer than p_older_than ago. Not granted to anyone:
-- the owner, or a scheduled job it sets up, runs it.
CREATE FUNCTION helix_ai.purge_jobs(p_older_than interval DEFAULT '7 days')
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

-- get_job_input (ADR-0006 decision 7, worker role only): the bounded,
-- authorized model-input contract RFC-0001/0002 never specified. A digest
-- alone cannot be run through a model; this re-validates the caller
-- actually holds p_job_id's current lease (not completed, not dead-
-- lettered, lease_epoch matches -- the same checks publish_result makes),
-- then returns *only* the current source row at that job's key, as one
-- jsonb object -- never an open SELECT, and never application-table
-- privilege granted to the worker role. Rows over 1 MiB are rejected
-- rather than silently truncated, so a worker can bound its own read
-- instead of discovering mid-inference that it only got part of a row.
--
-- Handoff-review findings #3/#4 (2026-10-22), both closed here:
--   #3 unclaimed input: lease_epoch = 0 is the never-claimed default
--      (claim_job always increments it to >= 1), not an acquired lease.
--      A caller presenting epoch 0 -- e.g. the job_id PUBLIC
--      request_refresh just handed back, never claimed by anyone -- was
--      previously accepted because 0 = 0. Source/key knowledge plus a
--      writable helix.tenant is not authorization; now rejected
--      regardless of what epoch the job itself still carries.
--   #4 obsolete input: this function validated the job's *lease* state
--      but never the *row's* state -- a lease acquired before a
--      delete+reinsert (or any content change) could still read
--      whatever now exists at that key. Now locks the sidecar row
--      (FOR SHARE) and checks its generation before reading the base
--      table at all, then re-checks the actual row's digest too, so a
--      concurrent tombstone/reactivation can't commit in the gap between
--      the two reads and neither check alone has to be perfectly timed.
CREATE FUNCTION helix_ai.get_job_input(p_job_id uuid, p_lease_epoch integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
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
    -- First, before any answer that depends on the job's state.
    IF v_job.job_id IS NOT NULL AND NOT helix_ai._may_work(v_job.tenant, v_job.target_model) THEN
        RAISE EXCEPTION 'helix: not_granted: % may not work this job (helix_ai.worker_grant)', helix_ai._caller();
    END IF;
    IF p_lease_epoch IS NOT NULL AND p_lease_epoch > 0 AND v_job.lease_epoch = p_lease_epoch
       AND v_job.closed_reason IN ('superseded', 'tombstoned') THEN
        RAISE EXCEPTION 'helix: stale_source: this job''s source row has changed since it was issued';
    END IF;
    IF p_lease_epoch IS NULL OR p_lease_epoch <= 0
       OR v_job.job_id IS NULL OR v_job.completed_at IS NOT NULL OR v_job.dead_letter
       OR v_job.lease_epoch = 0 OR v_job.lease_epoch <> p_lease_epoch OR v_job.deadline < now() THEN
        RAISE EXCEPTION 'helix: lease_invalid: job is not currently leased at epoch %', p_lease_epoch;
    END IF;

    PERFORM set_config('helix.tenant', v_job.tenant, true);

    -- Lock the sidecar row for this key so a concurrent delete/reinsert
    -- (which tombstones, then reactivates with a bumped generation) can't
    -- commit between this check and the base-table read below.
    SELECT status, generation INTO v_dv_status, v_generation
    FROM helix_ai.derived_value
    WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text
    FOR SHARE;

    IF v_dv_status IS NULL OR v_dv_status = 'deleted' OR v_generation <> v_job.source_generation THEN
        RAISE EXCEPTION 'helix: stale_source: this job''s source row has changed since it was issued';
    END IF;

    SELECT * INTO v_source FROM helix_ai.source WHERE id = v_job.source_id;
    PERFORM helix_ai._key_types(format('%I.%I', v_source.schema_name, v_source.table_name)::regclass, v_source.key_columns);

    FOREACH v_col IN ARRAY v_source.key_columns LOOP
        v_conds := v_conds || format('%I = %L', v_col, v_job.source_key ->> v_col);
    END LOOP;

    -- The key and tracked columns only (0.2.0), or the whole row.
    EXECUTE format('SELECT %s, %s FROM %I.%I AS t WHERE %s',
        CASE WHEN v_source.tracked_columns IS NULL THEN 'to_jsonb(t)'
             ELSE format('(SELECT jsonb_object_agg(e.key, e.value) FROM jsonb_each(to_jsonb(t)) AS e WHERE e.key = ANY (%L::text[]))',
                         v_source.key_columns || v_source.tracked_columns) END,
        helix_ai._digest_sql(v_source.key_columns, v_source.tracked_columns,
            format('%I.%I', v_source.schema_name, v_source.table_name)::regclass, 't'),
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

REVOKE ALL ON FUNCTION helix_ai.get_job_input(uuid, integer) FROM PUBLIC;

-- The partitions helix has seen under each registered partitioned table
-- (0.2.0), so the schema-change guard can tell which ones a statement
-- added or removed. regclass, so a dump and restore keeps it by name.
CREATE TABLE helix_ai.partition (
    part regclass PRIMARY KEY,
    root regclass NOT NULL
);

-- _sync_partitions: bring the record for registered table p_root in line
-- with its partition tree. Partitions gone (detached or dropped, at any
-- level) took their rows along with no row trigger firing: their values
-- are marked deleted. Partitions new (created or attached) get the
-- TRUNCATE guard, and rows they already hold are pointed out for backfill.
-- Nothing to do, nothing done: an unrelated ALTER TABLE costs a tree scan.
CREATE FUNCTION helix_ai._sync_partitions(p_root regclass)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_part  regclass;
    v_rows  boolean;
    v_id    bigint;
    v_count bigint;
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
                RAISE WARNING 'helix: TRUNCATE on partition % is not refused: %', v_part, SQLERRM;
            END;
        END IF;
        BEGIN
            EXECUTE format('SELECT EXISTS (SELECT 1 FROM %s)', v_part) INTO v_rows;
        EXCEPTION WHEN insufficient_privilege THEN
            v_rows := true;
        END;
        IF v_rows THEN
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
CREATE FUNCTION helix_ai._reconcile(p_source_id bigint)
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
    -- Rows hidden from helix_owner would look gone: then mark nothing.
    IF NOT pg_catalog.has_table_privilege(v_relid, 'SELECT')
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_class c WHERE c.oid IN (SELECT v_relid UNION SELECT relid FROM pg_catalog.pg_partition_tree(v_relid))
                  AND c.relrowsecurity AND c.relowner <> (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user)) THEN
        RAISE WARNING 'helix: values of % whose rows may have left it were not checked: helix_owner cannot read all of its rows', v_relid
            USING HINT = 'Mark them deleted by hand, or grant helix_owner SELECT (and a row-level security policy that sees every row).';
        RETURN 0;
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
CREATE FUNCTION helix_ai._guard_ddl()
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
    v_part    regclass;
    v_problem text;
BEGIN
    FOR c IN
        SELECT DISTINCT d.command_tag, d.object_type, d.objid FROM pg_catalog.pg_event_trigger_ddl_commands() d
        WHERE d.object_type IN ('table', 'table column', 'schema')
    LOOP
        -- A table with helix's own capture trigger that no registration
        -- finds by its current name was renamed or moved: capture would
        -- stop. (For ALTER SCHEMA, every such table in the schema.)
        SELECT rel.oid::regclass INTO v_part
        FROM pg_catalog.pg_class rel
        JOIN pg_catalog.pg_namespace n ON n.oid = rel.relnamespace
        JOIN pg_catalog.pg_trigger t ON t.tgrelid = rel.oid AND t.tgname = 'helix_ai_capture' AND t.tgparentid = 0
             AND t.tgfoid = 'helix_ai._capture_change()'::regprocedure
        WHERE CASE WHEN c.object_type = 'schema' THEN rel.relnamespace = c.objid ELSE rel.oid = c.objid END
          AND NOT EXISTS (SELECT 1 FROM helix_ai.source src WHERE src.schema_name = n.nspname AND src.table_name = rel.relname)
        LIMIT 1;
        IF v_part IS NOT NULL THEN
            RAISE EXCEPTION 'helix: % is registered under another name: renaming or moving a registered table, or renaming its schema, is not supported in 0.2.0', v_part;
        END IF;
        CONTINUE WHEN c.object_type = 'schema';

        -- Registrations of this table, or of a table it is a partition of,
        -- whose table still has helix's own capture trigger.
        FOR s IN
            SELECT src.id, src.schema_name, src.table_name, src.key_columns, src.tracked_columns, rel.oid AS relid, rel.relkind
            FROM helix_ai.source src
            JOIN pg_catalog.pg_namespace n ON n.nspname = src.schema_name
            JOIN pg_catalog.pg_class rel ON rel.relnamespace = n.oid AND rel.relname = src.table_name
            WHERE (rel.oid = c.objid OR rel.oid IN (SELECT relid FROM pg_catalog.pg_partition_ancestors(c.objid)))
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
                    USING HINT = 'Changing a registered table''s key, or renaming a key column, is not supported in 0.2.0.';
            END IF;
            SELECT array_agg(col) INTO v_gone FROM unnest(s.tracked_columns) AS col
            WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
                              WHERE a.attrelid = s.relid AND a.attname = col AND a.attnum > 0 AND NOT a.attisdropped);
            IF v_gone IS NOT NULL THEN
                RAISE EXCEPTION 'helix: %.% is registered: tracked column(s) % must stay', s.schema_name, s.table_name, v_gone
                    USING HINT = 'Renaming or dropping a tracked column is not supported in 0.2.0.';
            END IF;
            PERFORM helix_ai._key_types(s.relid, s.key_columns);
            -- ALTER TABLE ... DISABLE TRIGGER (or a replica-only or changed
            -- helix trigger) would let changes through uncaptured.
            SELECT format('%s on %s %s', t.tgname, t.tgrelid::regclass, helix_ai._trigger_problem(t)) INTO v_problem
            FROM pg_catalog.pg_trigger t
            WHERE t.tgname IN ('helix_ai_capture', 'helix_ai_no_truncate')
              AND (t.tgrelid = s.relid OR t.tgrelid IN (SELECT relid FROM pg_catalog.pg_partition_tree(s.relid)))
              AND helix_ai._trigger_problem(t) IS NOT NULL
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
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._guard_ddl() FROM PUBLIC;

-- Dropping a registered table removes its registrations (with their values
-- and jobs). Dropping a partition of one marks its rows' values deleted.
CREATE FUNCTION helix_ai._guard_drop()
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

CREATE EVENT TRIGGER helix_ai_guard_ddl ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE', 'CREATE TABLE', 'ALTER SCHEMA')
    EXECUTE FUNCTION helix_ai._guard_ddl();
CREATE EVENT TRIGGER helix_ai_guard_drop ON sql_drop
    EXECUTE FUNCTION helix_ai._guard_drop();

-- pg_dump (0.2.0): an extension's own tables are not dumped unless marked
-- as configuration. These hold the registrations, values, jobs, tenant
-- members and worker grants, so a dump without them restores an empty
-- helix. (pg_dump records no owners of extension objects: after a
-- restore, run helix_post_install_ownership.sql again; check_install()
-- reports it.)
SELECT pg_catalog.pg_extension_config_dump('helix_ai.source', '');
SELECT pg_catalog.pg_extension_config_dump('helix_ai.source_id_seq', '');
SELECT pg_catalog.pg_extension_config_dump('helix_ai.derived_value', '');
SELECT pg_catalog.pg_extension_config_dump('helix_ai.job', '');
SELECT pg_catalog.pg_extension_config_dump('helix_ai.tenant_member', '');
SELECT pg_catalog.pg_extension_config_dump('helix_ai.worker_grant', '');
SELECT pg_catalog.pg_extension_config_dump('helix_ai.partition', '');
