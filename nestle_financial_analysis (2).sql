/* =====================================================================
   PROJECT   : Nestle India - Financial Analysis (FY2025 vs FY2026)
   AUTHOR    : Lavina Chanchalani
   DATABASE  : MySQL 8.0
   SOURCE    : nestle_income_statement_clean.csv (consolidated income statement)
   UNITS     : INR million, except EPS (INR per share)
   -----------------------------------------------------------------
   CONTENTS
     1. Setup         - database and table
     2. Load          - import the CSV
     3. Validation    - row counts, duplicates, nulls, reconciliation
     4. Views         - reusable YoY and key-metric views
     5. Analysis      - queries that answer the business questions
   -----------------------------------------------------------------
   HOW TO RE-RUN : run the whole script top to bottom. It rebuilds the
   table, so it is safe to run again without creating duplicate data.
   ===================================================================== */


/* =====================================================================
   1. SETUP
   ===================================================================== */

CREATE DATABASE IF NOT EXISTS nestle_analytics;
USE nestle_analytics;

-- Drop views first because they depend on the table
DROP VIEW  IF EXISTS v_key_metrics;
DROP VIEW  IF EXISTS v_income_statement_yoy;
DROP TABLE IF EXISTS nestle_financials;

CREATE TABLE nestle_financials (
    id              INT            NOT NULL AUTO_INCREMENT,
    line_order      SMALLINT       NOT NULL COMMENT 'Position of the line in the statement',
    statement_type  VARCHAR(30)    NOT NULL,
    line_item       VARCHAR(150)   NOT NULL,
    line_type       ENUM('item', 'subtotal', 'memo') NOT NULL,
    source_ref      VARCHAR(15)    NULL     COMMENT 'Reference code from the statement layout',
    fiscal_year     SMALLINT       NOT NULL,
    amount          DECIMAL(15, 2) NOT NULL,
    unit            VARCHAR(20)    NOT NULL,
    PRIMARY KEY (id),
    -- Blocks duplicate imports: one row per line item, statement and year
    UNIQUE KEY uq_statement_line_year (statement_type, line_item, fiscal_year)
);


/* =====================================================================
   2. LOAD DATA
   Change the file path to where the CSV is saved on your computer.
   If MySQL blocks this command, enable local_infile:
       SET GLOBAL local_infile = 1;
   ===================================================================== */

LOAD DATA LOCAL INFILE 'C:/path/to/nestle_income_statement_clean.csv'
INTO TABLE nestle_financials
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\n'
IGNORE 1 LINES
(line_order, statement_type, line_item, line_type, @source_ref, fiscal_year, amount, unit)
SET source_ref = NULLIF(TRIM(@source_ref), '');


/* =====================================================================
   3. DATA VALIDATION
   ===================================================================== */

-- 3.1 Row count per fiscal year (expected: 32 rows in each year)
SELECT
    fiscal_year,
    COUNT(*) AS total_records
FROM nestle_financials
GROUP BY fiscal_year
ORDER BY fiscal_year;

-- 3.2 Duplicate check (expected: no rows returned)
SELECT
    statement_type,
    line_item,
    fiscal_year,
    COUNT(*) AS duplicate_count
FROM nestle_financials
GROUP BY statement_type, line_item, fiscal_year
HAVING COUNT(*) > 1;

-- 3.3 Missing values check (expected: all zeros)
SELECT
    SUM(line_item   IS NULL) AS missing_line_items,
    SUM(fiscal_year IS NULL) AS missing_years,
    SUM(amount      IS NULL) AS missing_amounts
FROM nestle_financials;

-- 3.4 Reconciliation: do subtotals equal the sum of their parts?
--     Each check compares a reported total with a recalculated one.
--     Any difference above 0.05 is flagged as FAIL.
WITH pivoted AS (
    SELECT
        fiscal_year,
        MAX(CASE WHEN line_item = 'Sale of products'                      THEN amount END) AS sale_of_products,
        MAX(CASE WHEN line_item = 'Other operating revenue'               THEN amount END) AS other_operating_revenue,
        MAX(CASE WHEN line_item = 'Revenue from operations'               THEN amount END) AS revenue,
        MAX(CASE WHEN line_item = 'Other income'                          THEN amount END) AS other_income,
        MAX(CASE WHEN line_item = 'Total income'                          THEN amount END) AS total_income,
        SUM(CASE WHEN source_ref LIKE 'B(%' AND line_type = 'item'        THEN amount END) AS expense_items_sum,
        MAX(CASE WHEN line_item = 'Total expenses'                        THEN amount END) AS total_expenses,
        MAX(CASE WHEN line_item = 'Profit before tax'                     THEN amount END) AS profit_before_tax,
        MAX(CASE WHEN line_item = 'Current tax'                           THEN amount END) AS current_tax,
        MAX(CASE WHEN line_item = 'Deferred tax'                          THEN amount END) AS deferred_tax,
        MAX(CASE WHEN line_item = 'Profit for the year'                   THEN amount END) AS profit_for_year,
        MAX(CASE WHEN line_item = 'Other comprehensive income, net of tax' THEN amount END) AS oci,
        MAX(CASE WHEN line_item = 'Total comprehensive income'            THEN amount END) AS total_comprehensive_income
    FROM nestle_financials
    GROUP BY fiscal_year
),
checks AS (
    SELECT fiscal_year, 'Revenue = Sale of products + Other operating revenue' AS check_name,
           revenue AS reported, sale_of_products + other_operating_revenue AS recalculated
    FROM pivoted
    UNION ALL
    SELECT fiscal_year, 'Total income = Revenue + Other income',
           total_income, revenue + other_income
    FROM pivoted
    UNION ALL
    SELECT fiscal_year, 'Total expenses = Sum of expense items',
           total_expenses, expense_items_sum
    FROM pivoted
    UNION ALL
    SELECT fiscal_year, 'Profit for the year = PBT - Current tax - Deferred tax',
           profit_for_year, profit_before_tax - current_tax - deferred_tax
    FROM pivoted
    UNION ALL
    SELECT fiscal_year, 'Total comprehensive income = Profit + OCI',
           total_comprehensive_income, profit_for_year + oci
    FROM pivoted
)
SELECT
    fiscal_year,
    check_name,
    reported,
    ROUND(recalculated, 2)                AS recalculated,
    ROUND(reported - recalculated, 2)     AS difference,
    CASE WHEN ABS(reported - recalculated) < 0.05 THEN 'PASS' ELSE 'FAIL' END AS result
FROM checks
ORDER BY fiscal_year, check_name;


/* =====================================================================
   4. VIEWS
   ===================================================================== */

-- 4.1 Year-on-year change for every line item
--     LAG() reads the previous year, so this works for any number of years.
CREATE VIEW v_income_statement_yoy AS
SELECT
    line_order,
    statement_type,
    line_item,
    line_type,
    fiscal_year,
    amount,
    LAG(amount) OVER w                                  AS prior_year_amount,
    amount - LAG(amount) OVER w                         AS change_amount,
    ROUND(
        (amount - LAG(amount) OVER w)
        / NULLIF(ABS(LAG(amount) OVER w), 0) * 100, 2
    )                                                   AS yoy_growth_pct,
    unit
FROM nestle_financials
WINDOW w AS (PARTITION BY statement_type, line_item ORDER BY fiscal_year);

-- 4.2 Key financial metrics and ratios per year
CREATE VIEW v_key_metrics AS
WITH pivoted AS (
    SELECT
        fiscal_year,
        MAX(CASE WHEN line_item = 'Revenue from operations'                   THEN amount END) AS revenue,
        MAX(CASE WHEN line_item = 'EBITDA'                                    THEN amount END) AS ebitda,
        MAX(CASE WHEN line_item = 'Profit before tax'                         THEN amount END) AS profit_before_tax,
        MAX(CASE WHEN line_item = 'Profit for the year'                       THEN amount END) AS net_profit,
        MAX(CASE WHEN line_item = 'Cost of materials consumed'                THEN amount END) AS material_cost,
        MAX(CASE WHEN line_item = 'Employee benefits expense'                 THEN amount END) AS employee_cost,
        MAX(CASE WHEN line_item = 'Other expenses'                            THEN amount END) AS other_expenses,
        MAX(CASE WHEN line_item = 'Finance costs'                             THEN amount END) AS finance_costs,
        MAX(CASE WHEN line_item = 'Current tax'                               THEN amount END) AS current_tax,
        MAX(CASE WHEN line_item = 'Deferred tax'                              THEN amount END) AS deferred_tax,
        MAX(CASE WHEN line_item = 'Basic and diluted EPS (face value Rs 1)'   THEN amount END) AS eps
    FROM nestle_financials
    WHERE statement_type = 'Income Statement'
    GROUP BY fiscal_year
)
SELECT
    fiscal_year,
    revenue,
    ROUND((revenue - LAG(revenue) OVER w) / NULLIF(LAG(revenue) OVER w, 0) * 100, 2)         AS revenue_growth_pct,
    ebitda,
    ROUND(ebitda / NULLIF(revenue, 0) * 100, 2)                                                AS ebitda_margin_pct,
    profit_before_tax,
    ROUND(profit_before_tax / NULLIF(revenue, 0) * 100, 2)                                     AS pbt_margin_pct,
    net_profit,
    ROUND((net_profit - LAG(net_profit) OVER w) / NULLIF(LAG(net_profit) OVER w, 0) * 100, 2) AS net_profit_growth_pct,
    ROUND(net_profit / NULLIF(revenue, 0) * 100, 2)                                            AS net_profit_margin_pct,
    ROUND((current_tax + deferred_tax) / NULLIF(profit_before_tax, 0) * 100, 2)                AS effective_tax_rate_pct,
    ROUND(material_cost / NULLIF(revenue, 0) * 100, 2)                                         AS material_cost_pct,
    ROUND(employee_cost / NULLIF(revenue, 0) * 100, 2)                                         AS employee_cost_pct,
    ROUND(other_expenses / NULLIF(revenue, 0) * 100, 2)                                        AS other_expenses_pct,
    ROUND(ebitda / NULLIF(finance_costs, 0), 1)                                                AS ebitda_interest_cover_x,
    eps
FROM pivoted
WINDOW w AS (ORDER BY fiscal_year);


/* =====================================================================
   5. ANALYSIS
   ===================================================================== */

-- 5.1 Headline metrics: growth, margins, tax rate and EPS by year
SELECT *
FROM v_key_metrics
ORDER BY fiscal_year;

-- 5.2 Full income statement for the latest year with YoY change
SELECT
    line_order,
    line_item,
    line_type,
    prior_year_amount,
    amount            AS current_year_amount,
    change_amount,
    yoy_growth_pct,
    unit
FROM v_income_statement_yoy
WHERE fiscal_year = (SELECT MAX(fiscal_year) FROM nestle_financials)
ORDER BY line_order;

-- 5.3 Cost structure: each expense head as a percentage of revenue
SELECT
    f.fiscal_year,
    f.line_item,
    f.amount,
    ROUND(f.amount / NULLIF(r.amount, 0) * 100, 2) AS pct_of_revenue
FROM nestle_financials AS f
JOIN nestle_financials AS r
    ON  r.fiscal_year     = f.fiscal_year
    AND r.statement_type  = f.statement_type
    AND r.line_item       = 'Revenue from operations'
WHERE f.source_ref LIKE 'B(%'
  AND f.line_type = 'item'
ORDER BY f.fiscal_year, f.line_order;

-- 5.4 Five biggest year-on-year movements among individual line items
SELECT
    line_item,
    prior_year_amount,
    amount AS current_year_amount,
    change_amount,
    yoy_growth_pct
FROM v_income_statement_yoy
WHERE fiscal_year = (SELECT MAX(fiscal_year) FROM nestle_financials)
  AND line_type   = 'item'
  AND change_amount IS NOT NULL
ORDER BY ABS(change_amount) DESC
LIMIT 5;
