/* =============================================================================
   09_marts.sql - business-facing semantic layer (consumed by Power BI)
   KPI definitions: docs/kpi-definitions.md. Defined once, in the database, so
   every report computes "margin" the same way.
   Conventions: ILS excluding VAT; refunded lines excluded from revenue and COGS
   (goods restocked) while their shipping cost stays a cost; ad spend attributed
   to products by their share of paid-channel revenue in the month.
   ============================================================================= */
SET NOCOUNT ON;
GO
/* ---------------------------------------------------------- daily KPI board */
CREATE OR ALTER VIEW mart.v_daily_kpi AS
WITH s AS (
    SELECT order_date_key AS date_key,
           COUNT(DISTINCT CASE WHEN is_refunded = 0 THEN order_name END)         AS orders,
           SUM(CASE WHEN is_refunded = 0 THEN quantity END)                      AS units,
           SUM(CASE WHEN is_refunded = 0 THEN net_revenue_ils ELSE 0 END)        AS net_revenue_ils,
           SUM(CASE WHEN is_refunded = 1 THEN net_revenue_ils ELSE 0 END)        AS refunded_revenue_ils,
           SUM(CASE WHEN is_refunded = 0 THEN cogs_ils ELSE 0 END)               AS cogs_ils,
           SUM(CASE WHEN is_refunded = 0 THEN shipping_charged_ils ELSE 0 END)   AS shipping_charged_ils,
           SUM(ISNULL(shipping_cost_ils, 0))                                     AS shipping_cost_ils
    FROM dw.fact_sales GROUP BY order_date_key
), a AS (
    SELECT date_key, SUM(spend_ils) AS ad_spend_ils, SUM(clicks) AS clicks, SUM(impressions) AS impressions
    FROM dw.fact_ad_spend GROUP BY date_key
), n AS (
    SELECT CONVERT(int, CONVERT(char(8), first_order_at, 112)) AS date_key, COUNT(*) AS new_customers
    FROM dw.dim_customer GROUP BY CONVERT(int, CONVERT(char(8), first_order_at, 112))
)
SELECT d.[date], d.date_key, d.year_month, d.day_name, d.is_weekend,
       ISNULL(s.orders, 0)                                           AS orders,
       ISNULL(s.units, 0)                                            AS units,
       CONVERT(decimal(19,2), ISNULL(s.net_revenue_ils, 0))          AS net_revenue_ils,
       CONVERT(decimal(19,2), ISNULL(s.refunded_revenue_ils, 0))     AS refunded_revenue_ils,
       CONVERT(decimal(19,2), ISNULL(s.cogs_ils, 0))                 AS cogs_ils,
       CONVERT(decimal(19,2), ISNULL(s.shipping_charged_ils, 0) - ISNULL(s.shipping_cost_ils, 0)) AS shipping_net_ils,
       CONVERT(decimal(19,2), ISNULL(s.net_revenue_ils, 0) - ISNULL(s.cogs_ils, 0)
                              + ISNULL(s.shipping_charged_ils, 0) - ISNULL(s.shipping_cost_ils, 0)) AS gross_profit_ils,
       CONVERT(decimal(19,2), ISNULL(a.ad_spend_ils, 0))             AS ad_spend_ils,
       CONVERT(decimal(19,2), ISNULL(s.net_revenue_ils, 0) - ISNULL(s.cogs_ils, 0)
                              + ISNULL(s.shipping_charged_ils, 0) - ISNULL(s.shipping_cost_ils, 0)
                              - ISNULL(a.ad_spend_ils, 0))           AS contribution_margin_ils,
       ISNULL(n.new_customers, 0)                                    AS new_customers,
       CONVERT(decimal(19,2), s.net_revenue_ils / NULLIF(s.orders, 0))        AS aov_ils,
       CONVERT(decimal(10,2), s.net_revenue_ils / NULLIF(a.ad_spend_ils, 0))  AS mer,
       CONVERT(decimal(19,2), a.ad_spend_ils / NULLIF(n.new_customers, 0))    AS blended_cac_ils
FROM dw.dim_date d
LEFT JOIN s ON s.date_key = d.date_key
LEFT JOIN a ON a.date_key = d.date_key
LEFT JOIN n ON n.date_key = d.date_key
WHERE s.date_key IS NOT NULL OR a.date_key IS NOT NULL;
GO

/* ------------------------------------------ monthly profitability by product */
CREATE OR ALTER VIEW mart.v_product_profitability_monthly AS
WITH sales AS (
    SELECT d.year_month, cur.sku, cur.product_name, cur.is_kit,
           SUM(f.quantity)                                                       AS units,
           SUM(f.net_revenue_ils)                                                AS net_revenue_ils,
           SUM(f.cogs_ils)                                                       AS cogs_ils,
           SUM(ISNULL(f.shipping_cost_ils, 0) - ISNULL(f.shipping_charged_ils, 0)) AS shipping_subsidy_ils,
           SUM(CASE WHEN ch.is_paid = 1 THEN f.net_revenue_ils ELSE 0 END)       AS paid_revenue_ils,
           SUM(CASE WHEN f.cogs_ils IS NULL THEN 1 ELSE 0 END)                   AS lines_missing_cost
    FROM dw.fact_sales f
    JOIN dw.dim_date d      ON d.date_key = f.order_date_key
    JOIN dw.dim_product p   ON p.product_sk = f.product_sk
    JOIN dw.dim_product cur ON cur.sku = p.sku AND cur.is_current = 1          -- report under today's name
    JOIN dw.dim_channel ch  ON ch.channel_sk = f.channel_sk
    WHERE f.is_refunded = 0
    GROUP BY d.year_month, cur.sku, cur.product_name, cur.is_kit
), spend AS (
    SELECT d.year_month, SUM(a.spend_ils) AS ad_spend_ils
    FROM dw.fact_ad_spend a JOIN dw.dim_date d ON d.date_key = a.date_key GROUP BY d.year_month
), mix AS (
    SELECT s.*, SUM(s.paid_revenue_ils) OVER (PARTITION BY s.year_month) AS month_paid_revenue_ils FROM sales s
), calc AS (
    SELECT m.*, ISNULL(sp.ad_spend_ils, 0) * m.paid_revenue_ils / NULLIF(m.month_paid_revenue_ils, 0) AS allocated_ads
    FROM mix m LEFT JOIN spend sp ON sp.year_month = m.year_month
)
SELECT year_month, sku, product_name, is_kit, units,
       CONVERT(decimal(19,2), net_revenue_ils)                                       AS net_revenue_ils,
       CONVERT(decimal(19,2), cogs_ils)                                              AS cogs_ils,
       CONVERT(decimal(19,2), shipping_subsidy_ils)                                  AS shipping_subsidy_ils,
       CONVERT(decimal(19,2), allocated_ads)                                         AS allocated_ad_spend_ils,
       CONVERT(decimal(19,2), net_revenue_ils - ISNULL(cogs_ils, 0) - shipping_subsidy_ils - ISNULL(allocated_ads, 0)) AS contribution_margin_ils,
       CONVERT(decimal(9,4), (net_revenue_ils - ISNULL(cogs_ils, 0) - shipping_subsidy_ils - ISNULL(allocated_ads, 0))
                             / NULLIF(net_revenue_ils, 0))                           AS contribution_margin_pct,
       lines_missing_cost
FROM calc;
GO

/* --------------- physical demand: units of each product, including inside kits
   "How many stands did we really sell?" - drives purchase planning with the supplier */
CREATE OR ALTER VIEW mart.v_component_demand_monthly AS
SELECT d.year_month,
       COALESCE(b.component_sku, p.sku)                                   AS sku,
       cp.product_name,
       SUM(f.quantity * ISNULL(b.quantity, 1))                            AS units_total,
       SUM(CASE WHEN b.kit_sku IS NULL THEN f.quantity ELSE 0 END)        AS units_sold_alone,
       SUM(CASE WHEN b.kit_sku IS NOT NULL THEN f.quantity * b.quantity ELSE 0 END) AS units_inside_kits
FROM dw.fact_sales f
JOIN dw.dim_date d    ON d.date_key = f.order_date_key
JOIN dw.dim_product p ON p.product_sk = f.product_sk
LEFT JOIN dw.bundle_component b ON b.kit_sku = p.sku
JOIN dw.dim_product cp ON cp.sku = COALESCE(b.component_sku, p.sku) AND cp.is_current = 1
WHERE f.is_refunded = 0
GROUP BY d.year_month, COALESCE(b.component_sku, p.sku), cp.product_name;
GO

/* ------------------------- channel performance + platform attribution gap */
CREATE OR ALTER VIEW mart.v_channel_performance_monthly AS
WITH sales AS (
    SELECT d.year_month, f.channel_sk, COUNT(DISTINCT f.order_name) AS orders, SUM(f.net_revenue_ils) AS net_revenue_ils
    FROM dw.fact_sales f JOIN dw.dim_date d ON d.date_key = f.order_date_key
    WHERE f.is_refunded = 0
    GROUP BY d.year_month, f.channel_sk
), ads AS (
    SELECT d.year_month, a.channel_sk, SUM(a.spend_ils) AS spend_ils, SUM(a.clicks) AS clicks,
           SUM(a.impressions) AS impressions, SUM(a.platform_conversions) AS platform_conversions
    FROM dw.fact_ad_spend a JOIN dw.dim_date d ON d.date_key = a.date_key
    GROUP BY d.year_month, a.channel_sk
)
SELECT COALESCE(s.year_month, a.year_month) AS year_month, ch.channel_name, ch.is_paid,
       ISNULL(s.orders, 0)                                                AS orders,
       CONVERT(decimal(19,2), ISNULL(s.net_revenue_ils, 0))               AS net_revenue_ils,
       CONVERT(decimal(19,2), ISNULL(a.spend_ils, 0))                     AS ad_spend_ils,
       a.impressions, a.clicks,
       CONVERT(decimal(9,4), a.clicks * 1.0 / NULLIF(a.impressions, 0))    AS ctr,
       CONVERT(decimal(10,2), s.net_revenue_ils / NULLIF(a.spend_ils, 0))  AS roas,
       CONVERT(decimal(19,2), a.spend_ils / NULLIF(s.orders, 0))           AS cost_per_order_ils,
       a.platform_conversions,
       -- how much the ad platform over-claims vs. orders actually recorded in Shopify
       CONVERT(decimal(9,4), (a.platform_conversions - s.orders) / NULLIF(s.orders * 1.0, 0)) AS attribution_gap_pct
FROM sales s
FULL OUTER JOIN ads a ON a.year_month = s.year_month AND a.channel_sk = s.channel_sk
JOIN dw.dim_channel ch ON ch.channel_sk = COALESCE(s.channel_sk, a.channel_sk);
GO

/* ---------------------------------------------- discount code performance
   Which codes bring profitable orders (welcome, seasonal, partner codes) */
CREATE OR ALTER VIEW mart.v_discount_codes AS
SELECT ISNULL(f.discount_code, N'(none)')                   AS discount_code,
       ch.channel_name,
       COUNT(DISTINCT f.order_name)                          AS orders,
       CONVERT(decimal(19,2), SUM(f.net_revenue_ils))        AS net_revenue_ils,
       CONVERT(decimal(19,2), SUM(f.discount_incl_vat_ils / (1 + f.vat_rate))) AS discount_given_ils,
       CONVERT(decimal(19,2), SUM(f.net_revenue_ils - ISNULL(f.cogs_ils, 0)
                                  + ISNULL(f.shipping_charged_ils, 0) - ISNULL(f.shipping_cost_ils, 0))) AS gross_profit_ils
FROM dw.fact_sales f JOIN dw.dim_channel ch ON ch.channel_sk = f.channel_sk
WHERE f.is_refunded = 0
GROUP BY ISNULL(f.discount_code, N'(none)'), ch.channel_name;
GO

/* ------------------------------------------------- customer retention cohorts */
CREATE OR ALTER VIEW mart.v_customer_cohorts AS
WITH o AS (
    SELECT DISTINCT f.customer_sk, DATEFROMPARTS(d.[year], d.[month], 1) AS month_start
    FROM dw.fact_sales f JOIN dw.dim_date d ON d.date_key = f.order_date_key
    WHERE f.is_refunded = 0
), c AS (
    SELECT customer_sk, DATEFROMPARTS(YEAR(first_order_at), MONTH(first_order_at), 1) AS cohort_start FROM dw.dim_customer
), sizes AS (
    SELECT cohort_start, COUNT(*) AS cohort_size FROM c GROUP BY cohort_start
)
SELECT CONVERT(char(7), c.cohort_start, 126)               AS cohort_month,
       DATEDIFF(month, c.cohort_start, o.month_start)     AS months_since_first_order,
       COUNT(DISTINCT o.customer_sk)                      AS active_customers,
       MAX(z.cohort_size)                                 AS cohort_size,
       CONVERT(decimal(9,4), COUNT(DISTINCT o.customer_sk) * 1.0 / MAX(z.cohort_size)) AS retention_pct
FROM o JOIN c ON c.customer_sk = o.customer_sk
JOIN sizes z ON z.cohort_start = c.cohort_start
GROUP BY c.cohort_start, DATEDIFF(month, c.cohort_start, o.month_start);
GO

/* ---------------------------------------------------------- data-quality board */
CREATE OR ALTER VIEW mart.v_data_quality AS
SELECT b.batch_id, b.source_label, b.started_at, r.rule_code, r.severity, r.description,
       cr.rows_checked, cr.rows_failed,
       CONVERT(decimal(9,6), cr.rows_failed * 1.0 / NULLIF(cr.rows_checked, 0)) AS failure_rate
FROM dq.check_result cr
JOIN dq.[rule] r ON r.rule_code = cr.rule_code
JOIN etl.batch b ON b.batch_id  = cr.batch_id;
GO
