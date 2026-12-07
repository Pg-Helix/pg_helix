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
    "$(sed -n "s/^CREATE FUNCTION helix_ai\.version().* RETURN '\([^']*\)';.*/\1/p" "sql/helix--$v.sql" 2>/dev/null)" "$v"
check "META.json version" "$(jq -r .version META.json)" "$v"
check "META.json provides.helix.version" "$(jq -r .provides.helix.version META.json)" "$v"
check "META.json provides.helix.file" "$(jq -r .provides.helix.file META.json)" "sql/helix--$v.sql"
check "CHANGELOG.md top version heading" "$(sed -n 's/^## \([0-9][0-9.]*\).*/\1/p' CHANGELOG.md | head -n 1)" "$v"
exit $fail
