# Guarantees and limits

Each guarantee names the tests that check it on PostgreSQL 16, 17 and 18. A bare name is a regression test, `test/regress/sql/<name>.sql`. "Concurrency" means a scenario in [`test/concurrency/`](../test/concurrency/). A path names a CI script.

| Guarantee | Checked by |
|---|---|
| Every change to a registered table is captured in the same transaction, or the write fails. A rolled-back write queues nothing. A write whose session names no tenant, or a tenant its role is not a member of, is refused rather than lost. helix's triggers cannot be disabled, dropped or replaced while the table is registered. Writes in `session_replication_role = replica` are an exception (see Limits). | `k3_capture_and_claim`, `capture_requires_tenant`, `k6_tenant_membership`, `k5_job_lifecycle`, `k10_ddl_guard`, `k18_break_review` |
| A row has one identity, whatever the session's settings or the key's JSON form. | `k4_canonical_key_timezone`, `k4_refresh_key_shape`, `k4_digest_settings` |
| A result is stored as `ready` only for the row's current content, model and pipeline. A result for an older version, or for a deleted row (even one deleted and inserted again), is refused. | `k3_publish_result_cas`, `k5_job_lifecycle`, `k3_tombstone`, `k3_generation_fence`, the quickstart, concurrency "publish_result vs a concurrent write" |
| One worker at a time holds a job, and a lease is the claiming role's. A worker whose lease expired, even while it waited on a lock, cannot read the input, publish or report a failure, whether or not another worker has claimed the job since. An epoch handed back with `fail_job` is no one's lease. | concurrency "competing claim_job", "competing publish_result" and "publish_result that waits on a lock past its lease", `k3_lease_expiry`, `k5_job_lifecycle`, `k13_lease_state` |
| A value waiting for a result (`pending` or `stale`) always has an open job: a job is dead-lettered only together with the value waiting for it, which becomes `failed`; if another transaction holds that value's lock, the job stays open for a later claim. A row key has at most one open job. A superseded, refused or deleted row's job is never claimed again. A job that runs out of attempts is dead-lettered. | `k5_job_lifecycle`, `k3_dead_letter`, `k15_dead_letter`, concurrency "claim_job dead-lettering while another transaction holds the value's lock" |
| `request_refresh` never stores an older digest and never revives a deleted key. | concurrency "request_refresh vs concurrent UPDATE", "request_refresh vs concurrent DELETE", "request_refresh in REPEATABLE READ" |
| A write and a worker never deadlock on the same row. | concurrency "publish_result vs a concurrent write", "claim_job dead-lettering vs a concurrent write" |
| Tenants are separate. Setting `helix.tenant` proves nothing: a role must be a member to register, refresh, write or read a tenant's rows. | `k6_tenant_membership`, `tenant_isolation` |
| helix runs no code but trusted code (functions owned by a superuser or by `helix_owner`) as `helix_owner` when it reads or captures a registered table: a table whose reads would run other code (a row-level security policy, a view or index it uses, a cast on a column's type) cannot be registered, and no command can add such code while it is registered. Reads check again each time (what a superuser can still change: [Setup](setup.md#roles)). | `k18_break_review`, `ci/upgrade-check.sh` |
| A worker sees only what it is granted: jobs of its granted tenants and models, and only the key and tracked columns. A grant for one model gives nothing for another. | `k7_scoped_workers`, `k3_worker_role_boundary`, `k3_get_job_input` |
| Partitioned tables are captured, whichever partition a row is in. Rows that leave through a detached or dropped partition are marked `deleted`. | `k4_partitioned`, `k10_ddl_guard` |
| Schema changes that would break capture, or change existing rows' content with no row trigger firing, are refused; only permanent tables can be registered, and none whose changes a row trigger cannot follow. (The supported changes: [Setup](setup.md#schema-changes).) | `k10_ddl_guard`, `k16_ddl_guard_2`, `k18_break_review` |
| Existing rows can be queued, also while they are being changed or deleted: a deleted row is never queued or revived. Malformed embedding results are refused. | `k9_backfill_and_values`, `k14_backfill`, concurrency "backfill vs a concurrent delete / update / reinsert" (rows in a partition being detached are not queued: "backfill vs a concurrent DETACH PARTITION", where backfill waits for the detach) |
| A misconfigured install is refused or reported. | `k8_check_install`, `ci/install-check.sh` |
| A dump and restore keeps helix's registrations, values, jobs, members and grants. | `ci/install-check.sh` |
| Upgrading from any release gives the same catalog as a fresh install, and repairs 0.1.0's data. | `ci/upgrade-check.sh` |
| Keyed lookups use an index under row-level security. The test checks the query plan; it does not measure time. | `k11_key_index` |
| The quickstart and the reference worker work end to end. | `examples/quickstart.out`, the CI worker step |

## Limits

- **Logical replication.** Changes applied with `session_replication_role = replica`, for example by a logical replication subscriber, skip all ordinary triggers, helix's included. They are not captured.
- **One tenant per table.** A table is registered by one tenant, and `<table>_ai` shows the first registration of it.
- **Superusers.** Superusers and `BYPASSRLS` roles bypass row-level security. Dump and restore as a superuser, then run the post-install ownership script again.
- **Row-level security on your tables.** If an application table has row-level security, `helix_owner` needs a policy that sees every row. helix cannot tell whether one does, so `check_consistency`, `requeue_waiting`, and detaching or dropping a partition that has live values need row-level security off on the table (see [Setup](setup.md#partitioned-tables)).
- **Tenants.** The tenant is the security boundary: a member can read all of its tenant's derived values, whatever your table's row-level security allows ([Setup](setup.md#the-tenant-is-the-security-boundary)).
- **Leases.** Workers that connect as the same role can use each other's leases.
- **Retry budget.** `p_max_attempts` is the claiming worker's: a worker granted a model's jobs can dead-letter them early with a low one. That worker is trusted with those jobs anyway (it can publish any value for them).
- **Code in your tables.** Row-level security policies that apply to `helix_owner`, and the views, indexes and casts its reads use, may call only functions owned by a superuser or by `helix_owner`; and `helix_owner` must have no other role's privileges ([Setup](setup.md#roles)). A refused `CREATE INDEX CONCURRENTLY` leaves its invalid index behind: drop it. When looking for code, helix follows one level of a domain's constraints.
- **Key length.** A row key's text form (as JSON) must stay under about 2,600 bytes, a little below what PostgreSQL's own index takes: a longer one fails the write with an index row size error on `helix_ai.derived_value`. It is never lost uncaptured.
- **Schema changes.** Dropping the generation expression of a covered column is refused, though it changes no row: the expression is part of what the schema-change guard compares. A registration's covered columns cannot be changed in place; the extension owner replaces it ([Setup](setup.md#schema-changes)).
- **Unlogged and temporary tables** cannot be registered or be partitions of a registered table.
- **`<table>_ai` view.** Don't drop it except to replace a registration ([Setup](setup.md#schema-changes)): `register_source` does not create it again for an existing registration.
- **Replica mode.** Event triggers do not fire under `session_replication_role = replica` either, so a superuser in that mode can make schema changes the guard would refuse, or disable helix's triggers. `check_install()` reports a disabled trigger afterwards, not a changed column.
- **Dropping roles.** helix cannot see role drops. Delete a role's rows from `tenant_member` and `worker_grant` before dropping the role.
- **Performance.** There are no performance benchmarks beyond the index check and the timings stated in the [CHANGELOG](../CHANGELOG.md).
- **Not included yet.** pgvector integration, model migration tooling, queue dashboards, and support for managed PostgreSQL services. Installing needs a superuser for `CREATE EXTENSION`.
