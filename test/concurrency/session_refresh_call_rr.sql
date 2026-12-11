-- REPEATABLE READ variant of session_refresh_call.sql: the snapshot is
-- taken while the writer's UPDATE is uncommitted, so request_refresh must
-- raise a serialization failure rather than store the older digest.
SET helix.tenant = 'cc-tenant';
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
BEGIN ISOLATION LEVEL REPEATABLE READ;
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
COMMIT;
