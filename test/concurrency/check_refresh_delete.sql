-- A DELETE that commits while request_refresh waits must win: the key
-- stays 'deleted' and no job is queued for it.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_outcome text;
    v_status  helix_ai.pseudo_column_status;
    v_jobs    int;
BEGIN
    SELECT outcome INTO v_outcome FROM public.cc_refresh_results WHERE session = 'refresh';
    IF v_outcome IS DISTINCT FROM 'error P0001 helix: source key {"id": "1"} is deleted; cannot request a refresh' THEN
        RAISE EXCEPTION 'expected request_refresh to refuse the deleted key, got %', COALESCE(v_outcome, 'nothing');
    END IF;

    SELECT dv.status INTO v_status
    FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_refresh';
    IF v_status IS DISTINCT FROM 'deleted' THEN
        RAISE EXCEPTION 'expected status deleted, got %', v_status;
    END IF;

    -- Only the INSERT in setup queued a job.
    SELECT count(*) INTO v_jobs FROM helix_ai.job j JOIN helix_ai.source s ON s.id = j.source_id
    WHERE s.table_name = 'cc_refresh';
    IF v_jobs IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'expected 1 job (from the INSERT), found %', v_jobs;
    END IF;
END $$;
