/* =============================================================================
   03_staging.sql - raw landing tables + bulk load procedure
   Input: the load-ready files written by ingest/prepare.py
          (UTF-16LE with BOM, pipe-delimited, CRLF -> BULK INSERT DATAFILETYPE='widechar').
   The CRLF row terminator is spelled per host OS: on Windows BULK INSERT reads
   '\n' as CRLF (and '\r\n' matches nothing), on Linux it needs '\r\n'. Verified on
   SQL Server 2022 for Windows (local) and for Linux (CI).
   Design decision: every column lands as NVARCHAR, exactly as delivered. A
   malformed value must never make the load fail and lose the rest of the file;
   it is caught and quarantined by the dq layer. Each table has an identity row
   id (traceability into the issue log) and a load view exposing only the file
   columns, so BULK INSERT can target it.
   No personal data exists in staging: prepare.py removes it at the edge.
   ============================================================================= */
SET NOCOUNT ON;
GO
IF OBJECT_ID(N'stg.orders', N'U') IS NULL
CREATE TABLE stg.orders
(
    stg_row_id        int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_orders PRIMARY KEY,
    order_name        nvarchar(50)  NULL,
    shopify_order_id  nvarchar(50)  NULL,
    created_at_local  nvarchar(50)  NULL,
    created_at_utc    nvarchar(50)  NULL,
    customer_key      nvarchar(64)  NULL,
    billing_city      nvarchar(100) NULL,
    billing_country   nvarchar(10)  NULL,
    currency          nvarchar(10)  NULL,
    subtotal          nvarchar(50)  NULL,
    shipping          nvarchar(50)  NULL,
    taxes             nvarchar(50)  NULL,
    total             nvarchar(50)  NULL,
    discount_code     nvarchar(100) NULL,
    discount_amount   nvarchar(50)  NULL,
    financial_status  nvarchar(50)  NULL,
    refunded_amount   nvarchar(50)  NULL,
    cancelled_at      nvarchar(50)  NULL,
    tags              nvarchar(400) NULL,
    utm_source        nvarchar(100) NULL,
    source_file       nvarchar(260) NULL,
    is_rejected       bit NOT NULL CONSTRAINT df_stg_orders_rej DEFAULT 0
);
GO
IF OBJECT_ID(N'stg.order_lines', N'U') IS NULL
CREATE TABLE stg.order_lines
(
    stg_row_id     int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_order_lines PRIMARY KEY,
    order_name     nvarchar(50)  NULL,
    line_no        nvarchar(10)  NULL,
    lineitem_name  nvarchar(400) NULL,
    sku            nvarchar(50)  NULL,
    variant        nvarchar(200) NULL,
    quantity       nvarchar(50)  NULL,
    unit_price     nvarchar(50)  NULL,
    line_discount  nvarchar(50)  NULL,
    source_file    nvarchar(260) NULL,
    is_rejected    bit NOT NULL CONSTRAINT df_stg_lines_rej DEFAULT 0
);
GO
IF OBJECT_ID(N'stg.products', N'U') IS NULL
CREATE TABLE stg.products
(
    stg_row_id     int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_products PRIMARY KEY,
    sku            nvarchar(50)  NULL,
    handle         nvarchar(200) NULL,
    title          nvarchar(400) NULL,
    product_type   nvarchar(100) NULL,
    status         nvarchar(50)  NULL,
    list_price     nvarchar(50)  NULL,
    variant_count  nvarchar(10)  NULL
);
GO
IF OBJECT_ID(N'stg.ads_daily', N'U') IS NULL
CREATE TABLE stg.ads_daily
(
    stg_row_id        int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_ads_daily PRIMARY KEY,
    platform          nvarchar(20)  NULL,
    report_date       nvarchar(50)  NULL,
    campaign_id       nvarchar(50)  NULL,
    campaign_name     nvarchar(400) NULL,
    currency          nvarchar(10)  NULL,
    spend             nvarchar(50)  NULL,
    impressions       nvarchar(50)  NULL,
    clicks            nvarchar(50)  NULL,
    conversions       nvarchar(50)  NULL,
    conversion_value  nvarchar(50)  NULL,
    is_rejected       bit NOT NULL CONSTRAINT df_stg_ads_rej DEFAULT 0
);
GO
IF OBJECT_ID(N'stg.shipments', N'U') IS NULL
CREATE TABLE stg.shipments
(
    stg_row_id         int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_shipments PRIMARY KEY,
    order_name         nvarchar(50) NULL,
    shipped_at         nvarchar(50) NULL,
    shipping_cost_usd  nvarchar(50) NULL
);
GO
IF OBJECT_ID(N'stg.supplier_costs', N'U') IS NULL
CREATE TABLE stg.supplier_costs
(
    stg_row_id     int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_supplier_costs PRIMARY KEY,
    sku            nvarchar(50) NULL,
    valid_from     nvarchar(50) NULL,
    unit_cost_usd  nvarchar(50) NULL
);
GO
IF OBJECT_ID(N'stg.fx_rates', N'U') IS NULL
CREATE TABLE stg.fx_rates
(
    stg_row_id    int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_fx_rates PRIMARY KEY,
    rate_date     nvarchar(50) NULL,
    currency      nvarchar(10) NULL,
    ils_per_unit  nvarchar(50) NULL
);
GO
IF OBJECT_ID(N'stg.bundle_components', N'U') IS NULL
CREATE TABLE stg.bundle_components
(
    stg_row_id     int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_bundle_components PRIMARY KEY,
    kit_sku        nvarchar(50) NULL,
    component_sku  nvarchar(50) NULL,
    quantity       nvarchar(10) NULL
);
GO
IF OBJECT_ID(N'stg.channel_rules', N'U') IS NULL
CREATE TABLE stg.channel_rules
(
    stg_row_id    int IDENTITY(1,1) NOT NULL CONSTRAINT pk_stg_channel_rules PRIMARY KEY,
    priority      nvarchar(10)  NULL,
    match_field   nvarchar(50)  NULL,
    match_type    nvarchar(20)  NULL,
    match_value   nvarchar(100) NULL,
    channel_code  nvarchar(30)  NULL
);
GO
/* ---- load views: file columns only, in file order ------------------------- */
CREATE OR ALTER VIEW stg.load_orders AS
SELECT order_name, shopify_order_id, created_at_local, created_at_utc, customer_key, billing_city, billing_country,
       currency, subtotal, shipping, taxes, total, discount_code, discount_amount, financial_status, refunded_amount,
       cancelled_at, tags, utm_source, source_file
FROM stg.orders;
GO
CREATE OR ALTER VIEW stg.load_order_lines AS
SELECT order_name, line_no, lineitem_name, sku, variant, quantity, unit_price, line_discount, source_file
FROM stg.order_lines;
GO
CREATE OR ALTER VIEW stg.load_products AS
SELECT sku, handle, title, product_type, status, list_price, variant_count FROM stg.products;
GO
CREATE OR ALTER VIEW stg.load_ads_daily AS
SELECT platform, report_date, campaign_id, campaign_name, currency, spend, impressions, clicks, conversions,
       conversion_value
FROM stg.ads_daily;
GO
CREATE OR ALTER VIEW stg.load_shipments AS
SELECT order_name, shipped_at, shipping_cost_usd FROM stg.shipments;
GO
CREATE OR ALTER VIEW stg.load_supplier_costs AS
SELECT sku, valid_from, unit_cost_usd FROM stg.supplier_costs;
GO
CREATE OR ALTER VIEW stg.load_fx_rates AS
SELECT rate_date, currency, ils_per_unit FROM stg.fx_rates;
GO
CREATE OR ALTER VIEW stg.load_bundle_components AS
SELECT kit_sku, component_sku, quantity FROM stg.bundle_components;
GO
CREATE OR ALTER VIEW stg.load_channel_rules AS
SELECT priority, match_field, match_type, match_value, channel_code FROM stg.channel_rules;
GO

/* -----------------------------------------------------------------------------
   etl.usp_load_staging - truncate staging and bulk-load one prepared folder.
   @data_path: folder on the SQL Server host (local path or UNC share).
   Requires ADMINISTER BULK OPERATIONS (granted to the SQL Agent ETL account).
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_staging
    @batch_id   int,
    @data_path  nvarchar(1000)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @log int, @rows int = 0, @sql nvarchar(max), @cnt int,
            @sep nchar(1) = CASE WHEN CHARINDEX(N'/', @data_path) > 0 THEN N'/' ELSE N'\' END,
            @rowterm nvarchar(10) = CASE WHEN (SELECT TOP (1) host_platform FROM sys.dm_os_host_info) = N'Windows'
                                         THEN N'\n' ELSE N'\r\n' END;
    EXEC etl.usp_step_begin @batch_id, N'load_staging', @log OUTPUT;
    BEGIN TRY
        IF RIGHT(@data_path, 1) NOT IN (N'/', N'\') SET @data_path += @sep;

        DECLARE @files TABLE (ord int IDENTITY, name sysname);
        INSERT @files (name) VALUES (N'orders'), (N'order_lines'), (N'products'), (N'ads_daily'), (N'shipments'),
                                    (N'supplier_costs'), (N'fx_rates'), (N'bundle_components'), (N'channel_rules');

        DECLARE @i int = 1, @n int = (SELECT COUNT(*) FROM @files), @name sysname;
        WHILE @i <= @n
        BEGIN
            SELECT @name = name FROM @files WHERE ord = @i;

            SET @sql = N'TRUNCATE TABLE stg.' + QUOTENAME(@name) + N';';
            EXEC sys.sp_executesql @sql;

            SET @sql = N'BULK INSERT stg.' + QUOTENAME(N'load_' + @name) +
                       N' FROM ''' + REPLACE(@data_path + @name + N'.txt', N'''', N'''''') + N'''' +
                       N' WITH (DATAFILETYPE = ''widechar'', FIELDTERMINATOR = ''|'', ROWTERMINATOR = ''' + @rowterm + N''',' +
                       N' FIRSTROW = 2, TABLOCK, MAXERRORS = 0);';
            EXEC sys.sp_executesql @sql;

            SET @sql = N'SELECT @c = COUNT(*) FROM stg.' + QUOTENAME(@name) + N';';
            EXEC sys.sp_executesql @sql, N'@c int OUTPUT', @c = @cnt OUTPUT;
            SET @rows += @cnt;
            SET @i += 1;
        END

        -- a delivery without orders is never "successful": usually a wrong path or file format
        IF NOT EXISTS (SELECT 1 FROM stg.orders)
            THROW 50010, 'No orders were loaded from the delivery folder - check @data_path and that prepare.py produced orders.txt.', 1;

        EXEC etl.usp_step_end @log, @rows;
    END TRY
    BEGIN CATCH
        DECLARE @msg nvarchar(4000) = ERROR_MESSAGE();
        EXEC etl.usp_step_end @log, NULL, 'FAILED', @msg;
        THROW;
    END CATCH
END
GO
