-- The REFRESH: reads the row while the writer's change is uncommitted.
-- An error is recorded, not raised, so the DELETE scenario can check it.
SET helix.tenant = 'cc-tenant';
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
DO $$
DECLARE
    v_outcome text;
BEGIN
    BEGIN
        SELECT 'job ' || helix_ai.request_refresh(s.id, '{"id": 1}') INTO v_outcome
        FROM helix_ai.source s WHERE s.table_name = 'cc_refresh';
    EXCEPTION WHEN OTHERS THEN
        v_outcome := 'error ' || SQLSTATE || ' ' || SQLERRM;
    END;
    INSERT INTO public.cc_refresh_results (session, outcome) VALUES ('refresh', v_outcome);
END $$;
