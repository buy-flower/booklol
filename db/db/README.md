# Booklol 数据库

数据库使用 MySQL 8.0.16+、InnoDB 和 `utf8mb4_general_ci`。索引对照脚本的 `EXPLAIN ANALYZE` 需要 MySQL 8.0.18+。从[项目 README](../../README.md)可以找到应用启动、实验命令与结果路径。

| 文件 | 用途 |
| --- | --- |
| `01_schema.sql` | 创建 13 张业务表及约束。会重建目标库中的业务表。 |
| `02_seed.sql`、`03_constraint_tests.sql`、`04_queries.sql` | 加载 `booklol` 演示数据，验证 12 项约束，执行 8 个业务查询。 |
| `05_generator.sql` | 重建 `booklol_bench` 或 `booklol_bench_*` 的合成数据。默认 S，可在同一连接先执行 `SET @scale = 'M'` 或 `SET @scale = 'L'`。 |
| `06_benchmark.sql` | 对同一个逾期借阅查询比较使用索引和忽略索引的实际执行计划。 |
| `07_health_check.sql` | 检查 14 项业务一致性规则。 |
| `08_storage_efficiency.sql` | 测量数据及二级索引占用，并对照等价的三层目录与单张扁平表。 |
| `09_load_test.py` | 在独立实验库中执行真实多连接读压力和混合读写压力。 |
| `图/` | 原有概念 ER 图、关系模型、模块图、流程图和截图。 |

作品、版本、实体副本分别存放在 `works`、`editions`、`copies`。副本是借阅和销售的库存单位，版本保存定价与封面 URL。生成列和唯一索引约束同一副本最多一条未结借阅、同一读者对同一作品最多一条等待预约。评价使用作品与会员的复合唯一键。应用事务维护副本状态和订单金额，查询按应还日计算逾期天数。
