-- The break-it review of 0.3.0 (0.3.1). In 0.3.0 each refused change below
-- went through.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k18', NULL);
SET helix.tenant = 'k18';

-- H1: code a table's owner writes must not run as helix's owner, which acts
-- for every tenant. k18_owner is an ordinary role, member of tenant k18.
CREATE ROLE k18_owner NOLOGIN;
CREATE ROLE k18_app NOLOGIN;
GRANT CREATE ON SCHEMA public TO k18_owner;
GRANT USAGE ON SCHEMA helix_ai TO k18_owner;
SET ROLE k18_owner;
CREATE FUNCTION public.k18_fn() RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT true';
-- A row-level security policy for everyone (helix's owner too) calling it.
CREATE TABLE public.k18_rls (id int PRIMARY KEY, body text);
GRANT SELECT, TRIGGER ON public.k18_rls TO helix_owner;
ALTER TABLE public.k18_rls ENABLE ROW LEVEL SECURITY;
CREATE POLICY k18_all ON public.k18_rls USING (public.k18_fn());
SELECT helix_ai.register_source('public', 'k18_rls', 'k18-model', 'rev1', 'pipeline-v1');
-- The documented way: that policy for the application's roles only, and
-- one for helix_owner. Registered; adding code for everyone later, or
-- giving that policy to everyone, is refused.
DROP POLICY k18_all ON public.k18_rls;
CREATE POLICY k18_app_rows ON public.k18_rls TO k18_app USING (public.k18_fn());
CREATE POLICY k18_helix_rows ON public.k18_rls TO helix_owner USING (current_setting('helix.tenant', true) IS NOT NULL);
SELECT helix_ai.register_source('public', 'k18_rls', 'k18-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
CREATE POLICY k18_all ON public.k18_rls USING (public.k18_fn());
ALTER POLICY k18_app_rows ON public.k18_rls TO PUBLIC;
-- An index the planner reads (its predicate), and a cast on a key's type.
CREATE INDEX k18_partial ON public.k18_rls (id) WHERE public.k18_fn();
CREATE TYPE public.k18_color AS ENUM ('red', 'blue');
CREATE FUNCTION public.k18_color_text(public.k18_color) RETURNS text LANGUAGE sql AS 'SELECT $1::name::text';
CREATE TABLE public.k18_keyed (color public.k18_color PRIMARY KEY, body text);
GRANT SELECT, TRIGGER ON public.k18_keyed TO helix_owner;
SELECT helix_ai.register_source('public', 'k18_keyed', 'k18-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
CREATE CAST (public.k18_color AS text) WITH FUNCTION public.k18_color_text(public.k18_color);
-- A cast on a type no registered table uses is no concern of helix's.
CREATE TYPE public.k18_other AS ENUM ('x');
CREATE FUNCTION public.k18_other_text(public.k18_other) RETURNS text LANGUAGE sql AS 'SELECT $1::name::text';
CREATE CAST (public.k18_other AS text) WITH FUNCTION public.k18_other_text(public.k18_other);
CREATE TABLE public.k18_cast_first (o public.k18_other PRIMARY KEY);
GRANT SELECT, TRIGGER ON public.k18_cast_first TO helix_owner;
SELECT helix_ai.register_source('public', 'k18_cast_first', 'k18-model', 'rev1', 'pipeline-v1');
-- Code reached through another table: a policy using a table whose own
-- policy calls k18_fn, or a view that does.
CREATE TABLE public.k18_lookup (id int PRIMARY KEY);
ALTER TABLE public.k18_lookup ENABLE ROW LEVEL SECURITY;
CREATE POLICY k18_lookup_all ON public.k18_lookup USING (public.k18_fn());
CREATE TABLE public.k18_deep (id int PRIMARY KEY);
GRANT SELECT, TRIGGER ON public.k18_deep TO helix_owner;
ALTER TABLE public.k18_deep ENABLE ROW LEVEL SECURITY;
CREATE POLICY k18_deep_all ON public.k18_deep USING (EXISTS (SELECT 1 FROM public.k18_lookup l WHERE l.id = k18_deep.id));
SELECT helix_ai.register_source('public', 'k18_deep', 'k18-model', 'rev1', 'pipeline-v1');
DROP POLICY k18_deep_all ON public.k18_deep;
CREATE VIEW public.k18_view AS SELECT g AS id FROM generate_series(1, 3) AS g WHERE public.k18_fn();
CREATE POLICY k18_deep_all ON public.k18_deep USING (id IN (SELECT id FROM public.k18_view));
SELECT helix_ai.register_source('public', 'k18_deep', 'k18-model', 'rev1', 'pipeline-v1');
DROP POLICY k18_deep_all ON public.k18_deep;
-- An operator whose function is k18_owner's.
CREATE FUNCTION public.k18_eq(int, int) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT $1 = $2';
CREATE OPERATOR public.=== (LEFTARG = int, RIGHTARG = int, FUNCTION = public.k18_eq);
CREATE POLICY k18_deep_all ON public.k18_deep USING (id OPERATOR(public.===) id);
SELECT helix_ai.register_source('public', 'k18_deep', 'k18-model', 'rev1', 'pipeline-v1');
DROP POLICY k18_deep_all ON public.k18_deep;
-- helix only reads registered tables: a policy for INSERT is no concern;
-- nor is one on a table with row-level security off, until it is turned on.
CREATE POLICY k18_deep_insert ON public.k18_deep FOR INSERT WITH CHECK (public.k18_fn());
CREATE TABLE public.k18_off (id int PRIMARY KEY);
GRANT SELECT, TRIGGER ON public.k18_off TO helix_owner;
CREATE POLICY k18_off_all ON public.k18_off USING (public.k18_fn());
SELECT helix_ai.register_source('public', 'k18_deep', 'k18-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
SELECT helix_ai.register_source('public', 'k18_off', 'k18-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
ALTER TABLE public.k18_off ENABLE ROW LEVEL SECURITY;
-- A view a policy uses, given code later by a rule of its own.
CREATE VIEW public.k18_ids AS SELECT g AS id FROM generate_series(1, 3) AS g;
CREATE POLICY k18_deep_ids ON public.k18_deep USING (id IN (SELECT id FROM public.k18_ids));
ALTER TABLE public.k18_deep ENABLE ROW LEVEL SECURITY;
CREATE OR REPLACE RULE "_RETURN" AS ON SELECT TO public.k18_ids DO INSTEAD SELECT g AS id FROM generate_series(1, 3) AS g WHERE public.k18_fn();
-- A rule for INSERT never runs on a read; nor does a cast helix does not
-- make (from integer to a type of k18_owner's).
CREATE TABLE public.k18_log (id int);
CREATE RULE k18_log_rule AS ON INSERT TO public.k18_deep DO ALSO INSERT INTO public.k18_log SELECT 1 WHERE public.k18_fn();
CREATE TYPE public.k18_box AS (n int);
CREATE FUNCTION public.k18_box_of(int) RETURNS public.k18_box LANGUAGE sql AS 'SELECT ROW($1)::public.k18_box';
CREATE CAST (int AS public.k18_box) WITH FUNCTION public.k18_box_of(int);
RESET ROLE;

-- A policy for a role helix's owner is made a member of would apply to its
-- reads, and no event trigger sees the GRANT: while helix_owner is a member
-- of any role, helix reads no registered table.
INSERT INTO public.k18_rls VALUES (1, 'a');
GRANT k18_app TO helix_owner;
SELECT helix_ai.request_refresh(s.id, '{"id": 1}') FROM helix_ai.source s WHERE s.table_name = 'k18_rls';
REVOKE k18_app FROM helix_owner;
-- A grant that gives no privileges (INHERIT FALSE) lets no policy apply.
GRANT k18_app TO helix_owner WITH INHERIT FALSE;
SELECT helix_ai.request_refresh(s.id, '{"id": 1}') IS NOT NULL AS refreshed FROM helix_ai.source s WHERE s.table_name = 'k18_rls';
REVOKE k18_app FROM helix_owner;
SELECT helix_ai.request_refresh(s.id, '{"id": 1}') IS NOT NULL AS refreshed FROM helix_ai.source s WHERE s.table_name = 'k18_rls';
DELETE FROM public.k18_rls;

-- Such code that got there some other way (here: with the guard
-- disabled) is reported by check_install, and helix reads none of the
-- table's rows until it is gone; a command that does not touch it is
-- warned about it, not refused.
ALTER EVENT TRIGGER helix_ai_guard_ddl DISABLE;
CREATE INDEX k18_partial ON public.k18_rls (id) WHERE public.k18_fn();
ALTER EVENT TRIGGER helix_ai_guard_ddl ENABLE;
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k18%';
SET helix.tenant = 'k18';
SELECT helix_ai.backfill(s.id) FROM helix_ai.source s WHERE s.table_name = 'k18_rls';
CREATE TABLE public.k18_unrelated (id int);
DROP INDEX public.k18_partial;
SELECT helix_ai.backfill(s.id) FROM helix_ai.source s WHERE s.table_name = 'k18_rls';

-- H2: CREATE OR REPLACE TRIGGER cannot change helix's triggers; the same
-- definition again is harmless.
CREATE TABLE public.k18_trg (id int PRIMARY KEY, body text);
SELECT helix_ai.register_source('public', 'k18_trg', 'k18-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
CREATE OR REPLACE TRIGGER helix_ai_capture AFTER INSERT ON public.k18_trg FOR EACH ROW EXECUTE FUNCTION helix_ai._capture_change();
CREATE FUNCTION public.k18_noop() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NULL; END';
CREATE OR REPLACE TRIGGER helix_ai_no_truncate BEFORE TRUNCATE ON public.k18_trg FOR EACH STATEMENT EXECUTE FUNCTION public.k18_noop();
CREATE OR REPLACE TRIGGER helix_ai_capture AFTER INSERT OR UPDATE OR DELETE ON public.k18_trg FOR EACH ROW EXECUTE FUNCTION helix_ai._capture_change();

-- M1: a table inheriting from a registered one is read as part of it, but
-- its writes fire no trigger of the registered table's.
CREATE TABLE public.k18_child () INHERITS (public.k18_trg);
CREATE TABLE public.k18_stray (id int PRIMARY KEY, body text);
ALTER TABLE public.k18_stray INHERIT public.k18_trg;
CREATE TABLE public.k18_parent (id int PRIMARY KEY, body text);
CREATE TABLE public.k18_parent_child () INHERITS (public.k18_parent);
SELECT helix_ai.register_source('public', 'k18_parent', 'k18-model', 'rev1', 'pipeline-v1');

-- M2: a covered virtual generated column (PostgreSQL 18). Older versions
-- have none: the same line is printed there.
DO $$
BEGIN
    IF current_setting('server_version_num')::int >= 180000 THEN
        EXECUTE 'CREATE TABLE public.k18_virtual (id int PRIMARY KEY, body text, up text GENERATED ALWAYS AS (upper(body)) VIRTUAL)';
        BEGIN
            PERFORM helix_ai.register_source('public', 'k18_virtual', 'k18-model', 'rev1', 'pipeline-v1');
            RAISE NOTICE 'virtual generated column: registered';
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'virtual generated column: %', SQLERRM;
        END;
        -- Left out with p_columns, it is no concern: the trigger's digest
        -- is the one a read of the row gives.
        PERFORM helix_ai.register_source('public', 'k18_virtual', 'k18-model', 'rev1', 'pipeline-v1', p_columns => '{body}');
        EXECUTE 'INSERT INTO public.k18_virtual VALUES (1, ''a'')';
        RAISE NOTICE 'virtual generated column left out: digests match: %',
            (SELECT dv.source_digest = (SELECT helix_ai._row_digest(ROW(t.id, t.body)) FROM public.k18_virtual t)
             FROM helix_ai.derived_value dv JOIN helix_ai.source s ON s.id = dv.source_id WHERE s.table_name = 'k18_virtual')::text;
        EXECUTE 'DROP VIEW public.k18_virtual_ai';
        EXECUTE 'DROP TABLE public.k18_virtual';
    ELSE
        RAISE NOTICE 'virtual generated column: helix: public.k18_virtual cannot be registered: column up is a virtual generated column, which a row trigger does not see; leave it out with p_columns';
        RAISE NOTICE 'virtual generated column left out: digests match: true';
    END IF;
END $$;

-- A composite type a covered column uses: its attributes reach a worker
-- (with their names) and the row's text. So does a table's row type used
-- as a column's type.
CREATE TYPE public.k18_addr AS (street text, zip int);
CREATE TABLE public.k18_inner (x int, y text);
CREATE TABLE public.k18_comp (id int PRIMARY KEY, a public.k18_addr, i public.k18_inner, many public.k18_inner[]);
SELECT helix_ai.register_source('public', 'k18_comp', 'k18-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
ALTER TYPE public.k18_addr RENAME ATTRIBUTE street TO line1;
ALTER TYPE public.k18_addr ADD ATTRIBUTE city text;
ALTER TABLE public.k18_inner ADD COLUMN z int;
ALTER TABLE public.k18_inner RENAME COLUMN y TO w;
ALTER TYPE public.k18_addr RENAME TO k18_address;
ALTER TABLE public.k18_inner ALTER COLUMN x SET DEFAULT 1;

-- M3: an enum reached through a domain over a domain; a new label is fine.
CREATE TYPE public.k18_mood AS ENUM ('ok', 'sad');
CREATE DOMAIN public.k18_d1 AS public.k18_mood;
CREATE DOMAIN public.k18_d2 AS public.k18_d1;
CREATE TABLE public.k18_dom (id int PRIMARY KEY, m public.k18_d2[]);
SELECT helix_ai.register_source('public', 'k18_dom', 'k18-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
ALTER TYPE public.k18_mood RENAME VALUE 'sad' TO 'happy';
ALTER TYPE public.k18_mood ADD VALUE 'tired';

-- L3: a worker is given the row with its column names: renaming a column
-- of a whole-row registration changes its input. A column a registration
-- with p_columns leaves out can be renamed.
ALTER TABLE public.k18_trg RENAME COLUMN body TO title;
CREATE TABLE public.k18_some (id int PRIMARY KEY, body text, note text);
SELECT helix_ai.register_source('public', 'k18_some', 'k18-model', 'rev1', 'pipeline-v1', p_columns => '{body}') IS NOT NULL AS registered;
ALTER TABLE public.k18_some RENAME COLUMN note TO remark;

-- L4: a reg* column's text changes when the object it names is renamed.
CREATE TABLE public.k18_reg (id int PRIMARY KEY, rel regclass, body text);
SELECT helix_ai.register_source('public', 'k18_reg', 'k18-model', 'rev1', 'pipeline-v1');
SELECT helix_ai.register_source('public', 'k18_reg', 'k18-model', 'rev1', 'pipeline-v1', p_columns => '{body}') IS NOT NULL AS registered;

-- L6, L7: the view <table>_ai cannot be made.
CREATE TABLE public.k18_named (id int PRIMARY KEY, ai_status text);
SELECT helix_ai.register_source('public', 'k18_named', 'k18-model', 'rev1', 'pipeline-v1');
CREATE TABLE public.k18_a_table_name_long_enough_that_its_view_name_would_be_cut_x (id int PRIMARY KEY);
SELECT helix_ai.register_source('public', 'k18_a_table_name_long_enough_that_its_view_name_would_be_cut_x', 'k18-model', 'rev1', 'pipeline-v1');

-- L1: SQL NULL is no value; JSON null is one.
INSERT INTO public.k18_trg VALUES (1, 'a'), (2, 'b');
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('helix_worker', 'k18', 'k18-model:rev1');
SET ROLE helix_worker;
SELECT j.* FROM helix_ai.claim_job('k18-model:rev1', 300) AS j \gset
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', NULL);
SELECT helix_ai.publish_result(:'job_id', :lease_epoch, :'source_digest', :'target_model', :'pipeline_version', 'null'::jsonb) AS publish_json_null;
RESET ROLE;
SELECT id, ai_status, ai_value FROM public.k18_trg_ai ORDER BY id;

-- Nothing was left behind for check_install to report.
SELECT regexp_replace(problem, 'source \d+', 'source <id>') AS problem FROM helix_ai.check_install() WHERE problem LIKE '%k18%';
DELETE FROM helix_ai.worker_grant WHERE tenant = 'k18';
RESET helix.tenant;
