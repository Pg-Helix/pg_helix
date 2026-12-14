-- The publish got the lock after the lease ran out: refused, the value not
-- stored, and the job still open for the next worker.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_worker text;
    v_status helix_ai.pseudo_column_status;
    v_open   int;
BEGIN
    IF (SELECT outcome FROM public.cc_lw_results WHERE session = 'worker_started_in_lease') IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'the worker''s publish did not start inside its lease: this run proves nothing';
    END IF;
    SELECT outcome INTO v_worker FROM public.cc_lw_results WHERE session = 'worker';
    IF v_worker IS DISTINCT FROM 'stale_lease' THEN
        RAISE EXCEPTION 'expected the worker''s publish after its lease ran out to be stale_lease, got %', v_worker;
    END IF;
    SELECT dv.status INTO v_status FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_lw';
    SELECT count(*) INTO v_open FROM helix_ai.job WHERE completed_at IS NULL;
    IF v_status IS DISTINCT FROM 'pending' OR v_open IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'expected pending with its job still open, got % and %', v_status, v_open;
    END IF;
END $$;
