-- Upgrade 0.3.1 -> 0.4.0, part 2: changes that need the new functions.

-- New in 0.4.0 (the generated function part leaves grants out).
REVOKE ALL ON FUNCTION helix_ai._view_source(oid) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.unregister_source(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.unregister_source(bigint) TO PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._lock_writes(regclass, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._capture_root(regclass) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.retry_failed(bigint, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.retry_failed(bigint, integer) TO PUBLIC;

-- helix_ai.queue_status (0.4.0): per registration of the session's tenant
-- (helix.tenant, for its members): how many values are in each status,
-- and its open jobs: all, leased now, and waiting to be retried (given
-- back by fail_job), with the age of the oldest. Values that failed are
-- what retry_failed queues again. It reads helix_ai.job, which has no
-- row-level security, as its owner: the tenant and membership filters are
-- its own (security_barrier keeps a caller's functions from seeing rows
-- before them). ponytail: counts every value and open job of a
-- registration per read; keep counters if that gets slow.
CREATE VIEW helix_ai.queue_status WITH (security_barrier = true) AS
SELECT
    s.id AS source_id,
    s.tenant,
    s.schema_name,
    s.table_name,
    s.model_id || ':' || s.model_revision AS target_model,
    s.pipeline_version,
    v.pending,
    v.ready,
    v.stale,
    v.failed,
    v.deleted,
    j.open_jobs,
    j.leased_jobs,
    j.waiting_retry_jobs,
    j.oldest_open_job_age
FROM helix_ai.source s
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE dv.status = 'pending') AS pending,
           count(*) FILTER (WHERE dv.status = 'ready') AS ready,
           count(*) FILTER (WHERE dv.status = 'stale') AS stale,
           count(*) FILTER (WHERE dv.status = 'failed') AS failed,
           count(*) FILTER (WHERE dv.status = 'deleted') AS deleted
    FROM helix_ai.derived_value dv WHERE dv.source_id = s.id
) v
CROSS JOIN LATERAL (
    SELECT count(*) AS open_jobs,
           count(*) FILTER (WHERE jb.deadline >= now()) AS leased_jobs,
           count(*) FILTER (WHERE jb.deadline IS NULL AND jb.available_at > now()) AS waiting_retry_jobs,
           now() - min(jb.created_at) AS oldest_open_job_age
    FROM helix_ai.job jb
    WHERE jb.source_id = s.id AND jb.completed_at IS NULL AND NOT jb.dead_letter
) j
WHERE s.tenant = current_setting('helix.tenant', true)
  AND helix_ai._is_member(s.tenant);

GRANT SELECT ON helix_ai.queue_status TO PUBLIC;

-- <table>_ai gains ai_ready_value: ai_value when ai_status is 'ready', else
-- NULL. Each view keeps its definition (its columns were fixed when it was
-- made, so the table may have others now), with the column added at the
-- end. Views are not extension members, and an extension script may not
-- CREATE OR REPLACE a non-member: each joins the extension just long
-- enough to be replaced (as in 0.2.0).
DO $$
DECLARE
    v_view regclass;
    v_def  text;
    v_new  text;
    v_opts text;
    v_path text := current_setting('search_path');
BEGIN
    -- Definitions read with qualified names.
    PERFORM set_config('search_path', 'pg_catalog, pg_temp', true);
    FOR v_view, v_opts IN
        -- Only each registration's own <schema>.<table>_ai, showing it.
        SELECT c.oid::regclass, array_to_string(c.reloptions, ', ')
        FROM helix_ai.source s
        JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
        JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = (s.table_name || '_ai')::name
        WHERE helix_ai._view_source(c.oid) = s.id
        ORDER BY c.oid
    LOOP
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid = v_view AND a.attname = 'ai_ready_value' AND NOT a.attisdropped) THEN
            RAISE WARNING 'helix upgrade: % already has a column ai_ready_value (its table''s): left as it is', v_view;
            CONTINUE;
        END IF;
        v_def := rtrim(pg_catalog.pg_get_viewdef(v_view), E'; \n');
        v_new := regexp_replace(v_def, '(dv\.generated_at AS ai_generated_at)',
                                '\1, CASE WHEN dv.status = ''ready''::helix_ai.pseudo_column_status THEN dv.value ELSE NULL::jsonb END AS ai_ready_value');
        IF v_new = v_def THEN
            RAISE WARNING 'helix upgrade: % is not as helix made it: left without ai_ready_value', v_view;
            CONTINUE;
        END IF;
        BEGIN
            EXECUTE format('ALTER EXTENSION helix ADD VIEW %s', v_view);
            EXECUTE format('CREATE OR REPLACE VIEW %s %s AS %s', v_view,
                           CASE WHEN v_opts IS NOT NULL THEN format('WITH (%s)', v_opts) ELSE '' END, v_new);
            EXECUTE format('ALTER EXTENSION helix DROP VIEW %s', v_view);
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'helix upgrade: could not add ai_ready_value to %: %', v_view, SQLERRM;
        END;
    END LOOP;
    PERFORM set_config('search_path', v_path, true);
END;
$$;
