-- One registration; B (REPEATABLE READ) was told to retry.
DO $$
DECLARE
    v_b    text;
    v_regs int;
BEGIN
    SELECT outcome INTO v_b FROM public.cc_reg_results WHERE session = 'b';
    SELECT count(*) INTO v_regs FROM helix_ai.source WHERE table_name = 'cc_reg';
    IF v_regs <> 1 OR v_b IS NULL OR v_b NOT LIKE '40001 %registered at the same time%' THEN
        RAISE EXCEPTION 'expected one registration and B told to retry (40001), got % registration(s) and B: %', v_regs, v_b;
    END IF;
END $$;
