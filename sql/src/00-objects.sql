-- Created here (not via control-file `schema`) so the schema is an extension member
-- and DROP EXTENSION removes it.
CREATE SCHEMA helix_ai;

-- =============================================================================
-- K2: registration (RFC-0001 M2, RFC-0003 pseudo-column lifecycle)
--
-- No new roles are created here: a narrow worker role that can write only
-- AI sidecars arrives in K3, where something other than register_source
-- itself first needs to write to helix_ai.derived_value. Until then, every
-- function below executes as whichever role owns the extension (SECURITY
-- DEFINER, fixed search_path, EXECUTE open to PUBLIC like version()) so an
-- ordinary application role can call it without direct table grants.
-- =============================================================================

-- pending: enqueued/never produced a result yet.
-- ready: value reflects the current source row, model and pipeline.
-- stale: the source row changed since value was generated.
-- failed: a worker gave up (see RFC-0003 dead-letter / attempts cap).
-- deleted: tombstoned; publish_result (K3) must reject any later write here.
CREATE TYPE helix_ai.pseudo_column_status AS ENUM ('pending', 'ready', 'stale', 'failed', 'deleted');

-- One row per register_source call: which table, which row key, which model
-- and pipeline this registration's enriched view and sidecar values are for.
-- tenant is read from the session (see register_source), never trusted from
-- the caller as a separate argument, so a connection cannot register on
-- behalf of a tenant it has not been placed into.
CREATE TABLE helix_ai.source (
    id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tenant           text NOT NULL,
    schema_name      name NOT NULL,
    table_name       name NOT NULL,
    -- Composite primary keys are supported: this is the source table's own
    -- PRIMARY KEY column list, in key order, auto-detected by register_source
    -- (never caller-supplied) so it can never drift from the real key.
    key_columns      name[] NOT NULL,
    model_id         text NOT NULL,
    model_revision   text NOT NULL,
    -- dims/metric only apply to embedding bindings; NULL for other kinds
    -- (classification, summary, typed prediction).
    dims             integer,
    metric           text,
    pipeline_version text NOT NULL,
    created_at       timestamptz NOT NULL DEFAULT now(),
    -- model_revision is part of this binding's identity, not metadata on
    -- top of it: a changed revision under the SAME model_id/pipeline
    -- must register as a genuinely distinct source, or a real-provider
    -- revision cutover would silently compare new query vectors against
    -- old document vectors published under the old revision. Previously
    -- omitted here, which made a second register_source call for a new
    -- revision raise a unique_violation instead of creating a new row.
    UNIQUE (tenant, schema_name, table_name, model_id, model_revision, pipeline_version),
    -- Columns besides the key that the AI value depends on (0.2.0), in
    -- column order; NULL means the whole row. The digest, and what a
    -- worker receives, cover the key and these columns only, so a change
    -- to any other column queues nothing and reaches no worker.
    tracked_columns  name[],
    -- The key backfill stopped at (0.3.0): the next call walks on from it.
    backfill_after   jsonb,
    -- _columns_signature at registration (0.3.0): the schema-change guard
    -- refuses changes to it.
    columns_signature text
);

ALTER TABLE helix_ai.source ENABLE ROW LEVEL SECURITY;

-- Forced so even the table owner (every helix_ai function runs SECURITY
-- DEFINER as that owner) only ever sees/writes its own tenant's rows; a
-- superuser connection in tests or operations still bypasses RLS, which is
-- PostgreSQL's own behaviour and out of scope for this policy to change.
ALTER TABLE helix_ai.source FORCE ROW LEVEL SECURITY;

-- The AI-derived sidecar (RFC-0003): one row per (source_id, source_key).
-- source_key is a jsonb object {column_name: column_value::text, ...} for
-- every column in helix_ai.source.key_columns, built the same way by every
-- reader and writer (see helix_ai._source_key_expr) -- this exact shape is
-- the contract K3's publish_result and C1's worker must also produce.
-- value/generated_at stay NULL until K3's publish_result (compare-and-set)
-- exists; K2 only establishes the schema, the enriched view and the status
-- view that read it.
CREATE TABLE helix_ai.derived_value (
    source_id     bigint NOT NULL REFERENCES helix_ai.source(id) ON DELETE CASCADE,
    tenant        text NOT NULL,
    source_key    jsonb NOT NULL,
    source_digest text,
    status        helix_ai.pseudo_column_status NOT NULL DEFAULT 'pending',
    value         jsonb,
    generated_at  timestamptz,
    -- Row-incarnation fence (ADR-0006 decision 3, helix-atlas, K3). Digest
    -- equality alone cannot tell a continuing row from a deleted-then-
    -- reinserted one that happens to land on the same key with the same
    -- content -- a job issued before the delete would otherwise pass
    -- publish_result's CAS against the reinserted row. Bumped only when a
    -- key reactivates out of 'deleted' (see _capture_change); a job freezes
    -- the generation it was issued against in helix_ai.job.source_generation.
    generation    bigint NOT NULL DEFAULT 1,
    PRIMARY KEY (source_id, source_key),
    -- A text copy of the key (0.2.0), indexed: under this table's row-level
    -- security a lookup by the jsonb key cannot use its index (jsonb = is
    -- not leakproof; text = is), so keyed lookups go through this.
    source_key_text text GENERATED ALWAYS AS (source_key::text) STORED
);

CREATE INDEX derived_value_key_text_idx ON helix_ai.derived_value (source_id, source_key_text);

ALTER TABLE helix_ai.derived_value ENABLE ROW LEVEL SECURITY;

ALTER TABLE helix_ai.derived_value FORCE ROW LEVEL SECURITY;

-- Tenant membership (0.2.0). helix.tenant is a setting any session can
-- change, so on its own it names a tenant without proving anything. A role
-- may act for a tenant (register, refresh, write a registered table, read
-- its rows through RLS) only if a row here names the tenant and a role
-- whose privileges it has (pg_has_role USAGE), or a NULL member (every
-- role). Roles are stored by OID: renaming one keeps its rows, and a role
-- dropped and created again under the same name gets none of them. The
-- role checked is the session's (login role, or SET ROLE), as in helix's
-- privilege checks, not the owner of an enclosing SECURITY DEFINER
-- function. Only the extension owner or a superuser edits this table.
CREATE TABLE helix_ai.tenant_member (
    tenant text NOT NULL,
    member regrole,
    UNIQUE NULLS NOT DISTINCT (tenant, member)
);

-- Worker grants (0.2.0): which roles may work which tenant's jobs for
-- which model. A NULL column matches anything: (NULL, NULL, NULL) lets any
-- role that can execute claim_job work every job, as in 0.1.0. Roles are
-- stored by OID and checked as in tenant_member. Only the extension owner
-- or a superuser edits this table.
CREATE TABLE helix_ai.worker_grant (
    member       regrole,
    tenant       text,
    target_model text,
    UNIQUE NULLS NOT DISTINCT (member, tenant, target_model)
);

-- =============================================================================
-- K3: refresh/publish (RFC-0001 M3, RFC-0003 job/worker protocol, ADR-0003)
--
-- Native capture mode only (ADR-0003): a row trigger writes the outbox job
-- in the same transaction as the source change. External-Go polling mode
-- (for deployments that cannot grant trigger-create privilege) is documented
-- in ADR-0003/ADR-0004 as a weaker fallback and is not implemented here.
--
-- Credential boundary: claim_job and publish_result are REVOKEd from PUBLIC
-- with no default grant (unlike register_source/request_refresh, which stay
-- open like version()) -- a deployment must explicitly GRANT EXECUTE to its
-- narrow worker role. Neither function, nor the role it is granted to,
-- needs or gets any privilege on application tables: both operate entirely
-- through helix_ai's own tables via SECURITY DEFINER.
-- =============================================================================

CREATE TYPE helix_ai.publish_outcome AS ENUM (
    'ok', 'stale_lease', 'stale_source', 'model_mismatch', 'pipeline_mismatch', 'tombstoned', 'dead_lettered'
);

-- helix_ai.job: the outbox (RFC-0003 job contract: tenant, immutable job_id,
-- source revision/digest, pipeline version, target model, deadline,
-- attempts, lease epoch, trace id). Not tenant-RLS'd: nothing ever queries
-- it directly -- app code only ever calls request_refresh, workers only
-- ever call claim_job/publish_result (both SECURITY DEFINER) -- so there is
-- no direct multi-tenant read path here for RLS to protect.
CREATE TABLE helix_ai.job (
    job_id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant           text NOT NULL,
    source_id        bigint NOT NULL REFERENCES helix_ai.source(id) ON DELETE CASCADE,
    source_key       jsonb NOT NULL,
    -- source_digest/target_model/pipeline_version are frozen at enqueue
    -- time: what this job was issued against. publish_result compares them
    -- against the CURRENT state (helix_ai.derived_value/helix_ai.source) to
    -- decide the five outcomes below -- comparing a job against itself
    -- would never catch anything, since nothing here ever changes post-insert
    -- except the lease, retry and closing columns below.
    source_digest    text NOT NULL,
    -- Frozen like source_digest (ADR-0006 decision 3): the generation
    -- helix_ai.derived_value carried for this key at enqueue time.
    source_generation bigint NOT NULL,
    target_model     text NOT NULL,
    pipeline_version text NOT NULL,
    deadline         timestamptz,
    attempts         integer NOT NULL DEFAULT 0,
    lease_epoch      integer NOT NULL DEFAULT 0,
    trace_id         text NOT NULL DEFAULT gen_random_uuid()::text,
    completed_at     timestamptz,
    dead_letter      boolean NOT NULL DEFAULT false,
    created_at       timestamptz NOT NULL DEFAULT now(),
    -- Why completed_at was set (0.2.0): 'done' (published), 'superseded'
    -- (a newer job for the same key replaced it), 'tombstoned' (its row
    -- was deleted), 'dead_lettered', or the outcome publish_result refused
    -- it with ('stale_source', 'model_mismatch', 'pipeline_mismatch').
    closed_reason    text,
    -- The last error a worker reported through fail_job (0.2.0).
    last_error       text,
    -- When a job a worker gave back (fail_job) may be claimed again
    -- (0.3.0). deadline is only ever a lease's end; NULL when not leased.
    available_at     timestamptz,
    -- The OID of the role that holds the current lease (0.3.0): the lease
    -- is that role's, not any granted worker's. A plain oid, not regrole:
    -- this table is dumped, and a restore must not need the worker's role.
    leased_by        oid
);

CREATE INDEX job_claimable_idx ON helix_ai.job (target_model, created_at)
    WHERE completed_at IS NULL AND NOT dead_letter;

-- At most one open job per row key: enqueueing supersedes the open one.
CREATE UNIQUE INDEX job_one_open_per_key ON helix_ai.job (source_id, source_key)
    WHERE completed_at IS NULL AND NOT dead_letter;

-- The partitions helix has seen under each registered partitioned table
-- (0.2.0), so the schema-change guard can tell which ones a statement
-- added or removed. regclass, so a dump and restore keeps it by name.
CREATE TABLE helix_ai.partition (
    part regclass PRIMARY KEY,
    root regclass NOT NULL
);
