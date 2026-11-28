-- =====================================================================
--  booklol · 数据库模式 (Schema)          MySQL 8.0.16+ · InnoDB · utf8mb4
-- ---------------------------------------------------------------------
--  用法  ：建库（字符集 utf8mb4 / 排序规则 utf8mb4_general_ci）后执行本文件。
--         Navicat：右键库名 →「运行 SQL 文件」；CLI：mysql -u root -p booklol < 01_schema.sql
--         库、表、连接三者排序规则须一致，否则字符串比较报 1267。
--
--  【版本】MySQL ≥ 8.0.16。CHECK 约束自 8.0.16 起真正生效，5.7 会解析但静默忽略。
--
--  【注意】MySQL 不支持部分唯一索引，业务规则①④改用「虚拟生成列 + 唯一索引」等价实现：
--      open_copy_id = IF(return_date IS NULL, copy_id, NULL)  已还时为 NULL
--      UNIQUE KEY (open_copy_id)                              NULL 之间不冲突
--
--  规则归属
--    ① 同一副本最多一条未结借阅   ④ 一人一作品最多一条等待预约   ⑤ 一人一作品最多一条评价
--       → 数据库约束（本文件）
--    ② 订单总额 = Σ 明细   ③ 副本状态只走合法跳变
--       → 应用层事务（数据库以 CHECK 兜底非法取值）
--
--  约束命名  ck_ 检查 / uq_ 唯一 / fk_ 外键 / idx_ 索引
-- =====================================================================

SET NAMES utf8mb4 COLLATE utf8mb4_general_ci;

-- ---- 开发期重置：按依赖倒序删除（正式环境请勿执行） ----
SET FOREIGN_KEY_CHECKS = 0;
DROP TABLE IF EXISTS reviews, order_items, orders, reservations, loans,
                     work_categories, work_authors, categories, authors,
                     copies, editions, works, members;
SET FOREIGN_KEY_CHECKS = 1;


-- ---- ① 核心：作品 → 版本 → 副本（三层书）+ 会员 ----

CREATE TABLE works (
    work_id            BIGINT       NOT NULL AUTO_INCREMENT,
    title              VARCHAR(300) NOT NULL                COMMENT '书名（作品级）',
    description        TEXT         NULL                    COMMENT '简介；搜索的目标字段',
    language           VARCHAR(10)  NOT NULL DEFAULT 'zh'   COMMENT 'zh 中文 | en 英文 | other 其他',
    first_publish_year INT          NULL                    COMMENT '首次出版年',
    created_at         DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (work_id),
    KEY idx_works_title (title),
    CONSTRAINT ck_works_language CHECK (language IN ('zh','en','other')),
    CONSTRAINT ck_works_year     CHECK (first_publish_year IS NULL
                                        OR first_publish_year BETWEEN 1000 AND 2100)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='作品：跨版本不变的信息（书名、简介、语种）';

CREATE TABLE editions (
    edition_id   BIGINT        NOT NULL AUTO_INCREMENT,
    work_id      BIGINT        NOT NULL                  COMMENT '所属作品',
    isbn         VARCHAR(17)   NOT NULL                  COMMENT '版本唯一标识',
    publisher    VARCHAR(120)  NULL,
    publish_date DATE          NULL,
    list_price   DECIMAL(10,2) NOT NULL                  COMMENT '定价（会变；订单里存成交快照）',
    format       VARCHAR(10)   NOT NULL DEFAULT 'paperback' COMMENT 'paperback 平装 | hardcover 精装',
    cover_url    VARCHAR(500)  NULL                      COMMENT '封面图 URL（外链或本地路径）；NULL 时前端用占位图',
    PRIMARY KEY (edition_id),
    UNIQUE KEY uq_editions_isbn (isbn),
    KEY idx_editions_work (work_id),
    CONSTRAINT fk_editions_work   FOREIGN KEY (work_id) REFERENCES works(work_id),
    CONSTRAINT ck_editions_price  CHECK (list_price >= 0),
    CONSTRAINT ck_editions_format CHECK (format IN ('paperback','hardcover'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='版本：一个 ISBN 一行（出版社、定价、版式）';

CREATE TABLE copies (
    copy_id        BIGINT      NOT NULL AUTO_INCREMENT,
    edition_id     BIGINT      NOT NULL,
    barcode        VARCHAR(32) NOT NULL              COMMENT '实体书条码（唯一）',
    copy_condition VARCHAR(6)  NOT NULL DEFAULT 'good' COMMENT '品相：new 新 | good 良 | fair 可',
    status         VARCHAR(10) NOT NULL DEFAULT 'available'
                   COMMENT 'available 在库可借 | for_sale 在库可售 | on_loan 已借 | sold 已售 | lost 遗失',
    acquired_at    DATE        NOT NULL              COMMENT '入库日',
    note           VARCHAR(200) NULL,
    PRIMARY KEY (copy_id),
    UNIQUE KEY uq_copies_barcode (barcode),
    KEY idx_copies_edition_status (edition_id, status),
    CONSTRAINT fk_copies_edition FOREIGN KEY (edition_id) REFERENCES editions(edition_id),
    CONSTRAINT ck_copies_condition CHECK (copy_condition IN ('new','good','fair')),
    CONSTRAINT ck_copies_status    CHECK (status IN
        ('available','for_sale','on_loan','sold','lost'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='副本：唯一的库存单位，既能借也能卖';

-- 注：字段原名 condition，但 CONDITION 是 MySQL 保留字，必须加反引号才能用 ——
--     为避免团队每次写 SQL 都要记得转义，改名为 copy_condition。

CREATE TABLE members (
    member_id     BIGINT       NOT NULL AUTO_INCREMENT,
    username      VARCHAR(50)  NOT NULL,
    password_hash VARCHAR(128) NOT NULL             COMMENT '只存哈希，绝不存明文',
    email         VARCHAR(120) NULL,
    display_name  VARCHAR(50)  NOT NULL,
    role          VARCHAR(6)   NOT NULL DEFAULT 'reader' COMMENT 'reader 读者 | clerk 店员',
    joined_at     DATE         NOT NULL             COMMENT '注册日',
    PRIMARY KEY (member_id),
    UNIQUE KEY uq_members_username (username),
    UNIQUE KEY uq_members_email (email),
    CONSTRAINT ck_members_role CHECK (role IN ('reader','clerk'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='会员：一张表 + role 字段（刻意不做权限系统）';


-- ---- ② 目录：作者与分类（两张 M:N 连接表） ----

CREATE TABLE authors (
    author_id  BIGINT       NOT NULL AUTO_INCREMENT,
    name       VARCHAR(100) NOT NULL,
    birth_year INT          NULL,
    PRIMARY KEY (author_id),
    CONSTRAINT ck_authors_year CHECK (birth_year IS NULL
                                      OR birth_year BETWEEN 1000 AND 2100)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='作者';

CREATE TABLE work_authors (
    work_id      BIGINT   NOT NULL,
    author_id    BIGINT   NOT NULL,
    author_order SMALLINT NOT NULL DEFAULT 1 COMMENT '署名顺序：1 为第一作者',
    PRIMARY KEY (work_id, author_id),
    KEY idx_work_authors_author (author_id),
    CONSTRAINT fk_work_authors_work   FOREIGN KEY (work_id)   REFERENCES works(work_id),
    CONSTRAINT fk_work_authors_author FOREIGN KEY (author_id) REFERENCES authors(author_id),
    CONSTRAINT ck_work_authors_order  CHECK (author_order >= 1)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='M:N 作品—作者，含署名顺序';

CREATE TABLE categories (
    category_id BIGINT      NOT NULL AUTO_INCREMENT,
    name        VARCHAR(50) NOT NULL,
    PRIMARY KEY (category_id),
    UNIQUE KEY uq_categories_name (name)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='分类（单级，刻意不做分类树）';

CREATE TABLE work_categories (
    work_id     BIGINT NOT NULL,
    category_id BIGINT NOT NULL,
    PRIMARY KEY (work_id, category_id),
    KEY idx_work_categories_cat (category_id),
    CONSTRAINT fk_work_categories_work FOREIGN KEY (work_id)     REFERENCES works(work_id),
    CONSTRAINT fk_work_categories_cat  FOREIGN KEY (category_id) REFERENCES categories(category_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='M:N 作品—分类';


-- ---- ③ 业务：借阅 / 预约 / 订单 / 评价 ----

CREATE TABLE loans (
    loan_id      BIGINT   NOT NULL AUTO_INCREMENT,
    copy_id      BIGINT   NOT NULL,
    member_id    BIGINT   NOT NULL,
    loan_date    DATE     NOT NULL              COMMENT '借出日',
    due_date     DATE     NOT NULL              COMMENT '应还日 = 借出日 + 30 天',
    return_date  DATE     NULL                  COMMENT '归还日；NULL = 未结（全系统关键语义）',
    renew_count  SMALLINT NOT NULL DEFAULT 0    COMMENT '续借次数，上限 2',
    -- ↓↓↓ 业务规则① 的载体：未结时等于 copy_id，已还时为 NULL
    open_copy_id BIGINT GENERATED ALWAYS AS (IF(return_date IS NULL, copy_id, NULL)) VIRTUAL
                 COMMENT '业务规则①：配合唯一索引实现"同一副本最多一条未结借阅"',
    PRIMARY KEY (loan_id),
    UNIQUE KEY uq_loans_one_open_per_copy (open_copy_id),
    KEY idx_loans_member (member_id, return_date),
    KEY idx_loans_loan_date (loan_date),
    KEY idx_loans_overdue (return_date, due_date),
    CONSTRAINT fk_loans_copy   FOREIGN KEY (copy_id)   REFERENCES copies(copy_id),
    CONSTRAINT fk_loans_member FOREIGN KEY (member_id) REFERENCES members(member_id),
    CONSTRAINT ck_loans_period CHECK (due_date > loan_date),
    CONSTRAINT ck_loans_return CHECK (return_date IS NULL OR return_date >= loan_date),
    CONSTRAINT ck_loans_renew  CHECK (renew_count BETWEEN 0 AND 2)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='借阅：return_date IS NULL = 未结';

CREATE TABLE reservations (
    reservation_id    BIGINT      NOT NULL AUTO_INCREMENT,
    work_id           BIGINT      NOT NULL                COMMENT '按作品排队（副本可互换）',
    member_id         BIGINT      NOT NULL,
    reserved_at       DATETIME    NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '排队顺序靠它',
    status            VARCHAR(10) NOT NULL DEFAULT 'waiting'
                      COMMENT 'waiting 等待 | converted 已转借 | cancelled 已取消',
    -- ↓↓↓ 业务规则④ 的载体：只有"等待中"才参与唯一性判断
    waiting_work_id   BIGINT GENERATED ALWAYS AS (IF(status = 'waiting', work_id,   NULL)) VIRTUAL,
    waiting_member_id BIGINT GENERATED ALWAYS AS (IF(status = 'waiting', member_id, NULL)) VIRTUAL,
    PRIMARY KEY (reservation_id),
    UNIQUE KEY uq_reservations_one_waiting (waiting_work_id, waiting_member_id),
    KEY idx_reservations_queue (work_id, reserved_at),
    CONSTRAINT fk_reservations_work   FOREIGN KEY (work_id)   REFERENCES works(work_id),
    CONSTRAINT fk_reservations_member FOREIGN KEY (member_id) REFERENCES members(member_id),
    CONSTRAINT ck_reservations_status CHECK (status IN ('waiting','converted','cancelled'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='预约：按作品排队，还书时转借给队首';

CREATE TABLE orders (
    order_id     BIGINT        NOT NULL AUTO_INCREMENT,
    member_id    BIGINT        NOT NULL,
    status       VARCHAR(10)   NOT NULL DEFAULT 'pending'
                 COMMENT 'pending 待支付 | paid 已支付 | cancelled 已取消',
    total_amount DECIMAL(10,2) NOT NULL DEFAULT 0.00 COMMENT '业务规则②：必须等于 Σ 订单明细',
    created_at   DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP,
    paid_at      DATETIME      NULL,
    PRIMARY KEY (order_id),
    KEY idx_orders_member (member_id, created_at),
    CONSTRAINT fk_orders_member FOREIGN KEY (member_id) REFERENCES members(member_id),
    CONSTRAINT ck_orders_status  CHECK (status IN ('pending','paid','cancelled')),
    CONSTRAINT ck_orders_total   CHECK (total_amount >= 0),
    CONSTRAINT ck_orders_paid_at CHECK (status <> 'paid' OR paid_at IS NOT NULL)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='订单：total_amount = Σ 订单明细';

CREATE TABLE order_items (
    order_id   BIGINT        NOT NULL,
    copy_id    BIGINT        NOT NULL,
    unit_price DECIMAL(10,2) NOT NULL COMMENT '成交单价快照（定价会变，历史订单不能跟着变）',
    PRIMARY KEY (order_id, copy_id),
    KEY idx_order_items_copy (copy_id),
    CONSTRAINT fk_order_items_order FOREIGN KEY (order_id) REFERENCES orders(order_id) ON DELETE CASCADE,
    CONSTRAINT fk_order_items_copy  FOREIGN KEY (copy_id)  REFERENCES copies(copy_id),
    CONSTRAINT ck_order_items_price CHECK (unit_price >= 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='订单明细：unit_price 为成交单价快照';

CREATE TABLE reviews (
    review_id  BIGINT       NOT NULL AUTO_INCREMENT,
    work_id    BIGINT       NOT NULL COMMENT '挂作品，不挂版本',
    member_id  BIGINT       NOT NULL,
    rating     SMALLINT     NOT NULL COMMENT '1–5 星',
    comment    VARCHAR(300) NULL,
    created_at DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (review_id),
    UNIQUE KEY uq_reviews_work_member (work_id, member_id),
    KEY idx_reviews_member (member_id),
    CONSTRAINT fk_reviews_work   FOREIGN KEY (work_id)   REFERENCES works(work_id),
    CONSTRAINT fk_reviews_member FOREIGN KEY (member_id) REFERENCES members(member_id),
    CONSTRAINT ck_reviews_rating CHECK (rating BETWEEN 1 AND 5)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
 COMMENT='评价：挂作品，一人一作品一条';


-- ---- 索引说明 ----
--  业务规则  uq_loans_one_open_per_copy（①）、uq_reservations_one_waiting（④）、uq_reviews_work_member（⑤）
--  查询支撑      idx_works_title（Q1，仅前缀有效，中缀 %kw% 用不上）
--                idx_reservations_queue（Q4）、idx_orders_member（Q5）
--                idx_loans_overdue（Q6；MySQL 无部分索引，故用 return_date+due_date 复合索引）
--                idx_loans_loan_date（Q7）、idx_reviews_work（Q8）、idx_copies_edition_status（Q2/Q3）
--  外键支撑      InnoDB 自动为外键列建索引，单列外键不必手写
--  已知冗余      idx_reviews_work 与 uq_reviews_work_member 左前缀重复（报告 §5 已记录）

-- ---- 下一步 ----
--  02_seed.sql → 03_constraint_tests.sql（12 项） → 04_queries.sql（8 个查询）
