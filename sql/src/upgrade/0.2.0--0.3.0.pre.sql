-- Upgrade 0.2.0 -> 0.3.0, part 1: changes to tables, types and other
-- objects, made before the functions below are replaced. ci/upgrade-check.sh
-- fails if an upgraded install's catalog differs from a fresh install.

-- A model is named model_id:model_revision; 0.3.0 refuses a ':' in
-- model_id, which made that name ambiguous. Stop on such a registration.
DO $$
DECLARE
    v_line text;
BEGIN
    SELECT string_agg(format('source %s (%I.%I, model %L)', id, schema_name, table_name, model_id), ', ' ORDER BY id) INTO v_line
    FROM helix_ai.source WHERE position(':' in model_id) > 0;
    IF v_line IS NOT NULL THEN
        RAISE EXCEPTION 'helix upgrade: a model_id contains '':'', which makes model names ambiguous: %', v_line
            USING HINT = 'Remove that registration first, as a superuser: DROP VIEW <schema>.<table>_ai (if it shows that registration), then DELETE FROM helix_ai.source WHERE id = <id> (its values and jobs go with it). Upgrade, then register the table again under a model_id without '':''.';
    END IF;
END $$;

-- Leases (0.3.0): a job's retry time is kept apart from its lease's end,
-- and a lease records the role holding it. 0.2.0 kept the retry time in
-- deadline; open jobs become claimable at that time, and leases held while
-- upgrading end (their workers get stale_lease).
ALTER TABLE helix_ai.job ADD COLUMN available_at timestamptz, ADD COLUMN leased_by oid;
UPDATE helix_ai.job SET available_at = deadline, deadline = NULL
WHERE completed_at IS NULL AND NOT dead_letter AND deadline IS NOT NULL;

-- Backfill walks a table in key order from where it stopped (0.3.0).
ALTER TABLE helix_ai.source ADD COLUMN backfill_after jsonb;

-- backfill takes p_restart (0.3.0): a new signature, created with the
-- default privileges (EXECUTE for PUBLIC). Privileges changed on the old
-- one are not carried over (made here, they would count as the extension's
-- own, and pg_dump would leave them out): say so.
DO $$
DECLARE
    f regprocedure := 'helix_ai.backfill(bigint, integer)';
BEGIN
    -- The default: EXECUTE for PUBLIC, and no one else besides the owner.
    IF NOT pg_catalog.has_function_privilege('public', f, 'EXECUTE')
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_proc p, pg_catalog.aclexplode(p.proacl) a
                  WHERE p.oid = f AND a.grantee NOT IN (0, p.proowner)) THEN
        RAISE WARNING 'helix upgrade: privileges on helix_ai.backfill were changed (%); backfill(bigint, integer, boolean) has the default ones: make your GRANT or REVOKE again',
            (SELECT p.proacl FROM pg_catalog.pg_proc p WHERE p.oid = f);
    END IF;
END $$;
DROP FUNCTION helix_ai.backfill(bigint, integer);

-- The schema-change guard (0.3.0): what each registration's digest covers,
-- and ALTER TRIGGER among its commands (an event trigger's tags cannot be
-- altered: it is created again after the functions).
ALTER TABLE helix_ai.source ADD COLUMN columns_signature text;
DROP EVENT TRIGGER helix_ai_guard_ddl;
