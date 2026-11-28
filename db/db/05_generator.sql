-- ---- booklol · 数据生成器 (Data Generator)   MySQL 8.0.16+ · InnoDB · utf8mb4 ----
--  ⚠ 仅在独立实验库运行，勿污染演示库 booklol。
--  前置  ：booklol_bench 库已执行 01_schema.sql
--  规模  ：同一连接先 SET @scale = 'S' / 'M' / 'L'，默认 S；分别生成 1 千 / 1 万 / 10 万作品。
--  校验  ：脚本末尾自动校验三条不变量（副本状态与未结借阅一致、无重复未结借阅、
--         订单总额 = Σ 明细），输出须为 0 / 0 / 0，否则性能数据无效。
--  手法  ：数字表 tally 当行源 + INSERT ... SELECT 批量插入（逐行循环造 120 万条需数十分钟）；
--         tally 以自乘翻倍生成（1 → 2 → 4 … → 2^20）。
-- ----------------------------------------------------------------------

SET NAMES utf8mb4 COLLATE utf8mb4_general_ci;

DROP PROCEDURE IF EXISTS sp_generate_benchmark;
DELIMITER $$
CREATE PROCEDURE sp_generate_benchmark(IN requested_scale VARCHAR(8))
BEGIN
DECLARE tally_width INT DEFAULT 1;
DECLARE tally_target INT;
DECLARE original_fk_checks BOOL DEFAULT @@SESSION.foreign_key_checks;
DECLARE EXIT HANDLER FOR SQLEXCEPTION
BEGIN
    SET SESSION FOREIGN_KEY_CHECKS = original_fk_checks;
    RESIGNAL;
END;

IF DATABASE() <> 'booklol_bench' AND LEFT(DATABASE(), 14) <> 'booklol_bench_' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Select a dedicated booklol_bench or booklol_bench_* schema';
END IF;
IF requested_scale NOT IN ('S', 'M', 'L') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Choose scale S, M or L';
END IF;

-- ---- 1. 规模配置表（改这张表就能调各种比例） ----
CREATE TABLE IF NOT EXISTS gen_config (
    scale              VARCHAR(2)  PRIMARY KEY,
    n_works            INT NOT NULL COMMENT '作品数',
    n_members          INT NOT NULL COMMENT '会员数',
    editions_per_work  INT NOT NULL COMMENT '每作品版本数',
    copies_per_edition INT NOT NULL COMMENT '每版本副本数',
    loans_per_copy     INT NOT NULL COMMENT '每副本历史借阅条数',
    n_orders           INT NOT NULL COMMENT '订单数',
    n_reservations     INT NOT NULL COMMENT '预约数',
    review_mod         INT NOT NULL COMMENT '每隔多少作品产生一条评价',
    open_loan_mod      INT NOT NULL COMMENT '每隔多少副本产生一条未结借阅'
) ENGINE=InnoDB COMMENT='造数规模配置';

INSERT IGNORE INTO gen_config VALUES
    ('S',   1000,   1000, 2, 3, 2,    500,   200, 37, 10),
    ('M',  10000,  10000, 2, 3, 2,   5000,  2000, 37, 10),
    ('L', 100000, 100000, 2, 3, 2,  50000, 20000, 37, 10);

SELECT n_works, n_members, editions_per_work, copies_per_edition,
       loans_per_copy, n_orders, n_reservations, review_mod
INTO @n_works, @n_members, @epw, @cpe, @lpc, @n_orders, @n_res, @rmod
FROM gen_config WHERE scale = requested_scale;

SELECT open_loan_mod INTO @olmod FROM gen_config WHERE scale = requested_scale;

SELECT requested_scale AS 规模, @n_works AS 作品, @n_members AS 会员,
       @n_works * @epw AS 版本, @n_works * @epw * @cpe AS 副本,
       @n_works * @epw * @cpe * @lpc AS 预计借阅;


-- ---- 2. 清空旧数据（倒序，先关外键检查） ----
SET FOREIGN_KEY_CHECKS = 0;
TRUNCATE TABLE reviews;
TRUNCATE TABLE order_items;
TRUNCATE TABLE orders;
TRUNCATE TABLE reservations;
TRUNCATE TABLE loans;
TRUNCATE TABLE work_categories;
TRUNCATE TABLE work_authors;
TRUNCATE TABLE categories;
TRUNCATE TABLE authors;
TRUNCATE TABLE copies;
TRUNCATE TABLE editions;
TRUNCATE TABLE works;
TRUNCATE TABLE members;
SET SESSION FOREIGN_KEY_CHECKS = original_fk_checks;

-- ---- 3. 造数助手：数字表 tally（用"自乘翻倍"快速生成 1..N） ----
CREATE TABLE IF NOT EXISTS tally (n INT PRIMARY KEY) ENGINE=InnoDB COMMENT='数字表：当行源用';

SET tally_target = GREATEST(@n_works, @n_members, @n_orders, @n_res);
TRUNCATE TABLE tally;
INSERT INTO tally (n) VALUES (1);
WHILE tally_width < tally_target DO
    INSERT INTO tally (n) SELECT n + tally_width FROM tally;
    SET tally_width = tally_width * 2;
END WHILE;
DELETE FROM tally WHERE n > tally_target;
SELECT COUNT(*) AS tally_行数 FROM tally;


-- ---- 4. 参考数据：作者 / 分类 / 作品 / 版本 / 会员 ----
INSERT INTO authors (name, birth_year)
SELECT CONCAT('作者', LPAD(n, 7, '0')), 1900 + (n % 100)
FROM tally WHERE n <= (@n_works DIV 3) + 1;

INSERT INTO categories (name)
SELECT CONCAT('分类', LPAD(n, 3, '0'))
FROM tally WHERE n <= 40;

INSERT INTO works (title, description, language, first_publish_year)
SELECT CONCAT('作品-', LPAD(n, 7, '0')),
       CONCAT('第 ', n, ' 部作品的简介文本，用于验证关键词搜索与全文检索。'),
       ELT(1 + (n % 3), 'zh', 'en', 'other'),
       1900 + (n % 120)
FROM tally WHERE n <= @n_works;

-- 每作品 1~2 个作者（合著）：第二作者只给每 5 部作品加，验证 author_order
INSERT IGNORE INTO work_authors (work_id, author_id, author_order)
SELECT w.work_id, 1 + (w.work_id % ((@n_works DIV 3) + 1)), 1 FROM works w;

INSERT IGNORE INTO work_authors (work_id, author_id, author_order)
SELECT w.work_id, 1 + ((w.work_id * 3 + 7) % ((@n_works DIV 3) + 1)), 2
FROM works w WHERE w.work_id % 5 = 0;

-- 每作品 1~2 个分类
INSERT IGNORE INTO work_categories (work_id, category_id)
SELECT w.work_id, 1 + (w.work_id % 40) FROM works w;

INSERT IGNORE INTO work_categories (work_id, category_id)
SELECT w.work_id, 1 + ((w.work_id * 7 + 3) % 40) FROM works w WHERE w.work_id % 3 = 0;

-- 版本：每作品 @epw 个，ISBN 用 work_id 拼出来保证唯一
INSERT INTO editions (work_id, isbn, publisher, publish_date, list_price, format)
SELECT w.work_id,
       CONCAT('978', LPAD(w.work_id * 10 + k.n, 10, '0')),
       CONCAT('出版社', LPAD(1 + (w.work_id % 50), 2, '0')),
       DATE_ADD(DATE '2000-01-01', INTERVAL (w.work_id * 3 % 9000) DAY),
       ROUND(15 + (w.work_id % 200) + 0.90, 2),
       IF(k.n = 1, 'paperback', 'hardcover')
FROM works w
JOIN tally k ON k.n <= @epw
ORDER BY w.work_id, k.n;

-- 会员：每 50 个里 1 个是店员
INSERT INTO members (username, password_hash, email, display_name, role, joined_at)
SELECT CONCAT('user_', LPAD(n, 8, '0')),
       REPEAT('x', 60),
       CONCAT('user', n, '@example.com'),
       CONCAT('读者', LPAD(n, 6, '0')),
       IF(n % 50 = 0, 'clerk', 'reader'),
       DATE_SUB(CURDATE(), INTERVAL (n % 1000) DAY)
FROM tally WHERE n <= @n_members;


-- ---- 5. 副本：每版本 @cpe 本；状态先给 available，再分出 for_sale / lost ----
INSERT INTO copies (edition_id, barcode, copy_condition, status, acquired_at)
SELECT e.edition_id,
       CONCAT('BC', LPAD(e.edition_id * 10 + k.n, 14, '0')),
       ELT(1 + ((e.edition_id + k.n) % 3), 'new', 'good', 'fair'),
       'available',
       DATE_SUB(CURDATE(), INTERVAL (e.edition_id % 900) DAY)
FROM editions e
JOIN tally k ON k.n <= @cpe
ORDER BY e.edition_id, k.n;

-- 每 7 本里 1 本转"可售"（留着后面被卖掉）
UPDATE copies SET status = 'for_sale' WHERE status = 'available' AND copy_id % 7 = 0;
-- 极少数标成"遗失"
UPDATE copies SET status = 'lost'     WHERE status = 'available' AND copy_id % 997 = 0;

SELECT status AS 副本状态, COUNT(*) AS 数量 FROM copies GROUP BY status ORDER BY 数量 DESC;


-- ---- 6. 借阅：历史借阅（已还，占绝大多数）+ 未结借阅（每 @olmod 本一条） ----

-- 6.1 历史借阅（return_date 非空 → 不参与业务规则①判重，同一副本可有多条）
INSERT INTO loans (copy_id, member_id, loan_date, due_date, return_date, renew_count)
SELECT x.copy_id,
       x.member_id,
       x.loan_date,
       DATE_ADD(x.loan_date, INTERVAL 30 DAY),                 -- 应还 = 借出 + 30 天
       DATE_ADD(x.loan_date, INTERVAL x.keep_days DAY),        -- 实际归还（早于今天）
       x.renew
FROM (
    SELECT c.copy_id,
           1 + ((c.copy_id * 7 + t.n * 13) % @n_members)                        AS member_id,
           DATE_SUB(CURDATE(), INTERVAL (40 + ((c.copy_id * 3 + t.n * 17) % 700)) DAY) AS loan_date,
           5 + ((c.copy_id + t.n * 7) % 25)                                     AS keep_days,
           (c.copy_id + t.n) % 3                                                AS renew
    FROM copies c
    JOIN tally t ON t.n <= @lpc
    WHERE c.status <> 'sold'                                     -- 已售副本不再有借阅历史
) x;

-- 6.2 未结借阅：只从"可借"副本里每隔 @olmod 本挑一本 → 每副本最多一条（业务规则①）
--     loan_date 取 1~60 天前，应还 = 借出 + 30 天 ⇒ 借出超过 30 天的自然就是"逾期"
INSERT INTO loans (copy_id, member_id, loan_date, due_date, return_date, renew_count)
SELECT x.copy_id,
       x.member_id,
       x.loan_date,
       DATE_ADD(x.loan_date, INTERVAL 30 DAY),
       NULL,
       0
FROM (
    SELECT c.copy_id,
           1 + ((c.copy_id * 11) % @n_members)                      AS member_id,
           DATE_SUB(CURDATE(), INTERVAL (1 + (c.copy_id % 60)) DAY) AS loan_date
    FROM copies c
    WHERE c.status = 'available'
      AND c.copy_id % @olmod = 0
) x;

-- 6.3 同步副本状态：有未结借阅的副本 → on_loan（业务规则③）
UPDATE copies
SET status = 'on_loan'
WHERE status = 'available'
  AND copy_id IN (SELECT copy_id FROM loans WHERE return_date IS NULL);


-- ---- 7. 预约（业务规则④：一人对一作品最多一条等待） ----
INSERT IGNORE INTO reservations (work_id, member_id, reserved_at, status)
SELECT w.work_id,
       1 + ((w.work_id * 13) % @n_members),
       DATE_SUB(NOW(), INTERVAL (w.work_id % 720) HOUR),
       'waiting'
FROM works w
-- 每隔 (@n_works DIV @n_res) 部作品挑 1 部 ⇒ 总数正好约等于配置里的 @n_res
WHERE w.work_id % GREATEST(1, @n_works DIV @n_res) = 0;

-- 再造一小批"已转借"的历史预约（不参与业务规则④判重）
INSERT INTO reservations (work_id, member_id, reserved_at, status)
SELECT w.work_id, 1 + ((w.work_id * 29) % @n_members),
       DATE_SUB(NOW(), INTERVAL (1000 + (w.work_id % 5000)) HOUR), 'converted'
FROM works w
WHERE w.work_id % 97 = 0;


-- ---- 8. 订单：把"可售"副本卖出去（业务规则②：总额 = Σ 明细） ----
-- 8.1 建订单（status 先给 paid，total_amount 稍后回填）
--     会员分配用 (t.n - 1) % @n_members，确保 1 号会员也有订单（否则 Q5 会返回 0 行）
INSERT INTO orders (member_id, status, total_amount, created_at, paid_at)
SELECT 1 + ((t.n - 1) % @n_members),
       'paid',
       0.00,
       DATE_SUB(NOW(), INTERVAL (1 + (t.n % 365)) DAY),
       DATE_SUB(NOW(), INTERVAL (1 + (t.n % 365)) DAY)
FROM tally t WHERE t.n <= @n_orders;

-- 8.2 明细：抽取约三分之二的可售副本分给订单，其余保留可售库存。
INSERT INTO order_items (order_id, copy_id, unit_price)
SELECT 1 + (c.copy_id % @n_orders), c.copy_id, e.list_price
FROM copies c
JOIN editions e ON e.edition_id = c.edition_id
WHERE c.status = 'for_sale' AND c.copy_id % 3 <> 0;

-- 8.3 回填订单总额 = Σ 明细（业务规则②）
UPDATE orders o
SET o.total_amount = COALESCE(
        (SELECT SUM(oi.unit_price) FROM order_items oi WHERE oi.order_id = o.order_id), 0);

-- 8.4 没有明细的订单改成"待支付"（此时 paid_at 必须为空，否则违反 ck_orders_paid_at）
UPDATE orders
SET status = 'pending', paid_at = NULL
WHERE order_id NOT IN (SELECT order_id FROM order_items);

-- 8.5 卖出去了的副本 → sold
UPDATE copies
SET status = 'sold'
WHERE copy_id IN (SELECT copy_id FROM order_items);


-- ---- 9. 评价（业务规则⑤：一人对一作品最多一条） ----
INSERT IGNORE INTO reviews (work_id, member_id, rating, comment, created_at)
SELECT w.work_id,
       1 + ((w.work_id * 17) % @n_members),
       1 + ((w.work_id * 7) % 5),
       CONCAT('自动生成的评论 #', w.work_id),
       DATE_SUB(NOW(), INTERVAL (w.work_id % 500) DAY)
FROM works w
WHERE w.work_id % @rmod = 0;


-- ---- 10. 收尾：更新统计信息 + 三条一致性校验 + 行数报告 ----
-- 大批量插入后必须 ANALYZE，否则优化器的行数估计是错的、EXPLAIN 数字不可信
ANALYZE TABLE works, editions, copies, members, authors, categories,
              work_authors, work_categories, loans, reservations,
              orders, order_items, reviews;

-- 校验 1：业务规则③ 副本状态 ⇔ 未结借阅（预期 0）
SELECT '业务规则③ 状态与借阅不一致' AS 检查项, COUNT(*) AS 问题行数
FROM copies c
LEFT JOIN (SELECT copy_id, COUNT(*) AS open_cnt FROM loans
           WHERE return_date IS NULL GROUP BY copy_id) l ON l.copy_id = c.copy_id
WHERE (COALESCE(l.open_cnt, 0) > 0 AND c.status <> 'on_loan')
   OR (COALESCE(l.open_cnt, 0) = 0 AND c.status  = 'on_loan')

UNION ALL
-- 校验 2：业务规则① 同一副本多条未结借阅（预期 0；有唯一索引兜底，理论上不可能）
SELECT '业务规则① 副本有多条未结借阅', COUNT(*) FROM (
    SELECT copy_id FROM loans WHERE return_date IS NULL
    GROUP BY copy_id HAVING COUNT(*) > 1) x

UNION ALL
-- 校验 3：业务规则② 订单总额 ≠ Σ 明细（预期 0）
SELECT '业务规则② 订单总额与明细不符', COUNT(*) FROM orders o
LEFT JOIN (SELECT order_id, SUM(unit_price) AS s FROM order_items
           GROUP BY order_id) i ON i.order_id = o.order_id
WHERE o.total_amount <> COALESCE(i.s, 0);

-- 行数报告（报告 §6 里"实验规模"一栏就填这些数字）
SELECT 'works'         AS 表, COUNT(*) AS 行数 FROM works
UNION ALL SELECT 'editions',        COUNT(*) FROM editions
UNION ALL SELECT 'copies',          COUNT(*) FROM copies
UNION ALL SELECT 'members',         COUNT(*) FROM members
UNION ALL SELECT 'authors',         COUNT(*) FROM authors
UNION ALL SELECT 'categories',      COUNT(*) FROM categories
UNION ALL SELECT 'work_authors',    COUNT(*) FROM work_authors
UNION ALL SELECT 'work_categories', COUNT(*) FROM work_categories
UNION ALL SELECT 'loans 总',        COUNT(*) FROM loans
UNION ALL SELECT 'loans 未结',      COUNT(*) FROM loans WHERE return_date IS NULL
UNION ALL SELECT 'loans 逾期',      COUNT(*) FROM loans
                                    WHERE return_date IS NULL AND due_date < CURDATE()
UNION ALL SELECT 'reservations',    COUNT(*) FROM reservations
UNION ALL SELECT 'orders',          COUNT(*) FROM orders
UNION ALL SELECT 'order_items',     COUNT(*) FROM order_items
UNION ALL SELECT 'reviews',         COUNT(*) FROM reviews;

END$$
DELIMITER ;
CALL sp_generate_benchmark(COALESCE(@scale, 'S'));
DROP PROCEDURE sp_generate_benchmark;
