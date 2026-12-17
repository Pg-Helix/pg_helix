-- Schema changes, continued (0.3.0). In 0.2.0 each refused change below
-- went through: the row's content changed with no row trigger firing (a
-- column added to a whole-row registration), a table could be emptied by
-- a crash (unlogged), or helix's trigger could be renamed and then dropped
-- unnoticed.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k16', NULL);
SET helix.tenant = 'k16';

-- A whole-row registration: every column is part of the content.
CREATE TABLE public.k16_whole (id int PRIMARY KEY, body text, extra text);
SELECT helix_ai.register_source('public', 'k16_whole', 'k16-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
ALTER TABLE public.k16_whole ADD COLUMN lang text DEFAULT 'en';
ALTER TABLE public.k16_whole DROP COLUMN extra CASCADE;
-- A default for new rows changes no existing row's content: allowed. So
-- does renaming a type a column uses. A column's new name changes what a
-- worker is given (the row with its column names): refused (0.3.1).
ALTER TABLE public.k16_whole ALTER COLUMN body SET DEFAULT 'empty';
ALTER TABLE public.k16_whole RENAME COLUMN extra TO more;
CREATE TYPE public.k16_mood AS ENUM ('calm', 'busy');
CREATE TABLE public.k16_typed (id int PRIMARY KEY, mood public.k16_mood);
SELECT helix_ai.register_source('public', 'k16_typed', 'k16-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
ALTER TYPE public.k16_mood RENAME TO k16_feeling;
ALTER TABLE public.k16_typed ALTER COLUMN mood SET DEFAULT 'calm';
-- A new enum label changes no row; renaming one changes every row that
-- has it.
ALTER TYPE public.k16_feeling ADD VALUE 'tired';
ALTER TYPE public.k16_feeling RENAME VALUE 'calm' TO 'relaxed';

-- To add a column, replace the whole-row registration with one that has
-- p_columns, in one transaction. Removing it alone leaves <table>_ai,
-- which a new registration reports clearly.
SELECT id AS k16_whole_id FROM helix_ai.source WHERE table_name = 'k16_whole' \gset
BEGIN;
DELETE FROM helix_ai.source WHERE id = :k16_whole_id;
SELECT helix_ai.register_source('public', 'k16_whole', 'k16-model', 'rev1', 'pipeline-v1', p_columns => '{body}');
ROLLBACK;
BEGIN;
DROP VIEW public.k16_whole_ai;
DELETE FROM helix_ai.source WHERE id = :k16_whole_id;
SELECT helix_ai.register_source('public', 'k16_whole', 'k16-model', 'rev1', 'pipeline-v1', p_columns => '{body}') IS NOT NULL AS replaced;
COMMIT;
ALTER TABLE public.k16_whole ADD COLUMN lang text DEFAULT 'en';
INSERT INTO public.k16_whole (id, body) VALUES (1, 'captured');
SELECT dv.status FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id WHERE s.table_name = 'k16_whole';

-- With tracked columns, only the key and those columns count.
CREATE TABLE public.k16_tracked (id int PRIMARY KEY, body text, words int GENERATED ALWAYS AS (length(body)) STORED, note text);
SELECT helix_ai.register_source('public', 'k16_tracked', 'k16-model', 'rev1', 'pipeline-v1', p_columns => '{body, words}') IS NOT NULL AS registered;
ALTER TABLE public.k16_tracked ADD COLUMN lang text;
-- A change that rewrites the table can change rows with no row trigger
-- firing (a generated column's new expression; here a volatile default).
ALTER TABLE public.k16_tracked ADD COLUMN noise float DEFAULT random();
-- A tracked generated column's expression is part of what it covers: a
-- new one changes every row (on PostgreSQL 18, with no rewrite for a
-- virtual column), so dropping or changing it is refused.
ALTER TABLE public.k16_tracked ALTER COLUMN words DROP EXPRESSION;

-- Permanent tables only.
CREATE UNLOGGED TABLE public.k16_unlogged (id int PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k16_unlogged', 'k16-model', 'rev1', 'pipeline-v1');
ALTER TABLE public.k16_whole SET UNLOGGED;
CREATE TABLE public.k16_parts (id int PRIMARY KEY) PARTITION BY RANGE (id);
CREATE TABLE public.k16_parts_1 PARTITION OF public.k16_parts FOR VALUES FROM (0) TO (10);
SELECT helix_ai.register_source('public', 'k16_parts', 'k16-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
CREATE UNLOGGED TABLE public.k16_parts_2 PARTITION OF public.k16_parts FOR VALUES FROM (10) TO (20);
-- A registered table made unlogged behind the guard's back (as 0.2.0
-- allowed) can be made logged again: that rewrite keeps every row.
ALTER EVENT TRIGGER helix_ai_guard_ddl DISABLE;
ALTER EVENT TRIGGER helix_ai_guard_rewrite DISABLE;
ALTER TABLE public.k16_typed SET UNLOGGED;
ALTER EVENT TRIGGER helix_ai_guard_ddl ENABLE;
ALTER EVENT TRIGGER helix_ai_guard_rewrite ENABLE;
ALTER TABLE public.k16_typed SET LOGGED;
CREATE TEMP TABLE k16_temp (id int PRIMARY KEY);
DO $$
BEGIN
    PERFORM helix_ai.register_source(pg_my_temp_schema()::regnamespace::name, 'k16_temp', 'k16-model', 'rev1', 'pipeline-v1');
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE '%', regexp_replace(SQLERRM, 'pg_temp_\d+', 'pg_temp_<n>');
END $$;

-- helix's triggers keep their names; other triggers can be renamed.
ALTER TRIGGER helix_ai_capture ON public.k16_whole RENAME TO k16_capture;
ALTER TRIGGER helix_ai_no_truncate ON public.k16_whole RENAME TO k16_no_truncate;
CREATE FUNCTION public.k16_noop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
CREATE TRIGGER k16_mine AFTER INSERT ON public.k16_whole FOR EACH ROW EXECUTE FUNCTION public.k16_noop();
ALTER TRIGGER k16_mine ON public.k16_whole RENAME TO k16_still_mine;
SELECT tgname FROM pg_trigger WHERE tgrelid = 'public.k16_whole'::regclass AND NOT tgisinternal ORDER BY 1;
RESET helix.tenant;

DROP TABLE public.k16_whole, public.k16_tracked, public.k16_unlogged, public.k16_parts, public.k16_typed CASCADE;
DROP TYPE public.k16_feeling;
DROP FUNCTION public.k16_noop();
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k16';
