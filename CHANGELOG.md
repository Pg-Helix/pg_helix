# Changelog

## 0.2.0 (unreleased)

### Added

- Upgrade path from 0.1.0: run `ALTER EXTENSION helix UPDATE TO '0.2.0'` as a superuser, then run the post-install ownership script again. CI checks that an install upgraded this way matches a fresh 0.2.0 install in every catalog entry it lists (`ci/catalog.sql`: functions, tables, columns, views, indexes, constraints, policies, enum labels, owners, privileges and `pg_init_privs`).

### Fixed

- `helix_ai._source_key_expr` and `helix_ai._row_key_jsonb` are no longer executable by PUBLIC ([#17](https://github.com/Pg-Helix/pg_helix/issues/17)).
- CI now fails when an example's `psql` run fails. It previously compared only standard output, so an error could go unnoticed.

## 0.1.0 (2026-12-08)

First release, status testing. Tested on PostgreSQL 16, 17 and 18.

### Added

- `helix_ai.register_source`: registers a table for one model, revision and pipeline. The row key is read from the table's primary key (composite keys work). Tables without a primary key are rejected, and the caller needs TRIGGER privilege on the table. `model_revision` is part of the registration's identity, so a new revision is a new registration.
- `<table>_ai` view (the table plus `ai_value`, `ai_status`, `ai_generated_at`) and the `helix_ai.status` view.
- Tenant isolation: row-level security on `helix_ai.source` and `helix_ai.derived_value`, keyed on the `helix.tenant` setting.
- Change capture: a trigger turns every INSERT, UPDATE and DELETE on a registered table into a job in the `helix_ai.job` outbox. A write from a session whose `helix.tenant` is unset or names another tenant fails with an error instead of going uncaptured.
- TRUNCATE guard: `TRUNCATE` on a registered table fails (it would bypass the row trigger). Use `DELETE`.
- `helix_ai.claim_job`: leases the oldest claimable job for one model (`FOR UPDATE SKIP LOCKED`), and dead-letters a job after too many attempts.
- `helix_ai.publish_result`: compare-and-set. A result is accepted only if the lease, the row's digest and generation, and the registration's current model and pipeline all still match. Otherwise it returns `stale_lease`, `stale_source`, `tombstoned`, `model_mismatch`, `pipeline_mismatch` or `dead_lettered`.
- Tombstones: once a row is deleted, no in-flight result can write its value back.
- Generation fence: after a delete and an identical re-insert, a result computed for the old row is rejected.
- `helix_ai.get_job_input`: gives a worker the current row for a job it holds the lease on, and nothing else.
- `helix_ai.request_refresh`: re-queues one row. The caller needs SELECT on the table.
- A worker role needs only `USAGE` on schema `helix_ai` and `EXECUTE` on `claim_job`, `get_job_input` and `publish_result`, and no table access.
- `examples/quickstart.sql` and `examples/late-writer.sql`. CI runs both and checks their output.

### Known limitations

- pg_helix ships no worker and makes no model calls. You run the worker.
- Capture is a trigger, so anything that skips triggers skips capture: `session_replication_role = replica` (logical replication apply, some restore tools) and `ALTER TABLE ... DISABLE TRIGGER`.
- `get_job_input`, `publish_result`, and `claim_job` when it dead-letters a job, set `helix.tenant` to the job's tenant for the rest of the transaction. Make each worker call in its own transaction.
- One table can be registered by one tenant. `<table>_ai` shows the first registration in that tenant. Read later registrations (for example a new model revision) from `helix_ai.derived_value` by `source_id`.
- The row digest covers the whole row, so a change to any column re-queues every registration on the table.
- A rejected result does not complete its job. The job becomes claimable again when its lease expires, and is dead-lettered after `p_max_attempts` (default 5) claims.
- Installing needs a superuser, followed by the post-install ownership script.
- No upgrade scripts yet.
- Comments in the SQL and tests reference design documents (ADR/RFC numbers) and repositories that are not public: `helix-atlas`, `helix-foundry`, and `helix-kernel` (this repository's former name).
