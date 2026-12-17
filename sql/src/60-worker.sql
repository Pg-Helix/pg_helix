-- _holds (0.3.0): was job p_job's lease at epoch p_epoch handed to the
-- caller's role? Checked first, so another role learns nothing about the
-- job (not even why it closed). An epoch fail_job moved past, which
-- nobody claimed, has no holder.
CREATE OR REPLACE FUNCTION helix_ai._holds(p_job helix_ai.job, p_epoch integer)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    SELECT coalesce(p_epoch > 0 AND p_job.lease_epoch = p_epoch
                    AND p_job.leased_by = (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = helix_ai._caller()),
                    false)
$$;

REVOKE ALL ON FUNCTION helix_ai._holds(helix_ai.job, integer) FROM PUBLIC;

-- _lease_live (0.3.0): does the caller hold that lease right now? Measured
-- against the real time (clock_timestamp()), not the transaction's start,
-- so a call that waited on a lock past the deadline holds no lease.
CREATE OR REPLACE FUNCTION helix_ai._lease_live(p_job helix_ai.job, p_epoch integer)
RETURNS boolean
LANGUAGE sql
VOLATILE
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
    SELECT helix_ai._holds(p_job, p_epoch) AND coalesce(p_job.deadline >= pg_catalog.clock_timestamp(), false)
$$;

REVOKE ALL ON FUNCTION helix_ai._lease_live(helix_ai.job, integer) FROM PUBLIC;

-- claim_job leases one claimable job for the model the caller declares
-- itself able to serve (p_target_model, required -- ADR-0006 decision 6: a
-- worker only ever claims jobs for its own declared model). FOR UPDATE SKIP
-- LOCKED: concurrent callers each get a different row, never the same one.
-- A job whose attempts just exceeded p_max_attempts is dead-lettered
-- instead: it stops being claimable, and its sidecar row is marked 'failed'
-- (RFC-0003 dead-letter) rather than re-leased forever -- but only if that
-- sidecar row is still in exactly the state this job was issued against
-- (ADR-0006 decision 5): an obsolete dead-lettering must never downgrade a
-- newer, already-published 'ready' value back to 'failed'.
CREATE OR REPLACE FUNCTION helix_ai.claim_job(p_target_model text, p_lease_seconds integer DEFAULT 30, p_max_attempts integer DEFAULT 5)
RETURNS helix_ai.job
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_job_id      uuid;
    v_job         helix_ai.job%ROWTYPE;
    v_all_tenants boolean;
    v_tenants     text[];
    v_prev_tenant text;
    v_passed      uuid[] := '{}';
BEGIN
    -- A lease of 0 or a huge one, or a retry budget of 0, is a caller bug
    -- that would make jobs unclaimable or stuck: clamp to sane bounds.
    p_lease_seconds := least(greatest(coalesce(p_lease_seconds, 30), 1), 3600);
    p_max_attempts := least(greatest(coalesce(p_max_attempts, 5), 1), 100);

    -- The tenants this role may work for this model, once per call rather
    -- than once per job scanned (same rule as _may_work).
    SELECT COALESCE(bool_or(g.tenant IS NULL), false), array_agg(g.tenant) FILTER (WHERE g.tenant IS NOT NULL)
    INTO v_all_tenants, v_tenants
    FROM helix_ai.worker_grant g
    WHERE (g.target_model IS NULL OR g.target_model = p_target_model)
      AND (g.member IS NULL
           OR EXISTS (SELECT 1 FROM pg_catalog.pg_roles r
                      WHERE r.oid = g.member AND pg_catalog.pg_has_role(helix_ai._caller(), r.oid, 'USAGE')));

    -- A job dead-lettered here is not the caller's answer: go on to the
    -- next one (0.3.0; 0.2.0 returned NULL, which a worker reads as "no
    -- work left").
    LOOP
        SELECT job_id INTO v_job_id
        FROM helix_ai.job
        WHERE completed_at IS NULL
          AND NOT dead_letter
          AND target_model = p_target_model
          -- Not leased, and past any retry delay (0.3.0: the real time, and the
          -- retry time apart from the lease's end).
          AND (deadline IS NULL OR deadline < pg_catalog.clock_timestamp())
          AND (available_at IS NULL OR available_at <= pg_catalog.clock_timestamp())
          -- Only jobs of tenants this role is granted for this model (0.2.0).
          AND (v_all_tenants OR tenant = ANY (v_tenants))
          -- Not one this call already left for later.
          AND job_id <> ALL (v_passed)
        ORDER BY created_at
        FOR UPDATE SKIP LOCKED
        LIMIT 1;

        IF v_job_id IS NULL THEN
            RETURN NULL;
        END IF;

        SELECT * INTO v_job FROM helix_ai.job WHERE job_id = v_job_id;

        IF v_job.attempts + 1 > p_max_attempts THEN
            -- helix_ai.derived_value is tenant-RLS'd and a worker session
            -- normally has no helix.tenant: take it from the job, as
            -- publish_result does, or this UPDATE silently matches no row.
            v_prev_tenant := current_setting('helix.tenant', true);
            PERFORM set_config('helix.tenant', v_job.tenant, true);
            -- The job's value, if it still waits for this job, becomes
            -- failed with it (a stale value keeps its old value: failed with
            -- a value means a refresh failed, with none the first try did).
            -- Writers lock that row before the job, which this call holds:
            -- take it without waiting, or the two could deadlock. If another
            -- transaction holds it, leave the job for a later claim (0.3.0:
            -- 0.2.0 dead-lettered it anyway, and the value was left waiting
            -- with no job).
            IF EXISTS (SELECT 1 FROM helix_ai.derived_value
                       WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text
                         AND source_digest = v_job.source_digest AND generation = v_job.source_generation
                         AND status IN ('pending', 'stale')) THEN
                UPDATE helix_ai.derived_value
                SET status = 'failed'
                WHERE (source_id, source_key) IN (
                    SELECT source_id, source_key FROM helix_ai.derived_value
                    WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text
                      AND source_digest = v_job.source_digest AND generation = v_job.source_generation
                      AND status IN ('pending', 'stale')
                    FOR UPDATE SKIP LOCKED);
                IF NOT FOUND THEN
                    -- Left exactly as it was (attempts too).
                    PERFORM set_config('helix.tenant', coalesce(v_prev_tenant, ''), true);
                    v_passed := v_passed || v_job_id;
                    CONTINUE;
                END IF;
            END IF;
            UPDATE helix_ai.job
            SET attempts = attempts + 1, dead_letter = true, completed_at = now(), closed_reason = 'dead_lettered'
            WHERE job_id = v_job_id;
            -- The caller's tenant again, before the next job (0.3.0).
            PERFORM set_config('helix.tenant', coalesce(v_prev_tenant, ''), true);
            CONTINUE;
        END IF;

        UPDATE helix_ai.job
        SET attempts = attempts + 1,
            lease_epoch = lease_epoch + 1,
            deadline = pg_catalog.clock_timestamp() + make_interval(secs => p_lease_seconds),
            available_at = NULL,
            leased_by = (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = helix_ai._caller())
        WHERE job_id = v_job_id
        RETURNING * INTO v_job;

        RETURN v_job;
    END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.claim_job(text, integer, integer) FROM PUBLIC;

-- publish_result: the compare-and-set (RFC-0003). p_expected_* must equal
-- what claim_job returned for this job_id -- a mismatch is a caller bug
-- (RAISE EXCEPTION), not one of the six soft outcomes below, which compare
-- against *current* state instead:
--   stale_lease        job gone, already completed, or re-leased to a
--                       higher epoch
--   dead_lettered        job already exhausted its retry budget (ADR-0006
--                       decision 5) -- checked before the epoch comparison,
--                       since dead-lettering does not itself bump the epoch
--   tombstoned          the sidecar row is deleted
--   stale_source        the sidecar's live digest/generation no longer
--                       matches (source row changed, or was deleted and
--                       reinserted, since this job was issued -- ADR-0006
--                       decision 3)
--   model_mismatch       the registration's current model no longer matches
--   pipeline_mismatch    the registration's current pipeline no longer matches
-- The sidecar write itself is ONE atomic UPDATE ... WHERE (not a separate
-- read then write): a concurrent source change racing this publish cannot
-- be silently overwritten by a write that read stale state just before it.
CREATE OR REPLACE FUNCTION helix_ai.publish_result(
    p_job_id            uuid,
    p_lease_epoch        integer,
    p_expected_digest    text,
    p_expected_model     text,
    p_expected_pipeline  text,
    p_value              jsonb
) RETURNS helix_ai.publish_outcome
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_job       helix_ai.job%ROWTYPE;
    v_source    helix_ai.source%ROWTYPE;
    v_dv_status helix_ai.pseudo_column_status;
    v_dv_digest text;
    v_dv_generation bigint;
    v_outcome   helix_ai.publish_outcome;
BEGIN
    -- First read without a lock, to find the key and check the lease.
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id;
    IF v_job.job_id IS NULL THEN
        RETURN 'stale_lease';
    END IF;
    -- First, before any answer that depends on the job's state (the
    -- expected_* check below would confirm a guessed digest).
    IF NOT helix_ai._may_work(v_job.tenant, v_job.target_model) THEN
        RAISE EXCEPTION 'helix: not_granted: % may not work this job (helix_ai.worker_grant)', helix_ai._caller();
    END IF;

    IF v_job.source_digest IS DISTINCT FROM p_expected_digest
       OR v_job.target_model IS DISTINCT FROM p_expected_model
       OR v_job.pipeline_version IS DISTINCT FROM p_expected_pipeline THEN
        RAISE EXCEPTION 'helix: expected_* parameters do not match the job identified by p_job_id; publish_result must be called with exactly what claim_job returned for this job';
    END IF;

    -- A dead-lettered job is refused first, even at its own epoch, since
    -- dead-lettering does not itself bump the epoch.
    IF v_job.dead_letter THEN
        RETURN 'dead_lettered';
    END IF;
    -- lease_epoch = 0 is the never-claimed default (claim_job always
    -- increments it to >= 1 before returning a job), not an acquired
    -- lease -- rejecting it here closes the same class of gap the
    -- handoff review's finding #3 reproduced against get_job_input:
    -- a caller presenting epoch 0 has not claimed anything, regardless
    -- of whether it happens to equal the job's own still-unclaimed epoch.
    -- And only the role it was handed to (0.3.0).
    IF p_lease_epoch IS NULL OR NOT helix_ai._holds(v_job, p_lease_epoch) THEN
        RETURN 'stale_lease';
    END IF;

    -- Set tenant context from the job's own recorded tenant BEFORE any read
    -- of helix_ai.source or helix_ai.derived_value, which are tenant-RLS'd
    -- (ADR-0006 decision 1): under FORCE RLS they return no row otherwise.
    PERFORM set_config('helix.tenant', v_job.tenant, true);

    -- Lock the key's derived_value row, then the job: the order writers
    -- (capture, tombstone, request_refresh) take them in, so a publish and
    -- a concurrent write to the row cannot deadlock. The job lock makes
    -- two publishes of the SAME job (a crashed-and-retried worker racing
    -- its own earlier attempt) serialize; re-check the job under it.
    SELECT status, source_digest, generation INTO v_dv_status, v_dv_digest, v_dv_generation
    FROM helix_ai.derived_value
    WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text
    FOR UPDATE;
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id FOR UPDATE;
    IF v_job.job_id IS NULL THEN
        RETURN 'stale_lease';
    END IF;

    -- The same checks again, under the lock.
    IF v_job.dead_letter THEN
        RETURN 'dead_lettered';
    END IF;
    IF NOT helix_ai._holds(v_job, p_lease_epoch) THEN
        RETURN 'stale_lease';
    END IF;
    -- A job closed under a valid lease says why (0.2.0): its row changed
    -- or was deleted, or publish_result already refused it. A job already
    -- published ('done') gets stale_lease, as in 0.1.0.
    IF v_job.completed_at IS NOT NULL THEN
        RETURN CASE
            WHEN v_job.closed_reason = 'superseded' THEN 'stale_source'
            WHEN v_job.closed_reason IN ('tombstoned', 'stale_source', 'model_mismatch', 'pipeline_mismatch')
                THEN v_job.closed_reason
            ELSE 'stale_lease' END::helix_ai.publish_outcome;
    END IF;
    -- A lease past its deadline is over even before another worker
    -- claims the job again (0.2.0; 0.1.0 accepted it until then). Checked
    -- here, after the locks, in real time, and for the role holding it
    -- (0.3.0).
    IF NOT helix_ai._lease_live(v_job, p_lease_epoch) THEN
        RETURN 'stale_lease';
    END IF;

    SELECT * INTO v_source FROM helix_ai.source WHERE id = v_job.source_id;
    IF (v_source.model_id || ':' || v_source.model_revision) IS DISTINCT FROM p_expected_model THEN
        v_outcome := 'model_mismatch';
    ELSIF v_source.pipeline_version IS DISTINCT FROM p_expected_pipeline THEN
        v_outcome := 'pipeline_mismatch';
    ELSIF v_dv_status = 'deleted' THEN
        v_outcome := 'tombstoned';
    ELSIF v_dv_status IS NULL OR v_dv_digest IS DISTINCT FROM p_expected_digest OR v_dv_generation <> v_job.source_generation THEN
        v_outcome := 'stale_source';
    END IF;

    IF v_outcome IS NOT NULL THEN
        -- A refused job would be refused again: close it (0.1.0 left it
        -- open, to be claimed again until it was dead-lettered). A row
        -- still waiting for a value gets a job for its current content
        -- (and, after a model change, the current model).
        UPDATE helix_ai.job SET completed_at = now(), closed_reason = v_outcome::text WHERE job_id = p_job_id;
        IF v_dv_status IN ('pending', 'stale') AND v_source.id IS NOT NULL THEN
            PERFORM helix_ai._enqueue(v_source, v_job.source_key, v_dv_digest, v_dv_generation, false);
        END IF;
        RETURN v_outcome;
    END IF;

    -- An embedding binding (dims set) takes exactly dims numbers (0.2.0;
    -- 0.1.0 stored anything as 'ready'). Raised, not returned: the job
    -- stays leased, is retried, and is dead-lettered if it keeps failing.
    IF v_source.dims IS NOT NULL
       AND NOT coalesce(jsonb_typeof(p_value) = 'array' AND jsonb_array_length(p_value) = v_source.dims
                        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_value) AS e WHERE jsonb_typeof(e) <> 'number'), false) THEN
        RAISE EXCEPTION 'helix: invalid_value: this binding takes a JSON array of % numbers', v_source.dims;
    END IF;
    -- No binding takes SQL NULL (0.3.1): 'ready' with no value would read
    -- as a value never computed. JSON null ('null'::jsonb) is a value.
    IF p_value IS NULL THEN
        RAISE EXCEPTION 'helix: invalid_value: p_value is NULL; publish a JSON value (''null''::jsonb for none)';
    END IF;

    -- The sidecar row is locked and matches this job: store the value.
    UPDATE helix_ai.derived_value
    SET value = p_value, status = 'ready', generated_at = now()
    WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text;
    UPDATE helix_ai.job SET completed_at = now(), closed_reason = 'done' WHERE job_id = p_job_id;

    RETURN 'ok';
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.publish_result(uuid, integer, text, text, text, jsonb) FROM PUBLIC;

-- fail_job (0.2.0): a worker that cannot process its leased job reports
-- why and gives the lease back. The job becomes claimable again after
-- p_retry_after_seconds (0 to 86400); claim_job dead-letters it once its
-- attempts run out. Returns false if the caller does not hold the lease.
CREATE OR REPLACE FUNCTION helix_ai.fail_job(p_job_id uuid, p_lease_epoch integer, p_error text, p_retry_after_seconds integer DEFAULT 30)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
AS $$
DECLARE
    v_job helix_ai.job;
BEGIN
    -- Lock the job first, then check the lease in real time: a lock waited
    -- for can outlast the lease (0.3.0).
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id FOR UPDATE;
    IF NOT FOUND OR v_job.completed_at IS NOT NULL OR v_job.dead_letter
       OR NOT helix_ai._lease_live(v_job, p_lease_epoch) OR NOT helix_ai._may_work(v_job.tenant, v_job.target_model) THEN
        RETURN false;
    END IF;
    UPDATE helix_ai.job j
    SET last_error = left(p_error, 10000),
        -- Ends the failing worker's lease: its epoch no longer publishes,
        -- and the next epoch is nobody's until claim_job hands it out.
        lease_epoch = lease_epoch + 1,
        deadline = NULL,
        leased_by = NULL,
        available_at = pg_catalog.clock_timestamp()
            + make_interval(secs => least(greatest(coalesce(p_retry_after_seconds, 30), 0), 86400))
    WHERE j.job_id = p_job_id;
    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.fail_job(uuid, integer, text, integer) FROM PUBLIC;

-- get_job_input (ADR-0006 decision 7, worker role only): the bounded,
-- authorized model-input contract RFC-0001/0002 never specified. A digest
-- alone cannot be run through a model; this re-validates the caller
-- actually holds p_job_id's current lease (not completed, not dead-
-- lettered, lease_epoch matches -- the same checks publish_result makes),
-- then returns *only* the current source row at that job's key, as one
-- jsonb object -- never an open SELECT, and never application-table
-- privilege granted to the worker role. Rows over 1 MiB are rejected
-- rather than silently truncated, so a worker can bound its own read
-- instead of discovering mid-inference that it only got part of a row.
--
-- Handoff-review findings #3/#4 (2026-10-22), both closed here:
--   #3 unclaimed input: lease_epoch = 0 is the never-claimed default
--      (claim_job always increments it to >= 1), not an acquired lease.
--      A caller presenting epoch 0 -- e.g. the job_id PUBLIC
--      request_refresh just handed back, never claimed by anyone -- was
--      previously accepted because 0 = 0. Source/key knowledge plus a
--      writable helix.tenant is not authorization; now rejected
--      regardless of what epoch the job itself still carries.
--   #4 obsolete input: this function validated the job's *lease* state
--      but never the *row's* state -- a lease acquired before a
--      delete+reinsert (or any content change) could still read
--      whatever now exists at that key. Now locks the sidecar row
--      (FOR SHARE) and checks its generation before reading the base
--      table at all, then re-checks the actual row's digest too, so a
--      concurrent tombstone/reactivation can't commit in the gap between
--      the two reads and neither check alone has to be perfectly timed.
CREATE OR REPLACE FUNCTION helix_ai.get_job_input(p_job_id uuid, p_lease_epoch integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, helix_ai, pg_temp
SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD' SET IntervalStyle = 'postgres' SET extra_float_digits = 3 SET bytea_output = 'hex' SET lc_monetary = 'C'
AS $$
DECLARE
    v_job        helix_ai.job%ROWTYPE;
    v_source     helix_ai.source%ROWTYPE;
    v_dv_status  helix_ai.pseudo_column_status;
    v_generation bigint;
    v_col        name;
    v_conds      text[] := '{}';
    v_input      jsonb;
    v_digest     text;
BEGIN
    -- Job ids are random (gen_random_uuid()); deliberately not interpolated
    -- into these messages, same as publish_result's own errors -- a
    -- message that echoed it could never match a fixed expected-output
    -- fixture across runs.
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id;
    -- First, before any answer that depends on the job's state.
    IF v_job.job_id IS NOT NULL AND NOT helix_ai._may_work(v_job.tenant, v_job.target_model) THEN
        RAISE EXCEPTION 'helix: not_granted: % may not work this job (helix_ai.worker_grant)', helix_ai._caller();
    END IF;
    IF helix_ai._holds(v_job, p_lease_epoch) AND v_job.closed_reason IN ('superseded', 'tombstoned') THEN
        RAISE EXCEPTION 'helix: stale_source: this job''s source row has changed since it was issued';
    END IF;
    IF v_job.job_id IS NULL OR v_job.completed_at IS NOT NULL OR v_job.dead_letter
       OR NOT helix_ai._lease_live(v_job, p_lease_epoch) THEN
        RAISE EXCEPTION 'helix: lease_invalid: job is not currently leased at epoch %', p_lease_epoch;
    END IF;

    PERFORM set_config('helix.tenant', v_job.tenant, true);

    -- Lock the sidecar row for this key so a concurrent delete/reinsert
    -- (which tombstones, then reactivates with a bumped generation) can't
    -- commit between this check and the base-table read below.
    SELECT status, generation INTO v_dv_status, v_generation
    FROM helix_ai.derived_value
    WHERE source_id = v_job.source_id AND source_key_text = v_job.source_key::text
    FOR SHARE;

    IF v_dv_status IS NULL OR v_dv_status = 'deleted' OR v_generation <> v_job.source_generation THEN
        RAISE EXCEPTION 'helix: stale_source: this job''s source row has changed since it was issued';
    END IF;
    -- The lock may have been waited for past the lease's end (0.3.0).
    SELECT * INTO v_job FROM helix_ai.job WHERE job_id = p_job_id;
    IF v_job.completed_at IS NOT NULL OR v_job.dead_letter OR NOT helix_ai._lease_live(v_job, p_lease_epoch) THEN
        RAISE EXCEPTION 'helix: lease_invalid: job is not currently leased at epoch %', p_lease_epoch;
    END IF;

    SELECT * INTO v_source FROM helix_ai.source WHERE id = v_job.source_id;
    PERFORM helix_ai._key_types(format('%I.%I', v_source.schema_name, v_source.table_name)::regclass, v_source.key_columns);
    PERFORM helix_ai._check_reads(format('%I.%I', v_source.schema_name, v_source.table_name)::regclass);

    FOREACH v_col IN ARRAY v_source.key_columns LOOP
        v_conds := v_conds || format('%I = %L', v_col, v_job.source_key ->> v_col);
    END LOOP;

    -- The key and tracked columns only (0.2.0), or the whole row.
    EXECUTE format('SELECT %s, %s FROM %I.%I AS t WHERE %s',
        CASE WHEN v_source.tracked_columns IS NULL THEN 'to_jsonb(t)'
             ELSE format('(SELECT jsonb_object_agg(e.key, e.value) FROM jsonb_each(to_jsonb(t)) AS e WHERE e.key = ANY (%L::text[]))',
                         v_source.key_columns || v_source.tracked_columns) END,
        helix_ai._digest_sql(v_source.key_columns, v_source.tracked_columns,
            format('%I.%I', v_source.schema_name, v_source.table_name)::regclass, 't'),
        v_source.schema_name, v_source.table_name, array_to_string(v_conds, ' AND '))
    INTO v_input, v_digest;

    -- Defense in depth beyond the generation check above: an in-place
    -- UPDATE that doesn't change the key or go through a delete bumps no
    -- generation, but does change the digest -- the same staleness
    -- publish_result's CAS already rejects at write time, checked here
    -- too so a read can't hand out content a write could never have
    -- published against this job.
    IF v_input IS NULL OR v_digest IS DISTINCT FROM v_job.source_digest THEN
        RAISE EXCEPTION 'helix: stale_source: this job''s source row has changed since it was issued';
    END IF;

    IF pg_column_size(v_input) > 1048576 THEN
        RAISE EXCEPTION 'helix: input_too_large: source row for this job exceeds the 1 MiB bound';
    END IF;

    RETURN v_input;
END;
$$;

REVOKE ALL ON FUNCTION helix_ai.get_job_input(uuid, integer) FROM PUBLIC;
