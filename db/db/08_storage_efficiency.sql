-- booklol: InnoDB storage measurement (MySQL 8.0.16+)
-- Run after 01_schema.sql and 05_generator.sql in booklol_bench or booklol_bench_<scale>.
-- Finish any benchmark that changes indexes before running this script. Keep the dataset idle.
-- DATA_LENGTH estimates clustered index allocation (including rows and primary key).
-- INDEX_LENGTH estimates secondary index allocation, including indexes used by constraints.
-- These page estimates exclude free tablespace, logs, and other files:
-- https://dev.mysql.com/doc/refman/8.0/en/information-schema-tables-table.html
-- The four _storage_catalog_* tables are scratch copies, removed after the run.
-- Small tables pay minimum page allocations, so savings can vary with scale.

SET NAMES utf8mb4 COLLATE utf8mb4_general_ci;

DROP PROCEDURE IF EXISTS sp_booklol_storage_efficiency;
DELIMITER $$
CREATE PROCEDURE sp_booklol_storage_efficiency()
BEGIN
    DECLARE original_stats_expiry BIGINT UNSIGNED DEFAULT @@session.information_schema_stats_expiry;
    DECLARE works_created BOOLEAN DEFAULT FALSE;
    DECLARE editions_created BOOLEAN DEFAULT FALSE;
    DECLARE copies_created BOOLEAN DEFAULT FALSE;
    DECLARE flat_created BOOLEAN DEFAULT FALSE;
    DECLARE n_works BIGINT UNSIGNED;
    DECLARE n_editions BIGINT UNSIGNED;
    DECLARE n_copies BIGINT UNSIGNED;
    DECLARE n_flat BIGINT UNSIGNED;
    DECLARE mismatched_rows BIGINT UNSIGNED;
    DECLARE normalized_bytes BIGINT UNSIGNED;
    DECLARE flat_bytes BIGINT UNSIGNED;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        IF flat_created THEN DROP TABLE _storage_catalog_flat; END IF;
        IF copies_created THEN DROP TABLE _storage_catalog_copies; END IF;
        IF editions_created THEN DROP TABLE _storage_catalog_editions; END IF;
        IF works_created THEN DROP TABLE _storage_catalog_works; END IF;
        SET SESSION information_schema_stats_expiry = original_stats_expiry;
        RESIGNAL;
    END;

    IF DATABASE() NOT REGEXP '^booklol_bench(_[[:alnum:]_]+)?$' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Select the booklol_bench experimental database';
    END IF;

    SELECT COUNT(*) INTO n_works FROM works;
    SELECT COUNT(*) INTO n_editions FROM editions;
    SELECT COUNT(*) INTO n_copies FROM copies;
    IF n_works = 0 OR n_editions = 0 OR n_copies = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Populate the experimental catalog with 05_generator.sql';
    END IF;

    -- A per-copy representation can encode the same catalog only if every work
    -- has at least one edition, and every edition has at least one copy.
    IF EXISTS (SELECT 1 FROM works w
               WHERE NOT EXISTS (SELECT 1 FROM editions e WHERE e.work_id = w.work_id))
       OR EXISTS (SELECT 1 FROM editions e
                  WHERE NOT EXISTS (SELECT 1 FROM copies c WHERE c.edition_id = e.edition_id)) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Catalog comparison requires all works and editions to have copies';
    END IF;

    -- A. Footprint of the application schema, excluding generator and benchmark tables.
    SET SESSION information_schema_stats_expiry = 0;
    ANALYZE LOCAL TABLE works, editions, copies, members, authors, work_authors,
        categories, work_categories, loans, reservations, orders, order_items, reviews;

    SELECT VERSION() AS mysql_version, DATABASE() AS experiment_schema,
           @@innodb_page_size AS innodb_page_bytes;

    WITH row_counts AS (
        SELECT 'works' AS table_name, n_works AS exact_rows
        UNION ALL SELECT 'editions', n_editions
        UNION ALL SELECT 'copies', n_copies
        UNION ALL SELECT 'members', COUNT(*) FROM members
        UNION ALL SELECT 'authors', COUNT(*) FROM authors
        UNION ALL SELECT 'work_authors', COUNT(*) FROM work_authors
        UNION ALL SELECT 'categories', COUNT(*) FROM categories
        UNION ALL SELECT 'work_categories', COUNT(*) FROM work_categories
        UNION ALL SELECT 'loans', COUNT(*) FROM loans
        UNION ALL SELECT 'reservations', COUNT(*) FROM reservations
        UNION ALL SELECT 'orders', COUNT(*) FROM orders
        UNION ALL SELECT 'order_items', COUNT(*) FROM order_items
        UNION ALL SELECT 'reviews', COUNT(*) FROM reviews
    ), measured_tables AS (
        SELECT c.table_name, c.exact_rows, t.DATA_LENGTH AS clustered_bytes,
               t.INDEX_LENGTH AS secondary_bytes
        FROM row_counts c
        JOIN information_schema.TABLES t
          ON t.TABLE_SCHEMA = DATABASE() AND t.TABLE_NAME = c.table_name
    ), totals AS (
        SELECT table_name, exact_rows, clustered_bytes, secondary_bytes, 0 AS total_row
        FROM measured_tables
        UNION ALL
        SELECT 'ALL_13_BUSINESS_TABLES', SUM(exact_rows), SUM(clustered_bytes), SUM(secondary_bytes), 1
        FROM measured_tables
    )
    SELECT table_name, exact_rows, clustered_bytes, secondary_bytes,
           clustered_bytes + secondary_bytes AS total_bytes,
           ROUND((clustered_bytes + secondary_bytes) / 1048576, 3) AS total_mib,
           ROUND((clustered_bytes + secondary_bytes) / NULLIF(exact_rows, 0), 2) AS bytes_per_row,
           ROUND(100 * secondary_bytes / NULLIF(clustered_bytes + secondary_bytes, 0), 2) AS secondary_pct
    FROM totals
    ORDER BY total_row, total_bytes DESC, table_name;

    -- B. Isolate the effect of storing shared metadata once. Both representations
    -- use InnoDB DYNAMIC and only primary keys. The comparison covers catalog
    -- attributes in works/editions/copies; author/category links are unchanged.
    CREATE TABLE _storage_catalog_works LIKE works;
    SET works_created = TRUE;
    ALTER TABLE _storage_catalog_works ROW_FORMAT = DYNAMIC,
        DROP INDEX idx_works_title;

    CREATE TABLE _storage_catalog_editions LIKE editions;
    SET editions_created = TRUE;
    ALTER TABLE _storage_catalog_editions ROW_FORMAT = DYNAMIC,
        DROP INDEX uq_editions_isbn, DROP INDEX idx_editions_work;

    CREATE TABLE _storage_catalog_copies LIKE copies;
    SET copies_created = TRUE;
    ALTER TABLE _storage_catalog_copies ROW_FORMAT = DYNAMIC,
        DROP INDEX uq_copies_barcode, DROP INDEX idx_copies_edition_status;

    CREATE TABLE _storage_catalog_flat LIKE _storage_catalog_copies;
    SET flat_created = TRUE;
    ALTER TABLE _storage_catalog_flat
        ADD COLUMN work_id BIGINT NOT NULL,
        ADD COLUMN isbn VARCHAR(17) NOT NULL,
        ADD COLUMN publisher VARCHAR(120) NULL,
        ADD COLUMN publish_date DATE NULL,
        ADD COLUMN list_price DECIMAL(10,2) NOT NULL,
        ADD COLUMN format VARCHAR(10) NOT NULL,
        ADD COLUMN cover_url VARCHAR(500) NULL,
        ADD COLUMN title VARCHAR(300) NOT NULL,
        ADD COLUMN description TEXT NULL,
        ADD COLUMN language VARCHAR(10) NOT NULL,
        ADD COLUMN first_publish_year INT NULL,
        ADD COLUMN created_at DATETIME NOT NULL;

    IF EXISTS (SELECT 1 FROM information_schema.STATISTICS
               WHERE TABLE_SCHEMA = DATABASE()
                 AND TABLE_NAME IN ('_storage_catalog_works', '_storage_catalog_editions',
                                    '_storage_catalog_copies', '_storage_catalog_flat')
                 AND INDEX_NAME <> 'PRIMARY') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Catalog comparison requires primary-key-only scratch tables';
    END IF;

    INSERT INTO _storage_catalog_works SELECT * FROM works ORDER BY work_id;
    INSERT INTO _storage_catalog_editions SELECT * FROM editions ORDER BY edition_id;
    INSERT INTO _storage_catalog_copies SELECT * FROM copies ORDER BY copy_id;
    INSERT INTO _storage_catalog_flat
        (copy_id, edition_id, barcode, copy_condition, status, acquired_at, note,
         work_id, isbn, publisher, publish_date, list_price, format, cover_url,
         title, description, language, first_publish_year, created_at)
    SELECT c.copy_id, c.edition_id, c.barcode, c.copy_condition, c.status, c.acquired_at, c.note,
           e.work_id, e.isbn, e.publisher, e.publish_date, e.list_price, e.format, e.cover_url,
           w.title, w.description, w.language, w.first_publish_year, w.created_at
    FROM _storage_catalog_copies c
    JOIN _storage_catalog_editions e ON e.edition_id = c.edition_id
    JOIN _storage_catalog_works w ON w.work_id = e.work_id
    ORDER BY c.copy_id;

    -- Verify one flat row per copy and byte-equivalent text (including NULLs).
    SELECT COUNT(*) INTO n_flat FROM _storage_catalog_flat;
    SELECT COUNT(*) INTO mismatched_rows
    FROM _storage_catalog_flat f
    LEFT JOIN _storage_catalog_copies c ON c.copy_id = f.copy_id
    LEFT JOIN _storage_catalog_editions e ON e.edition_id = c.edition_id
    LEFT JOIN _storage_catalog_works w ON w.work_id = e.work_id
    WHERE NOT (
        f.edition_id <=> c.edition_id AND f.work_id <=> w.work_id
        AND CAST(f.barcode AS BINARY) <=> CAST(c.barcode AS BINARY)
        AND CAST(f.copy_condition AS BINARY) <=> CAST(c.copy_condition AS BINARY)
        AND CAST(f.status AS BINARY) <=> CAST(c.status AS BINARY)
        AND f.acquired_at <=> c.acquired_at AND CAST(f.note AS BINARY) <=> CAST(c.note AS BINARY)
        AND CAST(f.isbn AS BINARY) <=> CAST(e.isbn AS BINARY)
        AND CAST(f.publisher AS BINARY) <=> CAST(e.publisher AS BINARY)
        AND f.publish_date <=> e.publish_date AND f.list_price <=> e.list_price
        AND CAST(f.format AS BINARY) <=> CAST(e.format AS BINARY)
        AND CAST(f.cover_url AS BINARY) <=> CAST(e.cover_url AS BINARY)
        AND CAST(f.title AS BINARY) <=> CAST(w.title AS BINARY)
        AND CAST(f.description AS BINARY) <=> CAST(w.description AS BINARY)
        AND CAST(f.language AS BINARY) <=> CAST(w.language AS BINARY)
        AND f.first_publish_year <=> w.first_publish_year AND f.created_at <=> w.created_at
    );

    IF n_flat <> n_copies OR mismatched_rows <> 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Flattened catalog failed data equivalence validation';
    END IF;

    ANALYZE LOCAL TABLE _storage_catalog_works, _storage_catalog_editions,
        _storage_catalog_copies, _storage_catalog_flat;

    SELECT SUM(DATA_LENGTH) INTO normalized_bytes
    FROM information_schema.TABLES
    WHERE TABLE_SCHEMA = DATABASE()
      AND TABLE_NAME IN ('_storage_catalog_works', '_storage_catalog_editions', '_storage_catalog_copies');

    SELECT DATA_LENGTH INTO flat_bytes
    FROM information_schema.TABLES
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '_storage_catalog_flat';

    SELECT n_works AS covered_works, n_editions AS covered_editions,
           n_copies AS normalized_copies, n_flat AS flat_copies, mismatched_rows AS mismatched_copy_rows,
           normalized_bytes, flat_bytes,
           ROUND(normalized_bytes / 1048576, 3) AS normalized_mib,
           ROUND(flat_bytes / 1048576, 3) AS flat_mib,
           ROUND(normalized_bytes / n_copies, 2) AS normalized_bytes_per_copy,
           ROUND(flat_bytes / n_copies, 2) AS flat_bytes_per_copy,
           ROUND(100 * (1 - normalized_bytes / NULLIF(flat_bytes, 0)), 2) AS normalization_savings_pct;

    DROP TABLE _storage_catalog_flat, _storage_catalog_copies, _storage_catalog_editions, _storage_catalog_works;
    SET SESSION information_schema_stats_expiry = original_stats_expiry;
END$$
DELIMITER ;

CALL sp_booklol_storage_efficiency();
DROP PROCEDURE sp_booklol_storage_efficiency;
