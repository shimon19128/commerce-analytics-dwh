/* =============================================================================
   04_dw_model.sql - the dimensional model (Kimball star schema)

   Facts
     dw.fact_sales      grain: one order line          (Shopify)
     dw.fact_ad_spend   grain: one campaign per day    (Meta + Google)
   Dimensions
     dw.dim_date        calendar (Israel local date), conformed across both facts
     dw.dim_product     SCD Type 2 - price/name history is preserved
     dw.dim_customer    SCD Type 1 - pseudonymised (SHA-256 key, no e-mail stored)
     dw.dim_channel     marketing channel (conformed: links sales to ad spend)
     dw.dim_campaign    ad campaign, per platform
   Reference / configuration
     dw.bundle_component  kit -> component products (kit COGS, physical demand)
     dw.channel_rule      how an order is attributed to a channel (data, not code)
     dw.fx_rate           Bank of Israel rate, ILS per unit of foreign currency
     dw.vat_rate          Israeli VAT by effective date (prices are VAT-inclusive)
     dw.product_cost      effective-dated supplier unit cost (USD)
   All reported money is ILS excluding VAT.
   ============================================================================= */
SET NOCOUNT ON;
GO
/* ---------------------------------------------------------------- dimensions */
IF OBJECT_ID(N'dw.dim_date', N'U') IS NULL
CREATE TABLE dw.dim_date
(
    date_key      int          NOT NULL CONSTRAINT pk_dim_date PRIMARY KEY,   -- yyyymmdd
    [date]        date         NOT NULL CONSTRAINT uq_dim_date_date UNIQUE,
    [year]        smallint     NOT NULL,
    [quarter]     tinyint      NOT NULL,
    [month]       tinyint      NOT NULL,
    month_name    varchar(10)  NOT NULL,
    year_month    char(7)      NOT NULL,                                       -- 2026-07
    iso_week      tinyint      NOT NULL,
    day_of_month  tinyint      NOT NULL,
    day_of_week   tinyint      NOT NULL,                                       -- 1 = Sunday (Israeli week)
    day_name      varchar(10)  NOT NULL,
    is_weekend    bit          NOT NULL                                        -- Friday/Saturday
);
GO
IF OBJECT_ID(N'dw.dim_product', N'U') IS NULL
CREATE TABLE dw.dim_product
(
    product_sk      int IDENTITY(1,1) NOT NULL CONSTRAINT pk_dim_product PRIMARY KEY,
    sku             varchar(40)    NOT NULL,
    product_name    nvarchar(200)  NOT NULL,
    handle          nvarchar(200)  NOT NULL,
    product_type    nvarchar(100)  NOT NULL,
    is_kit          bit            NOT NULL,
    list_price_ils  decimal(10,2)  NOT NULL,          -- VAT-inclusive shelf price
    variant_count   smallint       NOT NULL,
    status          varchar(20)    NOT NULL,
    row_hash        varbinary(32)  NOT NULL,
    valid_from      datetime2(0)   NOT NULL,
    valid_to        datetime2(0)   NULL,
    is_current      bit            NOT NULL,
    batch_id        int            NOT NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'uq_dim_product_current')
    CREATE UNIQUE INDEX uq_dim_product_current ON dw.dim_product (sku) WHERE is_current = 1;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'ix_dim_product_sku_validity')
    CREATE INDEX ix_dim_product_sku_validity ON dw.dim_product (sku, valid_from) INCLUDE (valid_to, product_sk);
GO
IF OBJECT_ID(N'dw.dim_customer', N'U') IS NULL
CREATE TABLE dw.dim_customer
(
    customer_sk     int IDENTITY(1,1) NOT NULL CONSTRAINT pk_dim_customer PRIMARY KEY,
    customer_key    char(64)       NOT NULL CONSTRAINT uq_dim_customer_key UNIQUE,  -- SHA-256(lower(email))
    country_code    char(2)        NOT NULL,
    city            nvarchar(100)  MASKED WITH (FUNCTION = 'default()') NOT NULL,
    first_order_at  datetime2(0)   NOT NULL,
    last_order_at   datetime2(0)   NOT NULL,
    batch_id        int            NOT NULL
);
GO
IF OBJECT_ID(N'dw.dim_channel', N'U') IS NULL
CREATE TABLE dw.dim_channel
(
    channel_sk    tinyint       NOT NULL CONSTRAINT pk_dim_channel PRIMARY KEY,
    channel_code  varchar(30)   NOT NULL CONSTRAINT uq_dim_channel_code UNIQUE,
    channel_name  nvarchar(50)  NOT NULL,
    is_paid       bit           NOT NULL
);
GO
MERGE dw.dim_channel AS t
USING (VALUES (1, 'meta',           N'Meta Ads',          1),
              (2, 'google',         N'Google Ads',        1),
              (3, 'organic_social', N'Organic social',    0),
              (4, 'email',          N'Email',             0),
              (5, 'partner',        N'Partner referrals', 0),
              (6, 'b2b',            N'B2B',               0),
              (7, 'direct',         N'Direct / untracked',0),
              (0, 'unknown',        N'Unknown',           0)) AS s (channel_sk, channel_code, channel_name, is_paid)
   ON t.channel_sk = s.channel_sk
WHEN MATCHED THEN UPDATE SET channel_code = s.channel_code, channel_name = s.channel_name, is_paid = s.is_paid
WHEN NOT MATCHED THEN INSERT (channel_sk, channel_code, channel_name, is_paid)
                      VALUES (s.channel_sk, s.channel_code, s.channel_name, s.is_paid);
GO
IF OBJECT_ID(N'dw.dim_campaign', N'U') IS NULL
CREATE TABLE dw.dim_campaign
(
    campaign_sk    int IDENTITY(1,1) NOT NULL CONSTRAINT pk_dim_campaign PRIMARY KEY,
    platform       varchar(20)    NOT NULL,
    campaign_id    varchar(40)    NOT NULL,
    campaign_name  nvarchar(200)  NOT NULL,
    channel_sk     tinyint        NOT NULL CONSTRAINT fk_dim_campaign_channel REFERENCES dw.dim_channel (channel_sk),
    batch_id       int            NOT NULL,
    CONSTRAINT uq_dim_campaign UNIQUE (platform, campaign_id)
);
GO
/* ---------------------------------------------------- reference / configuration */
IF OBJECT_ID(N'dw.bundle_component', N'U') IS NULL
CREATE TABLE dw.bundle_component
(
    kit_sku        varchar(40) NOT NULL,
    component_sku  varchar(40) NOT NULL,
    quantity       smallint    NOT NULL CONSTRAINT ck_bundle_qty CHECK (quantity > 0),
    CONSTRAINT pk_bundle_component PRIMARY KEY (kit_sku, component_sku)
);
GO
IF OBJECT_ID(N'dw.channel_rule', N'U') IS NULL
CREATE TABLE dw.channel_rule
(
    priority      int           NOT NULL CONSTRAINT pk_channel_rule PRIMARY KEY,
    match_field   varchar(30)   NOT NULL CONSTRAINT ck_channel_rule_field CHECK (match_field IN ('tag','discount_code','utm_source')),
    match_type    varchar(10)   NOT NULL CONSTRAINT ck_channel_rule_type  CHECK (match_type IN ('equals','prefix')),
    match_value   nvarchar(100) NOT NULL,
    channel_code  varchar(30)   NOT NULL
);
GO
IF OBJECT_ID(N'dw.fx_rate', N'U') IS NULL
CREATE TABLE dw.fx_rate
(
    rate_date     date           NOT NULL,
    currency      char(3)        NOT NULL,
    ils_per_unit  decimal(18,6)  NOT NULL CONSTRAINT ck_fx_rate_positive CHECK (ils_per_unit > 0),
    CONSTRAINT pk_fx_rate PRIMARY KEY (currency, rate_date)
);
GO
IF OBJECT_ID(N'dw.vat_rate', N'U') IS NULL
CREATE TABLE dw.vat_rate
(
    valid_from  date          NOT NULL CONSTRAINT pk_vat_rate PRIMARY KEY,
    rate        decimal(5,4)  NOT NULL
);
GO
MERGE dw.vat_rate AS t
USING (VALUES (CONVERT(date, '2015-10-01'), 0.17), (CONVERT(date, '2025-01-01'), 0.18)) AS s (valid_from, rate)
   ON t.valid_from = s.valid_from
WHEN MATCHED THEN UPDATE SET rate = s.rate
WHEN NOT MATCHED THEN INSERT (valid_from, rate) VALUES (s.valid_from, s.rate);
GO
IF OBJECT_ID(N'dw.product_cost', N'U') IS NULL
CREATE TABLE dw.product_cost
(
    sku            varchar(40)    NOT NULL,
    valid_from     date           NOT NULL,
    valid_to       date           NULL,          -- exclusive; NULL = still valid
    unit_cost_usd  decimal(10,2)  NOT NULL CONSTRAINT ck_product_cost_nonneg CHECK (unit_cost_usd >= 0),
    CONSTRAINT pk_product_cost PRIMARY KEY (sku, valid_from)
);
GO
/* --------------------------------------------------------------------- facts */
IF OBJECT_ID(N'dw.fact_sales', N'U') IS NULL
CREATE TABLE dw.fact_sales
(
    order_line_key        varchar(60)    NOT NULL,      -- order name + line number
    order_name            varchar(40)    NOT NULL,
    shopify_order_id      varchar(40)    NULL,
    order_date_key        int            NOT NULL CONSTRAINT fk_fact_sales_date     REFERENCES dw.dim_date (date_key),
    order_ts_local        datetime2(0)   NOT NULL,
    product_sk            int            NOT NULL CONSTRAINT fk_fact_sales_product  REFERENCES dw.dim_product (product_sk),
    customer_sk           int            NOT NULL CONSTRAINT fk_fact_sales_customer REFERENCES dw.dim_customer (customer_sk),
    channel_sk            tinyint        NOT NULL CONSTRAINT fk_fact_sales_channel  REFERENCES dw.dim_channel (channel_sk),
    variant               nvarchar(200)  NULL,
    discount_code         varchar(100)   NULL,
    quantity              int            NOT NULL,
    vat_rate              decimal(5,4)   NOT NULL,
    gross_incl_vat_ils    decimal(19,6)  NOT NULL,     -- quantity x shelf price, as paid
    discount_incl_vat_ils decimal(19,6)  NOT NULL,
    net_revenue_ils       decimal(19,6)  NOT NULL,     -- (gross - discount) / (1 + VAT)
    cogs_ils              decimal(19,6)  NULL,         -- NULL = a supplier cost is unknown (DQ warning)
    shipping_charged_ils  decimal(19,6)  NULL,         -- order shipping fee ex VAT, allocated by line revenue share
    shipping_cost_ils     decimal(19,6)  NULL,         -- courier invoice (USD -> ILS), allocated by line revenue share
    is_refunded           bit            NOT NULL,
    batch_id              int            NOT NULL,
    loaded_at             datetime2(0)   NOT NULL CONSTRAINT df_fact_sales_loaded DEFAULT SYSUTCDATETIME()
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'cci_fact_sales')
    CREATE CLUSTERED COLUMNSTORE INDEX cci_fact_sales ON dw.fact_sales;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'uq_fact_sales_line')
    CREATE UNIQUE NONCLUSTERED INDEX uq_fact_sales_line ON dw.fact_sales (order_line_key);
GO
IF OBJECT_ID(N'dw.fact_ad_spend', N'U') IS NULL
CREATE TABLE dw.fact_ad_spend
(
    date_key                        int            NOT NULL CONSTRAINT fk_fact_ads_date     REFERENCES dw.dim_date (date_key),
    campaign_sk                     int            NOT NULL CONSTRAINT fk_fact_ads_campaign REFERENCES dw.dim_campaign (campaign_sk),
    channel_sk                      tinyint        NOT NULL CONSTRAINT fk_fact_ads_channel  REFERENCES dw.dim_channel (channel_sk),
    spend_ils                       decimal(19,6)  NOT NULL,
    impressions                     int            NOT NULL,
    clicks                          int            NOT NULL,
    platform_conversions            decimal(18,2)  NOT NULL,   -- as claimed by the ad platform
    platform_conversion_value_ils   decimal(19,6)  NOT NULL,
    batch_id                        int            NOT NULL,
    loaded_at                       datetime2(0)   NOT NULL CONSTRAINT df_fact_ads_loaded DEFAULT SYSUTCDATETIME()
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'cci_fact_ad_spend')
    CREATE CLUSTERED COLUMNSTORE INDEX cci_fact_ad_spend ON dw.fact_ad_spend;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'uq_fact_ad_spend_grain')
    CREATE UNIQUE NONCLUSTERED INDEX uq_fact_ad_spend_grain ON dw.fact_ad_spend (date_key, campaign_sk);
GO

/* -----------------------------------------------------------------------------
   etl.usp_load_dim_date - set-based calendar generation (language independent)
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_load_dim_date
    @from date = '2025-01-01',
    @to   date = '2028-12-31'
AS
BEGIN
    SET NOCOUNT ON;
    WITH n AS (
        SELECT TOP (DATEDIFF(day, @from, @to) + 1)
               ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS i
        FROM sys.all_objects a CROSS JOIN sys.all_objects b
    ), d AS (
        SELECT DATEADD(day, i, @from) AS dt FROM n
    ), c AS (
        SELECT dt, ((DATEPART(weekday, dt) + @@DATEFIRST - 1) % 7) + 1 AS dow FROM d   -- 1 = Sunday
    )
    INSERT dw.dim_date (date_key, [date], [year], [quarter], [month], month_name, year_month, iso_week,
                        day_of_month, day_of_week, day_name, is_weekend)
    SELECT CONVERT(int, CONVERT(char(8), dt, 112)),
           dt,
           YEAR(dt),
           DATEPART(quarter, dt),
           MONTH(dt),
           CHOOSE(MONTH(dt), 'January','February','March','April','May','June','July',
                             'August','September','October','November','December'),
           CONVERT(char(7), dt, 126),
           DATEPART(iso_week, dt),
           DAY(dt),
           dow,
           CHOOSE(dow, 'Sunday','Monday','Tuesday','Wednesday','Thursday','Friday','Saturday'),
           CASE WHEN dow IN (6, 7) THEN 1 ELSE 0 END
    FROM c
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date x WHERE x.[date] = c.dt);
END
GO
EXEC etl.usp_load_dim_date;
GO
