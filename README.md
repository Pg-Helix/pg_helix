# pg_helix

A PostgreSQL extension (`helix`) that keeps AI-derived values, such as embeddings and labels, consistent with the rows they were computed from.

A worker typically reads a row, calls a model, and writes the result back. If the row changes or is deleted while the model runs, the late result overwrites newer data and nothing reports it. `helix` queues a job for every row change and stores a worker's result only if the row is still the version the worker read. Otherwise it refuses the result with a reason (`stale_source`, `tombstoned`, ...). [`examples/late-writer.sql`](examples/late-writer.sql) shows the race without and with `helix`.

The extension is written in SQL and PL/pgSQL, so there is nothing to compile. CI tests it on PostgreSQL 16, 17 and 18. It calls no models: you run the worker. Version 0.3.0 is in development; 0.2.0 is the latest release (status: testing).

## Quick start

Requires Docker.

```sh
git clone https://github.com/Pg-Helix/pg_helix.git
cd pg_helix
sh examples/docker-quickstart.sh
```

The script starts PostgreSQL 17, installs `helix` from the checkout and runs [the quickstart](examples/quickstart.sql). Then [the reference worker](examples/worker.py) turns five new rows `ready`. It takes one to two minutes. To run the quickstart on your own server instead, see [Setup](docs/setup.md#quickstart-without-docker).

## Install

You need `make` and the PostgreSQL 16+ server development files (`pg_config`).

```sh
make install    # may need sudo
```

Then, as a superuser, create the roles, run `CREATE EXTENSION helix`, and run the post-install ownership script. [`examples/setup.sql`](examples/setup.sql) does all of this. What each role needs is in [Setup](docs/setup.md).

To upgrade, run `ALTER EXTENSION helix UPDATE`, then run the ownership script again. Read [Upgrading](docs/setup.md#upgrading) and the [CHANGELOG](CHANGELOG.md) first.

## Use

Register a table, as a member of the tenant:

```sql
SET helix.tenant = 'demo';
SELECT helix_ai.register_source('public', 'notes', 'embed', 'rev1', 'pipeline-v1', p_dims => 3);
-- From now on every INSERT, UPDATE and DELETE on public.notes queues a job.
SELECT id, ai_status, ai_value FROM public.notes_ai;
```

A worker makes three calls, one transaction each:

```sql
SELECT * FROM helix_ai.claim_job('embed:rev1');           -- a job and its lease
SELECT helix_ai.get_job_input(job_id, lease_epoch);       -- the row to embed
SELECT helix_ai.publish_result(job_id, lease_epoch, source_digest, target_model, pipeline_version, '[0.1, 0.2, 0.3]');
```

## Documentation

| Topic | Document |
|---|---|
| Roles, tenants, worker grants, partitioned tables, schema changes, backup | [Setup](docs/setup.md) |
| Functions, job lifecycle, tracked columns, backfill | [API](docs/api.md) |
| What is guaranteed, the test that checks each guarantee, known limits | [Guarantees and limits](docs/guarantees.md) |
| Changes in each release, upgrade notes | [CHANGELOG.md](CHANGELOG.md) |

## Development

CI runs one script per PostgreSQL version. It covers the regression tests, the concurrency tests, the upgrade and dump/restore checks, the examples and the worker:

```sh
docker run --rm -v "$PWD":/src:ro postgres:17 /src/ci/run-tests.sh
```

Rules for changes: [CONTRIBUTING.md](CONTRIBUTING.md). Reporting a vulnerability: [SECURITY.md](SECURITY.md).

## License

[PostgreSQL License](LICENSE).
