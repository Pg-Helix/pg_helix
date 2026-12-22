-- Both finished (no deadlock); the app's write is in, the registration gone.
SET helix.tenant = 'cc-tenant';
DO $$
BEGIN
    IF (SELECT count(*) FROM public.cc_ur_results) <> 2 THEN
        RAISE EXCEPTION 'expected both sessions to finish';
    END IF;
    IF (SELECT body FROM public.cc_ur WHERE id = 1) <> 'new' THEN
        RAISE EXCEPTION 'the app''s write is missing';
    END IF;
    IF EXISTS (SELECT 1 FROM helix_ai.source) OR EXISTS (SELECT 1 FROM helix_ai.derived_value) OR to_regclass('public.cc_ur_ai') IS NOT NULL THEN
        RAISE EXCEPTION 'something of the registration is left';
    END IF;
END $$;
