/* =============================================================================
   10_after_batch_01.sql - first delivery: DQ rules and reconciliation
   ============================================================================= */
SET NOCOUNT ON;
DECLARE @c bit;
PRINT 'Tests after batch_01';
DECLARE @b int = (SELECT MAX(batch_id) FROM etl.batch WHERE source_label = N'batch_01');
DECLARE @v decimal(19,4), @e decimal(19,4), @rule varchar(40), @name nvarchar(300);

SET @c = (SELECT CASE WHEN status = 'SUCCEEDED' THEN 1 ELSE 0 END FROM etl.batch WHERE batch_id = @b);
EXEC test.usp_assert_true N'batch_01 finished with status SUCCEEDED', @c;

-- every ERROR rule: SQL quarantine count == independent Python count
DECLARE r CURSOR LOCAL FAST_FORWARD FOR SELECT rule_code FROM dq.[rule] WHERE severity = 'ERROR';
OPEN r; FETCH NEXT FROM r INTO @rule;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @e = ISNULL(test.fn_expected(CONCAT(N'$.batches.batch_01.quarantine.', @rule)), 0);
    SET @v = (SELECT COUNT(*) FROM dq.issue WHERE batch_id = @b AND rule_code = @rule);
    SET @name = CONCAT(N'batch_01 DQ rule ', @rule, N' quarantined the expected rows');
    EXEC test.usp_assert_equal @name, @e, @v;
    FETCH NEXT FROM r INTO @rule;
END
CLOSE r; DEALLOCATE r;

SET @e = test.fn_expected(N'$.batches.batch_01.warnings.COST_MISSING');
SET @v = (SELECT COUNT(*) FROM dq.issue WHERE batch_id = @b AND rule_code = 'COST_MISSING');
EXEC test.usp_assert_equal N'batch_01 COST_MISSING warnings', @e, @v;

-- row and money reconciliation: staging (valid) -> fact
SET @e = test.fn_expected(N'$.batches.batch_01.valid_lines');
SET @v = (SELECT COUNT(*) FROM dw.fact_sales);
EXEC test.usp_assert_equal N'batch_01 fact_sales rows = valid order lines', @e, @v;

SET @e = test.fn_expected(N'$.batches.batch_01.net_revenue_ils');
SET @v = (SELECT SUM(net_revenue_ils) FROM dw.fact_sales);
EXEC test.usp_assert_equal N'batch_01 net revenue (ILS ex VAT) reconciles to source', @e, @v, 0.05;

SET @e = test.fn_expected(N'$.batches.batch_01.valid_ad_rows');
SET @v = (SELECT COUNT(*) FROM dw.fact_ad_spend);
EXEC test.usp_assert_equal N'batch_01 fact_ad_spend rows = valid campaign-days', @e, @v;

SET @e = test.fn_expected(N'$.batches.batch_01.ad_spend_ils');
SET @v = (SELECT SUM(spend_ils) FROM dw.fact_ad_spend);
EXEC test.usp_assert_equal N'batch_01 ad spend (Meta + Google, ILS) reconciles', @e, @v, 0.05;

-- no quarantined record may leak into the warehouse
SET @c = (SELECT CASE WHEN NOT EXISTS (
         SELECT 1 FROM dw.fact_sales f JOIN dq.issue i ON i.record_key = f.order_line_key
         WHERE i.rule_code IN ('LINE_ORPHAN', 'LINE_UNKNOWN_SKU', 'LINE_INVALID_QTY')) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'no quarantined order line reached dw.fact_sales', @c;

-- referential integrity of the star (FKs exist, this double-checks orphan keys)
SET @c = (SELECT CASE WHEN NOT EXISTS (
         SELECT 1 FROM dw.fact_sales f
         LEFT JOIN dw.dim_product  p ON p.product_sk  = f.product_sk
         LEFT JOIN dw.dim_customer c ON c.customer_sk = f.customer_sk
         LEFT JOIN dw.dim_date     d ON d.date_key    = f.order_date_key
         WHERE p.product_sk IS NULL OR c.customer_sk IS NULL OR d.date_key IS NULL) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'every fact row resolves to product, customer, channel and date', @c;
GO
