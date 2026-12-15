-- Upgrade 0.2.0 -> 0.3.0, part 2: data changes that need the new functions.

-- New in 0.3.0 (the generated function part leaves grants out).
REVOKE ALL ON FUNCTION helix_ai._reads_all_rows(oid) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._holds(helix_ai.job, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._backfill_one(helix_ai.source, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._row_lookup_sql(helix_ai.source, oid, text[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._columns_signature(oid, name[], name[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._columns_unchanged(text, oid, name[], name[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._guard_rewrite() FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.requeue_waiting(bigint, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.backfill(bigint, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.backfill(bigint, integer, boolean) TO PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._lease_live(helix_ai.job, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.check_consistency(bigint) FROM PUBLIC;

CREATE EVENT TRIGGER helix_ai_guard_ddl ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE', 'CREATE TABLE', 'ALTER SCHEMA', 'ALTER TRIGGER', 'ALTER TYPE')
    EXECUTE FUNCTION helix_ai._guard_ddl();
CREATE EVENT TRIGGER helix_ai_guard_rewrite ON table_rewrite
    EXECUTE FUNCTION helix_ai._guard_rewrite();

-- 0.2.0 registered unlogged tables too, which a crash empties with no row
-- trigger firing; 0.3.0 refuses them, and any later ALTER of them.
DO $$
DECLARE
    v_line text;
BEGIN
    FOR v_line IN
        SELECT format('source %s (%I.%I)', s.id, s.schema_name, s.table_name)
        FROM helix_ai.source s
        JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
        JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = s.table_name AND c.relkind IN ('r', 'p')
        WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_class pc
                      WHERE pc.oid IN (SELECT c.oid UNION SELECT relid FROM pg_catalog.pg_partition_tree(c.oid))
                        AND pc.relpersistence <> 'p')
        ORDER BY s.id
    LOOP
        RAISE WARNING 'helix upgrade: % is an unlogged table (or has an unlogged partition): a crash empties it while its values stay', v_line
            USING HINT = 'Make it logged: ALTER TABLE ... SET LOGGED.';
    END LOOP;
END $$;

-- 0.2.0 attached a partition helix_owner had no TRIGGER privilege on with
-- only a WARNING, leaving it without its TRUNCATE guard; 0.3.0 refuses that.
DO $$
DECLARE
    v_part regclass;
BEGIN
    FOR v_part IN
        SELECT p.part FROM helix_ai.partition p
        WHERE to_regclass(p.part::text) IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger g WHERE g.tgrelid = p.part AND g.tgname = 'helix_ai_no_truncate')
        ORDER BY 1
    LOOP
        RAISE WARNING 'helix upgrade: partition % has no TRUNCATE guard: a TRUNCATE of it is not refused', v_part
            USING HINT = 'Grant helix_owner TRIGGER on it, then call register_source for its partitioned table again (as a member of its tenant).';
    END LOOP;
END $$;

-- Registrations made before 0.3.0: their columns as they are now.
UPDATE helix_ai.source s
SET columns_signature = helix_ai._columns_signature(c.oid, s.key_columns, s.tracked_columns)
FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = s.schema_name AND c.relname = s.table_name AND c.relkind IN ('r', 'p');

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

-- Values that 0.3.0 would not have left as they are. Runs as the
-- superuser running ALTER EXTENSION, so it reads every row.
--   - A 'ready' value that does not fit its registration's dims (stored by
--     0.1.0, which took any value; the 0.1.0 -> 0.2.0 upgrade only warned)
--     becomes 'stale' and is computed again.
--   - A value left pending or stale with no open job (0.2.0 could leave
--     one when it dead-lettered a job) gets one: requeue_waiting.
DO $$
DECLARE
    s       helix_ai.source%ROWTYPE;
    v_fixed integer;
    v_one   bigint;
    v_bad   bigint;
    v_total bigint := 0;
BEGIN
    FOR s IN SELECT * FROM helix_ai.source ORDER BY id LOOP
        BEGIN
            IF s.dims IS NOT NULL THEN
                UPDATE helix_ai.derived_value dv SET status = 'stale'
                WHERE dv.source_id = s.id AND dv.status = 'ready'
                  AND NOT coalesce(jsonb_typeof(dv.value) = 'array' AND jsonb_array_length(dv.value) = s.dims
                                   AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(dv.value) AS e WHERE jsonb_typeof(e) <> 'number'), false);
                GET DIAGNOSTICS v_bad = ROW_COUNT;
                IF v_bad > 0 THEN
                    RAISE WARNING 'helix upgrade: source % (%.%, dims %): % ready value(s) are not a JSON array of dims numbers; they will be computed again',
                        s.id, s.schema_name, s.table_name, s.dims, v_bad
                        USING HINT = 'Make the worker publish an array of exactly dims numbers, or its jobs will be dead-lettered.';
                END IF;
            END IF;
            v_one := 0;
            IF to_regclass(format('%I.%I', s.schema_name, s.table_name)) IS NOT NULL THEN
                LOOP
                    v_fixed := helix_ai.requeue_waiting(s.id, 100000);
                    v_one := v_one + v_fixed;
                    EXIT WHEN v_fixed = 0;
                END LOOP;
            END IF;
            v_total := v_total + v_one;
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'helix upgrade: source % (%.%): values waiting with no job not requeued: %', s.id, s.schema_name, s.table_name, SQLERRM
                USING HINT = 'Fix the cause, then run SELECT helix_ai.requeue_waiting(<id>) as the extension owner until it returns 0.';
        END;
    END LOOP;
    IF v_total > 0 THEN
        RAISE WARNING 'helix upgrade: % value(s) that were waiting with no job (or did not fit dims) were queued again', v_total;
    END IF;
END $$;
