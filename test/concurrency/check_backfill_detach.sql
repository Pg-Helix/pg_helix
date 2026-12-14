-- Only the row still in the table was queued.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_live text;
BEGIN
    SELECT string_agg(dv.source_key ->> 'id', ',' ORDER BY dv.source_key ->> 'id') INTO v_live
    FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_bfp' AND dv.status <> 'deleted';
    IF v_live IS DISTINCT FROM '11' THEN
        RAISE EXCEPTION 'expected a live value for row 11 only, got %', v_live;
    END IF;
END $$;
