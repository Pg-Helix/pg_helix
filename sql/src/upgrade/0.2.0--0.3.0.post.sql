-- Upgrade 0.2.0 -> 0.3.0, part 2: data changes that need the new functions.

-- New in 0.3.0 (the generated function part leaves grants out).
REVOKE ALL ON FUNCTION helix_ai._reads_all_rows(oid) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._holds(helix_ai.job, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._backfill_one(helix_ai.source, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._row_lookup_sql(helix_ai.source, oid, text[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.requeue_waiting(bigint, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.backfill(bigint, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.backfill(bigint, integer, boolean) TO PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._lease_live(helix_ai.job, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.check_consistency(bigint) FROM PUBLIC;

-- Functions this upgrade adds belong to the role running it. Give them to
-- helix_ai's owner now, as the post-install ownership script would: helix's
-- own functions run as that owner and call them, so until then every worker
-- call would fail.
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
