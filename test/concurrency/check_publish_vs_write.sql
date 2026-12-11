-- Both sessions finished (no deadlock), the writer's change won, and the
-- row has one open job, for its new content.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_writer text;
    v_worker text;
    v_status helix_ai.pseudo_column_status;
    v_open   int;
BEGIN
    SELECT outcome INTO v_writer FROM public.cc_pw_results WHERE session = 'writer';
    SELECT outcome INTO v_worker FROM public.cc_pw_results WHERE session = 'worker';
    IF v_writer IS DISTINCT FROM 'committed' OR v_worker IS DISTINCT FROM 'stale_source' THEN
        RAISE EXCEPTION 'expected writer committed and worker stale_source, got % and %', v_writer, v_worker;
    END IF;
    SELECT dv.status INTO v_status FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_pw';
    SELECT count(*) INTO v_open FROM helix_ai.job j JOIN helix_ai.source s ON s.id = j.source_id
    WHERE s.table_name = 'cc_pw' AND j.completed_at IS NULL
      AND j.source_digest = (SELECT helix_ai._row_digest(r) FROM public.cc_pw r WHERE id = 1);
    IF v_status IS DISTINCT FROM 'pending' OR v_open IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'expected pending with one open job for the new content, got % and %', v_status, v_open;
    END IF;
END $$;
