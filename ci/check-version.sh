#!/bin/sh
# Fails unless every place that states the extension version agrees with
# helix.control's default_version. Needs jq.
set -eu
cd "$(dirname "$0")/.."
v=$(sed -n "s/^default_version *= *'\([^']*\)'.*/\1/p" helix.control)
[ -n "$v" ] || { echo "FAIL no default_version in helix.control"; exit 1; }
echo "helix.control default_version = $v"
fail=0
check() {
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
check "sql/helix--$v.sql version() RETURN" \
    "$(sed -n -E "s/^CREATE (OR REPLACE )?FUNCTION helix_ai\.version\(\).* RETURN '([^']*)';.*/\2/p" "sql/helix--$v.sql" 2>/dev/null)" "$v"
check "META.json version" "$(jq -r .version META.json)" "$v"
check "META.json provides.helix.version" "$(jq -r .provides.helix.version META.json)" "$v"
check "META.json provides.helix.file" "$(jq -r .provides.helix.file META.json)" "sql/helix--$v.sql"
check "CHANGELOG.md top version heading" "$(sed -n 's/^## \([0-9][0-9.]*\).*/\1/p' CHANGELOG.md | head -n 1)" "$v"
# The scripts of the version in development are built from sql/src/.
gen=$(mktemp -d)
trap 'rm -rf "$gen"' EXIT
sh ci/build-sql.sh "$gen"
for f in "$gen"/*.sql; do
    if cmp -s "$f" "sql/$(basename "$f")"; then echo "ok   sql/$(basename "$f") matches sql/src/"
    else echo "FAIL sql/$(basename "$f") is not what sql/src/ builds: run make sql"; fail=1; fi
done
exit $fail
