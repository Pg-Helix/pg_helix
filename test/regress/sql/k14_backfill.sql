-- backfill (0.3.0): walks the table in key order from where the last call
-- stopped, and takes each row's sidecar lock and reads the row again before
-- queuing it (concurrent writes: test/concurrency, "backfill vs ...").
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('k14', NULL);
-- A composite key of types whose text depends on settings, read back here
-- under different session settings than the canonical ones.
SET TimeZone = 'Asia/Kolkata';
SET DateStyle = 'SQL, DMY';
CREATE TABLE public.k14_events (at timestamptz, tag text, n numeric, body text, PRIMARY KEY (at, tag, n));
INSERT INTO public.k14_events
SELECT timestamptz '2026-01-01 00:00:00+00' + make_interval(mins => g % 10), 'tag ' || (g % 3) || ' "q"', g / 7.0, 'row ' || g
FROM generate_series(1, 100) g;
SET helix.tenant = 'k14';
SELECT helix_ai.register_source('public', 'k14_events', 'k14-model', 'rev1', 'pipeline-v1') AS k14_id \gset
SELECT helix_ai.backfill(:k14_id, 30) AS b1, helix_ai.backfill(:k14_id, 30) AS b2, helix_ai.backfill(:k14_id, 30) AS b3,
       helix_ai.backfill(:k14_id, 30) AS b4, helix_ai.backfill(:k14_id, 30) AS b5;
SELECT count(*) AS values, count(*) FILTER (WHERE status = 'pending') AS pending,
       (SELECT count(*) FROM helix_ai.job WHERE source_id = :k14_id AND completed_at IS NULL) AS open_jobs
FROM helix_ai.derived_value WHERE source_id = :k14_id;
SELECT count(*) AS problems FROM helix_ai.check_consistency(:k14_id);

-- The walk is done: calls return 0 at once, even for rows written with no
-- trigger firing (here a replica-mode load), until a new walk starts:
-- p_restart, or attaching a partition with rows (k10_ddl_guard).
SET session_replication_role = replica;
INSERT INTO public.k14_events VALUES ('2025-01-01 00:00:00+00', 'loaded', 1, 'no trigger');
RESET session_replication_role;
SELECT helix_ai.backfill(:k14_id, 30) AS walk_done;
SELECT helix_ai.backfill(:k14_id, 30, p_restart => true) AS restarted, helix_ai.backfill(:k14_id, 30) AS then_done;
SELECT count(*) AS problems FROM helix_ai.check_consistency(:k14_id);
-- A walk done for other key types (the key column's type changed, which
-- rewrites every row with no trigger firing) does not count: a new one
-- starts.
SET session_replication_role = replica;
INSERT INTO public.k14_events VALUES ('2025-01-02 00:00:00+00', 'loaded', 2, 'no trigger');
RESET session_replication_role;
UPDATE helix_ai.source SET backfill_after = '{"done": true, "types": ["text", "text", "text"]}' WHERE id = :k14_id;
SELECT helix_ai.backfill(:k14_id, 30) AS after_type_change;

-- Names with % in them (format() placeholders) work.
CREATE TABLE public."k14_%s" ("a%s" int PRIMARY KEY, "b%I" text);
INSERT INTO public."k14_%s" VALUES (1, 'x'), (2, 'y');
SELECT helix_ai.register_source('public', 'k14_%s', 'k14-model', 'rev1', 'pipeline-v1') AS k14_pct_id \gset
SELECT helix_ai.backfill(:k14_pct_id, 1) AS pct_1, helix_ai.backfill(:k14_pct_id, 1) AS pct_2, helix_ai.backfill(:k14_pct_id, 1) AS pct_done;
DROP TABLE public."k14_%s" CASCADE;
RESET helix.tenant;
RESET TimeZone;
RESET DateStyle;

DROP TABLE public.k14_events CASCADE;
DELETE FROM helix_ai.tenant_member WHERE tenant = 'k14';
