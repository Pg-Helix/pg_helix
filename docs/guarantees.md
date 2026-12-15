# Guarantees and limits

Each guarantee names the tests that check it on PostgreSQL 16, 17 and 18. A bare name is a regression test, `test/regress/sql/<name>.sql`. "Concurrency" means a scenario in [`test/concurrency/`](../test/concurrency/). A path names a CI script.

| Guarantee | Checked by |
|---|---|
| Every change to a registered table is captured in the same transaction, or the write fails. A rolled-back write queues nothing. A write whose session names no tenant, or a tenant its role is not a member of, is refused rather than lost. helix's triggers cannot be disabled or dropped while the table is registered. Writes in `session_replication_role = replica` are an exception (see Limits). | `k3_capture_and_claim`, `capture_requires_tenant`, `k6_tenant_membership`, `k5_job_lifecycle`, `k10_ddl_guard` |
| A row has one identity, whatever the session's settings or the key's JSON form. | `k4_canonical_key_timezone`, `k4_refresh_key_shape`, `k4_digest_settings` |
| A result is stored as `ready` only for the row's current content, model and pipeline. A result for an older version, or for a deleted row (even one deleted and inserted again), is refused. | `k3_publish_result_cas`, `k5_job_lifecycle`, `k3_tombstone`, `k3_generation_fence`, the quickstart, concurrency "publish_result vs a concurrent write" |
| One worker at a time holds a job, and a lease is the claiming role's. A worker whose lease expired, even while it waited on a lock, cannot read the input, publish or report a failure, whether or not another worker has claimed the job since. An epoch handed back with `fail_job` is no one's lease. | concurrency "competing claim_job", "competing publish_result" and "publish_result that waits on a lock past its lease", `k3_lease_expiry`, `k5_job_lifecycle`, `k13_lease_state` |
| A value waiting for a result (`pending` or `stale`) always has an open job: a job is dead-lettered only together with the value waiting for it, which becomes `failed`; if another transaction holds that value's lock, the job stays open for a later claim. A row key has at most one open job. A superseded, refused or deleted row's job is never claimed again. A job that runs out of attempts is dead-lettered. | `k5_job_lifecycle`, `k3_dead_letter`, `k15_dead_letter`, concurrency "claim_job dead-lettering while another transaction holds the value's lock" |
| `request_refresh` never stores an older digest and never revives a deleted key. | concurrency "request_refresh vs concurrent UPDATE", "request_refresh vs concurrent DELETE", "request_refresh in REPEATABLE READ" |
| A write and a worker never deadlock on the same row. | concurrency "publish_result vs a concurrent write", "claim_job dead-lettering vs a concurrent write" |
| Tenants are separate. Setting `helix.tenant` proves nothing: a role must be a member to register, refresh, write or read a tenant's rows. | `k6_tenant_membership`, `tenant_isolation` |
| A worker sees only what it is granted: jobs of its granted tenants and models, and only the key and tracked columns. A grant for one model gives nothing for another. | `k7_scoped_workers`, `k3_worker_role_boundary`, `k3_get_job_input` |
| Partitioned tables are captured, whichever partition a row is in. Rows that leave through a detached or dropped partition are marked `deleted`. | `k4_partitioned`, `k10_ddl_guard` |
| Schema changes that would break capture, or change existing rows' content with no row trigger firing, are refused; only permanent tables can be registered. (The supported changes: [Setup](setup.md#schema-changes).) | `k10_ddl_guard`, `k16_ddl_guard_2` |
| Existing rows can be queued, also while they are being changed or deleted: a deleted row is never queued or revived. Malformed embedding results are refused. | `k9_backfill_and_values`, `k14_backfill`, concurrency "backfill vs a concurrent delete / update / reinsert" (rows in a partition being detached are not queued: "backfill vs a concurrent DETACH PARTITION", where backfill waits for the detach) |
| A misconfigured install is refused or reported. | `k8_check_install`, `ci/install-check.sh` |
| A dump and restore keeps helix's registrations, values, jobs, members and grants. | `ci/install-check.sh` |
| Upgrading from 0.1.0 gives the same catalog as a fresh install, and repairs 0.1.0's data. | `ci/upgrade-check.sh` |
| Keyed lookups use an index under row-level security. The test checks the query plan; it does not measure time. | `k11_key_index` |
| The quickstart and the reference worker work end to end. | `examples/quickstart.out`, the CI worker step |

## Limits

- **Logical replication.** Changes applied with `session_replication_role = replica`, for example by a logical replication subscriber, skip all ordinary triggers, helix's included. They are not captured.
- **One tenant per table.** A table is registered by one tenant, and `<table>_ai` shows the first registration of it.
- **Superusers.** Superusers and `BYPASSRLS` roles bypass row-level security. Dump and restore as a superuser, then run the post-install ownership script again.
- **Row-level security on your tables.** If an application table has row-level security, `helix_owner` needs a policy that sees every row.
- **`<table>_ai` view.** A key column's type can change once `<table>_ai` is dropped. Don't drop the view.
- **Dropping roles.** helix cannot see role drops. Delete a role's rows from `tenant_member` and `worker_grant` before dropping the role.
- **Performance.** There are no performance benchmarks beyond the index check and the timings stated in the [CHANGELOG](../CHANGELOG.md).
- **Not included yet.** pgvector integration, model migration tooling, queue dashboards, and support for managed PostgreSQL services. Installing needs a superuser for `CREATE EXTENSION`.
