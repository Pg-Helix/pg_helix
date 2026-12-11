-- complain if script is sourced in psql, rather than via ALTER EXTENSION
\echo Use "ALTER EXTENSION helix UPDATE TO '0.2.0'" to load this file. \quit

-- Upgrade 0.1.0 -> 0.2.0. Every change here must also be in helix--0.2.0.sql:
-- ci/upgrade-check.sh fails if an upgraded install's catalog differs from a
-- fresh 0.2.0 install's.

CREATE OR REPLACE FUNCTION helix_ai.version() RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE RETURN '0.2.0';

-- pg_helix#17: internal helpers, missed by 0.1.0's REVOKEs.
REVOKE ALL ON FUNCTION helix_ai._source_key_expr(name[], name) FROM PUBLIC;
REVOKE ALL ON FUNCTION helix_ai._row_key_jsonb(name[], record) FROM PUBLIC;
