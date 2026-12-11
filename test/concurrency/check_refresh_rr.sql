-- In REPEATABLE READ, request_refresh cannot read the writer's newer row,
-- so it must fail with a serialization error, and the sidecar keeps the
-- writer's newer digest.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_outcome text;
    v_digest  text;
BEGIN
    SELECT outcome INTO v_outcome FROM public.cc_refresh_results WHERE session = 'refresh';
    IF v_outcome IS NULL OR v_outcome NOT LIKE 'error 40001 %' THEN
        RAISE EXCEPTION 'expected a serialization failure, got %', COALESCE(v_outcome, 'nothing');
    END IF;

    SELECT dv.source_digest INTO v_digest
    FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_refresh';
    IF v_digest IS DISTINCT FROM (SELECT helix_ai._row_digest(r) FROM public.cc_refresh r WHERE id = 1) THEN
        RAISE EXCEPTION 'sidecar digest % is not the current row''s digest', v_digest;
    END IF;
END $$;
