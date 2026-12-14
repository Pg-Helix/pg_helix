-- The deleted row stays deleted, with no open job.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_status helix_ai.pseudo_column_status;
    v_open   int;
BEGIN
    SELECT dv.status INTO v_status FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id WHERE s.table_name = 'cc_bf';
    SELECT count(*) INTO v_open FROM helix_ai.job WHERE completed_at IS NULL;
    IF v_status IS DISTINCT FROM 'deleted' OR v_open <> 0 THEN
        RAISE EXCEPTION 'expected the deleted row to stay deleted with no open job, got % and % open job(s)', v_status, v_open;
    END IF;
END $$;
