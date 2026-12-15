-- Randomized state-machine check (0.3.0). Run on a fresh database by
-- ci/run-tests.sh, as a superuser. For each seed, on a table of its own
-- (so pg_temp.fuzz(seed) on a fresh database replays it exactly), a
-- couple of thousand random operations: writes (insert, update of a
-- tracked and of an untracked column, delete, reinsert, a write no trigger
-- sees), refreshes, backfills, and a worker's steps (claim, read, publish
-- for a current or a superseded job, publish a malformed value or a wrong
-- digest, fail, a lease running out, dead-lettering). After every
-- operation check_consistency() must find nothing. Each operation may meet
-- only the refusals named for it; anything else stops the run with its
-- seed and step. Each seed must also have done some real work.
\set ON_ERROR_STOP 1
\set QUIET on
\ir ../examples/setup.sql
\set ECHO none
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('fuzz', NULL);
INSERT INTO helix_ai.worker_grant (member, tenant, target_model) VALUES (NULL, 'fuzz', NULL);
SET helix.tenant = 'fuzz';

CREATE FUNCTION pg_temp.fuzz(p_seed float8, p_steps int) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_table  text := 'fz_' || replace(p_seed::text, '.', '_');
    v_source bigint;
    v_op     int;
    v_id     int;
    v_job    helix_ai.job;
    h        record;
    v_bad    text;
    v_outcome text;
    v_count  jsonb := '{}';
BEGIN
    PERFORM setseed(p_seed);
    EXECUTE format('CREATE TABLE public.%I (id int PRIMARY KEY, body text, note text)', v_table);
    v_source := helix_ai.register_source('public', v_table, 'fz-model', v_table, 'pipeline-v1', 2, p_columns => '{body}');
    CREATE TEMP TABLE IF NOT EXISTS held (job_id uuid, epoch int, digest text, model text, pipeline text);
    TRUNCATE held;
    FOR v_step IN 1..p_steps LOOP
        v_op := 1 + floor(random() * 15)::int;
        v_id := 1 + floor(random() * 12)::int;
        v_outcome := NULL;
        BEGIN
            CASE v_op
            WHEN 1 THEN EXECUTE format('INSERT INTO public.%I VALUES ($1, $2, ''n'') ON CONFLICT (id) DO NOTHING', v_table)
                            USING v_id, 'b' || floor(random() * 4);
            WHEN 2 THEN EXECUTE format('UPDATE public.%I SET body = $2 WHERE id = $1', v_table) USING v_id, 'b' || floor(random() * 4);
            WHEN 3 THEN EXECUTE format('UPDATE public.%I SET note = $2 WHERE id = $1', v_table) USING v_id, 'n' || floor(random() * 4);
            WHEN 4 THEN EXECUTE format('DELETE FROM public.%I WHERE id = $1', v_table) USING v_id;
            WHEN 5 THEN EXECUTE format('DELETE FROM public.%I WHERE id = $1', v_table) USING v_id;
                        EXECUTE format('INSERT INTO public.%I VALUES ($1, $2, ''n'')', v_table) USING v_id, 'b' || floor(random() * 4);
            WHEN 6 THEN PERFORM helix_ai.request_refresh(v_source, jsonb_build_object('id', v_id));
            WHEN 7 THEN PERFORM helix_ai.backfill(v_source, 1 + floor(random() * 5)::int, random() < 0.3);
            WHEN 8 THEN
                -- A write no trigger sees: only a restarted backfill finds it.
                SET LOCAL session_replication_role = replica;
                EXECUTE format('INSERT INTO public.%I VALUES ($1, ''quiet'', ''n'') ON CONFLICT (id) DO NOTHING', v_table) USING v_id;
                SET LOCAL session_replication_role = origin;
            WHEN 9, 10 THEN
                v_job := helix_ai.claim_job('fz-model:' || v_table, 300, 1 + floor(random() * 3)::int);
                IF v_job.job_id IS NOT NULL THEN
                    INSERT INTO held VALUES (v_job.job_id, v_job.lease_epoch, v_job.source_digest, v_job.target_model, v_job.pipeline_version);
                    v_outcome := 'claimed';
                END IF;
            WHEN 11 THEN
                -- Mostly a job still open; sometimes one that closed meanwhile.
                IF random() < 0.3 THEN
                    SELECT * INTO h FROM held ORDER BY random() LIMIT 1;
                ELSE
                    SELECT held.* INTO h FROM held JOIN helix_ai.job j USING (job_id) WHERE j.completed_at IS NULL ORDER BY random() LIMIT 1;
                END IF;
                IF FOUND THEN
                    BEGIN
                        PERFORM helix_ai.get_job_input(h.job_id, h.epoch);
                    EXCEPTION WHEN OTHERS THEN
                        IF SQLERRM NOT LIKE 'helix: lease_invalid:%' AND SQLERRM NOT LIKE 'helix: stale_source:%' THEN RAISE; END IF;
                    END;
                    v_outcome := 'publish ' || helix_ai.publish_result(h.job_id, h.epoch, h.digest, h.model, h.pipeline,
                                                                       jsonb_build_array(random(), random()));
                END IF;
            WHEN 12 THEN
                SELECT held.* INTO h FROM held JOIN helix_ai.job j USING (job_id) WHERE j.completed_at IS NULL ORDER BY random() LIMIT 1;
                IF FOUND AND helix_ai.fail_job(h.job_id, h.epoch, 'fuzz', 0) THEN
                    v_outcome := 'failed';
                END IF;
            WHEN 13 THEN
                -- Time passes: one held lease runs out.
                UPDATE helix_ai.job SET deadline = clock_timestamp() - interval '1 second'
                WHERE job_id = (SELECT held.job_id FROM held JOIN helix_ai.job j USING (job_id)
                                WHERE j.completed_at IS NULL AND j.deadline IS NOT NULL ORDER BY random() LIMIT 1);
            WHEN 14 THEN
                -- A malformed result (dims 2): refused.
                SELECT held.* INTO h FROM held JOIN helix_ai.job j USING (job_id) WHERE j.completed_at IS NULL ORDER BY random() LIMIT 1;
                IF FOUND THEN
                    PERFORM helix_ai.publish_result(h.job_id, h.epoch, h.digest, h.model, h.pipeline, '"x"');
                END IF;
            ELSE
                -- A digest the job was not issued with: refused.
                SELECT * INTO h FROM held ORDER BY random() LIMIT 1;
                IF FOUND THEN
                    PERFORM helix_ai.publish_result(h.job_id, h.epoch, 'not-the-digest', h.model, h.pipeline, '[1, 2]');
                END IF;
            END CASE;
        EXCEPTION WHEN OTHERS THEN
            IF NOT ((v_op = 6 AND (SQLERRM LIKE 'helix: no row matching%' OR SQLERRM LIKE 'helix: source key % is deleted%'))
                    OR (v_op = 14 AND SQLERRM LIKE 'helix: invalid_value:%')
                    OR (v_op = 15 AND SQLERRM LIKE 'helix: expected_* parameters do not match%')) THEN
                RAISE EXCEPTION 'fuzz seed % step % op %: unexpected error: %', p_seed, v_step, v_op, SQLERRM;
            END IF;
            v_outcome := 'refused';
        END;
        v_outcome := coalesce(v_outcome, 'op ' || v_op);
        v_count := jsonb_set(v_count, ARRAY[v_outcome], to_jsonb(coalesce((v_count ->> v_outcome)::int, 0) + 1));
        SELECT string_agg(format('%s %s', source_key, problem), '; ') INTO v_bad FROM helix_ai.check_consistency(v_source);
        IF v_bad IS NOT NULL THEN
            RAISE EXCEPTION 'fuzz seed % step % op %: %', p_seed, v_step, v_op, v_bad;
        END IF;
    END LOOP;
    -- Some real work, not only refusals.
    IF coalesce((v_count ->> 'claimed')::int, 0) < 100 OR coalesce((v_count ->> 'publish ok')::int, 0) < 10
       OR coalesce((v_count ->> 'op 2')::int, 0) < 50 OR coalesce((v_count ->> 'failed')::int, 0) < 20 THEN
        RAISE EXCEPTION 'fuzz seed %: too little real work: %', p_seed, v_count;
    END IF;
    RETURN format('seed %s: %s steps, ok (%s)', p_seed, p_steps, v_count);
END;
$$;

-- One transaction per seed.
SELECT pg_temp.fuzz(0.11, 2000);
SELECT pg_temp.fuzz(0.23, 2000);
SELECT pg_temp.fuzz(0.37, 2000);
SELECT pg_temp.fuzz(0.51, 2000);
SELECT pg_temp.fuzz(0.73, 2000);
