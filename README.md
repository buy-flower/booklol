# Booklol

Booklol is a database application for a small bookstore that lends and sells physical books. Readers browse an illustrated catalog, borrow, renew and return copies, manage reservations and reviews, and check out multiple sellable copies from a shopping bag. Clerks manage inventory and inspect circulation and sales records. This Track 1 course project uses a server-rendered Flask interface and MySQL/InnoDB for the relational schema, constraints, and transactions.

Booklol 面向兼营借阅与销售的小型书店。演示库使用英文馆藏，包含 60 部作品、10 个分类、76 个版本和 292 本实体副本。压力测试与存储实验使用独立的合成数据。

To share a browser preview with teammates, send [Booklol-Team-Preview.html](output/demo/Booklol-Team-Preview.html) as a file. It opens offline and includes catalog search, book details, reader and clerk examples, and the measured benchmark dashboard. The preview uses a read-only snapshot of the demo seed. The live app below supports checkout, circulation, and inventory updates.

## Run the local demo

Use Python 3.10+, a running MySQL 8 server (8.0.18+ for the query-plan experiment), and the `mysql` command-line client. Run the following PowerShell commands from the repository root. Update `$mysqlCli` if `mysql` is outside `PATH`, and update the connection settings to match your local server.

```powershell
python -m pip install -r app/requirements.txt

$mysqlCli = 'mysql'
$mysqlOptions = @('--no-defaults', '--protocol=TCP', '--host=127.0.0.1', '--port=3306', '--user=root', '--password', '--default-character-set=utf8mb4')
& $mysqlCli @mysqlOptions -e 'CREATE DATABASE IF NOT EXISTS booklol CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci'
& $mysqlCli @mysqlOptions -e 'source db/db/01_schema.sql' booklol
& $mysqlCli @mysqlOptions -e 'source db/db/02_seed.sql' booklol
```

Run the schema and seed scripts against a disposable local `booklol` database. `01_schema.sql` recreates the 13 application tables. Rerun these two scripts in order to restore the demo fixtures after recording.

```powershell
$env:BOOKLOL_DB_HOST = '127.0.0.1'
$env:BOOKLOL_DB_PORT = '3306'
$env:BOOKLOL_DB_USER = 'root'
$env:BOOKLOL_DB_NAME = 'booklol'
$env:BOOKLOL_DB_PASSWORD = Read-Host 'Local MySQL password (Enter if blank)'
python app/app.py
```

Open [the local catalog](http://127.0.0.1:5000/). The application binds to loopback and supports `BOOKLOL_HTTP_PORT` to change its HTTP port. Use the header selector to act as `alice`, `bob`, `carol`, `dave`, or `shop_clerk`. The selector is for the local seeded demonstration. Checkout records a simulated sale.

The fresh demo seed includes 17 members, 213 loans (29 open and 18 overdue at seed time), 21 reservations (13 waiting), 39 orders with 35 line items, and 86 reviews. Titles and author credits represent real works. Inventory, activity, store prices and identifiers prefixed with `DEMO-ISBN-` are synthetic. The seed SQL lists bibliographic references for selected works and editions.

As Alice, borrow `CP-0008` in *The Dispossessed*, renew it for 30 days in the account view, and return it. Readers may renew twice while the loan is current and no other reader is waiting. *Clean Code* shows reservation and cancellation.

For a multi-copy sale, add `CP-0011` from *Designing Data-Intensive Applications* and `CP-0018` from *Clean Code* to the shopping bag. The bag keeps selected copy IDs in the session. Checkout rechecks every copy under a database lock and commits one order with all item prices and stock changes together. The buyer can reopen the receipt from the account page.

As `shop_clerk`, look up a barcode, register a copy against an existing edition, or edit its condition, notes and eligible status. A newly borrowable copy goes to the first waiting reader when a queue exists. The [activity ledger](http://127.0.0.1:5000/staff/activity) filters loans and sales by date, status and keyword. Staff can see totals across matching records, open individual orders and export the current page as CSV.

### Verify the database

```powershell
& $mysqlCli @mysqlOptions -e 'source db/db/03_constraint_tests.sql' booklol
& $mysqlCli @mysqlOptions -e 'source db/db/07_health_check.sql' booklol
```

The constraint suite should return 12 of 12 checks and `ALL PASS`. The health check reports 14 business consistency checks and a status breakdown. Use [04_queries.sql](db/db/04_queries.sql) to run the catalog, inventory, order, and reporting queries in a MySQL client.

With `BOOKLOL_DB_*` configured and a fresh disposable seed, run the application integration checks. They exercise reader and staff HTTP flows, concurrent inventory updates, and reservation transfer. The test writes `output/results/demo_app.json` and changes the demo data. Restore the seed before recording.

```powershell
python -B scripts/verify_app.py --confirm-demo-data
```

## Reproduce the experiments

Open [Database Experiments](http://127.0.0.1:5000/benchmarks) to switch between the recorded S and M datasets and read-only and mixed workloads. The page shows successful operations per second, p95 latency, and errors by concurrency level, plus clustered and secondary index allocation and the normalized catalog comparison. It reads the saved MySQL results and offers the selected scale’s load CSV and storage TSV for download.

The runner creates or resets dedicated `booklol_bench_*` schemas and writes results under `output/results`. The standard run covers 1,000 and 10,000 works. To generate 100,000 works, add `L` to `--scales`.

```powershell
$env:MYSQL_PWD = $env:BOOKLOL_DB_PASSWORD
python scripts/run_experiments.py --mysql $mysqlCli --host 127.0.0.1 --port 3306 --user root --scales S,M --workers 1,4,8,16,32 --duration 3 --warmup 1 --repeats 3 --output-dir output/results
```

Use `--setup-demo` when you also intend to reset and reseed `booklol`. The runner needs database creation privileges and permission to create and use the experiment tables and routines. Use the generated row counts and recorded runtime configuration when comparing runs.

After an S and M run, regenerate the pressure and storage charts with the plotting script.

```powershell
python -m pip install matplotlib
python scripts/plot_results.py --results output/results
```

Each scale directory contains `dataset.tsv`, `index.tsv`, `load.csv`, `load.json`, `storage.tsv`, and the pre- and post-run health checks. The charts are `output/results/pressure.png` and `output/results/storage.png`.

| Experiment | Method and evidence |
| --- | --- |
| Query efficiency | `06_benchmark.sql` runs `EXPLAIN ANALYZE` for the same overdue-loan query with and without access to `idx_loans_overdue`. Compare the access path, actual rows, and timing. |
| Concurrent pressure | `09_load_test.py` runs read-only and mixed workloads with one pre-established connection per active worker. Compare successful operations per second, p50/p95/p99 latency, and errors across concurrency levels. The mixed workload exercises borrow and return DML in a committed transaction and checks that the test leaves the loan count and test copies consistent. |
| Storage efficiency | `08_storage_efficiency.sql` measures clustered and secondary index page allocation with exact counts for all 13 application tables. It also compares primary-key-only normalized and flattened representations of equivalent catalog data, using the same InnoDB row format. |

InnoDB page allocation is an estimate of clustered and secondary index footprint. The catalog comparison uses the generated fan-out of two editions per work and three copies per edition. The results capture this dataset, server configuration, and workload. [MySQL INFORMATION_SCHEMA reference](https://dev.mysql.com/doc/refman/8.0/en/information-schema-tables-table.html)

## Project structure

| Path | Contents |
| --- | --- |
| [`app/`](app/) | Flask application, Jinja templates, styling, and Python dependencies |
| [`db/db/`](db/db/) | Schema, demo seed, constraint and health checks, example queries, workload generator, experiment code, and source diagrams |
| [`scripts/`](scripts/) | Application integration checks, experiment runner, plotting, and PDF generation |
| [`output/results/`](output/results/) | Raw experiment outputs and measurements |
| [`output/demo/Booklol-demo.md`](output/demo/Booklol-demo.md) | Recording script and live demo cues |
| [`output/pdf/Booklol-report.pdf`](output/pdf/Booklol-report.pdf) | Track 1 report and measured results |

The data model distinguishes a **work**, an ISBN-level **edition**, and a barcoded **copy**. Author and category assignments use junction tables. Generated columns and unique indexes enforce one open loan per copy and one waiting reservation per reader and work. Return and staff inventory transactions share the same queue handoff. They hold the work lock and offer an eligible copy to the earliest waiting reader.

The homepage [bookshop photograph](app/static/images/bookshop-hero.png) was generated with built-in ImageGen. The prompt requested a photorealistic independent bookshop with walnut shelving, clothbound hardbacks, warm window light, and no people or text overlays.

## Prepare the report for submission

Fill `scripts/report_metadata.json` with the real group roster, undergraduate majors, contributions, repository URL, and accessible video URL. Each member entry has `name`, `major`, and `contribution` keys. Use the assigned group identifier in the PDF filename.

```powershell
python -m pip install reportlab
python scripts/build_report.py --output 'output/pdf/XXXX-report.pdf'
```
