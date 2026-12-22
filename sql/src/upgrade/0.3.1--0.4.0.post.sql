-- Upgrade 0.3.1 -> 0.4.0, part 2: changes that need the new functions.

-- New in 0.4.0 (the generated function part leaves grants out).
REVOKE ALL ON FUNCTION helix_ai._view_source(oid) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.unregister_source(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.unregister_source(bigint) TO PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._lock_writes(regclass, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._capture_root(regclass) FROM PUBLIC;

-- <table>_ai gains ai_ready_value: ai_value when ai_status is 'ready', else
-- NULL. Each view keeps its definition (its columns were fixed when it was
-- made, so the table may have others now), with the column added at the
-- end. Views are not extension members, and an extension script may not
-- CREATE OR REPLACE a non-member: each joins the extension just long
-- enough to be replaced (as in 0.2.0).
DO $$
DECLARE
    v_view regclass;
    v_def  text;
    v_new  text;
    v_opts text;
    v_path text := current_setting('search_path');
BEGIN
    -- Definitions read with qualified names.
    PERFORM set_config('search_path', 'pg_catalog, pg_temp', true);
    FOR v_view, v_opts IN
        -- Only each registration's own <schema>.<table>_ai, showing it.
        SELECT c.oid::regclass, array_to_string(c.reloptions, ', ')
        FROM helix_ai.source s
        JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
        JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = (s.table_name || '_ai')::name
        WHERE helix_ai._view_source(c.oid) = s.id
        ORDER BY c.oid
    LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid = v_view AND a.attname = 'ai_ready_value' AND NOT a.attisdropped) THEN
            RAISE WARNING 'helix upgrade: % already has a column ai_ready_value (its table''s): left as it is', v_view;
            CONTINUE;
        END IF;
        v_def := rtrim(pg_catalog.pg_get_viewdef(v_view), E'; \n');
        v_new := regexp_replace(v_def, '(dv\.generated_at AS ai_generated_at)',
                                '\1, CASE WHEN dv.status = ''ready''::helix_ai.pseudo_column_status THEN dv.value ELSE NULL::jsonb END AS ai_ready_value');
        IF v_new = v_def THEN
            RAISE WARNING 'helix upgrade: % is not as helix made it: left without ai_ready_value', v_view;
            CONTINUE;
        END IF;
        BEGIN
            EXECUTE format('ALTER EXTENSION helix ADD VIEW %s', v_view);
            EXECUTE format('CREATE OR REPLACE VIEW %s %s AS %s', v_view,
                           CASE WHEN v_opts IS NOT NULL THEN format('WITH (%s)', v_opts) ELSE '' END, v_new);
            EXECUTE format('ALTER EXTENSION helix DROP VIEW %s', v_view);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'helix upgrade: could not add ai_ready_value to %: %', v_view, SQLERRM;
        END;
    END LOOP;
    PERFORM set_config('search_path', v_path, true);
END;
$$;
