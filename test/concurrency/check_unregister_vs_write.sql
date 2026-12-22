-- Both finished; the writer's row is in the table, and nothing of the
-- registration is left: no value (not even the one the writer's capture
-- added), no job, no view.
SET helix.tenant = 'cc-tenant';
DO $$
BEGIN
    IF (SELECT count(*) FROM public.cc_uw_results) <> 2 THEN
        RAISE EXCEPTION 'expected both sessions to finish, got %', (SELECT string_agg(session, ', ') FROM public.cc_uw_results);
    END IF;
    IF (SELECT count(*) FROM public.cc_uw) <> 2 THEN
        RAISE EXCEPTION 'the writer''s row is missing';
    END IF;
    IF EXISTS (SELECT 1 FROM helix_ai.source) OR EXISTS (SELECT 1 FROM helix_ai.derived_value) OR EXISTS (SELECT 1 FROM helix_ai.job)
       OR to_regclass('public.cc_uw_ai') IS NOT NULL THEN
        RAISE EXCEPTION 'something of the registration is left: sources %, values %, jobs %, view %',
            (SELECT count(*) FROM helix_ai.source), (SELECT count(*) FROM helix_ai.derived_value),
            (SELECT count(*) FROM helix_ai.job), to_regclass('public.cc_uw_ai');
    END IF;
END $$;
