#!/bin/sh
# Install checks, run by ci/run-tests.sh against a running cluster (PGHOST
# set) after the regression suite:
#   1. The post-install ownership script refuses a helix_owner that
#      row-level security would not apply to (BYPASSRLS).
#   2. pg_dump / pg_restore keep every registration, value, job, tenant
#      member and worker grant; check_install() reports the restored
#      install's ownership (pg_dump records none for extension objects)
#      until the post-install script runs again; a write after the restore
#      is captured; a new registration does not reuse a restored id.
set -eu
PSQL="psql -X -q -v ON_ERROR_STOP=1"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "install check FAILED: $*"; exit 1; }

# 1. BYPASSRLS owner refused. helix_owner is cluster-wide: put it back.
dropdb --if-exists helix_bad_owner
createdb helix_bad_owner
$PSQL -d helix_bad_owner -c "CREATE EXTENSION helix"
$PSQL -d helix_bad_owner -c "ALTER ROLE helix_owner BYPASSRLS"
if $PSQL -d helix_bad_owner -f sql/helix_post_install_ownership.sql 2> "$tmp/bad.err"; then
    $PSQL -d helix_bad_owner -c "ALTER ROLE helix_owner NOBYPASSRLS"
    fail "the ownership script accepted a BYPASSRLS helix_owner"
fi
$PSQL -d helix_bad_owner -c "ALTER ROLE helix_owner NOBYPASSRLS"
grep -q "helix_owner must exist and be NOSUPERUSER NOBYPASSRLS" "$tmp/bad.err" || { cat "$tmp/bad.err"; fail "unexpected error"; }
dropdb helix_bad_owner
echo "install refusal ok: a BYPASSRLS helix_owner is refused"

# 2. Dump and restore.
counts() {
    psql -X -At -d "$1" -c "SELECT (SELECT count(*) FROM helix_ai.source) || ' sources, '
        || (SELECT count(*) FROM helix_ai.derived_value) || ' values, ' || (SELECT count(*) FROM helix_ai.job) || ' jobs, '
        || (SELECT count(*) FROM helix_ai.tenant_member) || ' members, ' || (SELECT count(*) FROM helix_ai.worker_grant) || ' grants'"
}
dropdb --if-exists helix_dump_src
dropdb --if-exists helix_dump_dst
createdb helix_dump_src
$PSQL -d helix_dump_src -f examples/quickstart.sql > /dev/null
# A registered partitioned table too: its partitions and triggers are
# restored around the schema-change guard's event triggers.
$PSQL -d helix_dump_src -c "SET helix.tenant = 'demo';
    CREATE TABLE public.parts (id int PRIMARY KEY, body text) PARTITION BY RANGE (id);
    CREATE TABLE public.parts_1 PARTITION OF public.parts FOR VALUES FROM (0) TO (100);
    SELECT helix_ai.register_source('public', 'parts', 'embed-demo', 'rev1', 'pipeline-v1');
    CREATE TABLE public.parts_2 PARTITION OF public.parts FOR VALUES FROM (100) TO (200);
    INSERT INTO public.parts VALUES (1, 'a'), (150, 'b');
    CREATE TYPE public.mood AS ENUM ('calm', 'busy');
    CREATE TABLE public.owners (id int PRIMARY KEY);
    CREATE TABLE public.moods (id int PRIMARY KEY, mood public.mood, owner_id int REFERENCES public.owners);
    SELECT helix_ai.register_source('public', 'moods', 'embed-demo', 'rev1', 'pipeline-v1');
    ALTER TABLE public.moods ENABLE ROW LEVEL SECURITY;
    CREATE POLICY moods_all ON public.moods USING (true);" > /dev/null
before=$(counts helix_dump_src)
pg_dump -Fc -d helix_dump_src -f "$tmp/helix.dump"
createdb helix_dump_dst
pg_restore --exit-on-error -d helix_dump_dst "$tmp/helix.dump"
after=$(counts helix_dump_dst)
[ "$before" = "$after" ] || fail "restored $after, dumped $before"

problems=$(psql -X -At -d helix_dump_dst -c "SELECT count(*) FROM helix_ai.check_install()")
[ "$problems" -gt 0 ] || fail "check_install() found nothing wrong with a restored install's ownership"
$PSQL -d helix_dump_dst -f sql/helix_post_install_ownership.sql
problems=$(psql -X -At -d helix_dump_dst -c "SELECT string_agg(problem, '; ') FROM helix_ai.check_install()")
[ -z "$problems" ] || fail "check_install() after the ownership script: $problems"

$PSQL -d helix_dump_dst -c "SET helix.tenant = 'demo'; INSERT INTO public.docs VALUES (2, 'after restore')"
captured=$(psql -X -At -d helix_dump_dst -c "SELECT dv.status || ' ' || (SELECT count(*) FROM helix_ai.job j
    WHERE j.source_key = dv.source_key AND j.completed_at IS NULL)
    FROM helix_ai.derived_value dv WHERE dv.source_key = '{\"id\": \"2\"}'")
[ "$captured" = "pending 1" ] || fail "a write after the restore gave '$captured', not 'pending 1'"
newid=$(psql -X -q -At -d helix_dump_dst -c "CREATE TABLE public.docs2 (id int PRIMARY KEY); SET helix.tenant = 'demo';
    SELECT helix_ai.register_source('public', 'docs2', 'embed-demo', 'rev1', 'pipeline-v1') > (SELECT max(id) FROM helix_ai.source WHERE table_name = 'docs')")
[ "$newid" = "t" ] || fail "a new registration after the restore reused a restored id"
guards=$(psql -X -At -d helix_dump_dst -c "SELECT count(*) FROM pg_trigger WHERE tgname = 'helix_ai_no_truncate'
    AND tgrelid IN ('public.parts'::regclass, 'public.parts_1'::regclass, 'public.parts_2'::regclass)")
[ "$guards" = "3" ] || fail "restored partitioned table has $guards TRUNCATE guards, not 3"
$PSQL -d helix_dump_dst -c "SET helix.tenant = 'demo'; INSERT INTO public.parts VALUES (160, 'c')"
# The schema-change guard after a restore (0.3.0): the restore itself (a
# foreign key, row-level security, an enum with a new OID, all added after
# the triggers) went through above; a harmless change goes through, and
# adding a column to a whole-row registration does not.
[ "$(psql -X -At -d helix_dump_dst -c "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.moods'::regclass AND contype = 'f'")" = 1 ] \
    || fail "the restored registered table lost its foreign key" 
$PSQL -d helix_dump_dst -c "ALTER TABLE public.moods ALTER COLUMN mood SET DEFAULT 'calm'" > /dev/null \
    || fail "a harmless ALTER of a restored registered table was refused"
if $PSQL -d helix_dump_dst -c "ALTER TABLE public.moods ADD COLUMN note text" > /dev/null 2>&1; then
    fail "after the restore, adding a column to a whole-row registration went through"
fi
dropdb helix_dump_src
dropdb helix_dump_dst
echo "dump/restore ok: $after kept, ownership reported then fixed, capture works"
