-- unregister_source (0.4.0): remove a registration, its values and jobs,
-- and <table>_ai if it shows this registration's values.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k19', NULL);
SET helix.tenant = 'k19';
CREATE TABLE public.k19_docs (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'k19_docs', 'k19-model', 'rev1', 'pipeline-v1') AS k19_first \gset
SELECT helix_ai.register_source('public', 'k19_docs', 'k19-model', 'rev2', 'pipeline-v1') AS k19_second \gset
INSERT INTO public.k19_docs VALUES (1, 'a'), (2, 'b');
-- Refusals name source ids, which depend on earlier tests: shown as <id>.
CREATE FUNCTION pg_temp.k19_try(p_id bigint) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM helix_ai.unregister_source(p_id);
    RETURN 'unregistered';
EXCEPTION WHEN OTHERS THEN
    RETURN regexp_replace(SQLERRM, '(source |\(|, )\d+', '\1<id>', 'g');
END $$;

-- The registration <table>_ai shows cannot go while another remains:
-- readers would silently see the other one's values.
SELECT pg_temp.k19_try(:k19_first);
-- The other one can; its values and jobs go with it, the view stays.
SELECT helix_ai.unregister_source(:k19_second);
SELECT count(*) AS values_of_second FROM helix_ai.derived_value WHERE source_id = :k19_second;
SELECT count(*) AS jobs_of_second FROM helix_ai.job WHERE source_id = :k19_second;
SELECT id, ai_status FROM public.k19_docs_ai ORDER BY id;

-- Not one of this tenant's, or not one at all.
SELECT pg_temp.k19_try(999999);
RESET helix.tenant;
SELECT helix_ai.unregister_source(:k19_first);
SET helix.tenant = 'k19';
-- A caller who could not add the trigger cannot remove the registration.
CREATE ROLE k19_reader NOLOGIN;
GRANT USAGE ON SCHEMA helix_ai TO k19_reader;
GRANT SELECT ON public.k19_docs TO k19_reader;
SET ROLE k19_reader;
SELECT helix_ai.unregister_source(:k19_first);
RESET ROLE;

-- The last one: the view goes. helix_owner cannot drop the table's
-- triggers (only its owner can): they stay, and do nothing.
SELECT helix_ai.unregister_source(:k19_first);
SELECT to_regclass('public.k19_docs_ai') AS view_left;
SELECT tgname FROM pg_trigger WHERE tgrelid = 'public.k19_docs'::regclass AND NOT tgisinternal ORDER BY 1;
INSERT INTO public.k19_docs VALUES (3, 'c');
UPDATE public.k19_docs SET body = 'z';
DELETE FROM public.k19_docs WHERE id = 1;
RESET helix.tenant;
INSERT INTO public.k19_docs VALUES (4, 'd');
TRUNCATE public.k19_docs;
SET helix.tenant = 'k19';
SELECT count(*) AS values_left FROM helix_ai.derived_value WHERE source_id IN (:k19_first, :k19_second);
-- Schema changes are no concern of helix's any more.
ALTER TABLE public.k19_docs ADD COLUMN extra int;
ALTER TABLE public.k19_docs RENAME TO k19_docs_renamed;
ALTER TABLE public.k19_docs_renamed RENAME TO k19_docs;
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE '%k19%';

-- Registering again uses the triggers left behind.
INSERT INTO public.k19_docs VALUES (1, 'a');
SELECT helix_ai.register_source('public', 'k19_docs', 'k19-model', 'rev1', 'pipeline-v1', p_columns => '{body}') AS k19_again \gset
SELECT tgname FROM pg_trigger WHERE tgrelid = 'public.k19_docs'::regclass AND NOT tgisinternal ORDER BY 1;
SELECT helix_ai.backfill(:k19_again);
INSERT INTO public.k19_docs VALUES (2, 'b');
SELECT id, ai_status FROM public.k19_docs_ai ORDER BY id;
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE '%k19%';

-- Replacing a registration (here: to cover the whole row) in one
-- transaction, so no write meets the table unregistered.
BEGIN;
SELECT helix_ai.unregister_source(:k19_again);
SELECT helix_ai.register_source('public', 'k19_docs', 'k19-model', 'rev1', 'pipeline-v1') IS NOT NULL AS replaced;
COMMIT;
SELECT helix_ai.backfill(s.id) FROM helix_ai.source s WHERE s.table_name = 'k19_docs';
SELECT id, ai_status FROM public.k19_docs_ai ORDER BY id;
-- While registered, its trigger cannot be marked as unregistered by hand.
CREATE OR REPLACE TRIGGER helix_ai_capture AFTER INSERT OR UPDATE OR DELETE ON public.k19_docs
    FOR EACH ROW EXECUTE FUNCTION helix_ai._capture_change('unregistered');
-- A new registration replaces the trigger (to wait for writes in flight),
-- which would reset ENABLE ALWAYS (only the table's owner can set it):
-- refused. A repeat call changes nothing, so it goes through. The table's
-- owner does it in one transaction.
ALTER TABLE public.k19_docs ENABLE ALWAYS TRIGGER helix_ai_capture;
SELECT helix_ai.register_source('public', 'k19_docs', 'k19-model', 'rev1', 'pipeline-v1') IS NOT NULL AS repeated;
SELECT helix_ai.register_source('public', 'k19_docs', 'k19-model', 'rev9', 'pipeline-v1');
BEGIN;
ALTER TABLE public.k19_docs ENABLE TRIGGER helix_ai_capture;
SELECT helix_ai.register_source('public', 'k19_docs', 'k19-model', 'rev9', 'pipeline-v1') AS k19_rev9 \gset
ALTER TABLE public.k19_docs ENABLE ALWAYS TRIGGER helix_ai_capture;
COMMIT;
SELECT tgenabled FROM pg_trigger WHERE tgrelid = 'public.k19_docs'::regclass AND tgname = 'helix_ai_capture';
ALTER TABLE public.k19_docs ENABLE TRIGGER helix_ai_capture;
SELECT helix_ai.unregister_source(:k19_rev9);

-- A partitioned table: helix forgets its partitions; a partition created
-- afterwards is no concern.
CREATE TABLE public.k19_parts (id int PRIMARY KEY, body text) PARTITION BY RANGE (id);
CREATE TABLE public.k19_parts_1 PARTITION OF public.k19_parts FOR VALUES FROM (0) TO (100);
SELECT helix_ai.register_source('public', 'k19_parts', 'k19-model', 'rev1', 'pipeline-v1') AS k19_parts_id \gset
INSERT INTO public.k19_parts VALUES (1, 'x');
SELECT count(*) AS partitions_known FROM helix_ai.partition WHERE root = 'public.k19_parts'::regclass;
SELECT helix_ai.unregister_source(:k19_parts_id);
SELECT count(*) AS partitions_known FROM helix_ai.partition WHERE root = 'public.k19_parts'::regclass;
CREATE TABLE public.k19_parts_2 PARTITION OF public.k19_parts FOR VALUES FROM (100) TO (200);
INSERT INTO public.k19_parts VALUES (150, 'y');
ALTER TABLE public.k19_parts DETACH PARTITION public.k19_parts_1;
TRUNCATE public.k19_parts_1;

-- REPEATABLE READ: the snapshot predates the writes register_source waited
-- for, so backfill in the same transaction is refused; afterwards it runs.
CREATE TABLE public.k19_rr (id int PRIMARY KEY, body text);
INSERT INTO public.k19_rr VALUES (1, 'a');
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT helix_ai.register_source('public', 'k19_rr', 'k19-model', 'rev1', 'pipeline-v1') AS k19_rr \gset
DO $$
BEGIN
    PERFORM helix_ai.backfill(s.id) FROM helix_ai.source s WHERE s.table_name = 'k19_rr';
EXCEPTION WHEN object_not_in_prerequisite_state THEN
    RAISE NOTICE '%', regexp_replace(SQLERRM, 'source \d+', 'source <id>');
END $$;
COMMIT;
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT helix_ai.backfill(:k19_rr);
SELECT helix_ai.backfill(:k19_rr, p_restart => true);
COMMIT;
SELECT helix_ai.unregister_source(:k19_rr);

-- A registration whose table was renamed while event triggers were off:
-- only a superuser removes it; the renamed table's trigger is left as it
-- was, and check_install() lists it.
CREATE TABLE public.k19_lost (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'k19_lost', 'k19-model', 'rev1', 'pipeline-v1') AS k19_lost \gset
SET session_replication_role = replica;
ALTER TABLE public.k19_lost RENAME TO k19_lost_renamed;
RESET session_replication_role;
SELECT helix_ai.unregister_source(:k19_lost);
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE '%k19_lost%';
DROP TRIGGER helix_ai_capture ON public.k19_lost_renamed;
DROP TRIGGER helix_ai_no_truncate ON public.k19_lost_renamed;
SELECT problem FROM helix_ai.check_install() WHERE problem LIKE '%k19_lost%';
RESET helix.tenant;
