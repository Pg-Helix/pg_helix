-- BACKFILL, started while the writer's change is uncommitted.
SET helix.tenant = 'cc-tenant';
SELECT pg_advisory_lock_shared(:gate_key);
SELECT pg_advisory_unlock_shared(:gate_key);
SELECT helix_ai.backfill(s.id) FROM helix_ai.source s;
