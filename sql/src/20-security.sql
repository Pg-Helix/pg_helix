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
