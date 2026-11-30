/* =============================================================================
   07_etl_facts.sql - fact loads (incremental, idempotent MERGE)

   Memory grants: the heavy statements carry OPTION (MAX_GRANT_PERCENT = 2).
   Found on a memory-constrained workstation: the optimizer asked for ~100 MB
   for a MERGE of 1,700 rows into a columnstore table while the query memory
   pool had 12 MB free, and the load waited on RESOURCE_SEMAPHORE indefinitely.
   Daily deltas are small, so a capped grant costs nothing and keeps the
   nightly job from stalling behind other workloads.
   ============================================================================= */
SET NOCOUNT ON;
GO
/* -----------------------------------------------------------------------------
   etl.usp_load_fact_sales
   * only rows that passed every ERROR rule (is_rejected = 0)
   * revenue ex VAT, with the VAT rate valid on the (Israel-local) order date
   * point-in-time product version (SCD2)
   * COGS = quantity x sum(component qty x supplier USD cost valid on the order
     date) x Bank of Israel rate on/before the order date. A kit's cost is the
     sum of its components (Shopify has no cost for kits). If any component has
     no cost, COGS is NULL (and a COST_MISSING warning is raised) - never a
     silently understated cost.
   * order-level shipping fee (ex VAT) and courier invoice (USD -> ILS) are
     allocated to lines by each line's share of the order's net revenue
   * channel from dw.channel_rule (first matching rule by priority)
   * MERGE on the natural key: re-running a batch never duplicates rows, and a
     later delivery can update a line (e.g. the order was refunded)
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_fact_sales
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @log int, @rows int;
    EXEC etl.usp_step_begin @batch_id, N'load_fact_sales', @log OUTPUT;
    BEGIN TRY
        SELECT CONVERT(varchar(60), CONCAT(l.order_name, '-', l.line_no))    AS order_line_key,
               CONVERT(varchar(40), o.order_name)                            AS order_name,
               CONVERT(varchar(40), o.shopify_order_id)                      AS shopify_order_id,
               TRY_CONVERT(datetime2(0), o.created_at_local, 126)            AS order_ts_local,
               CONVERT(varchar(40), TRIM(l.sku))                             AS sku,
               CONVERT(char(64), o.customer_key)                             AS customer_key,
               CONVERT(nvarchar(200), l.variant)                             AS variant,
               CONVERT(varchar(100), NULLIF(UPPER(TRIM(o.discount_code)), N'')) AS discount_code,
               LOWER(ISNULL(o.tags, N''))                                    AS tags,
               LOWER(ISNULL(o.utm_source, N''))                              AS utm_source,
               TRY_CONVERT(int, l.quantity)                                  AS quantity,
               TRY_CONVERT(decimal(18,2), l.unit_price)                      AS unit_price,
               ISNULL(TRY_CONVERT(decimal(18,2), l.line_discount), 0)        AS line_discount,
               ISNULL(TRY_CONVERT(decimal(18,2), o.shipping), 0)             AS order_shipping,
               CASE WHEN LOWER(o.financial_status) IN ('refunded', 'voided') OR NULLIF(o.cancelled_at, N'') IS NOT NULL
                    THEN 1 ELSE 0 END                                        AS is_refunded
        INTO #lines
        FROM stg.order_lines l
        JOIN stg.orders o ON o.order_name = l.order_name AND o.is_rejected = 0
        WHERE l.is_rejected = 0;

        SELECT x.*,
               CONVERT(date, x.order_ts_local) AS order_date,
               v.rate                          AS vat_rate,
               fx.ils_per_unit                 AS usd_ils,
               x.quantity * x.unit_price       AS gross_incl_vat,
               (x.quantity * x.unit_price - x.line_discount) / (1 + v.rate) AS net_ils,
               ch.channel_sk,
               (SELECT CASE WHEN COUNT(*) = COUNT(c.unit_cost_usd) THEN SUM(comp.qty * c.unit_cost_usd) END
                FROM (SELECT b.component_sku AS sku, b.quantity AS qty FROM dw.bundle_component b WHERE b.kit_sku = x.sku
                      UNION ALL
                      SELECT x.sku, 1 WHERE NOT EXISTS (SELECT 1 FROM dw.bundle_component b WHERE b.kit_sku = x.sku)) comp
                OUTER APPLY (SELECT TOP (1) pc.unit_cost_usd FROM dw.product_cost pc
                             WHERE pc.sku = comp.sku AND pc.valid_from <= CONVERT(date, x.order_ts_local)
                             ORDER BY pc.valid_from DESC) c)                 AS unit_cost_usd
        INTO #priced
        FROM #lines x
        CROSS APPLY (SELECT TOP (1) rate FROM dw.vat_rate WHERE valid_from <= CONVERT(date, x.order_ts_local)
                     ORDER BY valid_from DESC) v
        OUTER APPLY (SELECT TOP (1) ils_per_unit FROM dw.fx_rate WHERE currency = 'USD'
                     AND rate_date <= CONVERT(date, x.order_ts_local) ORDER BY rate_date DESC) fx
        OUTER APPLY (SELECT TOP (1) d.channel_sk
                     FROM dw.channel_rule r JOIN dw.dim_channel d ON d.channel_code = r.channel_code
                     WHERE (r.match_field = 'tag' AND (N',' + REPLACE(x.tags, N' ', N'') + N',') LIKE N'%,' + r.match_value + N',%')
                        OR (r.match_field = 'discount_code' AND r.match_type = 'prefix' AND LOWER(ISNULL(x.discount_code, '')) LIKE r.match_value + N'%')
                        OR (r.match_field = 'discount_code' AND r.match_type = 'equals' AND LOWER(ISNULL(x.discount_code, '')) = r.match_value)
                        OR (r.match_field = 'utm_source' AND r.match_type = 'equals' AND x.utm_source = r.match_value)
                        OR (r.match_field = 'utm_source' AND r.match_type = 'prefix' AND x.utm_source LIKE r.match_value + N'%')
                     ORDER BY r.priority) ch
        OPTION (MAX_GRANT_PERCENT = 2);   -- see note at top: small grant, never starves on a busy server

        WITH ship AS (
            SELECT CONVERT(varchar(40), order_name) AS order_name, SUM(TRY_CONVERT(decimal(18,2), shipping_cost_usd)) AS cost_usd
            FROM stg.shipments GROUP BY order_name
        )
        SELECT p.order_line_key, p.order_name, p.shopify_order_id,
               CONVERT(int, CONVERT(char(8), p.order_date, 112))       AS order_date_key,
               p.order_ts_local,
               COALESCE(pv.product_sk, pc.product_sk)                  AS product_sk,
               c.customer_sk,
               ISNULL(p.channel_sk, (SELECT channel_sk FROM dw.dim_channel WHERE channel_code = 'direct')) AS channel_sk,
               p.variant, p.discount_code, p.quantity, p.vat_rate,
               p.gross_incl_vat, p.line_discount AS discount_incl_vat, p.net_ils,
               p.quantity * p.unit_cost_usd * p.usd_ils                AS cogs_ils,
               p.order_shipping / (1 + p.vat_rate)
                   * p.net_ils / NULLIF(SUM(p.net_ils) OVER (PARTITION BY p.order_name), 0) AS shipping_charged_ils,
               s.cost_usd * p.usd_ils
                   * p.net_ils / NULLIF(SUM(p.net_ils) OVER (PARTITION BY p.order_name), 0) AS shipping_cost_ils,
               p.is_refunded
        INTO #src
        FROM #priced p
        JOIN dw.dim_customer c ON c.customer_key = p.customer_key
        OUTER APPLY (SELECT TOP (1) d.product_sk FROM dw.dim_product d
                     WHERE d.sku = p.sku AND d.valid_from <= p.order_ts_local ORDER BY d.valid_from DESC) pv
        OUTER APPLY (SELECT d.product_sk FROM dw.dim_product d WHERE d.sku = p.sku AND d.is_current = 1) pc
        LEFT JOIN ship s ON s.order_name = p.order_name
        OPTION (MAX_GRANT_PERCENT = 2);   -- see note at top: small grant, never starves on a busy server

        BEGIN TRANSACTION;
        MERGE dw.fact_sales AS t
        USING #src AS s
           ON t.order_line_key = s.order_line_key
        WHEN MATCHED THEN UPDATE SET
             order_date_key = s.order_date_key, order_ts_local = s.order_ts_local, product_sk = s.product_sk,
             customer_sk = s.customer_sk, channel_sk = s.channel_sk, variant = s.variant, discount_code = s.discount_code,
             quantity = s.quantity, vat_rate = s.vat_rate, gross_incl_vat_ils = s.gross_incl_vat,
             discount_incl_vat_ils = s.discount_incl_vat, net_revenue_ils = s.net_ils, cogs_ils = s.cogs_ils,
             shipping_charged_ils = s.shipping_charged_ils, shipping_cost_ils = s.shipping_cost_ils,
             is_refunded = s.is_refunded, batch_id = @batch_id, loaded_at = SYSUTCDATETIME()
        WHEN NOT MATCHED THEN INSERT
             (order_line_key, order_name, shopify_order_id, order_date_key, order_ts_local, product_sk, customer_sk,
              channel_sk, variant, discount_code, quantity, vat_rate, gross_incl_vat_ils, discount_incl_vat_ils,
              net_revenue_ils, cogs_ils, shipping_charged_ils, shipping_cost_ils, is_refunded, batch_id)
             VALUES
             (s.order_line_key, s.order_name, s.shopify_order_id, s.order_date_key, s.order_ts_local, s.product_sk,
              s.customer_sk, s.channel_sk, s.variant, s.discount_code, s.quantity, s.vat_rate, s.gross_incl_vat,
              s.discount_incl_vat, s.net_ils, s.cogs_ils, s.shipping_charged_ils, s.shipping_cost_ils, s.is_refunded,
              @batch_id)
        OPTION (MAX_GRANT_PERCENT = 2);   -- see note at top: small grant, never starves on a busy server
        SET @rows = @@ROWCOUNT;
        COMMIT;

        EXEC etl.usp_step_end @log, @rows;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        DECLARE @msg nvarchar(4000) = ERROR_MESSAGE();
        EXEC etl.usp_step_end @log, NULL, 'FAILED', @msg;
        THROW;
    END CATCH
END
GO

/* -----------------------------------------------------------------------------
   etl.usp_load_fact_ad_spend - Meta and Google conformed into one fact (ILS).
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_fact_ad_spend
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @log int, @rows int;
    EXEC etl.usp_step_begin @batch_id, N'load_fact_ad_spend', @log OUTPUT;
    BEGIN TRY
        SELECT CONVERT(int, CONVERT(char(8), TRY_CONVERT(date, a.report_date), 112)) AS date_key,
               c.campaign_sk, c.channel_sk,
               SUM(TRY_CONVERT(decimal(19,6), a.spend) *
                   CASE WHEN UPPER(a.currency) = 'ILS' THEN 1 ELSE fx.ils_per_unit END) AS spend_ils,
               SUM(ISNULL(TRY_CONVERT(int, a.impressions), 0))                        AS impressions,
               SUM(ISNULL(TRY_CONVERT(int, a.clicks), 0))                             AS clicks,
               SUM(ISNULL(TRY_CONVERT(decimal(18,2), a.conversions), 0))              AS conversions,
               SUM(ISNULL(TRY_CONVERT(decimal(19,6), a.conversion_value), 0) *
                   CASE WHEN UPPER(a.currency) = 'ILS' THEN 1 ELSE fx.ils_per_unit END) AS conversion_value_ils
        INTO #src
        FROM stg.ads_daily a
        JOIN dw.dim_campaign c ON c.platform = LOWER(TRIM(a.platform)) AND c.campaign_id = TRIM(a.campaign_id)
        OUTER APPLY (SELECT TOP (1) f.ils_per_unit FROM dw.fx_rate f
                     WHERE f.currency = UPPER(a.currency) AND f.rate_date <= TRY_CONVERT(date, a.report_date)
                     ORDER BY f.rate_date DESC) fx
        WHERE a.is_rejected = 0 AND TRY_CONVERT(date, a.report_date) IS NOT NULL AND TRY_CONVERT(decimal(19,6), a.spend) IS NOT NULL
        GROUP BY TRY_CONVERT(date, a.report_date), c.campaign_sk, c.channel_sk
        OPTION (MAX_GRANT_PERCENT = 2);   -- see note at top: small grant, never starves on a busy server

        BEGIN TRANSACTION;
        MERGE dw.fact_ad_spend AS t
        USING #src AS s
           ON t.date_key = s.date_key AND t.campaign_sk = s.campaign_sk
        WHEN MATCHED THEN UPDATE SET
             channel_sk = s.channel_sk, spend_ils = s.spend_ils, impressions = s.impressions, clicks = s.clicks,
             platform_conversions = s.conversions, platform_conversion_value_ils = s.conversion_value_ils,
             batch_id = @batch_id, loaded_at = SYSUTCDATETIME()
        WHEN NOT MATCHED THEN INSERT
             (date_key, campaign_sk, channel_sk, spend_ils, impressions, clicks, platform_conversions,
              platform_conversion_value_ils, batch_id)
             VALUES (s.date_key, s.campaign_sk, s.channel_sk, s.spend_ils, s.impressions, s.clicks, s.conversions,
                     s.conversion_value_ils, @batch_id);
        SET @rows = @@ROWCOUNT;
        COMMIT;
        EXEC etl.usp_step_end @log, @rows;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        DECLARE @msg nvarchar(4000) = ERROR_MESSAGE();
        EXEC etl.usp_step_end @log, NULL, 'FAILED', @msg;
        THROW;
    END CATCH
END
GO
