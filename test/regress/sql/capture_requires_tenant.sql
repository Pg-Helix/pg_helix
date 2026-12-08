-- A registered table's capture trigger never drops a change silently. A
-- write from a session whose helix.tenant does not see the registration
-- (unset, or another tenant) is an error, and so is TRUNCATE, which row
-- triggers cannot see.
\set VERBOSITY terse
CREATE TABLE public.cap_t (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cap-tenant';
SELECT helix_ai.register_source('public', 'cap_t', 'embed-v1', 'rev1', 'pipeline-v1') AS cap_source_id \gset
INSERT INTO public.cap_t VALUES (1, 'one'), (2, 'two');

-- No tenant set.
RESET helix.tenant;
INSERT INTO public.cap_t VALUES (3, 'three');
UPDATE public.cap_t SET body = 'uno' WHERE id = 1;
DELETE FROM public.cap_t WHERE id = 2;

-- Another tenant.
SET helix.tenant = 'cap-other-tenant';
INSERT INTO public.cap_t VALUES (3, 'three');
UPDATE public.cap_t SET body = 'uno' WHERE id = 1;
DELETE FROM public.cap_t WHERE id = 2;

-- TRUNCATE, even from the registering tenant.
SET helix.tenant = 'cap-tenant';
TRUNCATE public.cap_t;

-- None of those writes happened.
SELECT id, body FROM public.cap_t ORDER BY id;
SELECT count(*) AS jobs FROM helix_ai.job WHERE source_id = :cap_source_id;

-- The registering tenant's writes are captured as before.
INSERT INTO public.cap_t VALUES (3, 'three');
UPDATE public.cap_t SET body = 'uno' WHERE id = 1;
DELETE FROM public.cap_t WHERE id = 2;
SELECT id, body FROM public.cap_t ORDER BY id;
SELECT source_key, status FROM helix_ai.status WHERE source_id = :cap_source_id ORDER BY source_key;
SELECT count(*) AS jobs FROM helix_ai.job WHERE source_id = :cap_source_id;

-- A second registration on the table adds no second trigger of either kind.
SELECT helix_ai.register_source('public', 'cap_t', 'embed-v1', 'rev2', 'pipeline-v1') IS NOT NULL AS registered_rev2;
SELECT tgname FROM pg_catalog.pg_trigger
WHERE tgrelid = 'public.cap_t'::regclass AND NOT tgisinternal ORDER BY tgname;
\set VERBOSITY default
