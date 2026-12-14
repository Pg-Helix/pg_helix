-- One value, pending for the row's committed content, with one open job.
-- (check_consistency, run after every scenario, compares the digests.)
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_status helix_ai.pseudo_column_status;
    v_open   int;
BEGIN
    SELECT dv.status INTO STRICT v_status FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id WHERE s.table_name = 'cc_bf';
    SELECT count(*) INTO v_open FROM helix_ai.job WHERE completed_at IS NULL;
    IF v_status IS DISTINCT FROM 'pending' OR v_open <> 1 THEN
        RAISE EXCEPTION 'expected pending with one open job, got % and % open job(s)', v_status, v_open;
    END IF;
END $$;
