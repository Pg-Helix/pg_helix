-- The claim left the job alone (the value was locked): the job is still
-- open, not dead-lettered, and the value waits for it.
SET helix.tenant = 'cc-tenant';
DO $$
DECLARE
    v_status helix_ai.pseudo_column_status;
    v_open   int;
    v_dead   int;
    v_claim  text;
BEGIN
    SELECT outcome INTO v_claim FROM public.cc_dl_results WHERE session = 'claim';
    SELECT dv.status INTO v_status FROM helix_ai.derived_value dv;
    SELECT count(*) FILTER (WHERE completed_at IS NULL AND NOT dead_letter), count(*) FILTER (WHERE dead_letter)
    INTO v_open, v_dead FROM helix_ai.job;
    IF v_claim IS DISTINCT FROM 'none' OR v_status IS DISTINCT FROM 'pending' OR v_open <> 1 OR v_dead <> 0 THEN
        RAISE EXCEPTION 'expected claim none, the value pending with its job open and none dead-lettered; got %, %, % open, % dead-lettered',
            v_claim, v_status, v_open, v_dead;
    END IF;
END $$;
