-- Upgrade 0.3.0 -> 0.3.1, part 2: changes that need the new functions.

-- New in 0.3.1 (the generated function part leaves grants out).
REVOKE ALL ON FUNCTION helix_ai._type_paths(oid) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._code_problem(oid[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._table_problem(oid, name[], name[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._check_owner_roles() FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._code_problems(oid[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._check_reads(oid) FROM PUBLIC;

-- helix_ai's owner with another role's privileges: policies for that role
-- would apply to helix's reads, so 0.3.1 reads no registered table then.
-- Stop rather than upgrade into that.
DO $$
DECLARE
    v_owner oid := (SELECT nspowner FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai');
    v_roles text;
BEGIN
    SELECT string_agg(quote_ident(r.rolname), ', ' ORDER BY r.rolname) INTO v_roles
    FROM pg_catalog.pg_roles r
    WHERE r.oid <> v_owner AND pg_catalog.pg_has_role(v_owner, r.oid, 'USAGE')
      AND NOT (SELECT o.rolsuper FROM pg_catalog.pg_roles o WHERE o.oid = v_owner);
    IF v_roles IS NOT NULL THEN
        RAISE EXCEPTION 'helix upgrade: helix_ai''s owner % has the privileges of %: policies for those roles would apply to helix''s reads, which 0.3.1 refuses',
            pg_catalog.pg_get_userbyid(v_owner), v_roles
            USING HINT = format('REVOKE %s FROM %I, then upgrade again.', v_roles, pg_catalog.pg_get_userbyid(v_owner));
    END IF;
END $$;

-- Code helix would run as its owner when it reads a registered table (a
-- row-level security policy's function, a cast on a column's type, ...)
-- lets whoever wrote it act for every tenant. 0.3.1 refuses it; stop on a
-- registration that has some, as for ':' in a model_id (0.3.0).
DO $$
DECLARE
    v_line text;
BEGIN
    SELECT string_agg(format('source %s (%s): %s', s.id, c.oid::regclass, helix_ai._code_problem(ARRAY[c.oid])), '; ' ORDER BY s.id) INTO v_line
    FROM helix_ai.source s
    JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
    JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = s.table_name AND c.relkind IN ('r', 'p')
    WHERE helix_ai._code_problem(ARRAY[c.oid]) IS NOT NULL;
    IF v_line IS NOT NULL THEN
        RAISE EXCEPTION 'helix upgrade: helix would run code that is not trusted as its owner, which acts for every tenant: %', v_line
            USING HINT = 'Only functions owned by a superuser or by helix_ai''s owner may run when helix reads a registered table. Give row-level security policies that call your own functions TO your application roles (not PUBLIC), and give helix_owner a policy of its own, such as USING (true); drop other such objects. Then upgrade again.';
    END IF;
END $$;

-- What 0.3.1 refuses to register, and capture cannot follow: a table
-- inheriting from a registered one, a covered virtual generated column, a
-- covered reg* column. Their values can be wrong, and the schema-change
-- guard would refuse every later change to such a table: stop.
DO $$
DECLARE
    v_line text;
BEGIN
    SELECT string_agg(format('source %s (%s): %s', s.id, c.oid::regclass, helix_ai._table_problem(c.oid, s.key_columns, s.tracked_columns)), '; ' ORDER BY s.id) INTO v_line
    FROM helix_ai.source s
    JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
    JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = s.table_name AND c.relkind IN ('r', 'p')
    WHERE helix_ai._table_problem(c.oid, s.key_columns, s.tracked_columns) IS NOT NULL;
    IF v_line IS NOT NULL THEN
        RAISE EXCEPTION 'helix upgrade: registered tables whose changes capture cannot follow: %', v_line
            USING HINT = 'Drop the inheriting table (or ALTER TABLE ... NO INHERIT), or register the table again with p_columns leaving the column out (Setup: Schema changes). Then upgrade again.';
    END IF;
END $$;

-- Functions this upgrade adds belong to the role running it. Give them to
-- helix_ai's owner now, as the post-install ownership script would, and
-- before the schema-change guard is back: it runs as that owner and calls
-- them.
DO $$
DECLARE
    v_owner oid := (SELECT nspowner FROM pg_catalog.pg_namespace WHERE nspname = 'helix_ai');
    f       regprocedure;
BEGIN
    FOR f IN SELECT p.oid FROM pg_catalog.pg_proc p
             JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e'
             JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid AND e.extname = 'helix'
             WHERE p.proowner <> v_owner LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO %I', f, pg_catalog.pg_get_userbyid(v_owner));
    END LOOP;
END $$;

CREATE EVENT TRIGGER helix_ai_guard_ddl ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE', 'CREATE TABLE', 'ALTER SCHEMA', 'ALTER TRIGGER', 'ALTER TYPE', 'CREATE TRIGGER',
                 'CREATE POLICY', 'ALTER POLICY', 'CREATE INDEX', 'CREATE STATISTICS', 'ALTER STATISTICS', 'CREATE CAST',
                 'CREATE VIEW', 'ALTER VIEW', 'ALTER DOMAIN', 'ALTER OPERATOR', 'CREATE FUNCTION', 'ALTER FUNCTION',
                 'CREATE RULE')
    EXECUTE FUNCTION helix_ai._guard_ddl();

-- The record of each registration's columns gains names and deeper enum
-- labels (0.3.1): taken as the columns are now.
UPDATE helix_ai.source s
SET columns_signature = helix_ai._columns_signature(c.oid, s.key_columns, s.tracked_columns)
FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = s.schema_name AND c.relname = s.table_name AND c.relkind IN ('r', 'p');
