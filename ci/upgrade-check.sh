#!/bin/sh
# Proves that upgrading from every released version reaches exactly the
# catalog a fresh install of the default version creates. Run by
# ci/run-tests.sh as the postgres user with PGHOST set, from the repo root.
set -eu
PSQL="psql -X -q -v ON_ERROR_STOP=1"
to=$(sed -n "s/^default_version *= *'\([^']*\)'.*/\1/p" helix.control)
out=$(mktemp -d)

createdb helix_fresh
$PSQL -d helix_fresh -c "CREATE EXTENSION helix"
$PSQL -d helix_fresh -f ci/catalog.sql > "$out/fresh.txt"

for from in 0.1.0; do
    [ "$from" = "$to" ] && continue
    createdb "helix_up_$from"
    $PSQL -d "helix_up_$from" -c "CREATE EXTENSION helix VERSION '$from'" -c "ALTER EXTENSION helix UPDATE TO '$to'"
    $PSQL -d "helix_up_$from" -f ci/catalog.sql > "$out/up-$from.txt"
    if ! diff -u "$out/fresh.txt" "$out/up-$from.txt"; then
        echo "upgrade-equivalence FAILED: $from -> $to differs from a fresh $to install (diff above)"
        exit 1
    fi
    echo "upgrade-equivalence ok: $from -> $to ($(wc -l < "$out/fresh.txt") catalog lines)"
done
