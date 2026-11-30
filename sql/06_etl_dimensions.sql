/* =============================================================================
   06_etl_dimensions.sql - reference data, configuration and dimension loads
   All loads are idempotent: re-running the same batch changes nothing.
   ============================================================================= */
SET NOCOUNT ON;
GO
/* -----------------------------------------------------------------------------
   etl.usp_load_reference - FX, supplier costs, kit composition, channel rules
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_reference
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @log int, @rows int = 0;
    EXEC etl.usp_step_begin @batch_id, N'load_reference', @log OUTPUT;
    BEGIN TRY
        BEGIN TRANSACTION;

        -- Bank of Israel rates (business days only; lookups use the latest rate on or before a date)
        MERGE dw.fx_rate AS t
        USING (SELECT DISTINCT TRY_CONVERT(date, rate_date) AS rate_date,
                      CONVERT(char(3), UPPER(TRIM(currency))) AS currency,
                      TRY_CONVERT(decimal(18,6), ils_per_unit) AS ils_per_unit
               FROM stg.fx_rates
               WHERE TRY_CONVERT(date, rate_date) IS NOT NULL AND TRY_CONVERT(decimal(18,6), ils_per_unit) > 0) AS s
           ON t.rate_date = s.rate_date AND t.currency = s.currency
        WHEN MATCHED AND t.ils_per_unit <> s.ils_per_unit THEN UPDATE SET ils_per_unit = s.ils_per_unit
        WHEN NOT MATCHED THEN INSERT (rate_date, currency, ils_per_unit) VALUES (s.rate_date, s.currency, s.ils_per_unit);
        SET @rows += @@ROWCOUNT;

        -- supplier price list: full effective-dated history -> upsert, then rebuild validity ranges
        MERGE dw.product_cost AS t
        USING (SELECT CONVERT(varchar(40), TRIM(sku)) AS sku, TRY_CONVERT(date, valid_from) AS valid_from,
                      TRY_CONVERT(decimal(10,2), unit_cost_usd) AS unit_cost_usd
               FROM stg.supplier_costs
               WHERE TRY_CONVERT(date, valid_from) IS NOT NULL AND TRY_CONVERT(decimal(10,2), unit_cost_usd) >= 0) AS s
           ON t.sku = s.sku AND t.valid_from = s.valid_from
        WHEN MATCHED AND t.unit_cost_usd <> s.unit_cost_usd THEN UPDATE SET unit_cost_usd = s.unit_cost_usd
        WHEN NOT MATCHED THEN INSERT (sku, valid_from, unit_cost_usd) VALUES (s.sku, s.valid_from, s.unit_cost_usd);
        SET @rows += @@ROWCOUNT;

        WITH r AS (SELECT valid_to, LEAD(valid_from) OVER (PARTITION BY sku ORDER BY valid_from) AS next_from
                   FROM dw.product_cost)
        UPDATE r SET valid_to = next_from
        WHERE ISNULL(valid_to, '9999-12-31') <> ISNULL(next_from, '9999-12-31');

        -- kit composition: the delivered config is the complete truth -> full sync
        MERGE dw.bundle_component AS t
        USING (SELECT CONVERT(varchar(40), TRIM(kit_sku)) AS kit_sku, CONVERT(varchar(40), TRIM(component_sku)) AS component_sku,
                      TRY_CONVERT(smallint, quantity) AS quantity
               FROM stg.bundle_components WHERE TRY_CONVERT(smallint, quantity) > 0) AS s
           ON t.kit_sku = s.kit_sku AND t.component_sku = s.component_sku
        WHEN MATCHED AND t.quantity <> s.quantity THEN UPDATE SET quantity = s.quantity
        WHEN NOT MATCHED BY TARGET THEN INSERT (kit_sku, component_sku, quantity) VALUES (s.kit_sku, s.component_sku, s.quantity)
        WHEN NOT MATCHED BY SOURCE THEN DELETE;
        SET @rows += @@ROWCOUNT;

        -- channel attribution rules: full sync
        MERGE dw.channel_rule AS t
        USING (SELECT TRY_CONVERT(int, priority) AS priority, CONVERT(varchar(30), LOWER(TRIM(match_field))) AS match_field,
                      CONVERT(varchar(10), LOWER(TRIM(match_type))) AS match_type, LOWER(TRIM(match_value)) AS match_value,
                      CONVERT(varchar(30), LOWER(TRIM(channel_code))) AS channel_code
               FROM stg.channel_rules WHERE TRY_CONVERT(int, priority) IS NOT NULL) AS s
           ON t.priority = s.priority
        WHEN MATCHED THEN UPDATE SET match_field = s.match_field, match_type = s.match_type,
                                     match_value = s.match_value, channel_code = s.channel_code
        WHEN NOT MATCHED BY TARGET THEN INSERT (priority, match_field, match_type, match_value, channel_code)
                                        VALUES (s.priority, s.match_field, s.match_type, s.match_value, s.channel_code)
        WHEN NOT MATCHED BY SOURCE THEN DELETE;
        SET @rows += @@ROWCOUNT;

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
   etl.usp_load_dim_product - Slowly Changing Dimension Type 2
   A change in name / type / price / status closes the current version and opens
   a new one, so historical sales keep the attributes true when they happened.
   The Shopify product export carries no change date, so a snapshot is effective
   from the first order day of the delivery it arrived with.
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_dim_product
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @log int, @rows int = 0, @effective datetime2(0);
    EXEC etl.usp_step_begin @batch_id, N'load_dim_product', @log OUTPUT;
    BEGIN TRY
        SET @effective = ISNULL(
            (SELECT CONVERT(datetime2(0), MIN(CONVERT(date, TRY_CONVERT(datetime2(0), created_at_local, 126))))
             FROM stg.orders WHERE is_rejected = 0),
            CONVERT(datetime2(0), CONVERT(date, SYSUTCDATETIME())));

        SELECT CONVERT(varchar(40), TRIM(p.sku))                AS sku,
               CONVERT(nvarchar(200), TRIM(p.title))            AS product_name,
               CONVERT(nvarchar(200), TRIM(p.handle))           AS handle,
               CONVERT(nvarchar(100), ISNULL(TRIM(p.product_type), N'')) AS product_type,
               CASE WHEN EXISTS (SELECT 1 FROM dw.bundle_component b WHERE b.kit_sku = TRIM(p.sku)) THEN 1 ELSE 0 END AS is_kit,
               TRY_CONVERT(decimal(10,2), p.list_price)         AS list_price_ils,
               ISNULL(TRY_CONVERT(smallint, p.variant_count), 1) AS variant_count,
               CONVERT(varchar(20), LOWER(ISNULL(TRIM(p.status), N'active'))) AS status
        INTO #src
        FROM stg.products p
        WHERE NULLIF(TRIM(p.sku), N'') IS NOT NULL AND TRY_CONVERT(decimal(10,2), p.list_price) IS NOT NULL;

        ALTER TABLE #src ADD row_hash varbinary(32) NULL;
        UPDATE #src SET row_hash = HASHBYTES('SHA2_256',
               CONCAT_WS(N'|', product_name, handle, product_type, is_kit, CONVERT(nvarchar(20), list_price_ils), status));

        BEGIN TRANSACTION;
        UPDATE d SET valid_to = @effective, is_current = 0                         -- 1. close changed versions
        FROM dw.dim_product d JOIN #src s ON s.sku = d.sku
        WHERE d.is_current = 1 AND d.row_hash <> s.row_hash;
        SET @rows += @@ROWCOUNT;

        INSERT dw.dim_product (sku, product_name, handle, product_type, is_kit, list_price_ils, variant_count, status,
                               row_hash, valid_from, valid_to, is_current, batch_id)                    -- 2. open new ones
        SELECT s.sku, s.product_name, s.handle, s.product_type, s.is_kit, s.list_price_ils, s.variant_count, s.status,
               s.row_hash, CASE WHEN EXISTS (SELECT 1 FROM dw.dim_product x WHERE x.sku = s.sku) THEN @effective
                                ELSE CONVERT(datetime2(0), '2000-01-01') END,
               NULL, 1, @batch_id
        FROM #src s
        WHERE NOT EXISTS (SELECT 1 FROM dw.dim_product d WHERE d.sku = s.sku AND d.is_current = 1);
        SET @rows += @@ROWCOUNT;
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
   etl.usp_load_dim_customer - SCD Type 1, pseudonymised
   The key arrives already hashed (ingest/prepare.py): no e-mail ever enters the
   database, and "Dana@x.com" / "dana@x.com" resolve to the same customer.
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_dim_customer
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @log int, @rows int;
    EXEC etl.usp_step_begin @batch_id, N'load_dim_customer', @log OUTPUT;
    BEGIN TRY
        WITH o AS (
            SELECT CONVERT(char(64), customer_key) AS customer_key,
                   CONVERT(char(2), ISNULL(NULLIF(UPPER(TRIM(billing_country)), N''), N'IL')) AS country_code,
                   CONVERT(nvarchar(100), ISNULL(TRIM(billing_city), N''))  AS city,
                   TRY_CONVERT(datetime2(0), created_at_local, 126)         AS order_ts
            FROM stg.orders
            WHERE is_rejected = 0 AND NULLIF(customer_key, N'') IS NOT NULL
        ), agg AS (
            SELECT customer_key, MIN(order_ts) AS first_order_at, MAX(order_ts) AS last_order_at FROM o GROUP BY customer_key
        ), latest AS (
            SELECT customer_key, country_code, city, ROW_NUMBER() OVER (PARTITION BY customer_key ORDER BY order_ts DESC) AS rn FROM o
        )
        MERGE dw.dim_customer AS t
        USING (SELECT a.customer_key, l.country_code, l.city, a.first_order_at, a.last_order_at
               FROM agg a JOIN latest l ON l.customer_key = a.customer_key AND l.rn = 1) AS s
           ON t.customer_key = s.customer_key
        WHEN MATCHED THEN UPDATE SET
             country_code   = CASE WHEN s.last_order_at >= t.last_order_at THEN s.country_code ELSE t.country_code END,
             city           = CASE WHEN s.last_order_at >= t.last_order_at THEN s.city ELSE t.city END,
             first_order_at = CASE WHEN s.first_order_at < t.first_order_at THEN s.first_order_at ELSE t.first_order_at END,
             last_order_at  = CASE WHEN s.last_order_at > t.last_order_at THEN s.last_order_at ELSE t.last_order_at END
        WHEN NOT MATCHED THEN INSERT (customer_key, country_code, city, first_order_at, last_order_at, batch_id)
                              VALUES (s.customer_key, s.country_code, s.city, s.first_order_at, s.last_order_at, @batch_id);
        SET @rows = @@ROWCOUNT;
        EXEC etl.usp_step_end @log, @rows;
    END TRY
    BEGIN CATCH
        DECLARE @msg nvarchar(4000) = ERROR_MESSAGE();
        EXEC etl.usp_step_end @log, NULL, 'FAILED', @msg;
        THROW;
    END CATCH
END
GO

/* -----------------------------------------------------------------------------
   etl.usp_load_dim_campaign - SCD Type 1 (campaign renames overwrite)
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_dim_campaign
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @log int, @rows int;
    EXEC etl.usp_step_begin @batch_id, N'load_dim_campaign', @log OUTPUT;
    BEGIN TRY
        WITH latest AS (
            SELECT CONVERT(varchar(20), LOWER(TRIM(platform))) AS platform,
                   CONVERT(varchar(40), TRIM(campaign_id))       AS campaign_id,
                   CONVERT(nvarchar(200), TRIM(campaign_name))   AS campaign_name,
                   ROW_NUMBER() OVER (PARTITION BY platform, campaign_id ORDER BY TRY_CONVERT(date, report_date) DESC) AS rn
            FROM stg.ads_daily WHERE is_rejected = 0
        )
        MERGE dw.dim_campaign AS t
        USING (SELECT l.platform, l.campaign_id, l.campaign_name, c.channel_sk
               FROM latest l JOIN dw.dim_channel c ON c.channel_code = l.platform WHERE l.rn = 1) AS s
           ON t.platform = s.platform AND t.campaign_id = s.campaign_id
        WHEN MATCHED AND t.campaign_name <> s.campaign_name THEN UPDATE SET campaign_name = s.campaign_name
        WHEN NOT MATCHED THEN INSERT (platform, campaign_id, campaign_name, channel_sk, batch_id)
                              VALUES (s.platform, s.campaign_id, s.campaign_name, s.channel_sk, @batch_id);
        SET @rows = @@ROWCOUNT;
        EXEC etl.usp_step_end @log, @rows;
    END TRY
    BEGIN CATCH
        DECLARE @msg nvarchar(4000) = ERROR_MESSAGE();
        EXEC etl.usp_step_end @log, NULL, 'FAILED', @msg;
        THROW;
    END CATCH
END
GO
