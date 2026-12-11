#!/bin/sh
# One command: PostgreSQL 17 in Docker, helix built from this checkout,
# the quickstart, then the reference worker processing five rows.
#   sh examples/docker-quickstart.sh
set -eu
cd "$(dirname "$0")/.."
docker run --rm -v "$PWD":/src:ro postgres:17 sh -euc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq build-essential postgresql-server-dev-17 python3-psycopg > /dev/null 2>&1
    cp -r /src /build && chown -R postgres /build && cd /build
    make install > /dev/null
    su postgres -c "initdb -D /tmp/pg > /dev/null 2>&1 && pg_ctl -D /tmp/pg -w -o \"-k /tmp -c listen_addresses=\" start > /dev/null"
    su postgres -c "createdb -h /tmp helix_demo && psql -h /tmp -X -q -v ON_ERROR_STOP=1 -d helix_demo -f examples/quickstart.sql"
    echo; echo "== worker =="
    su postgres -c "psql -h /tmp -X -q -v ON_ERROR_STOP=1 -d helix_demo -f examples/worker-demo.sql"
    su postgres -c "python3 examples/worker.py --dsn \"host=/tmp dbname=helix_demo\" --model embed-demo:rev1 --dims 3 --role helix_worker --once"
    su postgres -c "psql -h /tmp -X -q -d helix_demo -c \"SET helix.tenant = '"'"'demo'"'"'; SELECT id, body, ai_status, ai_value FROM public.notes_ai ORDER BY id\""
'
