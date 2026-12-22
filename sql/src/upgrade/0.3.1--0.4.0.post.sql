-- Upgrade 0.3.1 -> 0.4.0, part 2: changes that need the new functions.

-- New in 0.4.0 (the generated function part leaves grants out).
REVOKE ALL ON FUNCTION helix_ai._view_source(oid) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai.unregister_source(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION helix_ai.unregister_source(bigint) TO PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._lock_writes(regclass, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._capture_root(regclass) FROM PUBLIC;
