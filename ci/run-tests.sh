#!/bin/sh
# Build and test the extension inside an official postgres:<major> image.
# Usage: docker run --rm -v "$PWD":/src:ro postgres:17 /src/ci/run-tests.sh
set -eu
apt-get update -qq
apt-get install -y -qq build-essential postgresql-server-dev-"$PG_MAJOR" python3-psycopg >/dev/null
mkdir /build && cp -r /src/. /build/ && chown -R postgres /build
cd /build && make clean >/dev/null && make && make install
su postgres -c "initdb -D /tmp/pg >/dev/null && pg_ctl -D /tmp/pg -w -o '-k /tmp -c listen_addresses=' start >/dev/null"
su postgres -c "cd /build && PGHOST=/tmp make installcheck" || { cat /build/regression.diffs 2>/dev/null; exit 1; }
# Installable versions: every release plus the current default (setup.out checks version() returns the default).
[ "$(su postgres -c "psql -h /tmp -XAtc \"SELECT string_agg(version, ' ' ORDER BY version) FROM pg_available_extension_versions WHERE name = 'helix'\"")" = "0.1.0 0.2.0 0.3.0 0.3.1 0.4.0" ] || { echo "version check failed"; exit 1; }
# Upgrading from each release must give the same catalog as a fresh install.
su postgres -c "cd /build && PGHOST=/tmp sh ci/upgrade-check.sh"
# Owner refusal, and dump/restore keeping helix's data.
su postgres -c "cd /build && PGHOST=/tmp sh ci/install-check.sh"
# make install ships the post-install ownership script next to the extension.
test -f "$(pg_config --sharedir)/extension/helix_post_install_ownership.sql" || { echo "post-install script not installed"; exit 1; }
su postgres -c "cd /build && PGHOST=/tmp make concurrency-selftest"
su postgres -c "cd /build && PGHOST=/tmp make concurrency-check"
# The examples the README points to: each runs on a fresh database and must
# reproduce its checked-in output exactly, so the docs cannot go stale.
for ex in quickstart late-writer; do
    # Output to a file, not a pipe: a pipe would hide psql's exit status, and an
    # error goes to stderr, so a regenerated .out could bake a failure in unseen.
    su postgres -c "cd /build && createdb -h /tmp helix_example_$ex && psql -h /tmp -X -v ON_ERROR_STOP=1 -d helix_example_$ex -f examples/$ex.sql > /tmp/$ex.actual" \
        || { echo "example $ex: psql failed (error above)"; exit 1; }
    diff -u examples/$ex.out /tmp/$ex.actual
done
# The reference worker's stand-in model gives any number of dims.
python3 -I /build/examples/worker.py --self-test
# The reference worker processes the demo rows: all five end up ready.
su postgres -c "cd /build && createdb -h /tmp helix_worker_demo && psql -h /tmp -X -q -v ON_ERROR_STOP=1 -d helix_worker_demo -f examples/setup.sql > /dev/null && psql -h /tmp -X -q -v ON_ERROR_STOP=1 -d helix_worker_demo -f examples/worker-demo.sql > /dev/null"
su postgres -c "cd /build && python3 examples/worker.py --dsn 'host=/tmp dbname=helix_worker_demo' --model embed-demo:rev1 --dims 3 --role helix_worker --once" > /tmp/worker.log
ready=$(su postgres -c "psql -h /tmp -X -At -d helix_worker_demo -c \"SET helix.tenant = 'demo'; SELECT count(*) FILTER (WHERE ai_status = 'ready' AND jsonb_array_length(ai_value) = 3) FROM public.notes_ai\"" | tail -1)
[ "$ready" = "5" ] || { cat /tmp/worker.log; echo "worker check FAILED: $ready of 5 notes ready"; exit 1; }
echo "worker ok: 5 of 5 notes ready ($(grep -c 'publish_result: ok$' /tmp/worker.log) published)"
# An application role with only what examples/setup.sql gives helix_app
# (plus SELECT on its own table) can refresh and read <table>_ai.
app=$(su postgres -c "psql -h /tmp -X -q -At -v ON_ERROR_STOP=1 -d helix_worker_demo -c \"CREATE ROLE demo_app NOLOGIN; GRANT helix_app TO demo_app; GRANT SELECT ON public.notes TO demo_app\" -c \"SET ROLE demo_app\" -c \"SET helix.tenant = 'demo'\" -c \"SELECT helix_ai.request_refresh(s.id, '{\\\"id\\\": 1}') IS NOT NULL FROM helix_ai.source s WHERE s.table_name = 'notes'\" -c \"SELECT count(*) FROM public.notes_ai WHERE ai_status IS NOT NULL\"" | tr '\n' ' ')
[ "$app" = "t 5 " ] || { echo "app role check FAILED: '$app'"; exit 1; }
echo "app role ok: refresh and <table>_ai read with helix_app's grants"
# Randomized state-machine check (0.3.0): thousands of random writes,
# refreshes, backfills and worker steps, with check_consistency() empty
# after each. A failure names its seed and step.
su postgres -c "cd /build && createdb -h /tmp helix_fuzz && psql -h /tmp -X -q -At -v ON_ERROR_STOP=1 -d helix_fuzz -f ci/fuzz.sql > /tmp/fuzz.log 2>&1" \
    || { tail -5 /tmp/fuzz.log; echo "fuzz FAILED"; exit 1; }
[ "$(grep -c '^seed .* ok (' /tmp/fuzz.log)" = 5 ] || { cat /tmp/fuzz.log; echo "fuzz FAILED: not every seed ran"; exit 1; }
echo "fuzz ok: $(grep -c '^seed .* ok (' /tmp/fuzz.log) seeds x 2000 steps, check_consistency() empty after every step"
