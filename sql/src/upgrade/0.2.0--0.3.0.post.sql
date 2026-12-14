-- Upgrade 0.2.0 -> 0.3.0, part 2: data changes that need the new functions.

-- New in 0.3.0 (the generated function part leaves grants out).
REVOKE ALL ON FUNCTION helix_ai._reads_all_rows(oid) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.check_consistency(bigint) FROM PUBLIC;
