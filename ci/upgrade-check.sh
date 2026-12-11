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

for from in 0.1.0; do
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
    $PSQL -d helix_up_data -c "ALTER EXTENSION helix UPDATE TO '$to'" -f sql/helix_post_install_ownership.sql
    $PSQL -d helix_up_data -f ci/upgrade-data-after.sql
} > "$out/data.txt"
dropdb helix_up_data
if ! diff -u ci/upgrade-data.out "$out/data.txt"; then
    echo "upgrade data check FAILED: 0.1.0 -> $to (diff above)"
    exit 1
fi
echo "upgrade data ok: 0.1.0 -> $to"
