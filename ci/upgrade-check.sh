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

for from in 0.1.0 0.2.0; do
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
    -c "REVOKE EXECUTE ON FUNCTION helix_ai.backfill(bigint, integer) FROM PUBLIC" \
    -c "ALTER EXTENSION helix UPDATE TO '$to'" > /dev/null
acl=$($PSQL -d helix_up_acl -XAtc "SELECT has_function_privilege('public', 'helix_ai.backfill(bigint, integer)', 'EXECUTE')")
dropdb helix_up_acl
[ "$acl" = f ] || { echo "upgrade privilege check FAILED: the upgrade granted EXECUTE on backfill to PUBLIC again"; exit 1; }
echo "upgrade privileges ok: a revoked grant stays revoked through 0.2.0 -> $to"
