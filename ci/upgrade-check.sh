#!/bin/sh
# Proves that upgrading from every released version reaches exactly the
# catalog a fresh install of the default version creates, ownership
# included. Both installs follow the documented procedure: install (or
# upgrade) as a superuser, then run the post-install ownership script.
# Run by ci/run-tests.sh as the postgres user with PGHOST set, from the
# repo root. Safe to re-run on the same cluster.
set -eu
PSQL="psql -X -q -v ON_ERROR_STOP=1"
to=$(sed -n "s/^default_version *= *'\([^']*\)'.*/\1/p" helix.control)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

$PSQL -d postgres -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'helix_owner') THEN CREATE ROLE helix_owner NOLOGIN NOSUPERUSER NOBYPASSRLS; END IF; END \$\$"

dropdb --if-exists helix_fresh
createdb helix_fresh
$PSQL -d helix_fresh -c "CREATE EXTENSION helix" -f sql/helix_post_install_ownership.sql
$PSQL -d helix_fresh -f ci/catalog.sql > "$out/fresh.txt"
dropdb helix_fresh

for from in 0.1.0 0.2.0 0.3.0 0.3.1; do
    [ "$from" = "$to" ] && continue
    dropdb --if-exists "helix_up_$from"
    createdb "helix_up_$from"
    $PSQL -d "helix_up_$from" -c "CREATE EXTENSION helix VERSION '$from'" -f sql/helix_post_install_ownership.sql
    $PSQL -d "helix_up_$from" -c "ALTER EXTENSION helix UPDATE TO '$to'" -f sql/helix_post_install_ownership.sql
    $PSQL -d "helix_up_$from" -f ci/catalog.sql > "$out/up-$from.txt"
    dropdb "helix_up_$from"
    if ! diff -u "$out/fresh.txt" "$out/up-$from.txt"; then
        echo "upgrade-equivalence FAILED: $from -> $to differs from a fresh $to install (diff above)"
        exit 1
    fi
    echo "upgrade-equivalence ok: $from -> $to ($(wc -l < "$out/fresh.txt") catalog lines)"
done

# Data: a 0.1.0 install seeded with the states this upgrade must repair
# (ci/upgrade-data-before.sql), upgraded the documented way, then checked
# (ci/upgrade-data-after.sql). Both outputs together must equal
# ci/upgrade-data.out.
dropdb --if-exists helix_up_data
createdb helix_up_data
$PSQL -d helix_up_data -c "CREATE EXTENSION helix VERSION '0.1.0'" -f sql/helix_post_install_ownership.sql
{
    $PSQL -d helix_up_data -f ci/upgrade-data-before.sql
    $PSQL -d helix_up_data -c "ALTER EXTENSION helix UPDATE TO '$to'" -f sql/helix_post_install_ownership.sql 2>&1
    $PSQL -d helix_up_data -f ci/upgrade-data-after.sql
} > "$out/data.txt"
dropdb helix_up_data
if ! diff -u ci/upgrade-data.out "$out/data.txt"; then
    echo "upgrade data check FAILED: 0.1.0 -> $to (diff above)"
    exit 1
fi
echo "upgrade data ok: 0.1.0 -> $to"

# A 0.1.0 registration whose key type 0.2.0 cannot handle safely (here a
# range) must stop the upgrade with a hint, not leave a registration whose
# every job fails.
dropdb --if-exists helix_up_refuse
createdb helix_up_refuse
$PSQL -d helix_up_refuse -c "CREATE EXTENSION helix VERSION '0.1.0'" -c "SET helix.tenant = 'up'" \
    -c "CREATE TABLE public.up_ranges (p int4range PRIMARY KEY)" \
    -c "SELECT helix_ai.register_source('public', 'up_ranges', 'm', 'r1', 'p1')" > /dev/null
if $PSQL -d helix_up_refuse -c "ALTER EXTENSION helix UPDATE TO '$to'" 2> "$out/refuse.txt"; then
    echo "upgrade refusal check FAILED: the upgrade accepted an unsupported key type"
    exit 1
fi
if ! grep -q 'has an unsupported type' "$out/refuse.txt"; then
    cat "$out/refuse.txt"
    echo "upgrade refusal check FAILED: wrong error (above)"
    exit 1
fi
[ "$($PSQL -d helix_up_refuse -XAtc "SELECT extversion FROM pg_extension WHERE extname = 'helix'")" = 0.1.0 ] \
    || { echo "upgrade refusal check FAILED: extension version changed"; exit 1; }
dropdb helix_up_refuse
echo "upgrade refusal ok: unsupported key type stops 0.1.0 -> $to"

# An upgrade keeps the privileges an installation changed on helix's
# functions (0.3.0 on): its script re-creates them, but grants nothing.
dropdb --if-exists helix_up_acl
createdb helix_up_acl
$PSQL -d helix_up_acl -c "CREATE EXTENSION helix VERSION '0.2.0'" -f sql/helix_post_install_ownership.sql \
    -c "REVOKE EXECUTE ON FUNCTION helix_ai.request_refresh(bigint, jsonb) FROM PUBLIC" \
    -c "REVOKE EXECUTE ON FUNCTION helix_ai.backfill(bigint, integer) FROM PUBLIC" \
    -c "ALTER EXTENSION helix UPDATE TO '$to'" > /dev/null 2> "$out/acl.txt"
grep -q 'privileges on helix_ai.backfill were changed' "$out/acl.txt" \
    || { cat "$out/acl.txt"; echo "upgrade privilege check FAILED: no warning that backfill's changed privileges were not kept"; exit 1; }
acl=$($PSQL -d helix_up_acl -XAtc "SELECT has_function_privilege('public', 'helix_ai.request_refresh(bigint, jsonb)', 'EXECUTE')")
dropdb helix_up_acl
[ "$acl" = f ] || { echo "upgrade privilege check FAILED: the upgrade granted EXECUTE on request_refresh to PUBLIC again"; exit 1; }
echo "upgrade privileges ok: a revoked grant stays revoked through 0.2.0 -> $to"

# A 0.2.0 job waiting to be retried (fail_job) keeps its retry time as
# available_at, holds no lease, and its next epoch cannot publish (0.3.0).
dropdb --if-exists helix_up_retry
createdb helix_up_retry
$PSQL -d helix_up_retry -c "CREATE EXTENSION helix VERSION '0.2.0'" -f sql/helix_post_install_ownership.sql \
    -c "INSERT INTO helix_ai.tenant_member VALUES ('t', NULL)" -c "INSERT INTO helix_ai.worker_grant VALUES (NULL, NULL, NULL)" \
    -c "CREATE TABLE public.r (id int PRIMARY KEY)" -c "GRANT CREATE ON SCHEMA public TO helix_owner" \
    -c "GRANT SELECT, TRIGGER ON public.r TO helix_owner" -c "SET helix.tenant = 't'" \
    -c "SELECT helix_ai.register_source('public', 'r', 'm', 'r1', 'p1')" -c "INSERT INTO public.r VALUES (1)" \
    -c "SELECT helix_ai.fail_job(j.job_id, j.lease_epoch, 'down', 600) FROM helix_ai.claim_job('m:r1', 300) AS j" > /dev/null
$PSQL -d helix_up_retry -c "ALTER EXTENSION helix UPDATE TO '$to'" > /dev/null
retry=$($PSQL -d helix_up_retry -XAt -c "SELECT deadline IS NULL AND available_at > now() + interval '500 seconds' FROM helix_ai.job" \
    -c "SELECT helix_ai.publish_result(job_id, lease_epoch, source_digest, target_model, pipeline_version, '\"v\"') FROM helix_ai.job" \
    -c "SELECT helix_ai.claim_job('m:r1') IS NULL" | tr '\n' ' ')
dropdb helix_up_retry
[ "$retry" = "t stale_lease t " ] || { echo "upgrade retry check FAILED: '$retry'"; exit 1; }
echo "upgrade retry ok: a 0.2.0 job waiting to be retried holds no lease after 0.2.0 -> $to"

# 0.2.0 values 0.3.0 would not have left so (0.3.0): a ready value that does
# not fit dims, and a pending one with no open job (made by hand here),
# both get a job.
dropdb --if-exists helix_up_repair
createdb helix_up_repair
$PSQL -d helix_up_repair -c "CREATE EXTENSION helix VERSION '0.2.0'" -f sql/helix_post_install_ownership.sql \
    -c "INSERT INTO helix_ai.tenant_member VALUES ('t', NULL)" \
    -c "CREATE TABLE public.r (id int PRIMARY KEY)" -c "GRANT CREATE ON SCHEMA public TO helix_owner" \
    -c "GRANT SELECT, TRIGGER ON public.r TO helix_owner" -c "SET helix.tenant = 't'" \
    -c "SELECT helix_ai.register_source('public', 'r', 'm', 'r1', 'p1', 2)" -c "INSERT INTO public.r VALUES (1), (2)" \
    -c "UPDATE helix_ai.derived_value SET status = 'ready', value = '\"x\"' WHERE source_key = '{\"id\": \"1\"}'" \
    -c "UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'superseded'" > /dev/null
$PSQL -d helix_up_repair -c "ALTER EXTENSION helix UPDATE TO '$to'" 2> "$out/repair.txt" > /dev/null
repair=$($PSQL -d helix_up_repair -XAt -c "SET helix.tenant = 't'" \
    -c "SELECT string_agg(format('%s:%s:%s', dv.source_key ->> 'id', dv.status,
            (SELECT count(*) FROM helix_ai.job j WHERE j.source_key = dv.source_key AND j.completed_at IS NULL)), ' ' ORDER BY dv.source_key ->> 'id')
        FROM helix_ai.derived_value dv" | tail -1)
dropdb helix_up_repair
[ "$repair" = "1:stale:1 2:pending:1" ] || { cat "$out/repair.txt"; echo "upgrade repair check FAILED: '$repair'"; exit 1; }
grep -q '2 value(s) that were waiting' "$out/repair.txt" || { cat "$out/repair.txt"; echo "upgrade repair check FAILED: no warning"; exit 1; }
echo "upgrade repair ok: 0.2.0 values waiting with no job, or not fitting dims, are queued again by 0.2.0 -> $to"

# A 0.2.0 registration whose model_id has a ':' (0.3.0 refuses one: model
# names would be ambiguous) stops the upgrade with a hint.
dropdb --if-exists helix_up_colon
createdb helix_up_colon
$PSQL -d helix_up_colon -c "CREATE EXTENSION helix VERSION '0.2.0'" -f sql/helix_post_install_ownership.sql \
    -c "INSERT INTO helix_ai.tenant_member VALUES ('t', NULL)" \
    -c "CREATE TABLE public.r (id int PRIMARY KEY)" -c "GRANT CREATE ON SCHEMA public TO helix_owner" \
    -c "GRANT SELECT, TRIGGER ON public.r TO helix_owner" -c "SET helix.tenant = 't'" \
    -c "SELECT helix_ai.register_source('public', 'r', 'a:b', 'c', 'p1')" > /dev/null
if $PSQL -d helix_up_colon -c "ALTER EXTENSION helix UPDATE TO '$to'" 2> "$out/colon.txt"; then
    echo "upgrade colon check FAILED: the upgrade accepted a model_id with ':'"; exit 1
fi
grep -q "model_id contains ':'" "$out/colon.txt" || { cat "$out/colon.txt"; echo "upgrade colon check FAILED: wrong error"; exit 1; }
[ "$($PSQL -d helix_up_colon -XAtc "SELECT extversion FROM pg_extension WHERE extname = 'helix'")" = 0.2.0 ] \
    || { echo "upgrade colon check FAILED: extension version changed"; exit 1; }
dropdb helix_up_colon
echo "upgrade refusal ok: a model_id with ':' stops 0.2.0 -> $to"

# A 0.3.0 registration whose table has code helix would run as its owner
# (here a row-level security policy for everyone calling a function an
# ordinary role owns: 0.3.1 refuses it) stops the upgrade with a hint. Given
# to application roles only, the policy no longer applies to helix's owner:
# the upgrade then goes through.
$PSQL -d postgres -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'helix_up_code_app') THEN CREATE ROLE helix_up_code_app NOLOGIN; END IF; END \$\$"
dropdb --if-exists helix_up_code
createdb helix_up_code
$PSQL -d helix_up_code -c "CREATE EXTENSION helix VERSION '0.3.0'" -f sql/helix_post_install_ownership.sql \
    -c "INSERT INTO helix_ai.tenant_member VALUES ('t', NULL)" \
    -c "CREATE TABLE public.r (id int PRIMARY KEY)" -c "GRANT CREATE ON SCHEMA public TO helix_owner" \
    -c "GRANT SELECT, TRIGGER ON public.r TO helix_owner" -c "SET helix.tenant = 't'" \
    -c "SELECT helix_ai.register_source('public', 'r', 'm', 'rev1', 'p1')" \
    -c "CREATE FUNCTION public.app_fn() RETURNS boolean LANGUAGE sql AS 'SELECT true'" \
    -c "ALTER FUNCTION public.app_fn() OWNER TO helix_up_code_app" \
    -c "ALTER TABLE public.r ENABLE ROW LEVEL SECURITY" -c "CREATE POLICY app_rows ON public.r USING (public.app_fn())" > /dev/null
if $PSQL -d helix_up_code -c "ALTER EXTENSION helix UPDATE TO '$to'" 2> "$out/code.txt"; then
    echo "upgrade code check FAILED: the upgrade accepted a policy helix would run as its owner"; exit 1
fi
grep -q "policy app_rows on table public.r uses function public.app_fn(), owned by helix_up_code_app" "$out/code.txt" \
    || { cat "$out/code.txt"; echo "upgrade code check FAILED: wrong error"; exit 1; }
[ "$($PSQL -d helix_up_code -XAtc "SELECT extversion FROM pg_extension WHERE extname = 'helix'")" = 0.3.0 ] \
    || { echo "upgrade code check FAILED: extension version changed"; exit 1; }
$PSQL -d helix_up_code -c "ALTER POLICY app_rows ON public.r TO helix_up_code_app" \
    -c "ALTER EXTENSION helix UPDATE TO '$to'" -f sql/helix_post_install_ownership.sql > /dev/null
[ "$($PSQL -d helix_up_code -XAtc "SELECT extversion FROM pg_extension WHERE extname = 'helix'")" = "$to" ] \
    || { echo "upgrade code check FAILED: the upgrade did not go through once the policy was fixed"; exit 1; }
dropdb helix_up_code
echo "upgrade refusal ok: code helix would run as its owner stops 0.3.0 -> $to, until it is fixed"

# A 0.3.0 registration whose changes 0.3.1 knows capture cannot follow
# (here a table inheriting from it) stops the upgrade with a hint; without
# the inheriting table it goes through.
dropdb --if-exists helix_up_inherit
createdb helix_up_inherit
$PSQL -d helix_up_inherit -c "CREATE EXTENSION helix VERSION '0.3.0'" -f sql/helix_post_install_ownership.sql \
    -c "INSERT INTO helix_ai.tenant_member VALUES ('t', NULL)" \
    -c "CREATE TABLE public.r (id int PRIMARY KEY)" -c "GRANT CREATE ON SCHEMA public TO helix_owner" \
    -c "GRANT SELECT, TRIGGER ON public.r TO helix_owner" -c "SET helix.tenant = 't'" \
    -c "SELECT helix_ai.register_source('public', 'r', 'm', 'rev1', 'p1')" \
    -c "CREATE TABLE public.r_child () INHERITS (public.r)" > /dev/null
if $PSQL -d helix_up_inherit -c "ALTER EXTENSION helix UPDATE TO '$to'" 2> "$out/inherit.txt"; then
    echo "upgrade inherit check FAILED: the upgrade accepted a table inheriting from a registered one"; exit 1
fi
grep -q "table public.r_child inherits from it" "$out/inherit.txt" || { cat "$out/inherit.txt"; echo "upgrade inherit check FAILED: wrong error"; exit 1; }
$PSQL -d helix_up_inherit -c "DROP TABLE public.r_child" -c "ALTER EXTENSION helix UPDATE TO '$to'" -f sql/helix_post_install_ownership.sql > /dev/null
[ "$($PSQL -d helix_up_inherit -XAtc "SELECT extversion FROM pg_extension WHERE extname = 'helix'")" = "$to" ] \
    || { echo "upgrade inherit check FAILED: the upgrade did not go through once the table was fixed"; exit 1; }
dropdb helix_up_inherit
echo "upgrade refusal ok: a table capture cannot follow stops 0.3.0 -> $to, until it is fixed"

# 0.4.0: <table>_ai gains ai_ready_value at the end, its definition kept as
# it was made: here a table that got a column after registration (allowed
# with tracked columns), so the view does not show it. Its grants and
# security_invoker stay, it is not left an extension member, and its
# definition is what a registration made now gets. A view of the user's
# that reads derived_value the same way is left as it is.
dropdb --if-exists helix_up_view
createdb helix_up_view
$PSQL -d helix_up_view -c "CREATE EXTENSION helix VERSION '0.3.1'" -f sql/helix_post_install_ownership.sql \
    -c "INSERT INTO helix_ai.tenant_member VALUES ('t', NULL)" -c "INSERT INTO helix_ai.worker_grant VALUES (NULL, NULL, NULL)" \
    -c "CREATE TABLE public.r (id int PRIMARY KEY, body text)" -c "GRANT CREATE ON SCHEMA public TO helix_owner" \
    -c "GRANT SELECT, TRIGGER ON public.r TO helix_owner" -c "SET helix.tenant = 't'" \
    -c "SELECT helix_ai.register_source('public', 'r', 'm', 'rev1', 'p1', p_columns => '{body}')" \
    -c "ALTER TABLE public.r ADD COLUMN extra int" -c "INSERT INTO public.r VALUES (1, 'a', 0)" \
    -c "SELECT helix_ai.publish_result(j.job_id, j.lease_epoch, j.source_digest, j.target_model, j.pipeline_version, '\"v\"') FROM helix_ai.claim_job('m:rev1') AS j" \
    -c "INSERT INTO public.r VALUES (2, 'b', 0)" -c "REVOKE SELECT ON public.r_ai FROM PUBLIC" -c "GRANT SELECT ON public.r_ai TO helix_up_code_app" \
    -c "CREATE VIEW public.mine AS SELECT src.id, dv.value AS ai_value, dv.generated_at AS ai_generated_at FROM public.r src LEFT JOIN helix_ai.derived_value dv ON dv.source_id = '1'::bigint" > /dev/null
acl_before=$($PSQL -d helix_up_view -XAtc "SELECT relacl::text FROM pg_class WHERE oid = 'public.r_ai'::regclass")
$PSQL -d helix_up_view -c "ALTER EXTENSION helix UPDATE TO '$to'" -f sql/helix_post_install_ownership.sql > /dev/null
view=$($PSQL -d helix_up_view -XAt -c "SET helix.tenant = 't'" \
    -c "SELECT string_agg(attname, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'public.r_ai'::regclass AND attnum > 0" \
    -c "SELECT string_agg(format('%s:%s:%s', id, ai_status, coalesce(ai_ready_value::text, '-')), ' ' ORDER BY id) FROM public.r_ai" \
    -c "SELECT relacl::text = '$acl_before' AND reloptions = '{security_invoker=true}' FROM pg_class WHERE oid = 'public.r_ai'::regclass" \
    -c "SELECT count(*) FROM pg_depend WHERE objid = 'public.r_ai'::regclass AND deptype = 'e'" \
    -c "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.mine'::regclass AND attname = 'ai_ready_value'" \
    -c "CREATE TABLE public.r2 (id int PRIMARY KEY, body text)" -c "GRANT SELECT, TRIGGER ON public.r2 TO helix_owner" \
    -c "SELECT helix_ai.register_source('public', 'r2', 'm', 'rev2', 'p1', p_columns => '{body}') IS NOT NULL" \
    -c "SELECT regexp_replace(pg_get_viewdef('public.r_ai'::regclass), '''\d+''', 'N') = regexp_replace(replace(pg_get_viewdef('public.r2_ai'::regclass), '(r2 src', '(r src'), '''\d+''', 'N')" \
    | grep -v '^SET$' | tr '\n' ' ')
dropdb helix_up_view
[ "$view" = "id,body,ai_value,ai_status,ai_generated_at,ai_ready_value 1:ready:\"v\" 2:pending:- t 0 0 t t " ] \
    || { echo "upgrade view check FAILED: '$view'"; exit 1; }
echo "upgrade view ok: <table>_ai gains ai_ready_value through 0.3.1 -> $to, as it was made"
