-- ---- booklol · 数据体检 (Health Check)       MySQL 8.0.16+ · InnoDB · utf8mb4 ----
--  用途  ：检查数据是否被写坏
--  性质  ：只读（SELECT + 临时表），不改任何数据，可随时执行
--  时机  ：后端每实现完一个写接口（借 / 还 / 续 / 约 / 买）；联调前；演示前
--  输出  ：14 项逐条 PASS/FAIL → 汇总（verdict 应为 ALL PASS）→ 状态分布观察项
--  FAIL  ：见文件末尾对照表，②⑤⑨ 最常见，均指向后端事务缺步骤
-- ----------------------------------------------------------------------

SET NAMES utf8mb4 COLLATE utf8mb4_general_ci;

DROP TEMPORARY TABLE IF EXISTS health_check;
CREATE TEMPORARY TABLE health_check (
    item VARCHAR(120) NOT NULL COMMENT '检查项',
    bad  BIGINT       NOT NULL COMMENT '问题行数'
) ENGINE=InnoDB;

-- ---- 一、硬校验：14 项，全部应为 0 ----

-- 1. 业务规则①：同一副本最多一条未结借阅
INSERT INTO health_check VALUES ('① 同一副本有多条未结借阅',
    (SELECT COUNT(*) FROM (SELECT copy_id FROM loans
                           WHERE return_date IS NULL
                           GROUP BY copy_id HAVING COUNT(*) > 1) t));

-- 2. 业务规则③：有未结借阅，但副本状态不是"已借"
INSERT INTO health_check VALUES ('② 有未结借阅但状态不是 on_loan',
    (SELECT COUNT(*) FROM copies c
     WHERE c.status <> 'on_loan'
       AND EXISTS (SELECT 1 FROM loans l
                   WHERE l.copy_id = c.copy_id AND l.return_date IS NULL)));

-- 3. 业务规则③：状态是"已借"，但没有任何未结借阅
INSERT INTO health_check VALUES ('③ 状态是 on_loan 但无未结借阅',
    (SELECT COUNT(*) FROM copies c
     WHERE c.status = 'on_loan'
       AND NOT EXISTS (SELECT 1 FROM loans l
                       WHERE l.copy_id = c.copy_id AND l.return_date IS NULL)));

-- 4. 业务规则③：已售出的副本不可能还在借出中
INSERT INTO health_check VALUES ('④ 已售出(sold)的副本仍有未结借阅',
    (SELECT COUNT(*) FROM copies c
     WHERE c.status = 'sold'
       AND EXISTS (SELECT 1 FROM loans l
                   WHERE l.copy_id = c.copy_id AND l.return_date IS NULL)));

-- 5. 业务规则②：订单总额必须等于明细之和
INSERT INTO health_check VALUES ('⑤ 订单总额 ≠ Σ 明细',
    (SELECT COUNT(*) FROM orders o
     LEFT JOIN (SELECT order_id, SUM(unit_price) AS s
                FROM order_items GROUP BY order_id) i ON i.order_id = o.order_id
     WHERE o.total_amount <> COALESCE(i.s, 0)));

-- 6. 已支付订单必须有明细（后端漏插明细的典型症状）
INSERT INTO health_check VALUES ('⑥ 已支付订单没有明细',
    (SELECT COUNT(*) FROM orders o
     WHERE o.status = 'paid'
       AND NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)));

-- 7. 业务规则④：一人对一作品最多一条"等待中"预约
INSERT INTO health_check VALUES ('⑦ 一人对一作品有多条等待预约',
    (SELECT COUNT(*) FROM (SELECT work_id, member_id FROM reservations
                           WHERE status = 'waiting'
                           GROUP BY work_id, member_id HAVING COUNT(*) > 1) t));

-- 8. 业务规则⑤：一人对一作品最多一条评价
INSERT INTO health_check VALUES ('⑧ 一人对一作品有多条评价',
    (SELECT COUNT(*) FROM (SELECT work_id, member_id FROM reviews
                           GROUP BY work_id, member_id HAVING COUNT(*) > 1) t));

-- 9. 卖出去的副本，状态必须是"已售"（后端漏改状态的典型症状）
INSERT INTO health_check VALUES ('⑨ 订单明细里的副本状态不是 sold',
    (SELECT COUNT(*) FROM order_items i
     JOIN copies c ON c.copy_id = i.copy_id
     WHERE c.status <> 'sold'));

-- 10. 状态是"已售"的副本，必须能追到一条明细（反向检查）
INSERT INTO health_check VALUES ('⑩ 状态是 sold 但找不到订单明细',
    (SELECT COUNT(*) FROM copies c
     WHERE c.status = 'sold'
       AND NOT EXISTS (SELECT 1 FROM order_items i WHERE i.copy_id = c.copy_id)));

-- 11. 归还日不能早于借出日
INSERT INTO health_check VALUES ('⑪ 归还日早于借出日',
    (SELECT COUNT(*) FROM loans
     WHERE return_date IS NOT NULL AND return_date < loan_date));

-- 12. 应还日必须晚于借出日
INSERT INTO health_check VALUES ('⑫ 应还日不晚于借出日',
    (SELECT COUNT(*) FROM loans WHERE due_date <= loan_date));

-- 13. 金额不能为负
INSERT INTO health_check VALUES ('⑬ 存在负数金额',
    (SELECT COUNT(*) FROM (
        SELECT list_price AS v FROM editions  WHERE list_price   < 0
        UNION ALL
        SELECT total_amount FROM orders       WHERE total_amount < 0
        UNION ALL
        SELECT unit_price  FROM order_items   WHERE unit_price   < 0
     ) t));

-- 14. 状态取值必须在合法集合内（CHECK 已保证，这里复查是否有绕过）
INSERT INTO health_check VALUES ('⑭ 存在非法副本状态值',
    (SELECT COUNT(*) FROM copies
     WHERE status NOT IN ('available','for_sale','on_loan','sold','lost')));

-- ---- 二、结果：逐项 PASS / FAIL ----
SELECT item                                AS 检查项,
       bad                                 AS 问题行数,
       CASE WHEN bad = 0 THEN 'PASS' ELSE 'FAIL' END AS 结论
FROM health_check;

-- ---- 三、汇总：应为 checks=14 / failed=0 / ALL PASS ----
SELECT COUNT(*)                            AS checks,
       SUM(bad > 0)                        AS failed,
       CASE WHEN SUM(bad > 0) = 0 THEN 'ALL PASS' ELSE 'HAS FAILURE' END AS verdict
FROM health_check;

-- ---- 四、观察项（不是错误，是"当前数据长什么样"） ----
SELECT '副本状态' AS 项目, status AS 取值, COUNT(*) AS 数量
FROM copies GROUP BY status
UNION ALL
SELECT '订单状态', status, COUNT(*) FROM orders GROUP BY status
UNION ALL
SELECT '预约状态', status, COUNT(*) FROM reservations GROUP BY status
UNION ALL
SELECT '借阅', IF(return_date IS NULL, '未结', '已还'), COUNT(*) FROM loans
GROUP BY IF(return_date IS NULL, '未结', '已还')
UNION ALL
SELECT '逾期', '未结且已过期', COUNT(*) FROM loans
WHERE return_date IS NULL AND due_date < CURDATE()
UNION ALL
SELECT '规模', 'works', COUNT(*) FROM works
UNION ALL
SELECT '规模', 'copies', COUNT(*) FROM copies
UNION ALL
SELECT '规模', 'members', COUNT(*) FROM members;

DROP TEMPORARY TABLE IF EXISTS health_check;

-- ---- FAIL 对照表 ----
--  ② 有未结借阅但状态不是 on_loan   → 借书事务漏改 copies.status
--  ⑤ 订单总额 ≠ Σ 明细             → 业务规则②失守：结账事务未回填 total_amount
--  ⑥ 已支付订单无明细              → 结账事务步骤顺序错，或明细被删
--  ⑨ 明细里的副本不是 sold         → 结账事务漏改副本状态
--  ①③④⑦⑧⑩                        → 绕过唯一索引 / 状态机被绕过 / 手工改数
--  ⑪⑫⑬⑭                            → CHECK 被绕过（服务端 < 8.0.16？）
--  最常 FAIL 的是 ②⑤⑨，均为后端事务少写一步，对照交付文档 §6.4 的事务步骤检查。
