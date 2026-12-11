-- Keyed lookups use an index under derived_value's row-level security
-- (0.2.0). jsonb = is not leakproof, so PostgreSQL would not use the key
-- index beneath the RLS policies: in 0.1.0 a point read of <table>_ai, and
-- every captured write, scanned all of a registration's values. Lookups
-- now go through source_key_text (text = is leakproof).
SET helix.tenant = 'k4-tenant';
CREATE TABLE public.k11_docs (id int PRIMARY KEY, body text);
INSERT INTO public.k11_docs SELECT g, 'row ' || g FROM generate_series(1, 5000) g;
SELECT helix_ai.register_source('public', 'k11_docs', 'k11-model', 'rev1', 'pipeline-v1') AS k11_source_id \gset
SELECT helix_ai.backfill(:k11_source_id, 10000) AS queued;
ANALYZE public.k11_docs, helix_ai.derived_value;

CREATE ROLE k11_reader NOLOGIN;
GRANT helix_app TO k11_reader;
GRANT USAGE ON SCHEMA helix_ai TO k11_reader;
GRANT SELECT ON public.k11_docs, helix_ai.derived_value TO k11_reader;
SET ROLE k11_reader;
-- (Plan text differs between PostgreSQL versions: look for the index.)
DO $$
DECLARE
    v_line text;
    v_used boolean := false;
BEGIN
    FOR v_line IN EXECUTE 'EXPLAIN (COSTS OFF) SELECT id, ai_status FROM public.k11_docs_ai WHERE id = 2500' LOOP
        v_used := v_used OR v_line LIKE '%Index Scan using derived_value_key_text_idx on derived_value%';
    END LOOP;
    RAISE NOTICE 'point read uses the key index: %', v_used;
END $$;
SELECT id, ai_status FROM public.k11_docs_ai WHERE id = 2500;
RESET ROLE;
RESET helix.tenant;

DROP TABLE public.k11_docs CASCADE;
DROP OWNED BY k11_reader;
DROP ROLE k11_reader;
