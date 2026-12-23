# API

All functions are in schema `helix_ai`. Defaults are shortened from what `\df helix_ai.*` shows: for example, `DEFAULT NULL::integer` is written `DEFAULT NULL`.

| Function | Returns | Who can call |
|---|---|---|
| `register_source(p_schema name, p_table name, p_model_id text, p_model_revision text, p_pipeline_version text, p_dims integer DEFAULT NULL, p_metric text DEFAULT NULL, p_columns name[] DEFAULT NULL)` | `bigint` (source id) | PUBLIC; needs TRIGGER on the table |
| `unregister_source(p_source_id bigint)` | `void` | PUBLIC; needs TRIGGER on the table |
| `request_refresh(p_source_id bigint, p_source_key jsonb)` | `uuid` (job id) | PUBLIC; needs SELECT on the table |
| `backfill(p_source_id bigint, p_batch integer DEFAULT 1000, p_restart boolean DEFAULT false)` | `integer` (rows queued) | PUBLIC; needs SELECT on the table |
| `retry_failed(p_source_id bigint, p_batch integer DEFAULT 1000)` | `integer` (values queued) | PUBLIC; needs SELECT on the table |
| `claim_job(p_target_model text, p_lease_seconds integer DEFAULT 30, p_max_attempts integer DEFAULT 5)` | `helix_ai.job` | granted roles (`helix_worker`) |
| `get_job_input(p_job_id uuid, p_lease_epoch integer)` | `jsonb` | granted roles (`helix_worker`) |
| `fail_job(p_job_id uuid, p_lease_epoch integer, p_error text, p_retry_after_seconds integer DEFAULT 30)` | `boolean` | granted roles (`helix_worker`) |
| `publish_result(p_job_id uuid, p_lease_epoch integer, p_expected_digest text, p_expected_model text, p_expected_pipeline text, p_value jsonb)` | `helix_ai.publish_outcome` | granted roles (`helix_worker`) |
| `purge_jobs(p_older_than interval DEFAULT '7 days')` | `bigint` (jobs deleted) | owner only (no grant) |
| `check_install()` | `TABLE (problem text)` | owner and superusers (no grant) |
| `check_consistency(p_source_id bigint DEFAULT NULL)` | `TABLE (source_id bigint, source_key jsonb, problem text)` | owner and superusers (no grant) |
| `requeue_waiting(p_source_id bigint, p_batch integer DEFAULT 1000)` | `integer` (values fixed) | owner and superusers (no grant) |
| `version()` | `text` | PUBLIC |

`register_source`, `unregister_source`, `request_refresh`, `backfill` and `retry_failed` also require the caller to be a member of the tenant ([Tenants](setup.md#tenants)). The worker functions require a [worker grant](setup.md#worker-grants).

Views:

- `<schema>.<table>_ai`: the table plus `ai_value`, `ai_status`, `ai_generated_at` and `ai_ready_value` (0.4.0: `ai_value` while `ai_status` is `ready`, else NULL). Its columns are fixed when it is made: a column added to the table later is not in it.
- `helix_ai.status`.
- `helix_ai.queue_status` (0.4.0): one row per registration of the session's tenant (`helix.tenant`), for its members: `pending`, `ready`, `stale`, `failed` and `deleted` value counts; `open_jobs`, of which `leased_jobs` (a worker holds the lease now) and `waiting_retry_jobs` (given back with `fail_job`, not yet due); and `oldest_open_job_age`. Readable by every role; it shows nothing to a role that is not a member of the tenant. It counts every value of a registration on each read.

## Monitoring and retrying

Read `helix_ai.queue_status` to see whether workers keep up: a growing `oldest_open_job_age` with few `leased_jobs` means no worker is claiming that model's jobs. A value is `failed` when its job ran out of attempts (`claim_job`'s `p_max_attempts`); `job.last_error` has the last error a worker reported. Once the cause is fixed, `retry_failed(source_id)` gives each failed value a job for its row as it is now (as `request_refresh` does for one row): up to `p_batch` per call, returning how many, so call it until it returns 0. A failed value that kept an earlier value goes back to `stale`, the others to `pending`. A value whose row helix cannot find (hidden by your table's row-level security) is skipped with a NOTICE.

## Registering a table

`register_source` installs a capture trigger and a `TRUNCATE` guard on the table and creates the `<table>_ai` view. It waits for writes to the table in flight, and holds off new ones until its transaction ends (0.4.0: also when the table already has a registration), so a write is either captured for the new registration or committed before `backfill` reads it. Each source registration is one model and pipeline on one table. A repeat call with the same arguments returns the same id. `p_target_model` in `claim_job` is `<model_id>:<model_revision>`; `model_id` may not contain `:`, so that name means one model only.

**Tracked columns.** `p_columns => '{body}'` makes the row's digest cover the key and those columns only. A change to any other column queues no job and leaves a `ready` value `ready`. `get_job_input` then returns only the key and the tracked columns, so a worker never receives the rest of the row, such as a column holding personal data. Without `p_columns` the whole row is used. A repeat call must name the same columns.

**Existing rows.** `register_source` queues nothing for rows already in the table. `backfill(source_id, batch)` queues up to `batch` of them (1 to 100000), in key order, and returns how many it queued. It queues a row if:

- the row has no value yet, or
- its value was marked `deleted` while the row was away, for example in a detached partition that was attached again.

Call `backfill` until it returns 0. It walks the table in key order, and each call goes on from the key where the last one stopped, so a call that queues rows costs about the same at any point of a large table; a call that meets only rows already queued walks on until it queues one or reaches the end. Once the walk reaches the end, calls return 0 at once. A new walk starts when a partition that has rows is attached, or with `backfill(source_id, batch, p_restart => true)`, for example after loading rows with no trigger firing (`session_replication_role = replica`).

Each row is queued the way `request_refresh` queues it: `backfill` takes the row's value lock, then reads the row again. A row that a concurrent transaction deleted is not queued, and its deleted value is never set back to pending. A row it changed is queued for its committed content. Rows written meanwhile are queued by the capture trigger and skipped.

## Keys

Keys and digests are built under fixed settings (`TimeZone` UTC, ISO dates, ...), so they do not depend on the session. `get_job_input` returns timestamps in UTC.

`request_refresh` takes `p_source_key` as a JSON object with exactly the table's primary-key columns, for example `{"id": 1}`. The values find the row the way a `WHERE` clause would, in the caller's own settings. The key stored for the refresh is then built from the row it found, so `{"id": 1}` and `{"id": "1"}` refresh the same row under one key. A key whose row was deleted is refused.

`request_refresh` waits for an uncommitted change to the same row and then stores the committed row. In `REPEATABLE READ` or `SERIALIZABLE` it raises a serialization failure (SQLSTATE `40001`) instead: retry the transaction.

## Jobs

A row key has at most one open job.

- **A row changes.** Its open job closes and a new one is queued. If the open job is already for the same content, model and pipeline, it is kept.
- **`request_refresh`.** If no worker has claimed the open job yet, `request_refresh` returns it. Otherwise it replaces the job with a fresh one.
- **The worker's job was closed.** If the job closed because its row changed, the worker gets `stale_source` from `get_job_input` and `publish_result`. If the row was deleted, `publish_result` returns `tombstoned` (`get_job_input` raises `stale_source`).
- **`publish_result` refuses a result.** The job is closed and not claimed again. Calling `publish_result` again for it gives the same outcome. If the row still needs a value, it gets a new job for its current content and for the registration's current model and pipeline.
- **Who holds a lease.** A lease belongs to the role that called `claim_job`, at the epoch it returned, until its deadline. Only that role can read the input, publish or call `fail_job` with it. Workers that connect as the same role can use each other's leases; give workers that must not do so separate roles.
- **The lease expires.** A worker whose lease has expired can no longer read the input, publish or call `fail_job`. The deadline is compared with the real time when the call runs, after any lock it waited for, not with the start of its transaction.
- **`fail_job`.** It records the worker's error, ends the lease, and makes the job claimable again after `p_retry_after_seconds` (0 to 86400). The epoch it ends is nobody's: the next lease starts when `claim_job` hands the job out again. It returns false if the caller does not hold the lease.
- **Attempts run out.** `claim_job` dead-letters a job once its attempts exceed `p_max_attempts`, clamped to 1 to 100, and goes on to the next claimable job; it returns NULL only when there is none. A value still waiting for that job becomes `failed`: with no value if the first try failed, keeping its old value if a refresh failed. If another transaction holds that value's lock at that moment, the job is left for a later claim rather than dead-lettered without it. `p_lease_seconds` is clamped to 1 to 3600.
- **Cleanup.** `purge_jobs` deletes jobs that were closed (published, superseded, refused or dead-lettered) longer ago than `p_older_than`. Schedule it yourself.

A value is never left `pending` or `stale` without an open job. `check_consistency()` reports one if it happens anyway; `requeue_waiting(source_id)`, run by the owner until it returns 0, gives each a job for its row as it is now, or marks it deleted if its row is gone.

`job.closed_reason` records why a job closed: `done`, `superseded`, `tombstoned`, `dead_lettered`, or the outcome `publish_result` refused it with. `job.last_error` holds the error the worker last reported with `fail_job`.

## Results

`publish_result` returns a `publish_outcome`:

| Outcome | Meaning |
|---|---|
| `ok` | stored as `ready` |
| `stale_lease` | the caller does not hold a live lease at that epoch: it expired, the job was handed back or claimed again, or another role claimed it |
| `stale_source` | the row changed since the job was issued |
| `model_mismatch` | the registration's model differs from the expected one |
| `pipeline_mismatch` | the registration's pipeline differs from the expected one |
| `tombstoned` | the row was deleted |
| `dead_lettered` | the job ran out of attempts |

For a registration with `p_dims`, `publish_result` raises `helix: invalid_value: ...` unless the value is a JSON array of exactly `p_dims` numbers. Without `p_dims`, it raises the same for SQL NULL (0.3.1): publish `'null'::jsonb` for no value. The job stays leased, so it is retried after its lease runs out, and dead-lettered if it keeps failing.

## Internal functions

Functions whose names start with `_` are internal and not for direct use. Only two of them are executable by PUBLIC, and neither reveals any rows:

- `_canon_text`, which every `<table>_ai` view calls, reads only its argument.
- `_is_member`, which the row-level security policies call, says only whether the caller is a member of a tenant.
