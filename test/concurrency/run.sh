#!/bin/sh
# Real concurrent-session tests (not serial simulation): two actual psql
# client processes launched together against the same running cluster,
# synchronized by a deterministic advisory-lock starting gate (lib.sh),
# not by hoping two pg_sleep calls overlap. Requires the extension
# already built/installed and a cluster already running (ci/run-tests.sh
# does both before calling this; PGHOST must point at it). Separate from
# pg_regress's REGRESS suite because pg_regress runs everything through
# one serial client connection and cannot express "two sessions act at
# the same time."
#
# Each scenario owns a uniquely-named, freshly-created database, dropped
# on success, failure or interruption -- never a fixed shared name, never
# a pre-existing developer database.
set -eu
CC_SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
export CC_SCRIPT_DIR
. "$CC_SCRIPT_DIR/lib.sh"

RUN_ID=$$
fail=0

cc_run_scenario \
    "competing claim_job: exactly one session claims the job" \
    "helix_cc_claim_$RUN_ID" \
    setup_competing_claim.sql session_claim_a.sql session_claim_b.sql check_competing_claim.sql \
    || fail=1

cc_run_scenario \
    "competing publish_result: exactly one session's CAS succeeds" \
    "helix_cc_publish_$RUN_ID" \
    setup_competing_publish.sql session_publish_a.sql session_publish_b.sql check_competing_publish.sql \
    || fail=1

cc_run_scenario \
    "request_refresh vs concurrent UPDATE: the sidecar keeps the newer digest" \
    "helix_cc_refresh_$RUN_ID" \
    setup_refresh_race.sql session_refresh_update.sql session_refresh_call.sql check_refresh_race.sql \
    || fail=1

cc_run_scenario \
    "request_refresh vs concurrent DELETE: the key stays deleted" \
    "helix_cc_refresh_del_$RUN_ID" \
    setup_refresh_race.sql session_refresh_delete.sql session_refresh_call.sql check_refresh_delete.sql \
    || fail=1

cc_run_scenario \
    "request_refresh in REPEATABLE READ vs concurrent UPDATE: serialization failure" \
    "helix_cc_refresh_rr_$RUN_ID" \
    setup_refresh_race.sql session_refresh_update.sql session_refresh_call_rr.sql check_refresh_rr.sql \
    || fail=1

cc_run_scenario \
    "publish_result vs a concurrent write to the same row: no deadlock" \
    "helix_cc_pw_$RUN_ID" \
    setup_publish_vs_write.sql session_pw_writer.sql session_pw_worker.sql check_publish_vs_write.sql \
    || fail=1

cc_run_scenario \
    "claim_job dead-lettering vs a concurrent write to the same row: no deadlock" \
    "helix_cc_dw_$RUN_ID" \
    setup_deadletter_vs_write.sql session_dw_writer.sql session_dw_claim.sql check_deadletter_vs_write.sql \
    || fail=1

cc_run_scenario \
    "publish_result that waits on a lock past its lease: stale_lease" \
    "helix_cc_lw_$RUN_ID" \
    setup_lease_wait.sql session_lw_holder.sql session_lw_worker.sql check_lease_wait.sql \
    || fail=1

exit $fail
