EXTENSION    = helix
DATA         = sql/helix--0.1.0.sql sql/helix--0.2.0.sql sql/helix--0.3.0.sql sql/helix--0.3.1.sql sql/helix--0.4.0.sql sql/helix--0.1.0--0.2.0.sql sql/helix--0.2.0--0.3.0.sql sql/helix--0.3.0--0.3.1.sql sql/helix--0.3.1--0.4.0.sql sql/helix_post_install_ownership.sql
REGRESS_OPTS = --inputdir=test/regress
REGRESS      = setup register_basic register_composite_key register_rejects_keyless register_requires_trigger_privilege tenant_isolation status_view identifier_injection \
               k3_capture_and_claim k3_publish_result_cas k3_tombstone k3_lease_expiry k3_worker_role_boundary \
               k3_generation_fence k3_dead_letter k3_claim_model_scope k3_get_job_input \
               k3_request_refresh_authorization \
               k3_model_revision_identity capture_requires_tenant \
               k4_canonical_key_timezone k4_refresh_key_shape k4_digest_settings internal_helpers_revoked \
               k4_partitioned k5_job_lifecycle k6_tenant_membership k7_scoped_workers k8_check_install k9_backfill_and_values k10_ddl_guard k11_key_index k12_check_consistency k13_lease_state k14_backfill k15_dead_letter k16_ddl_guard_2 k17_partition_strict k18_break_review k19_unregister k20_queue_status teardown

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# Real two-session concurrency tests (test/concurrency/): pg_regress runs
# everything through one serial client, so it cannot express "two sessions
# act at the same time." Needs the extension already `make install`ed and
# a cluster already running and reachable via psql's usual PG* env vars.
.PHONY: concurrency-check
concurrency-check:
	sh test/concurrency/run.sh

# Proves the concurrency harness itself actually detects failure (broken
# include path, an injected SQL error, a missing expected row, a forced
# wrong outcome) before concurrency-check's "ok" is trusted. Run in CI
# alongside concurrency-check, not as a one-off manual check.
.PHONY: concurrency-selftest
concurrency-selftest:
	sh test/concurrency/selftest.sh

# Rebuild the version in development (install and upgrade script) from
# sql/src/. ci/check-version.sh fails if the committed files are stale.
.PHONY: sql
sql:
	sh ci/build-sql.sh
