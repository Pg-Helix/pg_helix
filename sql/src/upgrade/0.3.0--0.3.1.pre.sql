-- Upgrade 0.3.0 -> 0.3.1, part 1: changes to objects, made before the
-- functions below are replaced. ci/upgrade-check.sh fails if an upgraded
-- install's catalog differs from a fresh install.

-- The schema-change guard takes more commands (0.3.1: CREATE TRIGGER, and
-- those that can add code helix's reads would run). An event trigger's tags
-- cannot be altered: it is created again after the functions.
DROP EVENT TRIGGER helix_ai_guard_ddl;
