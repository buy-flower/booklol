-- booklol: matched access-path experiment for the overdue-loan predicate.
-- Run after 05_generator.sql. EXPLAIN ANALYZE needs MySQL 8.0.18 or later.
-- Both statements read the same rows and columns. IGNORE INDEX applies only
-- to the comparison statement and leaves schema and integrity indexes intact.
SET NAMES utf8mb4 COLLATE utf8mb4_general_ci;
SET @as_of = CURDATE();

SELECT 'overdue_population' AS experiment, @as_of AS as_of_date,
       COUNT(*) AS loans, SUM(return_date IS NULL AND due_date < @as_of) AS qualifying_rows
FROM loans;

SELECT 'indexed_plan' AS experiment;
EXPLAIN ANALYZE
SELECT loan_id, copy_id, member_id, due_date
FROM loans
WHERE return_date IS NULL AND due_date < @as_of;

SELECT 'plan_without_overdue_index' AS experiment;
EXPLAIN ANALYZE
SELECT loan_id, copy_id, member_id, due_date
FROM loans IGNORE INDEX (idx_loans_overdue)
WHERE return_date IS NULL AND due_date < @as_of;
