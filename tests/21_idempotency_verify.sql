/* 21_idempotency_verify.sql - re-running the same delivery must change nothing */
SET NOCOUNT ON;
PRINT 'Idempotency tests (batch_01 loaded twice)';
DECLARE @e decimal(19,4), @v decimal(19,4);

SELECT @e = value FROM test.snapshot WHERE metric = 'fact_sales_rows';
SET @v = (SELECT COUNT(*) FROM dw.fact_sales);
EXEC test.usp_assert_equal N'rerun: fact_sales row count unchanged', @e, @v;

SELECT @e = value FROM test.snapshot WHERE metric = 'fact_sales_net';
SET @v = (SELECT SUM(net_revenue_ils) FROM dw.fact_sales);
EXEC test.usp_assert_equal N'rerun: fact_sales revenue unchanged', @e, @v;

SELECT @e = value FROM test.snapshot WHERE metric = 'fact_ad_rows';
SET @v = (SELECT COUNT(*) FROM dw.fact_ad_spend);
EXEC test.usp_assert_equal N'rerun: fact_ad_spend row count unchanged', @e, @v;

SELECT @e = value FROM test.snapshot WHERE metric = 'dim_customer_rows';
SET @v = (SELECT COUNT(*) FROM dw.dim_customer);
EXEC test.usp_assert_equal N'rerun: no duplicate customers', @e, @v;

SELECT @e = value FROM test.snapshot WHERE metric = 'dim_product_rows';
SET @v = (SELECT COUNT(*) FROM dw.dim_product);
EXEC test.usp_assert_equal N'rerun: no spurious SCD2 product versions', @e, @v;

SELECT @e = value FROM test.snapshot WHERE metric = 'dim_campaign_rows';
SET @v = (SELECT COUNT(*) FROM dw.dim_campaign);
EXEC test.usp_assert_equal N'rerun: no duplicate campaigns', @e, @v;
GO
