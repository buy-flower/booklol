-- ---- booklol · 约束测试 (Constraint Tests)      MySQL 8.0.16+ · InnoDB · utf8mb4 ----
-- ----------------------------------------------------------------------

SET NAMES utf8mb4 COLLATE utf8mb4_general_ci;

-- ---- 结果记录表（临时表：会话结束自动消失） ----
DROP TEMPORARY TABLE IF EXISTS test_log;
CREATE TEMPORARY TABLE test_log (
    no     INT          NOT NULL,
    name   VARCHAR(120) NOT NULL,
    ok     TINYINT      NOT NULL,   -- 1 = PASS, 0 = FAIL
    detail VARCHAR(200) NOT NULL
) ENGINE=InnoDB;

-- ---- 测试过程：先全部创建（DDL 会隐式提交，所以必须在事务之外） ----
DROP PROCEDURE IF EXISTS t01_open_loan;
DROP PROCEDURE IF EXISTS t02_waiting_reservation;
DROP PROCEDURE IF EXISTS t03_dup_review;
DROP PROCEDURE IF EXISTS t04_bad_status;
DROP PROCEDURE IF EXISTS t05_bad_period;
DROP PROCEDURE IF EXISTS t06_negative_price;
DROP PROCEDURE IF EXISTS t07_bad_rating;
DROP PROCEDURE IF EXISTS t08_paid_without_time;
DROP PROCEDURE IF EXISTS t09_dup_isbn;
DROP PROCEDURE IF EXISTS t10_delete_referenced_copy;
DROP PROCEDURE IF EXISTS t11_renew_over_limit;
DROP PROCEDURE IF EXISTS t12_reborrow_after_return;

DELIMITER $$

-- 测试 1 —— 业务规则①：同一副本最多一条未结借阅
CREATE PROCEDURE t01_open_loan()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO loans (copy_id, member_id, loan_date, due_date)
    SELECT c.copy_id, m.member_id, CURDATE(), DATE_ADD(CURDATE(), INTERVAL 30 DAY)
    FROM copies c, members m
    WHERE c.barcode = 'TEST-CP-0001' AND m.username = 't_reader2';

    INSERT INTO test_log VALUES (1, '业务规则① 同一副本最多一条未结借阅',
        IF(v_code = 1062, 1, 0),
        CASE WHEN v_code = 1062 THEN '第二条未结借阅被拒绝（1062 唯一键冲突）'
             WHEN v_code = 0    THEN '竟然插入成功 —— 业务规则①失守'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 2 —— 业务规则④：一人对一作品最多一条等待预约
CREATE PROCEDURE t02_waiting_reservation()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO reservations (work_id, member_id)
    SELECT w.work_id, m.member_id FROM works w, members m
    WHERE w.title = '测试用书' AND m.username = 't_reader';

    INSERT INTO test_log VALUES (2, '业务规则④ 一人对一作品最多一条等待预约',
        IF(v_code = 1062, 1, 0),
        CASE WHEN v_code = 1062 THEN '第二条等待预约被拒绝（1062 唯一键冲突）'
             WHEN v_code = 0    THEN '竟然插入成功 —— 业务规则④失守'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 3 —— 业务规则⑤：一人对一作品最多一条评价
CREATE PROCEDURE t03_dup_review()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO reviews (work_id, member_id, rating)
    SELECT w.work_id, m.member_id, 4 FROM works w, members m
    WHERE w.title = '测试用书' AND m.username = 't_reader';

    INSERT INTO test_log VALUES (3, '业务规则⑤ 一人对一作品最多一条评价',
        IF(v_code = 1062, 1, 0),
        CASE WHEN v_code = 1062 THEN '第二条评价被拒绝（1062 唯一键冲突）'
             WHEN v_code = 0    THEN '竟然插入成功 —— 业务规则⑤失守'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 4 —— 副本状态非法值（业务规则③ 的值域部分）
CREATE PROCEDURE t04_bad_status()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO copies (edition_id, barcode, status, acquired_at)
    SELECT edition_id, 'TEST-CP-0003', 'unknown', CURDATE()
    FROM editions WHERE isbn = 'TEST-ISBN-0001';

    INSERT INTO test_log VALUES (4, '副本状态值域：只允许 5 种合法取值',
        IF(v_code = 3819, 1, 0),
        CASE WHEN v_code = 3819 THEN '非法状态被拒绝（3819 CHECK 违规）'
             WHEN v_code = 0    THEN '非法状态竟然插入成功（MySQL < 8.0.16？）'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 5 —— 借期不合法：应还日必须晚于借出日
CREATE PROCEDURE t05_bad_period()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE v_rows INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO loans (copy_id, member_id, loan_date, due_date)
    SELECT c.copy_id, m.member_id, CURDATE(), CURDATE()
    FROM copies c, members m
    WHERE c.barcode = 'TEST-CP-0002' AND m.username = 't_reader';
    SET v_rows = ROW_COUNT();   -- 区分"插入 0 行（夹具缺失）"与"真的插进去了"

    INSERT INTO test_log VALUES (5, '借期：due_date 必须晚于 loan_date',
        IF(v_code = 3819, 1, 0),
        CASE WHEN v_code = 3819 THEN '借期不合法被拒绝（3819 CHECK 违规）'
             WHEN v_code = 0 AND v_rows = 0 THEN '测试无效：插入 0 行（夹具副本 TEST-CP-0002 不存在？）'
             WHEN v_code = 0    THEN 'due_date = loan_date 竟然插入成功'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 6 —— 金额不能为负
CREATE PROCEDURE t06_negative_price()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO editions (work_id, isbn, list_price)
    SELECT work_id, 'TEST-ISBN-0002', -1.00 FROM works WHERE title = '测试用书';

    INSERT INTO test_log VALUES (6, '金额：list_price 不能为负（用 DECIMAL 而非 FLOAT）',
        IF(v_code = 3819, 1, 0),
        CASE WHEN v_code = 3819 THEN '负数定价被拒绝（3819 CHECK 违规）'
             WHEN v_code = 0    THEN '负数定价竟然插入成功'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 7 —— 评分越界（6 分）
CREATE PROCEDURE t07_bad_rating()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO reviews (work_id, member_id, rating)
    SELECT w.work_id, m.member_id, 6 FROM works w, members m
    WHERE w.title = '测试用书' AND m.username = 't_reader2';

    INSERT INTO test_log VALUES (7, '评分值域：1–5',
        IF(v_code = 3819, 1, 0),
        CASE WHEN v_code = 3819 THEN '越界评分被拒绝（3819 CHECK 违规）'
             WHEN v_code = 0    THEN '评分 6 竟然插入成功'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 8 —— 订单状态与支付时间自相矛盾
CREATE PROCEDURE t08_paid_without_time()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO orders (member_id, status, total_amount, paid_at)
    SELECT member_id, 'paid', 10.00, NULL FROM members WHERE username = 't_reader2';

    INSERT INTO test_log VALUES (8, '订单：状态为已支付时 paid_at 不能为空',
        IF(v_code = 3819, 1, 0),
        CASE WHEN v_code = 3819 THEN '矛盾订单被拒绝（3819 CHECK 违规）'
             WHEN v_code = 0    THEN '状态=已支付但 paid_at 为空，竟然插入成功'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 9 —— ISBN 重复
CREATE PROCEDURE t09_dup_isbn()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    INSERT INTO editions (work_id, isbn, list_price)
    SELECT work_id, 'TEST-ISBN-0001', 60.00 FROM works WHERE title = '测试用书';

    INSERT INTO test_log VALUES (9, '版本：ISBN 全局唯一',
        IF(v_code = 1062, 1, 0),
        CASE WHEN v_code = 1062 THEN '重复 ISBN 被拒绝（1062 唯一键冲突）'
             WHEN v_code = 0    THEN '重复 ISBN 竟然插入成功'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 10 —— 删除仍有借阅历史的副本（外键保护）
CREATE PROCEDURE t10_delete_referenced_copy()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    DELETE FROM copies WHERE barcode = 'TEST-CP-0001';

    INSERT INTO test_log VALUES (10, '副本：有借阅历史时不允许删除（保住历史）',
        IF(v_code = 1451, 1, 0),
        CASE WHEN v_code = 1451 THEN '被外键拦住（1451 外键阻止删除）'
             WHEN v_code = 0    THEN '删除了有借阅记录的副本 —— 历史数据被破坏'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 11 —— 续借次数越界
CREATE PROCEDURE t11_renew_over_limit()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    UPDATE loans SET renew_count = 3
    WHERE copy_id = (SELECT copy_id FROM copies WHERE barcode = 'TEST-CP-0001')
      AND return_date IS NULL;

    INSERT INTO test_log VALUES (11, '续借：次数上限 2',
        IF(v_code = 3819, 1, 0),
        CASE WHEN v_code = 3819 THEN '越界续借次数被拒绝（3819 CHECK 违规）'
             WHEN v_code = 0    THEN '续借 3 次竟然通过'
             ELSE CONCAT('被拒但原因异常，错误号 ', v_code) END);
END$$

-- 测试 12（负向对照）—— 归还之后，同一副本必须可以再次借出
-- 这条是防"约束写过头"：未结唯一只能管住"未结"的记录
CREATE PROCEDURE t12_reborrow_after_return()
BEGIN
    DECLARE v_code INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_code = MYSQL_ERRNO;

    UPDATE loans SET return_date = CURDATE()
    WHERE copy_id = (SELECT copy_id FROM copies WHERE barcode = 'TEST-CP-0001')
      AND return_date IS NULL;
    UPDATE copies SET status = 'available' WHERE barcode = 'TEST-CP-0001';

    INSERT INTO loans (copy_id, member_id, loan_date, due_date)
    SELECT c.copy_id, m.member_id, CURDATE(), DATE_ADD(CURDATE(), INTERVAL 30 DAY)
    FROM copies c, members m
    WHERE c.barcode = 'TEST-CP-0001' AND m.username = 't_reader2';

    INSERT INTO test_log VALUES (12, '负向对照：归还后同一副本可再次借出',
        IF(v_code = 0, 1, 0),
        CASE WHEN v_code = 0    THEN '归还后成功再借出 —— 未结唯一只约束未结记录'
             ELSE CONCAT('归还后仍被拒（约束写过头了），错误号 ', v_code) END);
END$$

DELIMITER ;

-- ---- 正式开跑：夹具 + 12 个测试（全部在事务内，最后回滚） ----
START TRANSACTION;

-- ---- 夹具：一本测试用书 + 一条未结借阅 + 一条等待预约 + 一条评价 + 一张已支付订单 ----
INSERT INTO works (title, language) VALUES ('测试用书', 'zh');

INSERT INTO editions (work_id, isbn, list_price)
SELECT work_id, 'TEST-ISBN-0001', 50.00 FROM works WHERE title = '测试用书';

INSERT INTO copies (edition_id, barcode, acquired_at)
SELECT edition_id, 'TEST-CP-0001', CURDATE()
FROM editions WHERE isbn = 'TEST-ISBN-0001';

-- 第二本副本：不挂借阅。测试 5 需要一个"存在且无未结借阅"的副本来验证 ck_loans_period；
-- 若用 TEST-CP-0001，会先撞业务规则①的唯一索引（1062），报错原因就不是 3819。
INSERT INTO copies (edition_id, barcode, acquired_at)
SELECT edition_id, 'TEST-CP-0002', CURDATE()
FROM editions WHERE isbn = 'TEST-ISBN-0001';

INSERT INTO members (username, password_hash, display_name, role, joined_at) VALUES
    ('t_reader',  'x', '测试读者',   'reader', CURDATE()),
    ('t_reader2', 'x', '测试读者二', 'reader', CURDATE());

INSERT INTO loans (copy_id, member_id, loan_date, due_date)
SELECT c.copy_id, m.member_id,
       DATE_SUB(CURDATE(), INTERVAL 10 DAY), DATE_ADD(CURDATE(), INTERVAL 20 DAY)
FROM copies c, members m
WHERE c.barcode = 'TEST-CP-0001' AND m.username = 't_reader';

UPDATE copies SET status = 'on_loan' WHERE barcode = 'TEST-CP-0001';

INSERT INTO reservations (work_id, member_id)
SELECT w.work_id, m.member_id FROM works w, members m
WHERE w.title = '测试用书' AND m.username = 't_reader';

INSERT INTO reviews (work_id, member_id, rating)
SELECT w.work_id, m.member_id, 5 FROM works w, members m
WHERE w.title = '测试用书' AND m.username = 't_reader';

INSERT INTO orders (member_id, status, total_amount, paid_at)
SELECT member_id, 'paid', 50.00, NOW() FROM members WHERE username = 't_reader';

-- ---- 夹具自检 ----
-- 夹具缺失会导致后续 INSERT ... SELECT 插入 0 行 → 不报错 → 测试误判"约束没生效"。
-- 本行须显示"已存在 5 / 应为 5 / OK"。
SELECT '夹具自检' AS 检查项, SUM(v) AS 已存在, 5 AS 应为,
       IF(SUM(v) = 5, 'OK', '夹具缺失！后面的测试会失效') AS 结论
FROM (
    SELECT (SELECT COUNT(*) FROM copies  WHERE barcode  = 'TEST-CP-0001') AS v
    UNION ALL SELECT (SELECT COUNT(*) FROM copies  WHERE barcode  = 'TEST-CP-0002')
    UNION ALL SELECT (SELECT COUNT(*) FROM works   WHERE title    = '测试用书')
    UNION ALL SELECT (SELECT COUNT(*) FROM members WHERE username = 't_reader')
    UNION ALL SELECT (SELECT COUNT(*) FROM members WHERE username = 't_reader2')
) x;

-- ---- 跑测试 ----
CALL t01_open_loan();
CALL t02_waiting_reservation();
CALL t03_dup_review();
CALL t04_bad_status();
CALL t05_bad_period();
CALL t06_negative_price();
CALL t07_bad_rating();
CALL t08_paid_without_time();
CALL t09_dup_isbn();
CALL t10_delete_referenced_copy();
CALL t11_renew_over_limit();
CALL t12_reborrow_after_return();

-- ---- 结果汇总 ----
SELECT no,
       IF(ok = 1, 'PASS', 'FAIL') AS result,
       name,
       detail
FROM test_log
ORDER BY no;

SELECT SUM(ok) AS passed,
       COUNT(*) AS total,
       IF(SUM(ok) = COUNT(*), 'ALL PASS', 'HAS FAILURE') AS verdict
FROM test_log;

ROLLBACK;

-- 临时表与存储过程不参与事务，手动清理（下次运行会重建）
DROP TEMPORARY TABLE IF EXISTS test_log;
DROP PROCEDURE IF EXISTS t01_open_loan;
DROP PROCEDURE IF EXISTS t02_waiting_reservation;
DROP PROCEDURE IF EXISTS t03_dup_review;
DROP PROCEDURE IF EXISTS t04_bad_status;
DROP PROCEDURE IF EXISTS t05_bad_period;
DROP PROCEDURE IF EXISTS t06_negative_price;
DROP PROCEDURE IF EXISTS t07_bad_rating;
DROP PROCEDURE IF EXISTS t08_paid_without_time;
DROP PROCEDURE IF EXISTS t09_dup_isbn;
DROP PROCEDURE IF EXISTS t10_delete_referenced_copy;
DROP PROCEDURE IF EXISTS t11_renew_over_limit;
DROP PROCEDURE IF EXISTS t12_reborrow_after_return;

-- 事务已回滚，数据库保持原样。预期：12 / 12 PASS。
-- 若有 FAIL，说明该约束未真正生效，须修复后在报告 §6 中如实记录。
