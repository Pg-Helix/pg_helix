# Setup

[`examples/setup.sql`](../examples/setup.sql) is the full sequence for one database. This page explains each part.

## Install from source

You need `git`, `make` and the PostgreSQL 16+ server development files (`pg_config`).

```sh
git clone https://github.com/Pg-Helix/pg_helix.git
cd pg_helix
make install    # may need sudo
```

If installing the server development package upgraded a running PostgreSQL server, restart the server before `CREATE EXTENSION`.

## Quickstart without Docker

From the repository root, as a superuser, on a scratch database:

```sh
createdb helix_quickstart
psql -X -v ON_ERROR_STOP=1 -d helix_quickstart -f examples/quickstart.sql
```

The script runs `setup.sql`, registers a table, and takes a worker through three cases:

- a late result rejected after the row changed;
- a successful publish;
- a result rejected after the row was deleted.

Compare your output with [`examples/quickstart.out`](../examples/quickstart.out).

`setup.sql` creates the roles `helix_owner`, `helix_worker` and `helix_app` if they don't exist. Roles belong to the whole cluster, not to one database. In the scratch database, it also grants `CREATE` on schema `public` to `helix_owner`. It also runs `ALTER DEFAULT PRIVILEGES`, so `helix_owner` can read tables that your role creates there later.

To run the reference worker against that database:

```sh
python3 examples/worker.py --dsn "dbname=helix_quickstart" --model embed-demo:rev1 --dims 3 --role helix_worker
```

[`examples/worker.py`](../examples/worker.py) needs Python and psycopg 3. It claims a job, reads its input, runs the model and publishes, one call per transaction. It handles every outcome, and if the model fails it gives the lease back with `fail_job`. With `--once` it exits when there is nothing it can claim now (a job waiting out a retry delay, or leased by another worker, is left). Its model is a deterministic stand-in that gives any number of dimensions (`--self-test` checks it, with no database or psycopg): put your model call in `run_model`. Each line it prints names the step and its outcome.

## Roles

- **`helix_owner`** must be `NOLOGIN NOSUPERUSER NOBYPASSRLS`. It owns everything in `helix_ai` after the post-install step, so row-level security applies inside the extension's own functions. It needs:
  - `USAGE, CREATE` on each schema whose tables you register, for the `<table>_ai` views;
  - `SELECT, TRIGGER` on those tables.

  `setup.sql`'s `ALTER DEFAULT PRIVILEGES` covers only tables that the role which ran it creates later. For tables your application role creates, grant per table, or use `ALTER DEFAULT PRIVILEGES FOR ROLE <app_role>`. If an application table has row-level security, give `helix_owner` a policy that sees every row. Rows hidden from it are skipped by `backfill`, `request_refresh` and `get_job_input`; after adding such a policy, start a new backfill walk with `p_restart => true`. (`check_consistency`, `requeue_waiting`, and detaching or dropping a partition need row-level security off on the table, since helix cannot tell whether a policy shows it every row.)

  helix reads registered tables, and builds keys and digests from their rows, as `helix_owner`, which acts for every tenant. So no code but trusted code may run there: functions owned by a superuser or by `helix_owner` (PostgreSQL's own, an extension's, helix's). `register_source` refuses a table whose reads would run other code, and the schema-change guard refuses a command that adds some (0.3.1). If some gets there another way (a superuser's `REASSIGN OWNED`, an index left behind by a refused `CREATE INDEX CONCURRENTLY`), helix reads none of that table's rows until it is gone, `check_install()` reports it, schema changes to that table (or to what its reads reach) are refused, and other schema changes get a `WARNING`. The capture trigger does not check again on each write: a cast on a column's type whose function a superuser gives to an ordinary role (`REASSIGN OWNED`, or `ALTER ROLE ... NOSUPERUSER` of its owner) runs on writes until it is fixed. It looks at the policies helix's reads apply (for `SELECT` or `ALL`, on tables with row-level security on, `TO PUBLIC` or to `helix_owner`), the views and tables those policies use, index expressions and predicates, statistics, `CHECK` constraints, and the casts helix makes (from a column's type to `text` or `json`, from `text` to a key's type). Give a policy that calls your own function to your application roles, and `helix_owner` a policy of its own (or have a superuser own the function, which vouches for it):

  ```sql
  CREATE POLICY app_rows ON public.notes TO app_role USING (tenant_id = app.current_tenant());
  CREATE POLICY helix_rows ON public.notes TO helix_owner USING (true);
  ```

  `helix_owner` must have no other role's privileges: a policy for that role would apply to its reads, and granting a role fires no event trigger. While it has some, helix reads no registered table (`request_refresh`, `backfill`, `get_job_input` and detaching a partition fail), and `check_install()` reports it.
- **`helix_worker`** is the role your worker connects as. It needs:
  - `USAGE` on schema `helix_ai`;
  - `EXECUTE` on `claim_job`, `get_job_input`, `publish_result` and `fail_job`;
  - a row in `helix_ai.worker_grant` (see [Worker grants](#worker-grants)).

  It needs no access to your tables.
- **Application roles** must be members of a tenant (see [Tenants](#tenants)). They also need:
  - `USAGE` on schema `helix_ai`, to call its functions;
  - `SELECT` on `helix_ai.derived_value`, to read `<table>_ai`, which runs with the reader's privileges;
  - `SELECT` on `helix_ai.source` and `helix_ai.status`, if they read them.

  `setup.sql` grants these to `helix_app`.

## Post-install step

After `CREATE EXTENSION helix`, run the ownership script in the same database. `make install` puts it next to the extension:

```sh
psql -X -v ON_ERROR_STOP=1 -d yourdb -f "$(pg_config --sharedir)/extension/helix_post_install_ownership.sql"
```

The script refuses a `helix_owner` that is a superuser or has `BYPASSRLS`, because row-level security would not apply to it.

`SELECT * FROM helix_ai.check_install();` lists what is wrong with an install. Run it as a superuser or as `helix_owner`. It reports:

- the owner's flags: superuser, `BYPASSRLS`, or able to log in;
- roles that are members of the owner (they can act as it), and roles the owner is a member of (helix's functions run with their privileges);
- helix's event triggers missing or disabled;
- registered tables the owner has no `SELECT` or `TRIGGER` privilege on;
- `helix_ai` objects owned by another role;
- internal functions executable by `PUBLIC`;
- `tenant_member` and `worker_grant` rows with no member, which admit every role;
- registered tables that are gone, or whose `helix_ai_capture` or `helix_ai_no_truncate` trigger is missing, disabled or calls another function.

## Tenants

Every session that registers tables or writes to registered tables must set the tenant that registered the table: `SET helix.tenant = '...'`. Without it, a write to a registered table fails with `change not captured; set helix.tenant to the registering tenant`, and the change is not made. `TRUNCATE` on a registered table fails too: use `DELETE`.

Setting `helix.tenant` only names a tenant: any session can set it. Before a role can act for a tenant, `helix_ai.tenant_member` needs a row for that tenant whose `member` is either:

- a role whose privileges the session has (`pg_has_role(..., 'USAGE')`), or
- NULL, which admits every role.

Acting for a tenant means registering, refreshing, writing a registered table, or reading `helix_ai` rows.

Without such a row, registering, refreshing and writing fail with `role ... is not a member of tenant ...`, and reads return no rows. The role checked is the session's role: its login role, or the role it switched to with `SET ROLE`. It is never the owner of a `SECURITY DEFINER` function the session calls.

The extension owner or a superuser manages the table:

```sql
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('acme', 'acme_app');
GRANT acme_app TO acme_login;
```

A superuser has every role's privileges, but its tenant still needs a row. Membership grants no table privileges. `member` is a `regrole`: renaming a role keeps its rows, and a role that is dropped and created again under the same name gets none. Delete a role's rows before `DROP ROLE`.

Each table is registered by one tenant. If a second tenant tries to register it, it gets an error.

### The tenant is the security boundary

helix decides who may see a tenant's values by tenant, not by your application's own rules. Before you give a role membership, know what it gets:

- **Values.** A member of a tenant who can `SELECT` from `helix_ai.derived_value` or `helix_ai.status` sees every value of that tenant, for every row of every table it registered. Your application table's row-level security does not apply to those two tables; helix's tenant policies do.
- **`<table>_ai`.** The view runs with the reader's privileges (`security_invoker`), so your table's row-level security decides which rows, and so which values, a reader sees through it. But reading it needs `SELECT` on `helix_ai.derived_value`, so the same role can also query that table directly.
- **Refreshing.** `request_refresh` and `backfill` check that the caller may `SELECT` from the table, then read rows as `helix_owner`. A member can therefore queue a row that your row-level security hides from it. It learns no row content, only whether the key exists.

So treat every member of a tenant as trusted with all of that tenant's derived values. If different people within one tenant must see different rows' values, keep them away from `helix_ai.derived_value` and `helix_ai.status` and from `<table>_ai`, and serve values through your own views or functions. Finer, row-level authorization inside a tenant is not part of helix yet.

## Worker grants

`claim_job` returns only the jobs that `helix_ai.worker_grant (member, tenant, target_model)` grants to the calling role. A row matches when each of its columns is NULL or equal. The role is checked the same way as for tenant membership.

```sql
INSERT INTO helix_ai.worker_grant VALUES ('acme_worker', 'acme', 'embed:rev1');
```

For a job the caller is not granted:

- `get_job_input` and `publish_result` raise `helix: not_granted: ...` before any other check;
- `fail_job` returns false.

As with `tenant_member`, delete a role's rows before `DROP ROLE`.

A worker grant says which jobs a role may take. A lease says which worker holds one job now: it belongs to the role that called `claim_job`, at the epoch it returned, until its deadline. Workers that connect as the same role can use each other's leases, if they learn the job id and epoch. Give workers that must not do so separate roles.

`get_job_input` and `publish_result` set `helix.tenant` to the job's tenant for the rest of the current transaction. Make each worker call its own transaction. Autocommit does this.

## Partitioned tables

Register the partitioned table, not its partitions: registering a partition fails.

- Writes to any partition are captured.
- `TRUNCATE` is refused on the table and on every partition, including partitions created or attached later. Registering, or creating or attaching a partition, fails if the `TRUNCATE` guard cannot be added to a partition: the caller of `register_source`, and `helix_owner`, need `TRIGGER` on every partition.
- Rows already in a table when you attach it are not queued. Attaching prints a `WARNING`: then call `backfill`.
- Detaching or dropping a partition removes its rows without firing a row trigger. helix then marks their values `deleted` and closes their jobs. A detached table may be truncated again. If you attach it again, `backfill` brings those values back.
- To tell which rows left, helix must read every row of the table. With row-level security on for the partitioned table, it cannot (it cannot tell whether a policy shows it every row), so detaching or dropping a partition is refused while any value is live. Do it with row-level security off, in one transaction: `BEGIN; ALTER TABLE ... DISABLE ROW LEVEL SECURITY;` the `DETACH` or `DROP`, then `ALTER TABLE ... ENABLE ROW LEVEL SECURITY; COMMIT;`. `DETACH ... CONCURRENTLY` cannot run in a transaction: if it is refused after its first step, the partition stays pending; finish it with `ALTER TABLE ... DETACH PARTITION ... FINALIZE` in such a transaction.
- A foreign table cannot be a partition of a table with a primary key (PostgreSQL refuses it), so of no registered table.

A partition registered on its own in 0.1.0 keeps working, and its parent cannot also be registered.

## Schema changes

Only permanent tables can be registered: an unlogged table is emptied after a crash, and a temporary one with its session, with no row trigger firing.

Nor can a table be registered that another table inherits from (`INHERITS`: its rows would be read as the table's, but their changes not captured), or with a covered column that is a virtual generated column (PostgreSQL 18: a row trigger does not see it) or of a `reg*` type such as `regclass` (its text changes when the object it names is renamed). Leave such a column out with `p_columns`.

While a table is registered, event triggers check each `ALTER TABLE`, `CREATE TABLE`, `ALTER SCHEMA`, `CREATE TRIGGER`, `ALTER TRIGGER` and `ALTER TYPE`, and every table rewrite; and each command that can add code helix would run (`CREATE POLICY`, `ALTER POLICY`, `CREATE INDEX`, `CREATE STATISTICS`, `ALTER STATISTICS`, `CREATE CAST`, `CREATE VIEW`, `ALTER VIEW`, `CREATE RULE`, `ALTER DOMAIN`, `ALTER OPERATOR`, `CREATE FUNCTION`, `ALTER FUNCTION`; see [Roles](#roles)):

| Change | |
|---|---|
| Change or drop the primary key, rename a key column | refused |
| Rename or drop a tracked column | refused |
| Add or drop a column, when a registration of the table covers the whole row (no `p_columns`) | refused: every row's content changes with no row trigger firing |
| Change the type or generation expression (or drop the expression) of a column the values are computed from | refused |
| Rename a column, when a registration covers the whole row | refused: a worker is given the row with its column names |
| Rename a label of an enum type a covered column uses, also through a domain, array, composite or range | refused |
| Add, drop, rename or retype an attribute of a composite type a covered column uses, or a column of a table whose row type it uses | refused: the row's text, or a worker's input, changes |
| Any change that rewrites the table: a generated column's new expression, a column added with a volatile default, a type change | refused (except `SET LOGGED`) |
| Rename the table, move it to another schema, rename its schema | refused |
| Disable, drop, rename or replace (`CREATE OR REPLACE TRIGGER`) helix's triggers | refused |
| Make a table inherit from the registered one | refused |
| Add code helix would run as `helix_owner` (see [Roles](#roles)) | refused |
| Make the table, or a partition, unlogged | refused |
| Add a column (constant or no default) when every registration of the table has `p_columns`, rename a column that is not a key or tracked one when every registration has `p_columns`, change a default, add an index or constraint, rename a type, add an enum label | allowed |
| Drop a column | refused by PostgreSQL: `<table>_ai` uses every column |
| Create, attach, detach or drop a partition | allowed (see [Partitioned tables](#partitioned-tables)) |
| Drop the table | allowed: its registrations, values and jobs are removed |

A registration's covered columns cannot be changed in place. To change them (for example, to register a whole-row table with `p_columns` so that columns can be added), replace the registration in one transaction, so that no write meets the table unregistered:

```sql
BEGIN;
SET LOCAL helix.tenant = 'acme';
SELECT helix_ai.unregister_source(7);  -- its values and jobs go with it
SELECT helix_ai.register_source('public', 'notes', 'embed', 'rev1', 'pipeline-v1', 3, p_columns => '{body}');
COMMIT;
```

Then queue the table's rows again with `backfill`.

## Removing a registration

`unregister_source(source_id)` (0.4.0) removes a registration with its values and jobs. The caller needs what `register_source` needs: membership of the tenant and `TRIGGER` on the table. It runs in `READ COMMITTED` only (the default). Like `register_source`, it waits for writes to the table in flight, and holds off new ones until its transaction ends. It also waits for readers of the `<table>_ai` it drops; it waits for each lock only briefly and tries again, so a transaction that holds one of them and wants the other does not deadlock with it. Both do this by replacing helix's capture trigger by itself. That would reset an `ENABLE ALWAYS` the table's owner set on it (to capture changes a logical replication subscriber applies), so it is refused then: the table's owner runs, in one transaction, `ALTER TABLE ... ENABLE TRIGGER helix_ai_capture`, the helix call, and `ALTER TABLE ... ENABLE ALWAYS TRIGGER helix_ai_capture`. A partitioned table cannot be unregistered while one of its partitions is registered on its own (possible since 0.1.0): unregister the partition first. If `<table>_ai` shows this registration's values, the view goes too; while the table has other registrations, that one cannot be removed (readers would silently see another registration's values): remove the others first.

When no registration of the table is left, helix's triggers stay on it, because only the table's owner may drop them. `unregister_source` marks the capture trigger (`_capture_change('unregistered')`): it then does nothing (a write is not refused or captured, and `TRUNCATE` goes through), and `register_source` replaces it with an unmarked one. `check_install()` lists such tables; to save their small cost on each write, the table's owner drops them:

```sql
DROP TRIGGER helix_ai_capture ON public.notes;
DROP TRIGGER helix_ai_no_truncate ON public.notes;  -- and on each partition
```

After a dump and restore, run the post-install ownership script, as the restore steps say: it also stores again what each registration covers.

## Backup and restore

`pg_dump` includes helix's registrations, values, jobs, tenant members and worker grants.

1. Dump and restore as a superuser. Row-level security hides rows from anyone else, so a non-superuser's `pg_dump` fails on helix's tables. `--exclude-table-data='helix_ai.*'` skips them.
2. Restore the roles first, with `pg_dumpall --globals-only`. `tenant_member` and `worker_grant` name roles, and if a role is missing, that table's whole restore fails.
3. After `pg_restore`, run the post-install ownership script again. `pg_dump` does not record who owns an extension's objects. Until you run the script, `check_install()` reports this.

CI checks the whole round trip in [`ci/install-check.sh`](../ci/install-check.sh).

## Upgrading

```sql
ALTER EXTENSION helix UPDATE;
```

Run it as a superuser while nothing writes to registered tables. Then run the post-install ownership script again, and read the [upgrade notes](../CHANGELOG.md) of each version you upgrade across.

- **From 0.1.0.** Stored keys are re-encoded and 0.1.0's data repaired. A `ready` value stays ready only if it can be shown to be for the row as it is now (and, with `dims`, to be that many numbers); any other becomes `stale` and is computed again. The upgrade also adds a tenant member with no member for each tenant that has registrations, and a worker grant with no member, tenant or model, so nothing stops working. It prints a `WARNING` for each.
- **From 0.2.0.** Values left waiting with no job, and `ready` values that do not fit `dims`, get a job (`WARNING`).
- **From 0.3.0.** The upgrade stops if helix would run code that is not trusted when it reads a registered table (see [Roles](#roles)), or on a registered table 0.3.1 would refuse to register (a table inherits from it, or a covered column is a virtual generated column or a `reg*` type). Fix it, then upgrade again.

Then replace the rows that admit every role with your own roles, tenant by tenant. For example, for tenant `acme`:

```sql
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('acme', 'acme_app');
DELETE FROM helix_ai.tenant_member WHERE tenant = 'acme' AND member IS NULL;
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES ('acme_worker', 'acme', NULL);
```

Once every tenant's workers have their grants, delete the grant that admits every role, and check:

```sql
DELETE FROM helix_ai.worker_grant WHERE member IS NULL;
SELECT * FROM helix_ai.check_install();  -- lists any such row left
```
