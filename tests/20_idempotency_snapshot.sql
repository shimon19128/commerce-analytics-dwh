/* 20_idempotency_snapshot.sql - capture warehouse state before re-running batch_01 */
SET NOCOUNT ON;
TRUNCATE TABLE test.snapshot;
INSERT test.snapshot (metric, value) VALUES
 ('fact_sales_rows',   (SELECT COUNT(*) FROM dw.fact_sales)),
 ('fact_sales_net',    (SELECT SUM(net_revenue_ils) FROM dw.fact_sales)),
 ('fact_ad_rows',      (SELECT COUNT(*) FROM dw.fact_ad_spend)),
 ('dim_customer_rows', (SELECT COUNT(*) FROM dw.dim_customer)),
 ('dim_product_rows',  (SELECT COUNT(*) FROM dw.dim_product)),
 ('dim_campaign_rows', (SELECT COUNT(*) FROM dw.dim_campaign));
GO
