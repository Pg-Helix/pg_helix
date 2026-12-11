# pg_helix

A PostgreSQL extension (`helix`) that keeps AI-derived values, such as embeddings and labels, consistent with the rows they were computed from.

A worker that stores embeddings in Postgres typically reads a row, calls a model, and writes the result back. If the row changes while the model call is in flight, a slow worker can write the embedding of the old text over the embedding of the new text, and nothing reports an error. `helix` records every row change as a job, and accepts a worker's result only if the row is still the version the worker read. A late result is rejected with a reason (`stale_source`, `tombstoned`, ...), and a deleted row's value cannot be written back. [`examples/late-writer.sql`](examples/late-writer.sql) shows the race without and with `helix`.

## Status

- Version 0.1.0, release status: testing. `main` is working towards 0.2.0 (unreleased, see [CHANGELOG.md](CHANGELOG.md)); `CREATE EXTENSION helix` from `main` installs 0.2.0.
- One maintainer.
- Tested in CI on PostgreSQL 16, 17 and 18. No other versions are claimed.

## What it is not

- It calls no models. You run the worker; `examples/worker.py` is a reference one with a stand-in model. The worker protocol is `claim_job`, `get_job_input` and `publish_result` (plus `fail_job`).
- No pgvector integration, model migration tooling or queue dashboards yet.
- No support for managed PostgreSQL services is claimed. Installing needs a superuser for `CREATE EXTENSION`, followed by a post-install ownership script.

## Install from source

You need `git`, `make` and the PostgreSQL 16+ server development files (`pg_config`). Nothing is compiled: the extension is SQL and PL/pgSQL.

```sh
git clone https://github.com/Pg-Helix/pg_helix.git
cd pg_helix
make install    # may need sudo
```

If installing the server development package upgraded a running PostgreSQL server, restart the server before `CREATE EXTENSION`.

## Quickstart

From the repository root, as a superuser, on a scratch database:

```sh
createdb helix_quickstart
psql -X -v ON_ERROR_STOP=1 -d helix_quickstart -f examples/quickstart.sql
```

The script installs the extension ([`examples/setup.sql`](examples/setup.sql)), registers a table, and takes a worker through three steps: a late result rejected after the row changed, a successful publish, and a result rejected after the row was deleted. Compare your output with [`examples/quickstart.out`](examples/quickstart.out). CI runs both examples and fails if their standard output differs.

`setup.sql` also reaches outside that database: it creates the roles `helix_owner` and `helix_worker`, which exist for the whole cluster, if they don't exist yet. In the scratch database it also grants `CREATE` on schema `public` to `helix_owner` and runs `ALTER DEFAULT PRIVILEGES`, so tables your role creates there later are readable by `helix_owner`.

## Setup in your own database

[`examples/setup.sql`](examples/setup.sql) is the full sequence. In short:

- **`helix_owner`** (`NOLOGIN NOSUPERUSER NOBYPASSRLS`) owns everything in `helix_ai` after the post-install step, so row-level security applies inside the extension's own functions. It needs `USAGE, CREATE` on each schema whose tables you register (for the `<table>_ai` views), and `SELECT, TRIGGER` on those tables. `setup.sql`'s `ALTER DEFAULT PRIVILEGES` only covers tables later created by the role that ran it; for tables your application role creates, grant per table or use `ALTER DEFAULT PRIVILEGES FOR ROLE <app_role>`.
- **`helix_worker`** is the role your worker connects as. It needs `USAGE` on schema `helix_ai`, `EXECUTE` on `claim_job`, `get_job_input`, `publish_result` and `fail_job`, a row in `helix_ai.worker_grant` (0.2.0), and no access to your tables.
- **Application roles** (0.2.0: members of a tenant through `helix_ai.tenant_member`) need `USAGE` on schema `helix_ai` to call its functions, and `SELECT` on `helix_ai.derived_value` (and `helix_ai.source`, `helix_ai.status` if they read them) to read `<table>_ai`, which runs with the reader's privileges. `examples/setup.sql` grants these to `helix_app`.
- **Post-install step:** after `CREATE EXTENSION helix`, run the ownership script that `make install` puts next to the extension, in the same database:

  ```sh
  psql -X -v ON_ERROR_STOP=1 -d yourdb -f "$(pg_config --sharedir)/extension/helix_post_install_ownership.sql"
  ```

  In 0.2.0 (unreleased) the script refuses a `helix_owner` that is a superuser or has `BYPASSRLS`, since row-level security would not apply to it. `SELECT * FROM helix_ai.check_install();` (as a superuser or as `helix_owner`, which both see every tenant's registrations) lists what is wrong: the owner's flags, `helix_ai` objects owned by another role, internal functions executable by `PUBLIC`, and registered tables that are gone or whose `helix_ai_capture` or `helix_ai_no_truncate` trigger is missing, disabled or calls another function. `register_source` refuses a table whose trigger with one of those names is disabled or calls another function (0.1.0 trusted the name).
- **Schema changes (0.2.0, unreleased):** while a table is registered, changing its primary key, renaming a key column, renaming or dropping a tracked column, and renaming the table, moving it to another schema or renaming its schema are refused (an event trigger checks each `ALTER TABLE`); a key column's type cannot change anyway while `<table>_ai` uses it. Other changes, such as adding a column, work as before. Dropping a registered table removes its registrations, values and jobs. A table can be registered by one tenant only. In 0.1.0 these changes went through and capture then went wrong silently.
- **Backup and restore (0.2.0, unreleased):** `pg_dump` includes helix's registrations, values, jobs, tenant members and worker grants (in 0.1.0 it dumped none of them, so a restore had an empty helix). Dump and restore as a superuser, since row-level security would hide rows from anyone else (a non-superuser's `pg_dump` now fails on helix's tables; `--exclude-table-data='helix_ai.*'` skips them). Restore the roles first (`pg_dumpall --globals-only`): `tenant_member` and `worker_grant` name roles, and a missing one fails that table's whole restore. `pg_dump` does not record owners of an extension's objects, so after `pg_restore` run the post-install ownership script again; `check_install()` reports it until you do. CI checks the whole round trip (`ci/install-check.sh`).

- **Tenant:** every session that registers tables or writes to registered tables must `SET helix.tenant = '...'` to the tenant that registered the table. A write to a registered table from a session with no tenant, or with another tenant, fails with `change not captured; set helix.tenant to the registering tenant`, and the change is not made. `TRUNCATE` on a registered table also fails: use `DELETE`.
- **Tenant membership (0.2.0, unreleased):** `helix.tenant` only names a tenant; any session can set it. A role may register, refresh, write a registered table, or read `helix_ai` rows for a tenant only if `helix_ai.tenant_member` has a row for that tenant whose `member` is a role whose privileges it has (`pg_has_role(..., 'USAGE')`), or NULL (every role). Otherwise registering, refreshing and writing fail with `role ... is not a member of tenant ...`, and reads return no rows. The role checked is the session's (its login role, or the role it `SET ROLE` to), as in helix's privilege checks, not the owner of a `SECURITY DEFINER` function the session calls. `member` is a `regrole`: renaming a role keeps its rows, and a role dropped and created again under the same name gets none. The extension owner or a superuser manages the table: `INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('acme', 'acme_app');` and `GRANT acme_app TO <login role>`. A superuser has every role's privileges, but a tenant still needs a row. Membership adds no table privileges. Upgrading from 0.1.0 adds a NULL member for each tenant that has registrations (with a `WARNING`), so nothing stops working; replace it with your roles. In 0.1.0 any role could act for any tenant by setting `helix.tenant`.
- **Partitioned tables:** register the partitioned table, not its partitions (registering a partition fails). Writes to any partition are captured, and `TRUNCATE` is refused on the table and on every partition; partitions created or attached later are guarded as they are added (0.2.0). Rows already in a table when you attach it are not queued: attaching prints a `WARNING`, then call `backfill`, which also brings back values that were marked `deleted` when the table was detached. Detaching or dropping a partition takes its rows out without a row trigger firing, so helix then marks their values `deleted` and closes their jobs (one pass over the table's values); a detached table may be truncated again. A partition registered on its own in 0.1.0 keeps working, and its parent cannot also be registered. 0.2.0 (unreleased); in 0.1.0 every write to a registered partitioned table failed with `change not captured`.
- **Workers:** `get_job_input`, `publish_result`, and `claim_job` when it dead-letters a job, set `helix.tenant` to the job's tenant for the rest of the current transaction. Make each worker call in its own transaction (autocommit does this).

## Guarantees and limits (0.2.0, unreleased)

Each guarantee names the test that checks it on PostgreSQL 16, 17 and 18 (`test/regress/sql/<name>.sql`, `test/concurrency/` scenarios, or `ci/` scripts).

- **Every change to a registered table is captured in the same transaction (a rolled-back write queues nothing), or the write fails.** A write whose session names no tenant, or a tenant its role is not a member of, is refused rather than lost. helix's triggers cannot be disabled or dropped while the table is registered. Not in `session_replication_role = replica` (see Limits). `k3_capture_and_claim`, `capture_requires_tenant`, `k6_tenant_membership`, `k5_job_lifecycle`, `k10_ddl_guard`.
- **A row has one identity**, whatever the session's settings or the key's JSON form. `k4_canonical_key_timezone`, `k4_refresh_key_shape`, `k4_digest_settings`.
- **A result is stored as `ready` only for the row's current content, model and pipeline.** A result for an older version, or for a deleted (even deleted and reinserted) row, is refused. `k3_publish_result_cas` (model and pipeline), `k5_job_lifecycle` and the quickstart (older content), `k3_tombstone`, `k3_generation_fence`, concurrency "publish_result vs a concurrent write".
- **One worker at a time holds a job.** A worker whose lease expired cannot read the input, publish or report a failure, whether or not the job was claimed again. Concurrency "competing claim_job" and "competing publish_result", `k3_lease_expiry`, `k5_job_lifecycle`.
- **A row key has at most one open job.** A superseded, refused or deleted row's job is never claimed again, and a job that runs out of attempts is dead-lettered. `k5_job_lifecycle`, `k3_dead_letter`.
- **`request_refresh` never stores an older digest**, and never revives a deleted key. Concurrency "request_refresh vs concurrent UPDATE / DELETE", "request_refresh in REPEATABLE READ".
- **A write and a worker never deadlock** on the same row. Concurrency "publish_result vs a concurrent write", "claim_job dead-lettering vs a concurrent write".
- **Tenants are separate.** Setting `helix.tenant` proves nothing: a role must be a member to register, refresh, write or read a tenant's rows. `k6_tenant_membership`, `tenant_isolation`.
- **A worker sees only what it is granted.** It sees jobs of its granted tenants and models (a grant for one model gives nothing for another), and only the key and tracked columns. `k7_scoped_workers`, `k3_worker_role_boundary`, `k3_get_job_input`.
- **Partitioned tables are captured** whichever partition a row is in. Rows that leave through a detached or dropped partition are marked `deleted`. `k4_partitioned`, `k10_ddl_guard`.
- **Schema changes that would break capture are refused.** `k10_ddl_guard`.
- **Existing rows can be queued, and malformed embedding results are refused.** `k9_backfill_and_values`.
- **A misconfigured install is refused or reported.** `k8_check_install`, `ci/install-check.sh`.
- **Dump and restore keep everything.** `ci/install-check.sh`.
- **Upgrading from 0.1.0 gives the same catalog as a fresh install, and repairs 0.1.0's data.** `ci/upgrade-check.sh`.
- **Keyed lookups use an index under row-level security** (checked by the plan, not timed). `k11_key_index`.
- **The quickstart and the reference worker work end to end.** `examples/quickstart.out`, the CI worker step.

Limits:

- Changes applied with `session_replication_role = replica` (for example by a logical replication subscriber) skip all ordinary triggers, helix's included: they are not captured.
- A table is registered by one tenant. `<table>_ai` shows the first registration of it.
- Superusers and `BYPASSRLS` roles bypass row-level security. Dump and restore as a superuser, then run the post-install ownership script again.
- If an application table has row-level security, `helix_owner` needs a policy that sees every row.
- `backfill` walks past the rows already queued on each call. On a large table, use a large batch.
- A key column's type can change once `<table>_ai` is dropped. Don't drop it.
- Delete a role's rows from `tenant_member` and `worker_grant` before dropping the role.
- No performance benchmarks beyond the index check and the timings stated in [CHANGELOG.md](CHANGELOG.md).

## API

Functions in schema `helix_ai` in 0.1.0, plus the ones marked 0.2.0 (unreleased); the 0.1.0 signatures are unchanged in 0.2.0 except for `register_source`'s added last parameter (calls without it work as before), and behaviour changes are in [CHANGELOG.md](CHANGELOG.md). They are listed with the signatures `\df helix_ai.*` shows, with its defaults shortened (`DEFAULT NULL::integer` as `DEFAULT NULL`, `DEFAULT '7 days'::interval` as `DEFAULT '7 days'`, and so on):

| Function | Returns | Who can call |
|---|---|---|
| `register_source(p_schema name, p_table name, p_model_id text, p_model_revision text, p_pipeline_version text, p_dims integer DEFAULT NULL, p_metric text DEFAULT NULL, p_columns name[] DEFAULT NULL)` | `bigint` (source id) | PUBLIC; needs TRIGGER on the table; `p_columns` is 0.2.0 (unreleased) |
| `request_refresh(p_source_id bigint, p_source_key jsonb)` | `uuid` (job id) | PUBLIC; needs SELECT on the table |
| `backfill(p_source_id bigint, p_batch integer DEFAULT 1000)` | `integer` (rows queued) | PUBLIC; needs SELECT on the table; 0.2.0 (unreleased) |
| `claim_job(p_target_model text, p_lease_seconds integer DEFAULT 30, p_max_attempts integer DEFAULT 5)` | `helix_ai.job` | granted roles (`helix_worker`) |
| `get_job_input(p_job_id uuid, p_lease_epoch integer)` | `jsonb` | granted roles (`helix_worker`) |
| `fail_job(p_job_id uuid, p_lease_epoch integer, p_error text, p_retry_after_seconds integer DEFAULT 30)` | `boolean` | granted roles (`helix_worker`); 0.2.0 (unreleased) |
| `publish_result(p_job_id uuid, p_lease_epoch integer, p_expected_digest text, p_expected_model text, p_expected_pipeline text, p_value jsonb)` | `helix_ai.publish_outcome` | granted roles (`helix_worker`) |
| `purge_jobs(p_older_than interval DEFAULT '7 days')` | `bigint` (jobs deleted) | owner only (no grant); 0.2.0 (unreleased) |
| `check_install()` | `TABLE (problem text)` | owner and superusers (no grant); 0.2.0 (unreleased) |
| `version()` | `text` | PUBLIC |

Keys and digests are built under fixed settings (`TimeZone` UTC, ISO dates, ...), so they don't depend on the session's own settings, and `get_job_input` returns timestamps in UTC. `request_refresh` takes `p_source_key` as a JSON object with exactly the table's primary-key columns, for example `{"id": 1}`, read in the caller's own settings like a `WHERE` clause. 0.2.0 (unreleased); in 0.1.0 these depend on the session's settings and on the key's JSON form.

`request_refresh` waits for an uncommitted change to the same row and then stores the row as committed. In `REPEATABLE READ` or `SERIALIZABLE` it raises a serialization failure (SQLSTATE `40001`) instead; retry the transaction. 0.2.0 (unreleased); in 0.1.0 it could store the row's older digest.

`publish_outcome` is one of `ok`, `stale_lease`, `stale_source`, `model_mismatch`, `pipeline_mismatch`, `tombstoned` or `dead_lettered`. `p_target_model` is `<model_id>:<model_revision>`.

Existing rows (0.2.0, unreleased): `register_source` queues nothing for rows already in the table. `backfill(source_id, batch)` queues up to `batch` of them (1 to 100000) that have no value yet, or whose value was marked `deleted` while the row was away (a detached partition attached again), in key order, and returns how many; call it until it returns 0. Rows written meanwhile are queued by the capture trigger and skipped. Each call walks past the rows already queued again (an index probe each), so on a large table use a large batch. If an application table has row-level security, give `helix_owner` a policy that sees every row: `backfill`, `request_refresh` and `get_job_input` read the table as `helix_owner`, and rows hidden from it are skipped.

Result validation (0.2.0, unreleased): for a registration with `p_dims`, `publish_result` raises `helix: invalid_value: ...` unless the value is a JSON array of exactly `p_dims` numbers. The job stays leased, so it is retried after its lease, and dead-lettered if it keeps failing. In 0.1.0 any value was stored as `ready`.

Tracked columns (0.2.0, unreleased): `register_source(..., p_columns => '{body}')` makes the row's digest cover the key and those columns only. A change to any other column queues no job and leaves a `ready` value `ready`, and `get_job_input` returns the key and tracked columns only, so a worker never receives the rest (for example a column holding personal data). Without `p_columns` the whole row is used, as in 0.1.0. A repeat call must name the same columns.

Worker grants (0.2.0, unreleased): `claim_job` returns only jobs the calling role is granted in `helix_ai.worker_grant (member regrole, tenant text, target_model text)`: a row matches when each column is NULL or equal (the role checked as for tenant membership). `get_job_input` and `publish_result` raise `helix: not_granted: ...` (an exception, not a `publish_outcome`) for a job the caller is not granted, before any other check, and `fail_job` returns false. `member` is stored by OID; delete a role's rows before `DROP ROLE` (helix cannot see role drops), as for `tenant_member`. The extension owner or a superuser manages the table, for example `INSERT INTO helix_ai.worker_grant VALUES ('acme_worker', 'acme', 'embed:rev1');`. Upgrading from 0.1.0 adds a row of NULLs (every role, tenant and model), with a `WARNING`, so workers keep working; replace it with your grants. In 0.1.0 any role that could execute `claim_job` claimed any tenant's jobs for any model and received the whole row.

Jobs (0.2.0, unreleased): a row key has at most one open job. A change to the row closes its open job and queues a new one, unless the open job is for the same content, model and pipeline, which is kept. `request_refresh` returns the open job if no worker has claimed it yet, and otherwise replaces it with a fresh one. A worker whose job was closed because its row changed gets `stale_source` (from `publish_result` and `get_job_input`), or `tombstoned` if the row was deleted. A job `publish_result` refuses is closed, not claimed again; calling `publish_result` again for it gives the same outcome, and a row still waiting for a value gets a new job for its current content and the registration's current model and pipeline. `fail_job` records the worker's error, ends its lease, and makes the job claimable again after `p_retry_after_seconds` (0 to 86400); it returns false if the caller does not hold the lease. `claim_job` dead-letters a job once its attempts exceed `p_max_attempts` (clamped to 1 to 100); `p_lease_seconds` is clamped to 1 to 3600. `purge_jobs` deletes jobs closed (published, superseded, refused or dead-lettered) longer than `p_older_than` ago; schedule it yourself. In 0.1.0 every write queued another job, and superseded or refused jobs stayed open to be claimed again until dead-lettered.

Views: `<schema>.<table>_ai` (the table plus `ai_value`, `ai_status`, `ai_generated_at`) and `helix_ai.status`.

Internal, not for direct use: `_capture_change`, `_create_enriched_view`, `_ensure_capture_trigger`, `_reject_truncate`, `_row_key_jsonb`, `_source_key_expr`, `_tombstone_key`, and in 0.2.0 also `_canon_text`, `_canon_key`, `_caller`, `_digest_sql`, `_enqueue`, `_guard_ddl`, `_guard_drop`, `_is_member`, `_may_work`, `_reconcile`, `_sync_partitions`, `_tenant`, `_trigger_problem`, `_check_key`, `_key_types` and `_row_digest`. In 0.1.0, `_source_key_expr` and `_row_key_jsonb` can still be executed by PUBLIC. They run with the caller's own privileges and read only their arguments. 0.2.0 (unreleased) revokes this; its only PUBLIC-executable internal functions are `_canon_text`, which every `<table>_ai` view calls and which reads only its argument, and `_is_member`, which the row-level security policies call and which says only whether the caller is a member of a tenant.

Known limitations are listed in [CHANGELOG.md](CHANGELOG.md).


## Run a worker

[`examples/worker.py`](examples/worker.py) is a reference worker (Python, psycopg 3, about 100 lines): it claims a job, reads its input with `get_job_input`, runs the model, and publishes with `publish_result`, one call per transaction. It handles every outcome, gives the lease back with `fail_job` when the model fails, and exits when idle with `--once`. Its model is a deterministic stand-in (numbers from a hash of the row); put your model call in `run_model`.

```sh
python3 examples/worker.py --dsn "dbname=yourdb" --model embed-demo:rev1 --dims 3 --role helix_worker
```

[`examples/docker-quickstart.sh`](examples/docker-quickstart.sh) does everything in one command: PostgreSQL 17 in Docker, helix built from this checkout, the quickstart, then the worker turning five new rows `ready`. It takes about one to two minutes from a fresh clone with the `postgres:17` image already pulled (68 and 83 seconds in two runs), mostly installing packages. CI runs the worker the same way and checks all five rows end up `ready` with three numbers each.

## License

[PostgreSQL License](LICENSE). See also [CHANGELOG.md](CHANGELOG.md), [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).
