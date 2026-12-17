-- _is_member: may the session's role (see _caller) act for p_tenant?
-- SECURITY DEFINER so the RLS policies below can call it for any role
-- without that role reading tenant_member.
CREATE OR REPLACE FUNCTION helix_ai._is_member(p_tenant text)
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
CREATE OR REPLACE FUNCTION helix_ai._tenant()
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

-- _may_work: may the session's role work a job of p_tenant for p_model?
CREATE OR REPLACE FUNCTION helix_ai._may_work(p_tenant text, p_model text)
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

-- _code_problems (0.3.1): code that is not trusted and would run as helix's
-- owner when helix reads or captures the tables p_relids, one row each.
-- helix's functions read registered tables, and build keys and digests from
-- their rows, as helix_ai's owner, which may act for every tenant. Code
-- there written by a tenant's member (a table's owner, say) would run with
-- that reach: a row-level security policy's function, a cast on a column's
-- type, an index expression the planner evaluates. Trusted code is a
-- function owned by a superuser or by helix_ai's owner (PostgreSQL's own,
-- an extension's, helix's); every other function found is reported.
-- Looked at: the tables, their partitions and inheritance children, and the
-- relations used by the policies helix's reads apply and by views,
-- recursively; for each, those policies, view queries, index expressions
-- and predicates, statistics expressions, CHECK constraints and virtual
-- generated columns, with the functions behind their operators and the
-- constraints of domains they use; and the casts helix makes: from a type
-- the tables' columns are made of to text or json, and from text to one.
-- touches lists the objects a command must have changed to have caused the
-- problem (the code, what it belongs to, the function, the operator, and
-- every relation looked at), so the schema-change guard can tell.
-- ponytail: a domain constraint's own domains are not followed further.
CREATE OR REPLACE FUNCTION helix_ai._code_problems(p_relids oid[])
RETURNS TABLE (problem text, touches oid[])
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH RECURSIVE
    owner AS (SELECT n.nspowner AS oid FROM pg_namespace n WHERE n.nspname = 'helix_ai'),
    trusted AS (SELECT r.oid FROM pg_roles r WHERE r.rolsuper OR r.oid = (SELECT oid FROM owner)),
    -- Policies helix's reads apply: for SELECT (or ALL), on a table with
    -- row-level security on, for PUBLIC or helix's owner. (For a role the
    -- owner has the privileges of too, but helix reads nothing while it
    -- has any: see _check_owner_roles.)
    pol AS (
        SELECT p.oid, p.polrelid FROM pg_policy p
        JOIN pg_class c ON c.oid = p.polrelid AND c.relrowsecurity
        WHERE p.polcmd IN ('r', '*')
          AND (0 = ANY (p.polroles) OR (SELECT oid FROM owner) = ANY (p.polroles))
    ),
    -- A view's query (its ON SELECT rule); rules for other commands never
    -- run on a read.
    sel AS (SELECT rw.oid, rw.ev_class FROM pg_rewrite rw WHERE rw.ev_type = '1'),
    edge(parent, child) AS (
        SELECT i.inhparent, i.inhrelid FROM pg_inherits i
        UNION ALL
        SELECT pol.polrelid, d.refobjid FROM pol
        JOIN pg_depend d ON d.classid = 'pg_policy'::regclass AND d.objid = pol.oid AND d.refclassid = 'pg_class'::regclass
        UNION ALL
        SELECT sel.ev_class, d.refobjid FROM sel
        JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = sel.oid AND d.refclassid = 'pg_class'::regclass
        WHERE d.refobjid <> sel.ev_class
    ),
    rels(relid) AS (
        SELECT unnest(p_relids)
        UNION
        SELECT e.child FROM rels JOIN edge e ON e.parent = rels.relid
    ),
    -- Each piece of code, with the relation (or domain) it belongs to.
    code0(classid, objid, belongs) AS (
        SELECT 'pg_policy'::regclass::oid, pol.oid, pol.polrelid FROM pol WHERE pol.polrelid IN (SELECT relid FROM rels)
        UNION ALL
        SELECT 'pg_rewrite'::regclass, sel.oid, sel.ev_class FROM sel WHERE sel.ev_class IN (SELECT relid FROM rels)
        UNION ALL
        SELECT 'pg_class'::regclass, i.indexrelid, i.indrelid FROM pg_index i WHERE i.indrelid IN (SELECT relid FROM rels)
        UNION ALL
        SELECT 'pg_statistic_ext'::regclass, x.oid, x.stxrelid FROM pg_statistic_ext x WHERE x.stxrelid IN (SELECT relid FROM rels)
        UNION ALL
        SELECT 'pg_constraint'::regclass, c.oid, c.conrelid FROM pg_constraint c WHERE c.conrelid IN (SELECT relid FROM rels) AND c.contype = 'c'
        UNION ALL
        SELECT 'pg_attrdef'::regclass, ad.oid, ad.adrelid FROM pg_attrdef ad
        JOIN pg_attribute a ON a.attrelid = ad.adrelid AND a.attnum = ad.adnum
        WHERE ad.adrelid IN (SELECT relid FROM rels) AND a.attgenerated = 'v'
    ),
    dom(typ) AS (
        SELECT d.refobjid FROM code0
        JOIN pg_depend d ON d.classid = code0.classid AND d.objid = code0.objid AND d.refclassid = 'pg_type'::regclass
        UNION
        SELECT t.typbasetype FROM dom JOIN pg_type t ON t.oid = dom.typ WHERE t.typtype = 'd'
    ),
    code(classid, objid, belongs) AS (
        SELECT * FROM code0
        UNION ALL
        SELECT 'pg_constraint'::regclass, c.oid, c.contypid FROM pg_constraint c WHERE c.contypid IN (SELECT typ FROM dom)
    ),
    coltypes(typ) AS (
        SELECT DISTINCT tp.typ FROM pg_attribute a, helix_ai._type_paths(a.atttypid) AS tp
        WHERE a.attrelid = ANY (p_relids) AND a.attnum > 0 AND NOT a.attisdropped
    ),
    used(classid, objid, belongs, fn, via) AS (
        SELECT code.classid, code.objid, code.belongs, d.refobjid, 0::oid FROM code
        JOIN pg_depend d ON d.classid = code.classid AND d.objid = code.objid AND d.refclassid = 'pg_proc'::regclass
        UNION ALL
        SELECT code.classid, code.objid, code.belongs, f.fn, o.oid FROM code
        JOIN pg_depend d ON d.classid = code.classid AND d.objid = code.objid AND d.refclassid = 'pg_operator'::regclass
        JOIN pg_operator o ON o.oid = d.refobjid
        CROSS JOIN LATERAL (VALUES (o.oprcode::oid), (o.oprrest::oid), (o.oprjoin::oid)) AS f(fn)
        WHERE f.fn <> 0
        UNION ALL
        SELECT 'pg_cast'::regclass, c.oid, c.castsource, c.castfunc, c.casttarget FROM pg_cast c
        WHERE c.castfunc <> 0
          AND ((c.castsource IN (SELECT typ FROM coltypes) AND c.casttarget IN ('text'::regtype, 'json'::regtype))
               OR (c.castsource = 'text'::regtype AND c.casttarget IN (SELECT typ FROM coltypes)))
    )
    SELECT format('%s uses %s, owned by %s', pg_describe_object(u.classid, u.objid, 0),
                  pg_describe_object('pg_proc'::regclass, u.fn, 0), pg_get_userbyid(p.proowner)),
           ARRAY[u.objid, u.belongs, u.fn, u.via] || (SELECT array_agg(relid) FROM rels)
    FROM used u JOIN pg_proc p ON p.oid = u.fn
    WHERE p.proowner NOT IN (SELECT oid FROM trusted)
    ORDER BY 1
$$;

REVOKE ALL ON FUNCTION helix_ai._code_problems(oid[]) FROM PUBLIC;

-- _code_problem (0.3.1): the first of _code_problems, or NULL.
CREATE OR REPLACE FUNCTION helix_ai._code_problem(p_relids oid[])
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT problem FROM helix_ai._code_problems(p_relids) LIMIT 1
$$;

REVOKE ALL ON FUNCTION helix_ai._code_problem(oid[]) FROM PUBLIC;

-- _check_owner_roles (0.3.1): raise if the current role (helix's owner,
-- in helix's functions) has the privileges of another role (as
-- check_install() reports). Row-level security policies for that role
-- would then apply to helix's reads of registered tables, and run their
-- code with helix's privileges. A superuser bypasses row-level security. Role membership
-- changes fire no event trigger, so this is checked before each read.
CREATE OR REPLACE FUNCTION helix_ai._check_owner_roles()
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_roles text;
BEGIN
    SELECT string_agg(quote_ident(r.rolname), ', ' ORDER BY r.rolname) INTO v_roles
    FROM pg_roles r
    WHERE r.rolname <> current_user AND pg_has_role(current_user, r.oid, 'USAGE')
      AND NOT (SELECT u.rolsuper FROM pg_roles u WHERE u.rolname = current_user);
    IF v_roles IS NOT NULL THEN
        RAISE EXCEPTION 'helix: % has the privileges of %: policies for those roles would run with helix''s privileges, so helix reads no registered table', current_user, v_roles
            USING HINT = format('REVOKE %s FROM %I (check_install() lists it).', v_roles, current_user);
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._check_owner_roles() FROM PUBLIC;

-- _check_reads (0.3.1): raise unless helix may read registered table
-- p_relid as its owner now: the owner has no other role's privileges, and
-- the table has no code that is not trusted (_code_problems). The schema-
-- change guard refuses such code when a command adds it; this also covers
-- what no event trigger sees (a role granted, a function's owner changed by
-- REASSIGN OWNED, a superuser made an ordinary role). Checked before each
-- read; it costs a catalog query.
CREATE OR REPLACE FUNCTION helix_ai._check_reads(p_relid oid)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_problem text;
BEGIN
    PERFORM helix_ai._check_owner_roles();
    v_problem := helix_ai._code_problem(ARRAY[p_relid]);
    IF v_problem IS NOT NULL THEN
        RAISE EXCEPTION 'helix: % is registered: %; helix reads none of its rows until that is fixed (helix would run it as its owner, which acts for every tenant)', p_relid::regclass, v_problem
            USING HINT = 'Only functions owned by a superuser or by helix_ai''s owner may run when helix reads a registered table (check_install() lists what does not).';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai._check_reads(oid) FROM PUBLIC;
