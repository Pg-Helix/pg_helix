-- check_consistency() (0.3.0) lists values and jobs that break helix's
-- invariants. Each problem is made here by hand (as a superuser, or with
-- triggers off), then reported; a consistent registration reports nothing.
CREATE TABLE public.k12_docs (id int PRIMARY KEY, body text);
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k12', NULL);
SET helix.tenant = 'k12';
SELECT helix_ai.register_source('public', 'k12_docs', 'k12-model', 'rev1', 'pipeline-v1', 2) AS k12_id \gset
INSERT INTO public.k12_docs SELECT g, 'row ' || g FROM generate_series(1, 7) g;
-- Rows 1-5 get a value through the worker protocol.
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('helix_worker', 'k12', NULL);
SET ROLE helix_worker;
DO $$
DECLARE
    j helix_ai.job;
BEGIN
    FOR i IN 1..5 LOOP
        j := helix_ai.claim_job('k12-model:rev1', 300);
        PERFORM helix_ai.publish_result(j.job_id, j.lease_epoch, j.source_digest, j.target_model, j.pipeline_version, '[1, 2]');
    END LOOP;
END $$;
RESET ROLE;
SELECT string_agg(source_key ->> 'id', ', ' ORDER BY source_key ->> 'id') AS ready_rows
FROM helix_ai.derived_value WHERE source_id = :k12_id AND status = 'ready';
SELECT count(*) AS problems_when_consistent FROM helix_ai.check_consistency(:k12_id);

-- 1: a ready value whose stored digest is not the row's.
UPDATE helix_ai.derived_value SET source_digest = 'not-the-digest' WHERE source_id = :k12_id AND source_key = '{"id": "1"}';
-- 2: a ready value that does not fit dims 2.
UPDATE helix_ai.derived_value SET value = '[1]' WHERE source_id = :k12_id AND source_key = '{"id": "2"}';
-- 3: a row gone without its trigger firing.
SET session_replication_role = replica;
DELETE FROM public.k12_docs WHERE id = 3;
RESET session_replication_role;
-- 4: a pending value whose job was closed.
UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'superseded'
WHERE source_id = :k12_id AND source_key = '{"id": "6"}' AND completed_at IS NULL;
-- 5: an open job for other content than its value.
UPDATE helix_ai.job SET source_digest = 'other' WHERE source_id = :k12_id AND source_key = '{"id": "7"}' AND completed_at IS NULL;
-- 6: an open job for a deleted value.
UPDATE public.k12_docs SET body = 'changed' WHERE id = 4;
UPDATE helix_ai.derived_value SET status = 'deleted' WHERE source_id = :k12_id AND source_key = '{"id": "4"}';
SELECT source_key, problem FROM helix_ai.check_consistency(:k12_id) ORDER BY source_key::text, problem;

-- A table helix_owner cannot read every row of is reported, not checked.
ALTER TABLE public.k12_docs ENABLE ROW LEVEL SECURITY;
SET ROLE helix_owner;
SELECT problem FROM helix_ai.check_consistency(:k12_id) WHERE source_key IS NULL;
RESET ROLE;
ALTER TABLE public.k12_docs DISABLE ROW LEVEL SECURITY;

-- Who reads every row: the table's owner unless row security is forced,
-- a BYPASSRLS role, a superuser; with RLS on, no one else.
CREATE TABLE public.k12_rls (id int PRIMARY KEY);
ALTER TABLE public.k12_rls ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.k12_rls OWNER TO helix_owner;
CREATE ROLE k12_bypass NOLOGIN BYPASSRLS;
CREATE ROLE k12_plain NOLOGIN;
GRANT SELECT ON public.k12_rls TO k12_bypass, k12_plain;
GRANT USAGE ON SCHEMA helix_ai TO k12_bypass, k12_plain;
GRANT EXECUTE ON FUNCTION helix_ai._reads_all_rows(oid) TO k12_bypass, k12_plain;
SET ROLE helix_owner;
SELECT helix_ai._reads_all_rows('public.k12_rls'::regclass) AS owner_reads_all;
RESET ROLE;
ALTER TABLE public.k12_rls FORCE ROW LEVEL SECURITY;
SET ROLE helix_owner;
SELECT helix_ai._reads_all_rows('public.k12_rls'::regclass) AS owner_reads_all_when_forced;
RESET ROLE;
SET ROLE k12_bypass;
SELECT helix_ai._reads_all_rows('public.k12_rls'::regclass) AS bypassrls_reads_all;
RESET ROLE;
SET ROLE k12_plain;
SELECT helix_ai._reads_all_rows('public.k12_rls'::regclass) AS plain_role_reads_all;
RESET ROLE;
DROP TABLE public.k12_rls;
DROP OWNED BY k12_bypass, k12_plain;
DROP ROLE k12_bypass, k12_plain;

-- A registered table in a schema the caller cannot use is reported, not
-- an error that stops every other check.
CREATE SCHEMA k12_s;
GRANT USAGE, CREATE ON SCHEMA k12_s TO helix_owner;
CREATE TABLE k12_s.t (id int PRIMARY KEY);
GRANT SELECT, TRIGGER ON k12_s.t TO helix_owner;
SELECT helix_ai.register_source('k12_s', 't', 'k12-model', 'rev1', 'pipeline-v1') IS NOT NULL AS registered;
REVOKE USAGE ON SCHEMA k12_s FROM helix_owner;
SET ROLE helix_owner;
SELECT problem FROM helix_ai.check_consistency() WHERE problem LIKE '%k12_s%';
RESET ROLE;
GRANT USAGE ON SCHEMA k12_s TO helix_owner;
DROP SCHEMA k12_s CASCADE;

-- Only the owner and superusers may run it.
SET ROLE helix_worker;
SELECT * FROM helix_ai.check_consistency();
RESET ROLE;
RESET helix.tenant;

DROP TABLE public.k12_docs CASCADE;
DELETE FROM helix_ai.worker_grant WHERE tenant = 'k12';
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k12';
