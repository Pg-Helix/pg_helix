-- The sidecar must hold the digest of the row as it is NOW (the writer's
-- committed 'new' body), never the 'old' digest request_refresh read
-- before the writer committed (R6).
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_outcome text;
    v_digest  text;
    v_status  helix_ai.pseudo_column_status;
BEGIN
    SELECT outcome INTO v_outcome FROM public.cc_refresh_results WHERE session = 'refresh';
    IF v_outcome IS NULL OR v_outcome NOT LIKE 'job %' THEN
        RAISE EXCEPTION 'expected request_refresh to return a job, got %', COALESCE(v_outcome, 'nothing');
    END IF;

    SELECT dv.source_digest, dv.status INTO v_digest, v_status
    FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_refresh';

    IF v_digest IS DISTINCT FROM (SELECT helix_ai._row_digest(r) FROM public.cc_refresh r WHERE id = 1) THEN
        RAISE EXCEPTION 'sidecar digest % is not the current row''s digest (old row digest: %)',
            v_digest, helix_ai._row_digest(ROW(1, 'old')::public.cc_refresh);
    END IF;
    IF v_status IS DISTINCT FROM 'pending' THEN
        RAISE EXCEPTION 'expected status pending, got %', v_status;
    END IF;
END $$;
