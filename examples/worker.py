#!/usr/bin/env python3
"""Reference worker for helix: claim a job, read its input, run the model,
publish the result. One helix call per transaction (autocommit).

    python3 worker.py --dsn "dbname=app" --model embed-demo:rev1 --dims 3 [--role helix_worker] [--once]

The "model" here is a stand-in: `dims` numbers from a hash of the row. Put a
real model call in `run_model`. Needs psycopg 3 (pip install psycopg, or
the python3-psycopg package).
"""
import argparse
import hashlib
import json
import sys
import time

import psycopg
from psycopg import sql


def run_model(row: dict, dims: int) -> list:
    """Deterministic stand-in for a model: `dims` numbers from the row's hash."""
    digest = hashlib.sha256(json.dumps(row, sort_keys=True).encode()).digest()
    return [round(b / 255.0, 6) for b in digest[:dims]]


def call(conn, sql, *args):
    with conn.cursor() as cur:
        cur.execute(sql, args)
        return cur.fetchone()


def work_one(conn, model: str, dims: int, lease: int) -> bool:
    """Process one job. Returns False when there was nothing to claim."""
    job = call(conn, "SELECT job_id, lease_epoch, source_digest, target_model, pipeline_version"
                     " FROM helix_ai.claim_job(%s, %s)", model, lease)
    if job is None or job[0] is None:
        return False
    job_id, epoch, digest, target, pipeline = job

    try:
        row = call(conn, "SELECT helix_ai.get_job_input(%s, %s)", job_id, epoch)[0]
    except psycopg.errors.RaiseException as e:
        # stale_source (the row changed or was deleted), lease_invalid or
        # not_granted: nothing to do; helix has queued what is needed.
        print(f"{job_id}: skipped: {e.diag.message_primary}")
        return True

    try:
        value = run_model(row, dims)
    except Exception as e:  # the model failed: give the lease back, retried later
        call(conn, "SELECT helix_ai.fail_job(%s, %s, %s, %s)", job_id, epoch, repr(e), 30)
        print(f"{job_id}: failed: {e!r}")
        return True

    try:
        outcome = call(conn, "SELECT helix_ai.publish_result(%s, %s, %s, %s, %s, %s)::text",
                       job_id, epoch, digest, target, pipeline, json.dumps(value))[0]
    except psycopg.errors.RaiseException as e:
        # invalid_value (wrong shape for the binding) or not_granted.
        call(conn, "SELECT helix_ai.fail_job(%s, %s, %s, %s)", job_id, epoch, e.diag.message_primary, 30)
        print(f"{job_id}: refused: {e.diag.message_primary}")
        return True
    # ok; or stale_lease, stale_source, tombstoned, model_mismatch,
    # pipeline_mismatch, dead_lettered: the value was not stored, and helix
    # has already queued whatever the row still needs.
    print(f"{job_id}: {outcome}")
    return True


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dsn", required=True)
    ap.add_argument("--model", required=True, help="<model_id>:<model_revision>")
    ap.add_argument("--dims", type=int, default=3)
    ap.add_argument("--role", help="SET ROLE to this after connecting")
    ap.add_argument("--lease", type=int, default=60, help="lease seconds")
    ap.add_argument("--once", action="store_true", help="exit when there is nothing to claim")
    ap.add_argument("--poll", type=float, default=2.0, help="seconds to wait when idle")
    args = ap.parse_args()

    with psycopg.connect(args.dsn, autocommit=True) as conn:
        if args.role:
            conn.execute(sql.SQL("SET ROLE {}").format(sql.Identifier(args.role)))
        while True:
            if not work_one(conn, args.model, args.dims, args.lease):
                if args.once:
                    return 0
                time.sleep(args.poll)


if __name__ == "__main__":
    sys.exit(main())
