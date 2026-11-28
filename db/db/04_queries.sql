-- ---- booklol · 8 个 meaningful queries         MySQL 8.0.16+ · InnoDB · utf8mb4 ----
-- ----------------------------------------------------------------------

SET NAMES utf8mb4 COLLATE utf8mb4_general_ci;

-- 查询参数（改这里就能换场景，不用改 SQL）
SET @kw     = 'The Left Hand of Darkness';  -- Q1 搜索关键词
SET @cat    = 'Computing'; -- Q2 分类
SET @pmin   = 0;           -- Q2 价格下限
SET @pmax   = 100;         -- Q2 价格上限
SET @work   = 1;           -- Q3 作品 id（1 = The Left Hand of Darkness）
SET @me     = 'alice';     -- Q5 我的订单
SET @minrev = 2;           -- Q8 至少几条评价才统计


-- Q1  搜书：关键词匹配书名 / 简介 / 作者，带评分与价格
-- 场景：首页搜索框｜考点：多表 join + 模糊匹配 + 聚合（W4）｜落点：§5 示例查询｜索引：idx_works_title（只对前缀有效！见 §6）
SELECT w.work_id,
       w.title,
       w.language,
       w.first_publish_year,
       GROUP_CONCAT(DISTINCT a.name ORDER BY a.name SEPARATOR ' / ') AS authors,
       ROUND(AVG(r.rating), 2)      AS avg_rating,
       COUNT(DISTINCT r.review_id)  AS review_cnt,
       MIN(e.list_price)            AS min_price,
       MIN(e.cover_url)             AS cover_url     -- 多个版本时取任意一张（NULL 会被忽略）
FROM works w
LEFT JOIN work_authors wa ON wa.work_id = w.work_id
LEFT JOIN authors      a  ON a.author_id = wa.author_id
LEFT JOIN editions     e  ON e.work_id  = w.work_id
LEFT JOIN reviews      r  ON r.work_id  = w.work_id
WHERE w.title       LIKE CONCAT('%', @kw, '%')
   OR w.description LIKE CONCAT('%', @kw, '%')
   OR EXISTS (SELECT 1
              FROM work_authors wa2
              JOIN authors a2 ON a2.author_id = wa2.author_id
              WHERE wa2.work_id = w.work_id
                AND a2.name LIKE CONCAT('%', @kw, '%'))
GROUP BY w.work_id, w.title, w.language, w.first_publish_year
ORDER BY w.first_publish_year DESC
LIMIT 20;

-- 初始化后示例：The Left Hand of Darkness｜Ursula K. Le Guin｜avg_rating=4.50｜review_cnt=2｜min_price=35.00
-- 注：authors 用 DISTINCT 是因为 join 到 editions / reviews 会把作者行翻倍；
--     GROUP_CONCAT(DISTINCT x ORDER BY y) 中 ORDER BY 只能引用 DISTINCT 的表达式，故按 a.name 排序。


-- Q2  筛选：分类 + 价格区间 + 有可借或可售副本
-- 场景：分类页筛选器    考点：多条件 + EXISTS 半连接    落点：§5 / §6
-- 索引：idx_work_categories_cat + idx_copies_edition_status
SELECT w.work_id,
       w.title,
       MIN(e.list_price)      AS min_price,
       COUNT(DISTINCT e.edition_id) AS edition_cnt
FROM works w
JOIN work_categories wc ON wc.work_id = w.work_id
JOIN categories      ct ON ct.category_id = wc.category_id
JOIN editions        e  ON e.work_id = w.work_id
WHERE ct.name = @cat
  AND e.list_price BETWEEN @pmin AND @pmax
  AND EXISTS (SELECT 1
              FROM copies c
              WHERE c.edition_id = e.edition_id
                AND c.status IN ('available','for_sale'))
GROUP BY w.work_id, w.title
ORDER BY min_price;

-- 初始化后示例：Clean Code（59.00）与 Structure and Interpretation of Computer Programs（79.00）均符合条件。
-- Designing Data-Intensive Applications 属于 Computing，定价 128 超出 @pmax=100。
-- 说明：EXISTS 是"半连接"——只判断"存在满足条件的副本"，不会把副本行乘进结果。
--       若改用 JOIN copies，一本书有 2 个在库副本就会重复出现 2 行。


-- Q3  某作品当前在库副本（两种写法对照 + 一致性校验）
-- 场景：书目详情页查看可借副本｜考点：反连接 / 冗余列｜落点：§5 示例查询

-- ---- 写法 A（快路径）：直接读 copies.status 这个冗余列 ----
SELECT c.copy_id, c.barcode, c.copy_condition, c.status,
       e.isbn, e.list_price
FROM copies c
JOIN editions e ON e.edition_id = c.edition_id
WHERE e.work_id = @work
  AND c.status = 'available';

-- ---- 写法 B（"纯"写法）：从借阅记录反连接推出来 ----
SELECT c.copy_id, c.barcode
FROM copies c
JOIN editions e ON e.edition_id = c.edition_id
WHERE e.work_id = @work
  AND NOT EXISTS (SELECT 1 FROM loans l
                  WHERE l.copy_id = c.copy_id AND l.return_date IS NULL);

-- ---- 一致性校验：副本的借出状态与未结借阅一致 ----
-- 不变量：有未结借阅 ⇔ copies.status = 'on_loan'
-- 预期：0 行。若有行，说明冗余列和借阅记录脱节了 —— 这是最严重的一类数据错误。
SELECT c.copy_id, c.barcode, c.status,
       IF(COALESCE(l.open_cnt, 0) > 0, '有未结借阅', '无未结借阅') AS loan_state,
       '状态与借阅记录不一致' AS problem
FROM copies c
LEFT JOIN (SELECT copy_id, COUNT(*) AS open_cnt
           FROM loans WHERE return_date IS NULL
           GROUP BY copy_id) l ON l.copy_id = c.copy_id
WHERE (COALESCE(l.open_cnt, 0) > 0 AND c.status <> 'on_loan')
   OR (COALESCE(l.open_cnt, 0) = 0 AND c.status  = 'on_loan');

-- 初始化后，The Left Hand of Darkness 有两本可借。写法 A 返回 CP-0002 和 CP-0003。
-- 写法 B 查找没有未结借阅的副本，因此也返回可售的 CP-0004。一致性校验应返回 0 行。


-- Q4  预约队列：某作品谁在排、排第几、等了多久
-- 场景：书目详情页排队列表    考点：窗口函数 ROW_NUMBER    落点：§5
-- 索引：idx_reservations_queue (work_id, reserved_at)
SELECT w.title,
       ROW_NUMBER() OVER (PARTITION BY r.work_id ORDER BY r.reserved_at) AS queue_pos,
       m.display_name,
       r.reserved_at,
       TIMESTAMPDIFF(HOUR, r.reserved_at, NOW()) AS waiting_hours
FROM reservations r
JOIN works   w ON w.work_id   = r.work_id
JOIN members m ON m.member_id = r.member_id
WHERE r.status = 'waiting'
ORDER BY w.title, queue_pos;

-- 初始化后有 13 条等待预约。The Left Hand of Darkness 的队列中 Dave 第 1、Bob 第 2，The Hobbit 中 Carol 第 1。
-- 说明：ROW_NUMBER 是窗口函数（MySQL 8.0 起支持）。若用 5.7 得自己写变量模拟，
--       这也是本项目要求 MySQL ≥ 8.0 的原因之一。


-- Q5  我的订单：历史订单 + 件数 + 明细合计（顺带验证业务规则②）
-- 场景："我的订单"页｜考点：join + 聚合 + GROUP BY（W4）+ 事务不变量（W12）｜落点：§5 示例查询｜索引：idx_orders_member (member_id, created_at)
SELECT o.order_id,
       o.status,
       o.created_at,
       o.total_amount,
       COUNT(oi.copy_id)  AS item_cnt,
       SUM(oi.unit_price) AS items_sum,
       IF(COALESCE(SUM(oi.unit_price), 0) = o.total_amount, '一致', '不一致') AS total_check
FROM orders o
JOIN members m ON m.member_id = o.member_id
LEFT JOIN order_items oi ON oi.order_id = o.order_id
WHERE m.username = @me
GROUP BY o.order_id, o.status, o.created_at, o.total_amount
ORDER BY o.created_at DESC;

-- 预期：@me='alice' → 1 行：已支付，2 件，total_amount = 118.00 = items_sum，total_check='一致'
-- 说明：total_check 这一列就是业务规则②的在线体检 —— 每次看订单列表都在验证"总额 = Σ 明细"。
--       这也演示了为什么 total_amount 是"冗余但值得"的：列表页不必每次都去聚合明细。


-- Q6  逾期名单（店员）
-- 场景：店员首页待办｜考点：派生条件 + 日期运算 + 多表 join｜落点：§5 + §6 实验主角 + 视频演示
-- 索引：idx_loans_overdue (return_date, due_date)
SELECT m.display_name,
       m.email,
       w.title,
       e.isbn,
       c.barcode,
       l.loan_date,
       l.due_date,
       DATEDIFF(CURDATE(), l.due_date)               AS overdue_days
FROM loans l
JOIN copies   c ON c.copy_id   = l.copy_id
JOIN editions e ON e.edition_id = c.edition_id
JOIN works    w ON w.work_id   = e.work_id
JOIN members  m ON m.member_id = l.member_id
WHERE l.return_date IS NULL
  AND l.due_date < CURDATE()
ORDER BY overdue_days DESC;

-- 播种当天应有 18 条逾期记录，其中 Alice 借的 The Left Hand of Darkness（CP-0001）逾期 10 天。
-- 说明：overdue_days 对应 ER 图上的派生属性，由 due_date 和查询日期实时计算。


-- Q7  借阅 TopN：近 30 天哪几本书最抢手
-- 场景：店员"热门榜"｜考点：区间过滤 + 聚合 + 排序 + LIMIT（W4）｜落点：§5 示例查询｜索引：idx_loans_loan_date
SELECT w.work_id,
       w.title,
       COUNT(*) AS borrow_cnt
FROM loans l
JOIN copies   c ON c.copy_id   = l.copy_id
JOIN editions e ON e.edition_id = c.edition_id
JOIN works    w ON w.work_id   = e.work_id
WHERE l.loan_date >= DATE_SUB(CURDATE(), INTERVAL 30 DAY)
GROUP BY w.work_id, w.title
ORDER BY borrow_cnt DESC, w.title
LIMIT 10;

-- 播种当天，A Wizard of Earthsea 有两次近 30 天借出（CP-0005 和 CP-0007）。
-- 近期借阅榜还包含扩展演示记录，最终只返回借阅次数靠前的 10 部作品。


-- Q8  分类平均分：只统计评价数达标的分类
-- 场景：分类页"口碑榜"｜考点：多表 join + 聚合 + HAVING（W4）｜落点：§5 示例查询｜索引：uq_reviews_work_member
SELECT ct.name                     AS category,
       COUNT(DISTINCT w.work_id)   AS works_with_reviews,
       COUNT(*)                    AS review_cnt,
       ROUND(AVG(r.rating), 2)     AS avg_rating
FROM reviews r
JOIN works           w  ON w.work_id  = r.work_id
JOIN work_categories wc ON wc.work_id = w.work_id
JOIN categories      ct ON ct.category_id = wc.category_id
GROUP BY ct.name
HAVING review_cnt >= @minrev
ORDER BY avg_rating DESC, review_cnt DESC;

-- 说明：HAVING 是"分组后筛选"，依赖 COUNT 结果故不能放 WHERE；MySQL 允许 HAVING 引用 SELECT 别名。
-- The Hobbit 同属 Fantasy 与 Young Readers，它的每条评价在两个分类中各计一次。


-- ---- §6 执行计划演示 ----
--  ① 看执行计划：EXPLAIN <查询>，关注 type / key / rows 三列。
--     type：ALL 全表扫 / range 范围扫 / ref 等值 / eq_ref 唯一等值；key 为 NULL 表示未用索引。
--  ② 06_benchmark.sql 在独立实验库比较同一逾期查询的 EXPLAIN ANALYZE 执行计划。
--     对照语句通过 IGNORE INDEX 跳过 idx_loans_overdue，保留索引定义和相同数据。
--  ③ 比较前缀与中缀匹配的计划：
--       EXPLAIN SELECT work_id FROM works WHERE title LIKE 'The Left Hand%';
--       EXPLAIN SELECT work_id FROM works WHERE title LIKE '%The Left Hand%';
--     B-tree 能为前缀构造索引范围。中缀开头的通配符无法构造同类范围，仍可能全扫覆盖索引。
