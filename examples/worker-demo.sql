-- Rows for examples/worker.py to process (run after setup.sql), used by
-- ci/run-tests.sh and examples/docker-quickstart.sh.
SET helix.tenant = 'demo';
CREATE TABLE public.notes (id bigint PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'notes', 'embed-demo', 'rev1', 'pipeline-v1', 3, 'cosine') IS NOT NULL AS registered;
INSERT INTO public.notes SELECT g, 'note ' || g FROM generate_series(1, 5) g;
SELECT id, body, ai_status FROM public.notes_ai ORDER BY id;
