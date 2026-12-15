-- One table, one tenant: A registered it, and B got the one-tenant refusal
-- (not some other error from racing A).
DO $$
DECLARE
    v_b    text;
    v_regs int;
BEGIN
    SELECT outcome INTO v_b FROM public.cc_reg_results WHERE session = 'b';
    SELECT count(*) INTO v_regs FROM helix_ai.source WHERE table_name = 'cc_reg';
    IF v_regs <> 1 OR v_b IS NULL OR v_b NOT LIKE '%registered by another tenant%'
       OR NOT EXISTS (SELECT 1 FROM public.cc_reg_results WHERE session = 'a' AND outcome = 'registered') THEN
        RAISE EXCEPTION 'expected one registration and B refused as another tenant, got % registration(s) and B: %', v_regs, v_b;
    END IF;
END $$;
