-- Rev B's value waits for the row as the writer left it.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_status helix_ai.pseudo_column_status;
    v_digest text;
BEGIN
    IF (SELECT count(*) FROM public.cc_rw_results) <> 2 THEN
        RAISE EXCEPTION 'expected both sessions to finish';
    END IF;
    SELECT dv.status, dv.source_digest INTO v_status, v_digest
    FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id
    WHERE s.table_name = 'cc_rw' AND s.model_revision = 'cc-rev-b';
    IF v_status IS DISTINCT FROM 'pending'
       OR v_digest IS DISTINCT FROM (SELECT helix_ai._row_digest(r) FROM public.cc_rw r WHERE id = 1) THEN
        RAISE EXCEPTION 'expected a pending rev B value for the row''s new content, got % (digest of the old content: %)',
            v_status, v_digest = md5('(1,old)');
    END IF;
END $$;
