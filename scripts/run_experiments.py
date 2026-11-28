"""Rebuild isolated Booklol datasets and record reproducible MySQL measurements."""

import argparse
import os
from pathlib import Path
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
SQL = ROOT / "db" / "db"


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mysql", default="mysql", help="Path to the MySQL CLI executable")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=3306)
    parser.add_argument("--user", default="root")
    parser.add_argument("--scales", default="S,M", help="Comma-separated S, M or L. An empty string skips experiments.")
    parser.add_argument("--workers", default="1,4,8,16,32")
    parser.add_argument("--duration", type=float, default=3)
    parser.add_argument("--warmup", type=float, default=1)
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--output-dir", type=Path, default=ROOT / "output" / "results")
    parser.add_argument("--setup-demo", action="store_true", help="Create and reset the booklol demo schema")
    args = parser.parse_args()
    args.scales = [scale.strip().upper() for scale in args.scales.split(",") if scale.strip()]
    if len(set(args.scales)) != len(args.scales) or any(scale not in {"S", "M", "L"} for scale in args.scales):
        parser.error("Choose a unique list of scales from S, M and L.")
    return args


def run_sql(client, sql, schema=None, report=None):
    command = [*client, *([schema] if schema else [])]
    result = subprocess.run(command, input=sql, stdout=subprocess.PIPE, check=True)
    if report:
        report.write_bytes(result.stdout)
    return result.stdout.decode("utf-8")


def read_sql(name):
    return (SQL / name).read_text(encoding="utf-8-sig").encode("utf-8")


def setup_schema(client, name):
    run_sql(client, f"CREATE DATABASE IF NOT EXISTS `{name}` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;".encode())
    run_sql(client, read_sql("01_schema.sql"), name)


def verify_health(client, name, report):
    health = run_sql(client, read_sql("07_health_check.sql"), name, report)
    if not any(line.endswith("\t0\tALL PASS") for line in health.splitlines()):
        raise RuntimeError(f"Health checks failed in {name}. See {report}.")


def setup_demo(client, destination):
    print("Preparing the booklol demo schema", flush=True)
    setup_schema(client, "booklol")
    run_sql(client, read_sql("02_seed.sql"), "booklol", destination / "demo_seed.tsv")
    checks = run_sql(client, read_sql("03_constraint_tests.sql"), "booklol", destination / "demo_constraints.tsv")
    if not any(line.endswith("\tALL PASS") for line in checks.splitlines()):
        raise RuntimeError("Demo constraint checks failed. See demo_constraints.tsv.")
    run_sql(client, read_sql("04_queries.sql"), "booklol", destination / "demo_queries.tsv")
    verify_health(client, "booklol", destination / "demo_health.tsv")


def run_experiment(args, client, scale):
    name = f"booklol_bench_{scale.lower()}"
    destination = args.output_dir / scale.lower()
    destination.mkdir(parents=True, exist_ok=True)
    print(f"Generating {name}", flush=True)
    setup_schema(client, name)
    generator = f"SET @scale = '{scale}';\n".encode() + read_sql("05_generator.sql")
    run_sql(client, generator, name, destination / "dataset.tsv")
    verify_health(client, name, destination / "health_before.tsv")
    print(f"Measuring storage and the overdue query on {name}", flush=True)
    run_sql(client, read_sql("08_storage_efficiency.sql"), name, destination / "storage.tsv")
    run_sql(client, read_sql("06_benchmark.sql"), name, destination / "index.tsv")
    print(f"Running concurrent workloads on {name}", flush=True)
    load = subprocess.run([
        sys.executable, str(SQL / "09_load_test.py"),
        "--host", args.host, "--port", str(args.port), "--user", args.user,
        "--database", name, "--workers", args.workers, "--duration", str(args.duration),
        "--warmup", str(args.warmup), "--repeats", str(args.repeats),
        "--output", str(destination / "load.json"),
    ])
    verify_health(client, name, destination / "health_after.tsv")
    return load.returncode


def main():
    args = parse_args()
    args.output_dir = args.output_dir.resolve()
    args.output_dir.mkdir(parents=True, exist_ok=True)
    client = [
        args.mysql, "--no-defaults", "--protocol=TCP", "--host", args.host, "--port", str(args.port),
        "--user", args.user, "--default-character-set=utf8mb4", "--batch", "--raw",
    ]
    if args.setup_demo:
        setup_demo(client, args.output_dir)
    statuses = [run_experiment(args, client, scale) for scale in args.scales]
    if any(statuses):
        print("At least one load test reported errors. See the raw JSON and CSV files.", file=sys.stderr)
    return int(any(statuses))


if __name__ == "__main__":
    raise SystemExit(main())
