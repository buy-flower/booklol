# Booklol screencast

**Target runtime** 7 minutes 35 seconds. Read the English narration while following the Chinese screen cues. Read the measured values shown on screen.

Before recording, restore the demo fixtures with `01_schema.sql` and `02_seed.sql` in `booklol` and start Flask. Prepare the catalog, [ER diagram](../../db/db/图/ER-Chen.png), `output/results/m/index.tsv`, and the [experiment dashboard](http://127.0.0.1:5000/benchmarks) in separate tabs. Run the S and M experiments ahead of time if the saved outputs are missing. Keep database credentials outside the recording frame.

## 0:00–0:30 · Application and data model

*画面*　打开 Booklol 首页，展示书架与馆藏概览。切到 ER 图，依次指向 `works`、`editions`、`copies`。

“Booklol helps a small bookstore lend and sell books from one inventory. The demo has 60 English-language works, 76 editions and 292 barcoded copies. The database separates a work, an ISBN-level edition and a physical copy. A paperback and a hardcover can share one work, and each copy keeps its own barcode and status. Flask connects the browser to the MySQL database.”

## 0:30–1:05 · Catalog and SQL joins

*画面*　身份选择 `Alice`。选择 `Science Fiction`、`可借阅` 和 `评分较高`，应用筛选。搜索 `The Dispossessed`，进入详情，指向作者、版本号和副本列表。

“I’m acting as Alice using the local demo selector. I can filter by category and current availability and sort by reader rating. Here is The Dispossessed by Ursula K. Le Guin. The catalog draws author names from the work–author relationship. The detail page joins editions to physical copies, and the availability badges come from the latest committed copy statuses.”

## 1:05–1:45 · Borrow, renew, and return

*画面*　借阅 `The Dispossessed` 的 `CP-0008`。在个人页点击「续借 30 天」，展示应还日延后，再归还同一副本。

“Flask locks the work and copy before checking availability. The transaction creates a loan and updates the copy. I can extend the due date by 30 days if the loan is current, has fewer than two renewals, and nobody else is waiting. Returning this copy closes the loan and releases the copy because its queue is empty.”

## 1:45–2:45 · Shopping bag and receipt

*画面*　打开 `Designing Data-Intensive Applications`，把 `CP-0011` 加入购物袋。打开 `Clean Code`，把 `CP-0018` 加入购物袋。在「购物袋」核对两条条码和 ¥187.00 合计，点击「模拟结账」，展示一张订单中的两条成交单价。若重录，先恢复演示种子数据。

“The bag holds these two physical copies for Alice’s session. At checkout, the server locks each work and copy in a consistent order, and checks that every copy is still for sale. One transaction records the order, saves the price of each copy, and marks both copies sold. If a copy becomes unavailable, the whole checkout fails and Alice can remove the unavailable item. The receipt opens from Alice’s account and keeps the prices from the moment of sale.”

## 2:45–3:10 · Reservations and reviews

*画面*　返回 `Clean Code` 详情，展示加入预约后的排位。个人页可取消预约。若时间充足，在作品页展示「读者书评」的评分与编辑入口。

“Clean Code has no borrowable copies, so Alice can join its work-level queue and cancel from her account. When an eligible copy becomes available, the transaction can lend it to the queue head. A reader can also save one review per work.”

## 3:10–4:20 · Staff records and database checks

*画面*　切换店员身份 `shop_clerk`，展示工作台的库存与成交额。在「业务记录」选「销售流水」、日期「今天」、状态「已支付」，用 `Alice` 查询刚才的订单。打开订单核对两条条码，返回流水展示「导出本页 CSV」。再切到逾期名单查找 `CP-0001`。终端提前准备下方 SQL 和约束测试汇总。

```sql
SELECT m.username, c.barcode, l.loan_date, l.due_date, l.renew_count, l.return_date, c.status
FROM loans l JOIN members m USING (member_id) JOIN copies c USING (copy_id)
WHERE m.username = 'alice' AND c.barcode = 'CP-0008'
ORDER BY l.loan_id DESC;
```

“Staff can register and edit inventory and filter circulation or sales by date, status and keyword. The sales ledger shows Alice’s order with two copies and lets me export the current page. The overdue list shows open loans with past due dates. The SQL result shows Alice’s earlier renewal and return. A generated column holds the copy ID while its loan is open, and a unique index prevents a second open loan. Here are the database constraint results.”

## 4:20–4:55 · Matched index experiment

*画面*　打开 `output/results/m/index.tsv`。先指符合条件的借阅数量，再比较两组 `EXPLAIN ANALYZE` 的 access path、actual rows 和时间。

“The overdue filter is also our index experiment. Both statements request the same four columns with the same conditions and reference date. The comparison query uses `IGNORE INDEX` for the overdue index, so we can compare access paths on the same data. Follow the actual row counts at the scan and filter steps, then the reported execution time. The index combines return date and due date so the engine can locate overdue open records by range.”

## 4:55–6:20 · Concurrent pressure test

*画面*　打开「数据库实验」，切换 S 与 M，再比较「只读」与「读写混合」。指向 1、16 和 32 并发的吞吐量和 p95、实测错误以及「下载负载 CSV」。打开原始 `load.json` 指出 `integrity_before` 和 `integrity_after`。需要现场短跑时，在独立实验库运行下方命令。

```powershell
$env:MYSQL_PWD = $env:BOOKLOL_DB_PASSWORD
python db/db/09_load_test.py --host $env:BOOKLOL_DB_HOST --port $env:BOOKLOL_DB_PORT --user $env:BOOKLOL_DB_USER --database booklol_bench_s --workers 1,4 --duration 1 --warmup 0.5 --repeats 1 --output output/demo/load_preview.json
```

“The dashboard reads the recorded MySQL results. Each worker owns a connection. The read-only workload requests copy availability and order history. The mixed workload adds a committed borrow-and-return transaction. Each condition was warmed up and measured repeatedly. The dashboard shows median successful operations per second and the median of the runs’ p95 latencies. Compare these values as concurrency rises. The errors are shown separately, and the raw output includes before-and-after consistency checks.”

## 6:20–7:35 · Storage efficiency and close

*画面*　在「数据库实验」查看 M 的存储区和「下载存储 TSV」。读出业务表总量、二级索引占比、归一化与宽表的 MiB 和节省百分比。切换 S 查看规模影响，并展示对照数据的匹配行检查。

“For storage, we paired exact row counts with InnoDB’s page allocation estimates. The clustered index includes the rows and primary key. The secondary index column shows the additional allocated index space. Next, we compared two fresh catalog representations. The normalized version stores work and edition attributes once. The flat version repeats both sets of attributes in each copy’s row. Both use the same InnoDB row format and only their primary keys. We checked every flattened row against the normalized tables. Here are the measured MiB and bytes per copy for the two designs, and here is the difference in total catalog allocation. These measurements show the cost of secondary indexes and how much repeated catalog metadata costs on our generated dataset.”

*收尾*　录制后确认视频长度在 5–8 分钟内。将视频放入课程允许的文件共享服务，用未登录窗口验证链接可访问，再把视频链接填入最终 PDF。
