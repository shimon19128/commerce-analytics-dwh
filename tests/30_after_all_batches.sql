/* =============================================================================
   30_after_all_batches.sql - incremental load, SCD2, warnings, KPI sanity
   ============================================================================= */
SET NOCOUNT ON;
DECLARE @c bit;
PRINT 'Tests after batch_02 (incremental load)';
DECLARE @b2 int = (SELECT MAX(batch_id) FROM etl.batch WHERE source_label = N'batch_02');
DECLARE @v decimal(19,4), @e decimal(19,4), @rule varchar(40), @name nvarchar(300);

SET @c = (SELECT CASE WHEN status = 'SUCCEEDED' THEN 1 ELSE 0 END FROM etl.batch WHERE batch_id = @b2);
EXEC test.usp_assert_true N'batch_02 finished with status SUCCEEDED', @c;

DECLARE r CURSOR LOCAL FAST_FORWARD FOR SELECT rule_code FROM dq.[rule] WHERE severity = 'ERROR';
OPEN r; FETCH NEXT FROM r INTO @rule;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @e = ISNULL(test.fn_expected(CONCAT(N'$.batches.batch_02.quarantine.', @rule)), 0);
    SET @v = (SELECT COUNT(*) FROM dq.issue WHERE batch_id = @b2 AND rule_code = @rule);
    SET @name = CONCAT(N'batch_02 DQ rule ', @rule, N' quarantined the expected rows');
    EXEC test.usp_assert_equal @name, @e, @v;
    FETCH NEXT FROM r INTO @rule;
END
CLOSE r; DEALLOCATE r;

-- WARNING rule: new SKU sold before its supplier cost was registered
SET @e = test.fn_expected(N'$.batches.batch_02.warnings.COST_MISSING');
SET @v = (SELECT COUNT(*) FROM dq.issue WHERE batch_id = @b2 AND rule_code = 'COST_MISSING');
EXEC test.usp_assert_equal N'batch_02 COST_MISSING warnings (loaded, COGS unknown)', @e, @v;
SET @e = test.fn_expected(N'$.batches.batch_01.warnings.COST_MISSING') + test.fn_expected(N'$.batches.batch_02.warnings.COST_MISSING');
SET @v = (SELECT COUNT(*) FROM dw.fact_sales WHERE cogs_ils IS NULL);
EXEC test.usp_assert_equal N'warning rows are loaded with NULL COGS, not dropped (all batches)', @e, @v;

-- cumulative reconciliation
SET @e = test.fn_expected(N'$.after_all_batches.fact_sales_rows');
SET @v = (SELECT COUNT(*) FROM dw.fact_sales);
EXEC test.usp_assert_equal N'all batches: fact_sales rows', @e, @v;

SET @e = test.fn_expected(N'$.after_all_batches.net_revenue_ils');
SET @v = (SELECT SUM(net_revenue_ils) FROM dw.fact_sales);
EXEC test.usp_assert_equal N'all batches: net revenue (ILS ex VAT) reconciles', @e, @v, 0.05;

SET @e = test.fn_expected(N'$.after_all_batches.fact_ad_spend_rows');
SET @v = (SELECT COUNT(*) FROM dw.fact_ad_spend);
EXEC test.usp_assert_equal N'all batches: fact_ad_spend rows', @e, @v;

SET @e = test.fn_expected(N'$.after_all_batches.ad_spend_ils');
SET @v = (SELECT SUM(spend_ils) FROM dw.fact_ad_spend);
EXEC test.usp_assert_equal N'all batches: ad spend reconciles', @e, @v, 0.05;

SET @e = test.fn_expected(N'$.after_all_batches.distinct_customers');
SET @v = (SELECT COUNT(*) FROM dw.dim_customer);
EXEC test.usp_assert_equal N'customers de-duplicated across batches and e-mail casing', @e, @v;

-- SCD Type 2
SET @e = test.fn_expected(N'$.after_all_batches.dim_product_current_rows');
SET @v = (SELECT COUNT(*) FROM dw.dim_product WHERE is_current = 1);
EXEC test.usp_assert_equal N'SCD2: one current version per product (incl. new SKU)', @e, @v;

SET @e = test.fn_expected(N'$.after_all_batches.dim_product_history_rows');
SET @v = (SELECT COUNT(*) FROM dw.dim_product WHERE is_current = 0);
EXEC test.usp_assert_equal N'SCD2: price changes produced closed history versions', @e, @v;

SET @c = (SELECT CASE WHEN NOT EXISTS (
         SELECT 1 FROM dw.dim_product h
         JOIN dw.dim_product c ON c.sku = h.sku AND c.is_current = 1
         WHERE h.is_current = 0 AND (h.valid_to IS NULL OR h.valid_to <> c.valid_from)) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'SCD2: history versions have valid_to = successor valid_from (no gaps/overlaps)', @c;

SET @c = (SELECT CASE WHEN EXISTS (
         SELECT 1 FROM dw.fact_sales f JOIN dw.dim_product p ON p.product_sk = f.product_sk
         WHERE p.sku = 'DSK-MOUSE' AND p.is_current = 0 AND f.order_ts_local < p.valid_to)
       AND NOT EXISTS (
         SELECT 1 FROM dw.fact_sales f JOIN dw.dim_product p ON p.product_sk = f.product_sk
         WHERE p.is_current = 0 AND f.order_ts_local >= p.valid_to) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'SCD2: sales before a price change point to the old product version', @c;

-- point-in-time supplier cost, kits costed from their components, USD -> ILS at the order date
SET @c = (SELECT CASE WHEN NOT EXISTS (
    SELECT 1
    FROM dw.fact_sales f
    JOIN dw.dim_product p ON p.product_sk = f.product_sk
    CROSS APPLY (SELECT TOP (1) r.ils_per_unit FROM dw.fx_rate r
                 WHERE r.currency = 'USD' AND r.rate_date <= CONVERT(date, f.order_ts_local) ORDER BY r.rate_date DESC) fx
    CROSS APPLY (SELECT SUM(x.qty * pc.unit_cost_usd) AS unit_cost
                 FROM (SELECT component_sku AS sku, quantity AS qty FROM dw.bundle_component WHERE kit_sku = p.sku
                       UNION ALL SELECT p.sku, 1 WHERE p.is_kit = 0) x
                 JOIN dw.product_cost pc ON pc.sku = x.sku AND pc.valid_from <= CONVERT(date, f.order_ts_local)
                                        AND (pc.valid_to IS NULL OR pc.valid_to > CONVERT(date, f.order_ts_local))) k
    WHERE f.cogs_ils IS NOT NULL AND ABS(f.cogs_ils - f.quantity * k.unit_cost * fx.ils_per_unit) > 0.0001) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'COGS = components x supplier cost valid on order date x BoI rate', @c;

SET @c = (SELECT CASE WHEN EXISTS (SELECT 1 FROM dw.fact_sales f JOIN dw.dim_product p ON p.product_sk = f.product_sk
                                   WHERE p.is_kit = 1 AND f.cogs_ils > 0) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'kits have a COGS even though Shopify has no cost for them', @c;

-- shipping: allocated line shares sum back to each order's courier invoice (latest batch)
SET @c = (SELECT CASE WHEN NOT EXISTS (
    SELECT 1
    FROM (SELECT order_name, MIN(order_ts_local) AS ts, SUM(shipping_cost_ils) AS allocated
          FROM dw.fact_sales GROUP BY order_name) a
    JOIN (SELECT order_name, SUM(TRY_CONVERT(decimal(18,2), shipping_cost_usd)) AS usd FROM stg.shipments GROUP BY order_name) s
      ON s.order_name = a.order_name
    CROSS APPLY (SELECT TOP (1) r.ils_per_unit FROM dw.fx_rate r
                 WHERE r.currency = 'USD' AND r.rate_date <= CONVERT(date, a.ts) ORDER BY r.rate_date DESC) fx
    WHERE ABS(a.allocated - s.usd * fx.ils_per_unit) > 0.01) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'courier cost allocation sums back to each order''s invoice', @c;

-- VAT: revenue is stored ex VAT (18% since 2025)
SET @c = (SELECT CASE WHEN NOT EXISTS (
    SELECT 1 FROM dw.fact_sales
    WHERE ABS(net_revenue_ils * (1 + vat_rate) - (gross_incl_vat_ils - discount_incl_vat_ils)) > 0.0001 OR vat_rate <> 0.18)
    THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'net revenue excludes 18% Israeli VAT', @c;

-- channel attribution rules
SET @c = (SELECT CASE WHEN NOT EXISTS (
    SELECT 1 FROM dw.fact_sales f JOIN dw.dim_channel ch ON ch.channel_sk = f.channel_sk
    WHERE f.discount_code LIKE 'PARTNER-%' AND ch.channel_code <> 'partner')
  AND EXISTS (SELECT 1 FROM dw.fact_sales f JOIN dw.dim_channel ch ON ch.channel_sk = f.channel_sk WHERE ch.channel_code = 'b2b')
  AND EXISTS (SELECT 1 FROM dw.fact_sales f JOIN dw.dim_channel ch ON ch.channel_sk = f.channel_sk WHERE ch.channel_code = 'meta')
  THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'channel rules: partner codes, B2B tag and UTM sources attributed', @c;

-- component demand: kit units expand to their components
SET @c = (SELECT CASE WHEN
    (SELECT SUM(units_total) FROM mart.v_component_demand_monthly) =
    (SELECT SUM(f.quantity * ISNULL(b.quantity, 1)) FROM dw.fact_sales f JOIN dw.dim_product p ON p.product_sk = f.product_sk
     LEFT JOIN dw.bundle_component b ON b.kit_sku = p.sku WHERE f.is_refunded = 0)
  AND NOT EXISTS (SELECT 1 FROM mart.v_component_demand_monthly WHERE sku LIKE '%KIT%') THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'component demand expands kits into physical products', @c;

-- KPI sanity on the mart layer
SET @c = (SELECT CASE WHEN SUM(net_revenue_ils) / NULLIF(SUM(ad_spend_ils), 0) BETWEEN 1 AND 20 THEN 1 ELSE 0 END
                   FROM mart.v_daily_kpi);
EXEC test.usp_assert_true N'mart: MER is positive and plausible (1..20)', @c;
SET @c = (SELECT CASE WHEN MIN(contribution_margin_pct) >= -1 AND MAX(contribution_margin_pct) <= 1 THEN 1 ELSE 0 END
                   FROM mart.v_product_profitability_monthly);
EXEC test.usp_assert_true N'mart: product margin % between -100% and 100%', @c;
SET @c = (SELECT CASE WHEN NOT EXISTS (
         SELECT 1 FROM (SELECT year_month, SUM(allocated_ad_spend_ils) AS alloc FROM mart.v_product_profitability_monthly GROUP BY year_month) p
         JOIN (SELECT year_month, SUM(ad_spend_ils) AS spend FROM mart.v_daily_kpi GROUP BY year_month) k ON k.year_month = p.year_month
         WHERE ABS(p.alloc - k.spend) > 1.00) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'mart: allocated ad spend per month equals actual ad spend', @c;
SET @c = (SELECT CASE WHEN AVG(attribution_gap_pct) > 0 THEN 1 ELSE 0 END
                   FROM mart.v_channel_performance_monthly WHERE channel_name = N'Meta Ads');
EXEC test.usp_assert_true N'mart: Meta reports more conversions than real orders (attribution gap detected)', @c;
SET @c = (SELECT CASE WHEN EXISTS (SELECT 1 FROM mart.v_daily_kpi)
                                AND EXISTS (SELECT 1 FROM mart.v_product_profitability_monthly)
                                AND EXISTS (SELECT 1 FROM mart.v_channel_performance_monthly)
                                AND EXISTS (SELECT 1 FROM mart.v_customer_cohorts)
                                AND EXISTS (SELECT 1 FROM mart.v_data_quality)
                                AND EXISTS (SELECT 1 FROM mart.v_component_demand_monthly)
                                AND EXISTS (SELECT 1 FROM mart.v_discount_codes) THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'mart: every mart view returns rows', @c;

-- audit trail
SET @c = (SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM etl.step_log WHERE status <> 'SUCCEEDED')
                                AND (SELECT COUNT(DISTINCT step_name) FROM etl.step_log) = 9 THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'every pipeline step of every batch is logged as SUCCEEDED', @c;
GO
