-- Both finished (no deadlock). The claim found the row's value locked by
-- the writer, so it left the old job alone (0.3.0: dead-lettering it then
-- could leave the value waiting with no job), and the writer's change
-- superseded it: the row is pending with one open job for its new content.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_writer text;
    v_claim  text;
    v_status helix_ai.pseudo_column_status;
    v_dead   int;
    v_open   int;
BEGIN
    SELECT outcome INTO v_writer FROM public.cc_dw_results WHERE session = 'writer';
    SELECT outcome INTO v_claim FROM public.cc_dw_results WHERE session = 'claim';
    IF v_writer IS DISTINCT FROM 'committed' OR v_claim IS DISTINCT FROM 'none' THEN
        RAISE EXCEPTION 'expected writer committed and claim none, got % and %', v_writer, v_claim;
    END IF;
    SELECT dv.status INTO v_status FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_dw';
    SELECT count(*) FILTER (WHERE j.closed_reason = 'superseded'),
           count(*) FILTER (WHERE j.completed_at IS NULL
                              AND j.source_digest = (SELECT helix_ai._row_digest(r) FROM public.cc_dw r WHERE id = 1))
    INTO v_dead, v_open
    FROM helix_ai.job j JOIN helix_ai.source s ON s.id = j.source_id WHERE s.table_name = 'cc_dw';
    IF v_status IS DISTINCT FROM 'pending' OR v_dead IS DISTINCT FROM 1 OR v_open IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'expected pending, 1 superseded, 1 open for new content; got %, %, %', v_status, v_dead, v_open;
    END IF;
END $$;
