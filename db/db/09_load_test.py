"""Run closed-loop concurrent database workloads against the generated booklol data."""

import argparse
import csv
import getpass
import json
import math
import os
import platform
import random
import re
import sys
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import ExitStack, closing, suppress
from datetime import datetime, timezone
from importlib.metadata import version
from pathlib import Path
from threading import Barrier, BrokenBarrierError


AVAILABILITY = """
SELECT c.copy_id, c.barcode, c.copy_condition, c.status, e.isbn, e.list_price
FROM copies c JOIN editions e ON e.edition_id = c.edition_id
WHERE e.work_id = %s AND c.status = 'available'
"""

ORDER_HISTORY = """
SELECT o.order_id, o.status, o.created_at, o.total_amount,
       COUNT(i.copy_id), SUM(i.unit_price),
       COALESCE(SUM(i.unit_price), 0) = o.total_amount AS total_matches
FROM orders o LEFT JOIN order_items i ON i.order_id = o.order_id
WHERE o.member_id = %s
GROUP BY o.order_id, o.status, o.created_at, o.total_amount
ORDER BY o.created_at DESC
"""


class UnavailableCopyError(ValueError):
    """A write-pool copy changed outside the benchmark transaction."""


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=3306)
    parser.add_argument("--user", default="root")
    parser.add_argument("--database", default="booklol_bench")
    parser.add_argument("--ask-password", action="store_true", help="Prompt instead of using MYSQL_PWD.")
    parser.add_argument("--workers", default="1,4,8,16", help="Comma-separated connection counts.")
    parser.add_argument("--duration", type=float, default=4, help="Measurement seconds per case.")
    parser.add_argument("--warmup", type=float, default=1, help="Warmup seconds per case.")
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--workload", default="read,mixed", help="Comma-separated read and/or mixed.")
    parser.add_argument("--write-targets", type=int, default=32, help="Available copies in the write pool.")
    parser.add_argument("--seed", type=int, default=5003)
    parser.add_argument("--output", type=Path, default=Path("load_results.json"))
    args = parser.parse_args()
    if not re.fullmatch(r"booklol_bench(?:_[a-z0-9_]+)?", args.database):
        parser.error("--database must be booklol_bench or booklol_bench_<suffix>.")
    try:
        args.workers = list(dict.fromkeys(int(value) for value in args.workers.split(",")))
    except ValueError:
        parser.error("--workers must be a comma-separated list of positive integers.")
    if min(args.workers) < 1 or min(args.repeats, args.write_targets) < 1:
        parser.error("Worker counts, repeats and write targets must be positive.")
    if not 1 <= args.port <= 65535:
        parser.error("--port must be in 1–65535.")
    if not (math.isfinite(args.duration) and args.duration > 0 and math.isfinite(args.warmup) and args.warmup >= 0):
        parser.error("--duration must be positive and --warmup must be nonnegative.")
    args.workload = list(dict.fromkeys(value.strip() for value in args.workload.split(",")))
    if any(value not in {"read", "mixed"} for value in args.workload):
        parser.error("--workload accepts read, mixed, or read,mixed.")
    if args.output.suffix.lower() != ".json":
        parser.error("--output must be a .json filename. A companion .csv is also written.")
    return args


def checkout_return(connection, cursor, copy_id, member_id):
    """Exercise checkout and return DML in a single committed benchmark transaction."""
    connection.begin()
    try:
        cursor.execute("SELECT status FROM copies WHERE copy_id = %s FOR UPDATE", (copy_id,))
        if cursor.fetchone() != ("available",):
            raise UnavailableCopyError(f"Copy {copy_id} is no longer available in the scratch database")
        cursor.execute("""
            INSERT INTO loans (copy_id, member_id, loan_date, due_date)
            VALUES (%s, %s, CURDATE(), DATE_ADD(CURDATE(), INTERVAL 30 DAY))
            """, (copy_id, member_id))
        loan_id = cursor.lastrowid
        cursor.execute("UPDATE copies SET status = 'on_loan' WHERE copy_id = %s", (copy_id,))
        cursor.execute("UPDATE loans SET return_date = loan_date WHERE loan_id = %s", (loan_id,))
        cursor.execute("UPDATE copies SET status = 'available' WHERE copy_id = %s", (copy_id,))
        # Remove the synthetic history so all repeats use the same logical data size.
        cursor.execute("DELETE FROM loans WHERE loan_id = %s", (loan_id,))
        connection.commit()
    except Exception:
        with suppress(Exception):
            connection.rollback()
        raise


def work_until(connection, cursor, rng, deadline, workload, ids, request_errors, record):
    samples = {"availability": [], "order_history": [], "checkout_return": []}
    errors = Counter()
    work_ids, member_ids, copy_ids = ids
    while connection.open and time.perf_counter() < deadline:
        draw = rng.random()
        if workload == "mixed" and draw < 0.10:
            operation = "checkout_return"
        elif draw < (0.70 if workload == "mixed" else 0.67):
            operation = "availability"
        else:
            operation = "order_history"
        start = time.perf_counter()
        try:
            if operation == "checkout_return":
                checkout_return(connection, cursor, rng.choice(copy_ids), rng.choice(member_ids))
            elif operation == "availability":
                cursor.execute(AVAILABILITY, (rng.choice(work_ids),))
                cursor.fetchall()
            else:
                cursor.execute(ORDER_HISTORY, (rng.choice(member_ids),))
                cursor.fetchall()
        except request_errors as error:
            code = error.args[0] if error.args and isinstance(error.args[0], int) else type(error).__name__
            errors[f"{operation}:{code}"] += 1
        else:
            if record:
                samples[operation].append((time.perf_counter() - start) * 1000)
    return samples, errors


def run_case(connections, args, workload, repeat, ids, request_errors):
    worker_count = len(connections)
    starts = {}
    warm = Barrier(worker_count, timeout=30, action=lambda: starts.update(warm=time.perf_counter()))
    measure = Barrier(worker_count, timeout=30, action=lambda: starts.update(measure=time.perf_counter()))

    def worker(index):
        try:
            connection = connections[index]
            with connection.cursor() as cursor:
                seed = args.seed + repeat * 1000003 + index
                warm.wait()
                _, warm_errors = work_until(
                    connection, cursor, random.Random(-seed - 1), starts["warm"] + args.warmup,
                    workload, ids, request_errors, record=False,
                )
                measure.wait()
                samples, errors = work_until(
                    connection, cursor, random.Random(seed), starts["measure"] + args.duration,
                    workload, ids, request_errors, record=True,
                )
                return time.perf_counter(), samples, errors, warm_errors
        except Exception:
            warm.abort()
            measure.abort()
            raise

    with ThreadPoolExecutor(max_workers=worker_count) as pool:
        futures = [pool.submit(worker, index) for index in range(worker_count)]
        results = []
        for future in as_completed(futures):
            with suppress(BrokenBarrierError):
                results.append(future.result())
    if len(results) != worker_count:
        raise RuntimeError("Workers did not reach the start barrier within 30 seconds.")

    elapsed = max(end for end, *_ in results) - starts["measure"]
    errors = sum((result[2] for result in results), Counter())
    warm_errors = sum((result[3] for result in results), Counter())
    latencies = {
        op: [latency for _, by_operation, _, _ in results for latency in by_operation[op]]
        for op in results[0][1]
    }
    return {
        "workload": workload,
        "workers": worker_count,
        "repeat": repeat,
        "elapsed_seconds": round(elapsed, 6),
        **summarize([ms for values in latencies.values() for ms in values], sum(errors.values()), elapsed),
        "warmup_errors": sum(warm_errors.values()),
        "error_codes": dict(errors),
        "warmup_error_codes": dict(warm_errors),
        "per_operation": {
            op: summarize(values, sum(n for code, n in errors.items() if code.startswith(f"{op}:")), elapsed)
            for op, values in latencies.items()
        },
    }


def summarize(latencies, error_count, elapsed):
    latencies.sort()
    successful = len(latencies)
    attempted = successful + error_count

    def percentile(p):
        if latencies:
            return round(latencies[math.ceil(p * successful) - 1], 4)
        return None

    return {
        "attempted": attempted,
        "successful": successful,
        "errors": error_count,
        "error_pct": round(100 * error_count / attempted, 4) if attempted else None,
        "successful_ops_per_sec": round(successful / elapsed, 2),
        "p50_ms": percentile(0.50),
        "p95_ms": percentile(0.95),
        "p99_ms": percentile(0.99),
    }


def integrity(cursor, copy_ids):
    cursor.execute("SELECT COUNT(*) FROM loans")
    loan_rows = cursor.fetchone()[0]
    bad_copies = 0
    if copy_ids:
        placeholders = ",".join(["%s"] * len(copy_ids))
        cursor.execute(f"""
            SELECT COUNT(*) FROM copies c
            WHERE c.copy_id IN ({placeholders})
              AND (c.status <> 'available' OR EXISTS (
                    SELECT 1 FROM loans l WHERE l.open_copy_id = c.copy_id))
            """, copy_ids)
        bad_copies = cursor.fetchone()[0]
    return {"loan_rows": loan_rows, "write_pool_inconsistencies": bad_copies}


def prepare(cursor, args):
    cursor.execute("SELECT work_id FROM works ORDER BY work_id")
    work_ids = [row[0] for row in cursor.fetchall()]
    cursor.execute("SELECT DISTINCT member_id FROM orders ORDER BY member_id")
    member_ids = [row[0] for row in cursor.fetchall()]
    copy_ids = []
    if "mixed" in args.workload:
        cursor.execute("SELECT copy_id FROM copies WHERE status = 'available' ORDER BY copy_id LIMIT %s", (args.write_targets,))
        copy_ids = [row[0] for row in cursor.fetchall()]
    if not work_ids or not member_ids or ("mixed" in args.workload and not copy_ids):
        raise ValueError("No eligible work, order member, or write target. Load the benchmark dataset first.")
    counts = {"works": len(work_ids)}
    for table in ("editions", "copies", "members", "orders"):
        cursor.execute(f"SELECT COUNT(*) FROM {table}")
        counts[table] = cursor.fetchone()[0]
    cursor.execute("""
        SHOW VARIABLES WHERE Variable_name IN (
            'version', 'version_comment', 'innodb_buffer_pool_size', 'innodb_flush_log_at_trx_commit',
            'innodb_page_size', 'sync_binlog', 'log_bin', 'transaction_isolation', 'tx_isolation')
        """)
    server = dict(cursor.fetchall())
    return (work_ids, member_ids, copy_ids), counts, server


def write_results(path, output):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(output, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    rows = output["runs"]
    with path.with_suffix(".csv").open("w", newline="", encoding="utf-8") as file:
        nested = {"per_operation", "error_codes", "warmup_error_codes"}
        writer = csv.DictWriter(file, [key for key in rows[0] if key not in nested], extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)


def main():
    args = parse_args()
    try:
        import pymysql
    except ImportError:
        sys.exit('Install the driver with python -m pip install "PyMySQL[rsa]==1.1.2"')
    password = getpass.getpass("MySQL password: ") if args.ask_password else os.getenv("MYSQL_PWD", "")

    def connect():
        return pymysql.connect(
            host=args.host, port=args.port, user=args.user, password=password, database=args.database,
            autocommit=True, charset="utf8mb4", connect_timeout=10, read_timeout=15, write_timeout=15,
        )

    started_at = datetime.now(timezone.utc).isoformat()
    with closing(connect()) as connection, connection.cursor() as cursor:
        ids, counts, server = prepare(cursor, args)
        before = integrity(cursor, ids[2])
    if before["write_pool_inconsistencies"]:
        sys.exit("The selected write pool has open loans or unavailable copies before the test.")

    runs = []
    case_order = random.Random(args.seed)
    request_errors = (pymysql.MySQLError, UnavailableCopyError)
    # Establish connections before timing, avoiding a burst of TCP handshakes
    # at the start of each case. One worker owns each active connection.
    with ExitStack() as stack:
        connections = [stack.enter_context(closing(connect())) for _ in range(max(args.workers))]
        for connection in connections:
            with connection.cursor() as cursor:
                cursor.execute("SET SESSION innodb_lock_wait_timeout = 5")
        for repeat in range(1, args.repeats + 1):
            conditions = [(workload, workers) for workload in args.workload for workers in args.workers]
            case_order.shuffle(conditions)
            for workload, workers in conditions:
                active = connections[:workers]
                for connection in active:
                    if not connection.open:
                        connection.connect()
                        with connection.cursor() as cursor:
                            cursor.execute("SET SESSION innodb_lock_wait_timeout = 5")
                result = run_case(active, args, workload, repeat, ids, request_errors)
                runs.append(result)
                print(f"{workload:5} clients={workers:3} repeat={repeat} "
                      f"ops/s={result['successful_ops_per_sec']:.2f} "
                      f"p95_ms={result['p95_ms']} errors={result['errors']} "
                      f"warmup_errors={result['warmup_errors']}", flush=True)

    with closing(connect()) as connection, connection.cursor() as cursor:
        after = integrity(cursor, ids[2])
    write_results(args.output, {
        "started_at_utc": started_at,
        "database": args.database,
        "client": {"platform": platform.platform(), "python": platform.python_version(),
                   "logical_cpus": os.cpu_count(), "pymysql": version("PyMySQL")},
        "server": server,
        "dataset_rows": {**counts, "loans": before["loan_rows"]},
        "parameters": {"seed": args.seed, "duration_seconds": args.duration, "warmup_seconds": args.warmup,
                       "repeats": args.repeats, "workers": args.workers, "workloads": args.workload,
                       "write_pool_size": len(ids[2]), "order_member_pool_size": len(ids[1])},
        "operation_weights": {"read": {"availability": 0.67, "order_history": 0.33},
                              "mixed": {"availability": 0.60, "order_history": 0.30, "checkout_return": 0.10}},
        "integrity_before": before,
        "integrity_after": after,
        "runs": runs,
    })
    return int(before != after or any(run["errors"] or run["warmup_errors"] or not run["attempted"] for run in runs))


if __name__ == "__main__":
    raise SystemExit(main())
