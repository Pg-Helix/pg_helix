# Changelog

## 0.4.0 (unreleased)

### Added

- `helix_ai.unregister_source(source_id)` removes a registration with its values and jobs, and `<table>_ai` if it shows that registration's values. The caller needs the tenant's membership and `TRIGGER` on the table, as for `register_source`. The registration `<table>_ai` shows cannot be removed while the table has others. With none left, helix forgets the table's partitions and marks its capture trigger (only the table's owner may drop it): it does nothing, and a later `register_source` replaces it; `check_install()` lists such tables. Replacing a registration (to change its covered columns) is now `unregister_source` then `register_source` in one transaction, open to the tenant's members rather than only the extension owner. It runs in `READ COMMITTED` only, and waits for writes to the table in flight and readers of the view without deadlocking. (`k19_unregister`, `ci/upgrade-data-after.sql`, concurrency "unregister_source vs a concurrent uncommitted write", "unregister_source vs a transaction that read <table>_ai and then writes the table")

- `<table>_ai` has a column `ai_ready_value`: `ai_value` while `ai_status` is `ready`, else NULL, so a reader that wants only current values need not check the status. The upgrade adds it, at the end, to existing views, keeping the rest of their definition, grants and options. A table with a column of that name cannot be registered (an upgraded view whose table has one is left as it is, with a warning). (`status_view`, `ci/upgrade-check.sh` "upgrade view")

- `helix_ai.queue_status`: per registration of the session's tenant, value counts by status, open, leased and waiting-to-retry jobs, and the age of the oldest open job. Members of the tenant only. (`k20_queue_status`)
- `helix_ai.retry_failed(source_id, batch)`: failed values get a job for their row as it is now; one that kept an earlier value goes back to `stale`. The caller needs what `request_refresh` needs. (`k20_queue_status`)

### Changed

- Adding a registration to a table whose `helix_ai_capture` trigger is set to `ENABLE ALWAYS` (to capture what a logical replication subscriber applies) is now refused: waiting for writes in flight replaces the trigger, which would reset that setting, and only the table's owner can set it again. The table's owner runs, in one transaction, `ALTER TABLE ... ENABLE TRIGGER helix_ai_capture`, `register_source`, and `ALTER TABLE ... ENABLE ALWAYS TRIGGER helix_ai_capture`. A repeat call for an existing registration is not affected. (`k19_unregister`)
- `backfill` of a registration made in the same `REPEATABLE READ` or `SERIALIZABLE` transaction is refused: that transaction's snapshot predates the writes `register_source` waited for. Call it after the transaction commits. (`k19_unregister`)
- `check_install()` also lists tables with helix's capture trigger that no registration finds by name: left by `unregister_source` (the trigger does nothing), or renamed while event triggers were off (every write fails). (`k19_unregister`)

### Fixed

- A second registration of a table (another model or revision) did not wait for writes in flight: a write whose trigger had already read the registrations was captured for the others only, and committed after `backfill` read the row, so the new registration's value was for the old content. `register_source` now always waits for writes in flight and holds off new ones until it commits. (concurrency "register_source (a second registration) vs a concurrent uncommitted write", and "register_source (triggers left by unregister_source) vs ...")

## 0.3.1 (2026-12-17)

Fixes from an adversarial review of 0.3.0. Each was reproduced on 0.3.0 first.

| Finding on 0.3.0 | What 0.3.1 does | Checked by |
|---|---|---|
| A tenant's member could run its own code as `helix_owner`, which acts for every tenant: a row-level security policy calling its function, or a cast on an enum type used as a key, ran when helix read or captured the table. It could add itself to other tenants and read their rows and values. | Only trusted code (functions owned by a superuser or by `helix_owner`) may run when helix reads or captures a registered table. `register_source` refuses a table whose reads would run other code; the schema-change guard refuses adding it later; `check_install()` reports it; the upgrade stops on it. Each read checks again (a role granted to `helix_owner`, or a function's owner changed, fires no event trigger): while `helix_owner` has another role's privileges, or a table has such code, helix reads none of its rows. (The capture trigger relies on the guard; see Setup.) | `k18_break_review`, `ci/upgrade-check.sh` |
| `CREATE OR REPLACE TRIGGER` could replace helix's triggers: updates went uncaptured, `TRUNCATE` went through. | Refused. | `k18_break_review` |
| A table inheriting from a registered one (`INHERITS`): its rows were read, queued and computed, but their changes were not captured. | Refused: at registration, `CREATE TABLE ... INHERITS` and `ALTER TABLE ... INHERIT`; the upgrade stops on one. | `k18_break_review` |
| PostgreSQL 18 virtual generated columns: a row trigger does not see them, so no row of such a table was ever computed. | A covered virtual generated column is refused; leave it out with `p_columns`. | `k18_break_review` (on 18) |
| Renaming an enum label used through a domain over a domain went unnoticed. | Enum labels are recorded through domains, arrays, composites and ranges, at any depth. | `k18_break_review` |
| Renaming a column of a whole-row registration changed what workers were given; values stayed `ready`. | Refused. | `k16_ddl_guard_2`, `k18_break_review` |
| A change to a composite type a covered column uses (an attribute added, dropped, renamed or retyped, also a column of a table whose row type it is) went unnoticed. | Refused. | `k18_break_review` |
| A `regclass` (or other `reg*`) column's text changed when the object it names was renamed. | A covered `reg*` column is refused; leave it out with `p_columns`. | `k18_break_review` |
| `publish_result(..., NULL)` stored `ready` with no value. | Refused (`'null'::jsonb` is still a value). | `k18_break_review` |
| A table with a column named `ai_value`, `ai_status` or `ai_generated_at`, or a name over 60 bytes: an unclear error, or a cut-short `<table>_ai`. | Refused with a clear error. | `k18_break_review` |
| `examples/worker.py` left a job leased when `get_job_input` refused it (an input too large, say). | It gives the lease back with helix's error; any other error (a lost connection, an install problem) stops it, rather than using up every job's attempts. | run by hand |

Also fixed: a record of a registration's columns stored by 0.3.0 and restored into 0.3.1 is read correctly, and the post-install ownership script changes the owner of the schema-change guard's functions last.

Also documented: `p_max_attempts` is the claiming worker's; a row key's text must stay under about 2,600 bytes; a refused `CREATE INDEX CONCURRENTLY` leaves its invalid index behind.

### Upgrade notes (0.3.0 -> 0.3.1)

- The upgrade stops if helix would run code that is not trusted when it reads a registered table, and names it. Give row-level security policies that call your own functions to your application roles, and `helix_owner` a policy of its own ([Setup](docs/setup.md#roles)); then upgrade again.
- The upgrade also stops on a registered table 0.3.1 would refuse (a table inheriting from it, a covered virtual generated or `reg*` column), and if `helix_ai`'s owner has another role's privileges; it names what to fix.
- Each registration's record of its columns is taken again as they are now. Run the post-install ownership script afterwards, as for every upgrade; it now changes the owner of the schema-change guard's functions last.

## 0.3.0 (2026-12-17)

This release answers an outside review of 0.2.0. Its points, and what this release did with each:

| # | Point | What changed | Checked by |
|---|---|---|---|
| 1 | Backfill vs a concurrent delete | Each row is locked and read again before it is queued; a deleted row is never revived | concurrency "backfill vs a concurrent delete / update / reinsert / DETACH PARTITION" |
| 2 | Retry state vs an active lease | `available_at` for retries; `deadline` only for a lease; the epoch `fail_job` ends is no one's | `k13_lease_state` |
| 3 | `now()` in lease checks | Real time (`clock_timestamp()`), checked after the locks | concurrency "publish_result / fail_job that waits on a lock past its lease" |
| 4 | Dead-letter vs a locked value | A job is dead-lettered only with the value waiting for it; `requeue_waiting` repairs | `k15_dead_letter`, concurrency "claim_job dead-lettering while another transaction holds the value's lock" |
| 5 | Upgrade keeps unverified ready values | A ready value stays ready only when its 0.1.0 digest matches the row and it fits `dims`; 0.2.0 -> 0.3.0 requeues misfits and waiting values | `ci/upgrade-check.sh` (data, repair) |
| 6 | Schema changes that change row content | Covered columns recorded and compared; rewrites refused; supported changes listed in `docs/setup.md` | `k16_ddl_guard_2`, `ci/install-check.sh` |
| 7 | Trigger rename | `ALTER TRIGGER` guarded; helix's triggers keep their names | `k16_ddl_guard_2` |
| 8 | Partitions: warnings instead of refusals | Refused: unguardable partitions, detach/drop under RLS with live values | `k17_partition_strict`, `k4_partitioned` |
| 9 | Unlogged and temporary tables | Refused at registration and after | `k16_ddl_guard_2` |
| 10 | Tenant vs application RLS | Documented: the tenant is the security boundary | `docs/setup.md` |
| 11 | Wildcard grants after an upgrade | `check_install` reports them; `docs/setup.md` shows how to replace them | `k8_check_install` |
| 12 | Lease ownership | A lease belongs to the claiming role | `k13_lease_state` |
| 13 | Ambiguous model names | `:` refused in `model_id`; the upgrade stops on one | `k3_model_revision_identity`, `ci/upgrade-check.sh` |
| 14 | Install checks | `check_install` reports owner login, memberships, event triggers, missing privileges | `k8_check_install` |
| 15 | Backfill scalability | Keyset walk from the last key; flat per-call cost | `k14_backfill`, measured (see Changed) |
| 16 | Reference worker | Any `dims`; `claim_job` no longer ends `--once` early | `worker.py --self-test`, `k13_lease_state` |
| 17 | Queue monitoring | Not in this release (planned: a queue status view) | |
| 18 | Code organization | SQL built from modules in `sql/src/` | `ci/check-version.sh` |
| 19 | More tests | `check_consistency()`, 9 new concurrency scenarios, a randomized state-machine check | `ci/fuzz.sql`, `test/concurrency/` |
| 20-23 | pgvector, a real-model example, strict freshness reads, source lifecycle (`unregister_source`) | Not in this release: planned next | |
| 24 | Document chunking | Not planned yet | |

### Added

- `helix_ai.check_consistency(source_id)` lists values and jobs that break helix's invariants: a pending or stale value with no open job, an open job for a deleted value or for other content than its value, a value whose row is gone, a ready value computed from other content than its row has, or one that does not fit `dims`. It reads every value and row of the tables it checks; the owner and superusers run it. CI runs it after every concurrency scenario and at the end of the regression suite.
- `check_install()` reports `tenant_member` and `worker_grant` rows with no member, which admit every role (an upgrade from 0.1.0 adds them so that nothing stops working). `docs/setup.md` shows how to replace them.
- `check_install()` also reports an owner that can log in, roles that are members of the owner or that it is a member of, helix's event triggers missing or disabled, and registered tables the owner has no `SELECT` or `TRIGGER` privilege on.
- `ci/fuzz.sql`, a randomized state-machine check that CI runs. For 5 seeds it makes 2,000 random operations each on a registered table of its own: writes, including one no trigger sees; refreshes; backfills; and a worker's claim, read, publish (for a current or a superseded job, with a malformed value or a wrong digest), fail, lease expiry and dead-lettering. `check_consistency()` must be empty after every operation, each operation may meet only the refusals named for it, and each seed must do some real work. It catches, for example, the stale-value dead-letter gap described under Changed, when that fix is reverted.
- `helix_ai.requeue_waiting(source_id, batch)` gives each value left `pending` or `stale` with no open job a job for its row as it is now, or marks it deleted if its row is gone. It is owner-only and reads all of the registration's values.

### Changed

- When `claim_job` dead-letters a job, a `stale` value waiting for it now becomes `failed` too, keeping its old value (`failed` with a value: a refresh failed; with none: the first try did). 0.2.0 left it `stale` with no job.
- A row change makes its value `stale` whenever it has a value (also a `stale` or `failed` one), and `pending` only when it has none; 0.2.0 made a `stale` or `failed` value `pending`, the status of a value not yet computed.
- `backfill` walks the table in key order from where the last call stopped (new column `helix_ai.source.backfill_after`), so each call costs about the same however much is already queued (0.2.0 re-walked the queued rows and held all their keys in memory). In one measurement, 10,000-row calls took 1.6 s at 100,000 rows and 1.9 s at 5,000,000 rows, and a full backfill of 1,000,000 rows took 173 s instead of 445 s. A call that meets only rows already queued walks on until it queues one or reaches the end (the first call after a new walk starts on a large table that is mostly queued). Once the walk is done, calls return 0 at once; a new walk starts when a partition that has rows is attached, or with the new parameter `p_restart => true`.
- A lease belongs to the role that claimed the job: another role, even one granted the same tenant and model, can no longer read the input, publish or fail it. `helix_ai.job` has two new columns: `leased_by` (that role) and `available_at` (when a job handed back with `fail_job` may be claimed again). `deadline` is now only a lease's end.
- `claim_job` goes on to the next job after dead-lettering one; it returns NULL only when there is nothing to claim (0.2.0 returned NULL, so a worker that stops on NULL stopped early).
- The install and upgrade scripts are now built from modules in `sql/src/` (`make sql`); CI fails if the committed scripts are out of date. No change in behaviour.

### Fixed

- After `fail_job`, the next lease epoch, which no worker had claimed, could publish, read the input and fail the job until the retry time: `fail_job` had moved the deadline to the retry time. Epochs are sequential, so the worker that had just failed could publish at epoch + 1. (`k13_lease_state`)
- A lease was checked against `now()`, the start of the caller's transaction, so a `publish_result` that started inside its lease and got its locks after the lease ran out was accepted. Leases are now checked against the real time after the locks, by `publish_result`, `get_job_input` and `fail_job`. (concurrency "publish_result that waits on a lock past its lease", "fail_job that waits on a lock past its lease")
- `backfill` could set the value of a row deleted while it ran back to `pending`, with a job for a row that no longer existed. It read the row in its scan's snapshot and then revived the deleted value. Each row is now queued after taking its value lock and reading it again, as `request_refresh` does. (concurrency "backfill vs a concurrent delete of the row it read")
- `claim_job` dead-lettered a job even when another transaction held its value's lock (it skipped the value so the two could not deadlock), and the value stayed `pending` with no job, never to be computed. It now leaves such a job for a later claim. (concurrency "claim_job dead-lettering while another transaction holds the value's lock", `k15_dead_letter`)
- Upgrading from 0.1.0 kept every `ready` value `ready`, with its digest recomputed from the row as it is now, though 0.1.0 could have stored it for older content (a refresh racing a write) or stored a value that does not fit `dims`. With this release's copy of the 0.1.0 -> 0.2.0 upgrade script, a `ready` value stays ready only if its stored 0.1.0 digest matches the row as it is now and it fits `dims`; any other becomes `stale` and gets a job. Only that script's data step changed. A row whose text depends on session settings (a `timestamptz`, `interval` or `money` column, say) cannot be checked against a digest 0.1.0 made in the writer's settings, so its value is computed again too. Installs already upgraded to 0.2.0 cannot be checked this way any more (0.2.0 replaced the digests): if you suspect such values, call `request_refresh` for their rows. (`ci/upgrade-data-before.sql`: `up_race`, `up_vec`)
- Upgrading from 0.2.0 queues `ready` values that do not fit `dims` (stored by 0.1.0) and values left `pending` or `stale` with no job, with a `WARNING`. (`ci/upgrade-check.sh`: "upgrade repair")
- The schema-change guard let through changes that alter what existing rows hold, or how they hash, with no row trigger firing, so their values stayed `ready`: adding or dropping a column of a table registered for the whole row, or changing the type or generation expression of a covered column. It now compares each registration's covered columns, as their numbers and types (new column `helix_ai.source.columns_signature`), after every `ALTER TABLE`, and refuses any change that rewrites a registered table (new event trigger `helix_ai_guard_rewrite`). (`k16_ddl_guard_2`)
- helix's triggers could be renamed (`ALTER TRIGGER` was not checked), after which dropping them went unnoticed. Renaming them is refused. (`k16_ddl_guard_2`)
- Unlogged and temporary tables could be registered, though a crash or the session's end empties them with no row trigger firing. `register_source` refuses them, and making a registered table or one of its partitions unlogged is refused. (`k16_ddl_guard_2`)
- Unsafe set-ups of partitioned tables were only warned about. A partition that the TRUNCATE guard could not be added to (no `TRIGGER` privilege) was registered or attached unguarded. When row-level security hid rows from `helix_owner`, a partition was detached or dropped and its rows' values stayed `ready`. These are refused now. (`k17_partition_strict`, `k4_partitioned`)

- A model is named `model_id:model_revision` (jobs, worker grants, `claim_job`), so `model_id` `a:b` with revision `c` and `a` with revision `b:c` were the same model `a:b:c`. `register_source` refuses a `:` in `model_id`. (`k3_model_revision_identity`)
- Two tenants registering the same table at the same moment: the second got an internal error (a duplicate key in `pg_type`) instead of the one-tenant refusal. Registrations of one table now wait for each other before that check. (concurrency "two tenants register one table at once")

- `examples/worker.py`: its stand-in model gave at most 32 numbers (SHA-256 has 32 bytes), so `--dims 768` produced 32. It now uses SHAKE-256 for any number; `--self-test` checks 1, 3, 768 and 1536 dimensions with no database, and CI runs it. Each line it prints names the step and its outcome, including whether `fail_job` gave the lease back. (Its `--once` stopping early after a dead-letter is fixed in `claim_job`, above.)

### Upgrade notes (from 0.2.0)

- The upgrade queues values 0.2.0 left `pending` or `stale` with no job, and `ready` values that do not fit `dims`, with a `WARNING` (it reads all of helix's values). Then check with `SELECT * FROM helix_ai.check_consistency()` (it reads every registered row).
- After upgrading, adding a column to a table registered for the whole row is refused (see Fixed). To allow that, the extension owner replaces the registration with one that has `p_columns` (`docs/setup.md`, Schema changes, shows how). The upgrade warns about registered unlogged tables.
- After a dump and restore, run the post-install ownership script, as before: it now also stores again what each registration covers.
- Partitions are stricter (see Fixed): creating or attaching one that `helix_owner` has no `TRIGGER` privilege on now fails, and so does detaching or dropping one while row-level security is on for the partitioned table and any value is live (see `docs/setup.md`, Partitioned tables). The upgrade warns about partitions 0.2.0 left without a TRUNCATE guard.
- The upgrade stops if a registration's `model_id` contains `:`, with a hint to register again under another one first.
- `backfill` has a new signature (an added last parameter, `p_restart`); calls without it work as before. The function is dropped and created again with its default privileges (`EXECUTE` for PUBLIC), so `GRANT`s or `REVOKE`s you made on it yourself must be made again.
- Leases held while upgrading end: their workers get `stale_lease`, and the jobs can be claimed again once the old deadline passes.
- The upgrade re-creates every helix function (`CREATE OR REPLACE`). Privileges you changed on them are kept; settings you added with `ALTER FUNCTION ... SET` are reset.

## 0.2.0 (2026-12-12)

### Added

- Upgrade path from 0.1.0: run `ALTER EXTENSION helix UPDATE TO '0.2.0'` as a superuser, then run the post-install ownership script again. CI checks that an install upgraded this way matches a fresh 0.2.0 install in every catalog entry it lists (`ci/catalog.sql`: functions, tables, columns, views, indexes, constraints, policies, enum labels, owners, privileges and `pg_init_privs`).
- `fail_job` lets a worker report an error and give its lease back; the job is retried after a delay and dead-lettered once its attempts run out. `helix_worker` is granted it in `examples/setup.sql`.
- `purge_jobs(older_than)` deletes closed and dead-lettered jobs; not granted to anyone, so the owner or a scheduled job runs it.
- Tenant membership: `helix_ai.tenant_member (tenant, member regrole)` lists which roles may act for which tenant (a NULL member for every role). Managed by the extension owner or a superuser.
- Tracked columns: `register_source(..., p_columns name[])`. The digest covers the key and those columns only, so changes to other columns queue nothing, and `get_job_input` returns only the key and those columns.
- Worker grants: `helix_ai.worker_grant (member, tenant, target_model)`, NULL matching anything. `claim_job` returns only granted jobs; `get_job_input` and `publish_result` refuse others, and `fail_job` returns false.
- `backfill(source_id, batch)` queues a registered table's existing rows (those with no value yet, or whose value was marked deleted while the row was away) in batches; call it until it returns 0.
- `examples/worker.py`, a reference worker (Python, psycopg 3), and `examples/docker-quickstart.sh`, which runs the quickstart and the worker in Docker with one command. CI runs the worker.
- `helix_ai.check_install()` lists install problems: owner flags, objects not owned by the owner, internal functions executable by PUBLIC, registered tables that are gone or whose helix triggers are missing, disabled or call another function. Not granted to PUBLIC.
- `job.closed_reason` (`done`, `superseded`, `tombstoned`, `dead_lettered`, or the outcome `publish_result` refused it with) and `job.last_error`. A dead-lettered job now also gets `completed_at`.

### Changed

- A row key has at most one open job (a unique index backs this). A change to the row closes the open job as superseded and queues one for the new content. `request_refresh` returns the open job when no worker has claimed it yet and it is for the row's current content, model and pipeline; otherwise it queues a fresh one. The claim index covers the model, so `claim_job` no longer scans other models' jobs.
- `claim_job` clamps `p_lease_seconds` to 1..3600 and `p_max_attempts` to 1..100.
- Row keys, row digests and the row a worker receives from `get_job_input` are built under fixed settings (`TimeZone` UTC, `DateStyle` ISO, `IntervalStyle` postgres, `extra_float_digits` 3, `bytea_output` hex, `lc_monetary` C), whatever the session's own settings. A worker's input shows timestamps in UTC.
- `request_refresh` accepts only a JSON object with exactly the table's key columns, and anything else is rejected. The values find the row the way a `WHERE` clause would, in the caller's own settings (a `timestamptz` without an offset is read in the caller's `TimeZone`). The key stored for the refresh is then built from the row it found, so `{"id": 1}`, `{"id": "1"}` and, for a `numeric` key stored as `1.0`, `{"id": 1}` all refresh that one row under its one key. A value longer than its column allows matches nothing instead of being cut short, and a domain's `CHECK` constraints are not run. A key whose value was concurrently deleted is refused, never revived.
- `register_source` rejects a table whose key type is not a base or enum type or an array of one (after reading a domain as its base type): an array of a domain, or a composite or range key, would run a domain's `CHECK` inside helix's functions whenever a key is parsed.

### Fixed

- A `timestamptz` (or other settings-dependent) primary key written in one time zone and deleted from another left the row's value `ready` with a second, tombstoned key, and a late result for the deleted row was accepted. Keys are now the same in every session.
- `request_refresh` with a key in a different JSON form (`{"id": 1}`) created a second identity for the row, which a `DELETE` did not tombstone, so a late result for the deleted row was accepted.
- A worker whose session settings (for example `TimeZone`) differed from the writer's always got `stale_source` from `get_job_input`, and a no-op `UPDATE` from such a session re-queued the row.
- `request_refresh` called while another transaction's `UPDATE` of the same row was uncommitted stored the row's older digest over the newer one once that `UPDATE` committed, so a result for the old content could be published as `ready`. It now locks the row's sidecar entry before reading the row it stores the digest of. In `REPEATABLE READ` or `SERIALIZABLE` it raises a serialization failure instead; retry the transaction.
- Every write to a registered partitioned table failed with `change not captured` (the capture trigger looked up the partition's name, not the registered table's). Writes to any partition are now captured, with digests in the registered table's column order, so a partition whose columns are in another order no longer gives `stale_source`. `TRUNCATE` of a single partition is now refused too. Registering a partition on its own is refused: register the partitioned table. A partition registered on its own in 0.1.0 keeps working, and the upgrade adds the `TRUNCATE` guard to the partitions of registered partitioned tables (a partition `helix_owner` has no `TRIGGER` privilege on is skipped with a `WARNING`).
- Any role could act for any tenant by setting `helix.tenant`: register a table under it, refresh, write, and read its rows. `register_source`, `request_refresh` and every captured write now require the caller to be a member of the tenant, and the row-level security policies on `helix_ai.source` and `helix_ai.derived_value` show a tenant's rows only to its members.
- Any role that could execute `claim_job` claimed every tenant's jobs for every model, and `get_job_input` returned the whole row, including columns the model does not need. Workers are now limited to their grants, and with tracked columns receive only the key and those columns.
- `publish_result` stored any value as `ready`. For a registration with `dims`, it now raises `invalid_value` unless the value is a JSON array of exactly that many numbers.
- `pg_dump` dumped none of helix's own tables, so a restored database had no registrations, values, jobs, members or grants (and refused every write once membership was enforced). They are now marked as extension configuration and dumped. After a restore, run the post-install ownership script again (pg_dump does not record owners of extension objects); `check_install()` reports it.
- The post-install ownership script accepted a `helix_owner` with `BYPASSRLS` or `SUPERUSER`, for which row-level security never applies. It now refuses one.
- `register_source` treated any trigger named `helix_ai_capture` or `helix_ai_no_truncate` as helix's own, even disabled or calling another function, leaving changes uncaptured. It now refuses such a table.
- Schema changes that broke capture silently are refused on a registered table: dropping or changing its primary key, renaming a key column, renaming or dropping a tracked column, renaming the table, moving it to another schema or renaming its schema. Dropping a registered table now removes its registrations. Partitions created or attached later get the `TRUNCATE` guard, and detaching or dropping a partition marks its rows' values `deleted`. A second tenant registering the same table gets a clear error.
- Performance: under `helix_ai.derived_value`'s row-level security, PostgreSQL could not use the key index (jsonb `=` is not leakproof), so every captured write, `publish_result`, `get_job_input` and point read of `<table>_ai` scanned all of a registration's values (in one manual measurement, a write took 15 ms at 200,000 rows and grew with the table). Keyed lookups now go through an indexed text copy of the key (about 1 ms per write and 0.8 ms per point read in the same measurement); `k11_key_index` checks the plan uses the index.
- A worker whose lease had expired could still publish until another worker claimed the job again. `publish_result`, `get_job_input` and `fail_job` now refuse an expired lease.
- `ALTER TABLE ... DISABLE TRIGGER` and `DROP TRIGGER` of helix's triggers on a registered table silently stopped capture; they are refused now.
- helix's functions set `search_path` without `pg_temp` last, so a session's temporary table named like a built-in type could break them in that session; `pg_temp` is now searched last.
- Every write queued another job, and a job that could no longer publish (superseded, its row deleted, or refused by `publish_result`) stayed open: it was claimed again after each lease until it was dead-lettered. Such jobs are now closed; a worker still holding one gets `stale_source` or `tombstoned`, a retried publish gets the same outcome, and a refused row that still needs a value gets a new job.
- `helix_ai._source_key_expr` and `helix_ai._row_key_jsonb` are no longer executable by PUBLIC ([#17](https://github.com/Pg-Helix/pg_helix/issues/17)).
- CI now fails when an example's `psql` run fails. It previously compared only standard output, so an error could go unnoticed.

### Known limitations

- Changes applied with `session_replication_role = replica` (logical replication apply) are not captured.
- One tenant per registered table, and `<table>_ai` shows the first registration of it.
- A key column's type can still change if `<table>_ai` is dropped first.
- `backfill` re-walks the rows it already queued on each call.
- `tenant_member` and `worker_grant` rows of a dropped role stay until deleted by hand.
- No pgvector integration, model migration tooling, queue dashboards or managed-PostgreSQL support yet.

### Upgrade notes (from 0.1.0)

- Run the upgrade while nothing writes to registered tables. It takes `SHARE` locks on every registered table (waiting for writes already in flight), then `EXCLUSIVE` locks on helix's own tables, until it commits. An application transaction that holds locks in another order can make it fail with a deadlock; run it again.
- The upgrade re-encodes every stored key and digest. Each stored key is looked up in the table by equality and moved to that row's own key. Keys that land on the same row are merged (best status wins, except that a `ready` value merged with a pending, stale or failed change becomes `stale`), a key whose row no longer exists becomes `deleted`, and a live row's digest is recomputed from the row as it is now (a `ready` value stays `ready`). Open jobs are closed as superseded and one new job is queued per `pending` or `stale` row, so workers holding a lease during the upgrade get `stale_source`. Registrations the upgrade leaves unchanged keep only their newest open job per key. A stored key is only read if its text cannot mean something else (a type whose text never depends on settings, a `timestamptz` in ISO form, or text that prints back exactly as stored); a key such as a date stored as `01/02/2026` under another `DateStyle` is not guessed. When a stored value ends up with no row (its key was unreadable or its row is gone), every row of that table without a stored value is queued, with a `WARNING`. A registration whose table is gone or lost a key column is left unchanged, with a `WARNING`. A registration whose key type 0.2.0 does not support stops the upgrade with a hint on removing it.
- `pg_dump` now dumps helix's tables, which have row-level security, so it must run as a superuser; a non-superuser's dump that used to succeed now fails (`--exclude-table-data='helix_ai.*'` skips helix's data). The upgrade also no longer stops at a registered table whose helix trigger was disabled or changed: it prints a `WARNING`, and `check_install()` lists it.
- Worker grants: the upgrade adds a grant for every role, tenant and model, so workers keep working as in 0.1.0, and prints a `WARNING`. Add your workers' grants to `helix_ai.worker_grant`, then delete that row.
- `register_source` has a new signature (an added last parameter, `p_columns`); calls without it work as before. The function is dropped and created again, so `GRANT`s you made on it yourself must be made again.
- Tenant membership: every tenant that has registrations gets a NULL member, so every role may still act for it as in 0.1.0, and the upgrade prints a `WARNING` naming those tenants. Add your roles to `helix_ai.tenant_member`, then delete the rows whose `member` is NULL.
- Each `<table>_ai` view is replaced in place with the new join, keeping its owner, grants and dependent objects. If a registered table's columns changed after it was registered, the replacement fails and the upgrade stops with a hint.
- CI runs this on a 0.1.0 install seeded with the broken states above (`ci/upgrade-data-before.sql`, `ci/upgrade-data-after.sql`).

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
