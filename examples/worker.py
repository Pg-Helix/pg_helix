#!/usr/bin/env python3
"""Reference worker for helix: claim a job, read its input, run the model,
publish the result. One helix call per transaction (autocommit).

    python3 worker.py --dsn "dbname=app" --model embed-demo:rev1 --dims 3 [--role helix_worker] [--once]
    python3 worker.py --self-test    # checks the stand-in model, no database

The "model" here is a stand-in: `dims` numbers from a hash of the row. Put a
real model call in `run_model`. Needs psycopg 3 (pip install psycopg, or
the python3-psycopg package).
"""
import argparse
import hashlib
import json
import sys
import time


def run_model(row: dict, dims: int) -> list:
    """Deterministic stand-in for a model: `dims` numbers in [0, 1) from the
    row's hash (SHAKE-256 gives as many bytes as asked for, so any dims)."""
    digest = hashlib.shake_256(json.dumps(row, sort_keys=True).encode()).digest(4 * dims)
    return [int.from_bytes(digest[i:i + 4], "big") / 2**32 for i in range(0, 4 * dims, 4)]


def self_test() -> int:
    """Checks the stand-in model; needs no database (nor psycopg)."""
    for dims in (1, 3, 768, 1536):
        v = run_model({"id": 1, "body": "x"}, dims)
        if len(v) != dims or not all(0 <= x < 1 for x in v) or v != run_model({"id": 1, "body": "x"}, dims):
            print(f"self-test FAILED for {dims} dims")
            return 1
    if run_model({"id": 1}, 8) == run_model({"id": 2}, 8):
        print("self-test FAILED: two rows gave the same numbers")
        return 1
    print("self-test ok: 1, 3, 768 and 1536 dims")
    return 0


def give_back(conn, job_id, epoch, error: str) -> str:
    """fail_job: give the lease back, to be retried in 30 s."""
    released = call(conn, "SELECT helix_ai.fail_job(%s, %s, %s, %s)", job_id, epoch, error, 30)[0]
    return "fail_job: lease given back" if released else "fail_job: lease already lost"


JOB_ERRORS = ("stale_source", "lease_invalid", "not_granted", "input_too_large", "invalid_value")


def job_error(e) -> bool:
    """Is this database error helix refusing this one job (give its lease
    back), rather than something every job would meet (stop the worker)?"""
    msg = (e.diag.message_primary or "") if e.diag else ""
    return msg.startswith(tuple(f"helix: {code}:" for code in JOB_ERRORS))


def call(conn, sql, *args):
    with conn.cursor() as cur:
        cur.execute(sql, args)
        return cur.fetchone()


def work_one(conn, model: str, dims: int, lease: int) -> bool:
    """Process one job. Returns False when claim_job found nothing it could
    claim now (jobs waiting out a retry delay, or leased by another worker,
    are left for later; a job it dead-letters it passes by)."""
    import psycopg
    job = call(conn, "SELECT job_id, lease_epoch, source_digest, target_model, pipeline_version"
                     " FROM helix_ai.claim_job(%s, %s)", model, lease)
    if job is None or job[0] is None:
        return False
    job_id, epoch, digest, target, pipeline = job

    try:
        row = call(conn, "SELECT helix_ai.get_job_input(%s, %s)", job_id, epoch)[0]
    except psycopg.DatabaseError as e:
        if not job_error(e):
            raise  # not about this job (a lost connection, an install problem, ...): stop
        # stale_source (the row changed or was deleted), lease_invalid,
        # not_granted or input_too_large: give the lease back (a no-op if it
        # is already lost), so the job is retried or dead-lettered with its
        # error recorded rather than left leased.
        print(f"{job_id}: get_job_input: refused: {e.diag.message_primary}; {give_back(conn, job_id, epoch, e.diag.message_primary)}")
        return True

    try:
        value = run_model(row, dims)
    except Exception as e:  # the model failed: give the lease back, retried later
        print(f"{job_id}: run_model failed: {e!r}; {give_back(conn, job_id, epoch, repr(e))}")
        return True

    try:
        outcome = call(conn, "SELECT helix_ai.publish_result(%s, %s, %s, %s, %s, %s)::text",
                       job_id, epoch, digest, target, pipeline, json.dumps(value))[0]
    except psycopg.DatabaseError as e:
        if not job_error(e):
            raise
        # invalid_value (wrong shape for the binding) or not_granted.
        print(f"{job_id}: publish_result: refused: {e.diag.message_primary}; {give_back(conn, job_id, epoch, e.diag.message_primary)}")
        return True
    # ok; or stale_lease, stale_source, tombstoned, model_mismatch,
    # pipeline_mismatch, dead_lettered: the value was not stored, and helix
    # has already queued whatever the row still needs.
    print(f"{job_id}: publish_result: {outcome}")
    return True


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--self-test", action="store_true", help="check the stand-in model and exit")
    ap.add_argument("--dsn")
    ap.add_argument("--model", help="<model_id>:<model_revision>")
    ap.add_argument("--dims", type=int, default=3)
    ap.add_argument("--role", help="SET ROLE to this after connecting")
    ap.add_argument("--lease", type=int, default=60, help="lease seconds")
    ap.add_argument("--once", action="store_true", help="exit when there is nothing to claim now")
    ap.add_argument("--poll", type=float, default=2.0, help="seconds to wait when idle")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    if not args.dsn or not args.model:
        ap.error("--dsn and --model are required")
    if args.dims < 1:
        ap.error("--dims must be at least 1")
    import psycopg
    from psycopg import sql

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
