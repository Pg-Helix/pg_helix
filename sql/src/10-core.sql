CREATE OR REPLACE FUNCTION helix_ai.version() RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE RETURN '0.3.0';

REVOKE ALL ON FUNCTION helix_ai.version() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.version() TO PUBLIC;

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
CREATE OR REPLACE FUNCTION helix_ai._canon_text(anyelement)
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
CREATE OR REPLACE FUNCTION helix_ai._row_digest(row_value record)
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
CREATE OR REPLACE FUNCTION helix_ai._digest_sql(p_key_columns name[], p_tracked name[], p_relid oid, p_alias text)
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
CREATE OR REPLACE FUNCTION helix_ai._caller()
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$ SELECT CASE WHEN current_setting('role') = 'none' THEN session_user::text ELSE current_setting('role') END $$;

REVOKE ALL ON FUNCTION helix_ai._caller() FROM PUBLIC;

-- _reads_all_rows (0.3.0): can the current user read every row of p_relid?
-- Rows it cannot read would look gone. It needs USAGE on the schema,
-- SELECT, and row-level security not to apply: off on the table (the
-- policies of the table queried, not of its partitions, apply), or the
-- user bypasses it (a superuser, BYPASSRLS, or the table's owner when row
-- security is not forced).
CREATE OR REPLACE FUNCTION helix_ai._reads_all_rows(p_relid oid)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(bool_and(
               pg_catalog.has_schema_privilege(c.relnamespace, 'USAGE')
               AND pg_catalog.has_table_privilege(c.oid, 'SELECT')
               AND (NOT c.relrowsecurity OR r.rolsuper OR r.rolbypassrls
                    OR (NOT c.relforcerowsecurity AND pg_catalog.pg_has_role(r.oid, c.relowner, 'USAGE')))), false)
    FROM pg_catalog.pg_class c, pg_catalog.pg_roles r
    WHERE c.oid = p_relid AND r.rolname = current_user
$$;

REVOKE ALL ON FUNCTION helix_ai._reads_all_rows(oid) FROM PUBLIC;

-- _columns_signature (0.3.0): the columns a registration's digest covers
-- (every column for the whole row, p_tracked NULL; else the key and
-- tracked columns), as a JSON array: each column's number, type (as an
-- OID and as a name), typmod, an enum's labels, a generated column's
-- expression. A change to these (a column added or dropped, a type
-- changed, an enum label renamed, a new generation expression) changes what
-- existing rows hold, or how they hash, with no row trigger firing: the
-- schema-change guard refuses it (see _columns_unchanged). Column names
-- are left out: renaming a key or tracked column is refused on its own, and
-- renaming another column changes nothing.
CREATE OR REPLACE FUNCTION helix_ai._columns_signature(p_relid oid, p_key name[], p_tracked name[])
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'n', a.attnum, 'oid', a.atttypid, 'mod', a.atttypmod, 'type', format_type(a.atttypid, a.atttypmod),
               'labels', (SELECT jsonb_agg(e.enumlabel ORDER BY e.enumsortorder) FROM pg_enum e
                          WHERE e.enumtypid IN (a.atttypid, t.typelem, t.typbasetype)),
               'expr', CASE WHEN a.attgenerated <> '' THEN pg_get_expr(d.adbin, d.adrelid) END)
             ORDER BY a.attnum), '[]')::text
    FROM pg_attribute a
    JOIN pg_type t ON t.oid = a.atttypid
    LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attrelid = p_relid AND a.attnum > 0 AND NOT a.attisdropped
      AND (p_tracked IS NULL OR a.attname = ANY (p_key || p_tracked))
$$;

REVOKE ALL ON FUNCTION helix_ai._columns_signature(oid, name[], name[]) FROM PUBLIC;

-- _columns_unchanged (0.3.0): do a registration's covered columns still
-- match p_stored, a _columns_signature? The same columns, each with the
-- same typmod and generation expression, the same type by OID or by name
-- (a renamed type keeps its OID; a dump and restore keeps its name), and
-- every stored enum label still there (adding a label changes no row).
CREATE OR REPLACE FUNCTION helix_ai._columns_unchanged(p_stored text, p_relid oid, p_key name[], p_tracked name[])
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH s AS (SELECT * FROM jsonb_to_recordset(p_stored::jsonb) AS x(n int, oid oid, mod int, type text, labels jsonb, expr text)),
         c AS (SELECT * FROM jsonb_to_recordset(helix_ai._columns_signature(p_relid, p_key, p_tracked)::jsonb)
                          AS x(n int, oid oid, mod int, type text, labels jsonb, expr text))
    SELECT (SELECT array_agg(n ORDER BY n) FROM s) IS NOT DISTINCT FROM (SELECT array_agg(n ORDER BY n) FROM c)
       AND NOT EXISTS (SELECT 1 FROM s JOIN c USING (n)
                       WHERE s.mod <> c.mod
                          OR (s.oid <> c.oid AND s.type <> c.type)
                          OR NOT coalesce(c.labels @> s.labels, s.labels IS NULL)
                          OR s.expr IS DISTINCT FROM c.expr)
$$;

REVOKE ALL ON FUNCTION helix_ai._columns_unchanged(text, oid, name[], name[]) FROM PUBLIC;
