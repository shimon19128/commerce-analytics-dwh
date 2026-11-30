/* =============================================================================
   05_data_quality.sql - rule-driven data-quality framework

   * dq.rule          catalogue of rules (code, description, severity)
   * dq.issue         every violation, with the offending record as JSON
                      ERROR   -> the staging row is quarantined (never reaches dw)
                      WARNING -> the row is loaded, the issue is logged for follow-up
   * dq.check_result  rows checked / failed per rule per batch (trend over time)

   The rules are evaluated set-based, in a deliberate order: order-level rules
   first, because "orphan line" means "line whose order is not valid".
   The same rules are implemented independently in Python
   (generator/generate_sample_data.py -> reference_dq); the test suite requires
   both implementations to agree exactly.
   ============================================================================= */
SET NOCOUNT ON;
GO
IF OBJECT_ID(N'dq.rule', N'U') IS NULL
CREATE TABLE dq.[rule]
(
    rule_code     varchar(40)    NOT NULL CONSTRAINT pk_dq_rule PRIMARY KEY,
    source_table  sysname        NOT NULL,
    severity      varchar(10)    NOT NULL CONSTRAINT ck_dq_rule_severity CHECK (severity IN ('ERROR','WARNING')),
    description   nvarchar(400)  NOT NULL,
    is_active     bit            NOT NULL CONSTRAINT df_dq_rule_active DEFAULT 1
);
GO
MERGE dq.[rule] AS t
USING (VALUES
  ('ORD_DUPLICATE',            'stg.orders',      'ERROR',   N'Order delivered more than once (e.g. overlapping exports); the first occurrence is kept.'),
  ('ORD_INVALID_DATE',         'stg.orders',      'ERROR',   N'Created at is not a valid timestamp (e.g. file re-saved in Excel) or lies in the future.'),
  ('ORD_UNSUPPORTED_CURRENCY', 'stg.orders',      'ERROR',   N'Order is not in ILS (e.g. Shopify Markets) - not supported by the reporting model.'),
  ('LINE_DUPLICATE',           'stg.order_lines', 'ERROR',   N'Same order line delivered more than once; the first occurrence is kept.'),
  ('LINE_ORPHAN',              'stg.order_lines', 'ERROR',   N'Line belongs to an order that is missing from the delivery or was quarantined.'),
  ('LINE_UNKNOWN_SKU',         'stg.order_lines', 'ERROR',   N'Line item could not be mapped to a catalogue SKU (custom item, renamed product, missing sku_map entry).'),
  ('LINE_INVALID_QTY',         'stg.order_lines', 'ERROR',   N'Quantity is not a positive whole number.'),
  ('ADS_NEGATIVE_SPEND',       'stg.ads_daily',   'ERROR',   N'Ad spend is negative (platform credit/adjustment row) - kept out of spend KPIs.'),
  ('COST_MISSING',             'dw.fact_sales',   'WARNING', N'No supplier cost valid on the order date for the product or one of its kit components - COGS unknown.')
) AS s (rule_code, source_table, severity, description)
   ON t.rule_code = s.rule_code
WHEN MATCHED THEN UPDATE SET source_table = s.source_table, severity = s.severity, description = s.description
WHEN NOT MATCHED THEN INSERT (rule_code, source_table, severity, description)
                      VALUES (s.rule_code, s.source_table, s.severity, s.description);
GO
IF OBJECT_ID(N'dq.issue', N'U') IS NULL
CREATE TABLE dq.issue
(
    issue_id      bigint IDENTITY(1,1) NOT NULL CONSTRAINT pk_dq_issue PRIMARY KEY,
    batch_id      int            NOT NULL CONSTRAINT fk_dq_issue_batch REFERENCES etl.batch (batch_id),
    rule_code     varchar(40)    NOT NULL CONSTRAINT fk_dq_issue_rule  REFERENCES dq.[rule] (rule_code),
    source_table  sysname        NOT NULL,
    stg_row_id    int            NULL,
    record_key    nvarchar(200)  NULL,
    record_json   nvarchar(max)  NULL,
    detected_at   datetime2(0)   NOT NULL CONSTRAINT df_dq_issue_detected DEFAULT SYSUTCDATETIME()
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'ix_dq_issue_batch_rule')
    CREATE INDEX ix_dq_issue_batch_rule ON dq.issue (batch_id, rule_code) INCLUDE (source_table, stg_row_id);
GO
IF OBJECT_ID(N'dq.check_result', N'U') IS NULL
CREATE TABLE dq.check_result
(
    batch_id      int          NOT NULL CONSTRAINT fk_dq_check_batch REFERENCES etl.batch (batch_id),
    rule_code     varchar(40)  NOT NULL CONSTRAINT fk_dq_check_rule  REFERENCES dq.[rule] (rule_code),
    rows_checked  int          NOT NULL,
    rows_failed   int          NOT NULL,
    checked_at    datetime2(0) NOT NULL CONSTRAINT df_dq_check_at DEFAULT SYSUTCDATETIME(),
    CONSTRAINT pk_dq_check_result PRIMARY KEY (batch_id, rule_code)
);
GO
/* Quarantine = issues raised by ERROR rules */
CREATE OR ALTER VIEW dq.v_quarantine AS
SELECT i.issue_id, i.batch_id, i.rule_code, r.description, i.source_table, i.stg_row_id,
       i.record_key, i.record_json, i.detected_at
FROM dq.issue i
JOIN dq.[rule] r ON r.rule_code = i.rule_code
WHERE r.severity = 'ERROR';
GO

/* -----------------------------------------------------------------------------
   dq.usp_record_result - write check_result and flag quarantined staging rows
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dq.usp_record_result
    @batch_id   int,
    @rule_code  varchar(40),
    @checked    int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @failed int = (SELECT COUNT(*) FROM dq.issue WHERE batch_id = @batch_id AND rule_code = @rule_code);
    MERGE dq.check_result AS t
    USING (SELECT @batch_id AS batch_id, @rule_code AS rule_code) AS s
       ON t.batch_id = s.batch_id AND t.rule_code = s.rule_code
    WHEN MATCHED THEN UPDATE SET rows_checked = @checked, rows_failed = @failed, checked_at = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN INSERT (batch_id, rule_code, rows_checked, rows_failed)
                          VALUES (@batch_id, @rule_code, @checked, @failed);
END
GO

/* -----------------------------------------------------------------------------
   dq.usp_flag_rejected - mark staging rows hit by one ERROR rule as rejected
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dq.usp_flag_rejected
    @batch_id   int,
    @rule_code  varchar(40)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @table sysname = (SELECT source_table FROM dq.[rule] WHERE rule_code = @rule_code);
    IF @table = 'stg.orders'
        UPDATE o SET is_rejected = 1 FROM stg.orders o
        WHERE EXISTS (SELECT 1 FROM dq.issue i WHERE i.batch_id = @batch_id AND i.rule_code = @rule_code AND i.stg_row_id = o.stg_row_id);
    ELSE IF @table = 'stg.order_lines'
        UPDATE l SET is_rejected = 1 FROM stg.order_lines l
        WHERE EXISTS (SELECT 1 FROM dq.issue i WHERE i.batch_id = @batch_id AND i.rule_code = @rule_code AND i.stg_row_id = l.stg_row_id);
    ELSE IF @table = 'stg.ads_daily'
        UPDATE a SET is_rejected = 1 FROM stg.ads_daily a
        WHERE EXISTS (SELECT 1 FROM dq.issue i WHERE i.batch_id = @batch_id AND i.rule_code = @rule_code AND i.stg_row_id = a.stg_row_id);
END
GO

/* -----------------------------------------------------------------------------
   dq.usp_run_checks - pre-load rules on staging (runs before any dw load)
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dq.usp_run_checks
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @log int, @n int, @issues int;
    EXEC etl.usp_step_begin @batch_id, N'dq_run_checks', @log OUTPUT;
    BEGIN TRY
        BEGIN TRANSACTION;
        UPDATE stg.orders      SET is_rejected = 0;
        UPDATE stg.order_lines SET is_rejected = 0;
        UPDATE stg.ads_daily   SET is_rejected = 0;
        DELETE dq.issue WHERE batch_id = @batch_id AND rule_code <> 'COST_MISSING';

        /* ---------- ORD_DUPLICATE: keep the first occurrence (file order) */
        SET @n = (SELECT COUNT(*) FROM stg.orders);
        WITH d AS (SELECT stg_row_id, ROW_NUMBER() OVER (PARTITION BY order_name ORDER BY stg_row_id) AS rn FROM stg.orders)
        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'ORD_DUPLICATE', 'stg.orders', o.stg_row_id, o.order_name,
               (SELECT o.order_name, o.created_at_local, o.total, o.source_file FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.orders o JOIN d ON d.stg_row_id = o.stg_row_id
        WHERE d.rn > 1;
        EXEC dq.usp_flag_rejected @batch_id, 'ORD_DUPLICATE';
        EXEC dq.usp_record_result @batch_id, 'ORD_DUPLICATE', @n;

        /* ---------- ORD_INVALID_DATE */
        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'ORD_INVALID_DATE', 'stg.orders', o.stg_row_id, o.order_name,
               (SELECT o.order_name, o.created_at_local, o.source_file FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.orders o
        WHERE o.is_rejected = 0
          AND (   TRY_CONVERT(datetime2(0), o.created_at_local, 126) IS NULL
               OR TRY_CONVERT(datetime2(0), o.created_at_utc, 127) IS NULL
               OR TRY_CONVERT(datetime2(0), o.created_at_utc, 127) > DATEADD(day, 1, SYSUTCDATETIME()));
        EXEC dq.usp_flag_rejected @batch_id, 'ORD_INVALID_DATE';
        EXEC dq.usp_record_result @batch_id, 'ORD_INVALID_DATE', @n;

        /* ---------- ORD_UNSUPPORTED_CURRENCY */
        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'ORD_UNSUPPORTED_CURRENCY', 'stg.orders', o.stg_row_id, o.order_name,
               (SELECT o.order_name, o.currency, o.total FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.orders o
        WHERE o.is_rejected = 0 AND ISNULL(o.currency, N'') <> N'ILS';
        EXEC dq.usp_flag_rejected @batch_id, 'ORD_UNSUPPORTED_CURRENCY';
        EXEC dq.usp_record_result @batch_id, 'ORD_UNSUPPORTED_CURRENCY', @n;

        /* ---------- LINE_DUPLICATE first; the other line rules run on unique lines */
        SET @n = (SELECT COUNT(*) FROM stg.order_lines);
        WITH d AS (SELECT stg_row_id, ROW_NUMBER() OVER (PARTITION BY order_name, line_no ORDER BY stg_row_id) AS rn
                   FROM stg.order_lines)
        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'LINE_DUPLICATE', 'stg.order_lines', l.stg_row_id, CONCAT(l.order_name, N'-', l.line_no),
               (SELECT l.order_name, l.line_no, l.source_file FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.order_lines l JOIN d ON d.stg_row_id = l.stg_row_id
        WHERE d.rn > 1;
        EXEC dq.usp_flag_rejected @batch_id, 'LINE_DUPLICATE';
        EXEC dq.usp_record_result @batch_id, 'LINE_DUPLICATE', @n;

        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'LINE_ORPHAN', 'stg.order_lines', l.stg_row_id, CONCAT(l.order_name, N'-', l.line_no),
               (SELECT l.order_name, l.line_no, l.lineitem_name FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.order_lines l
        WHERE l.is_rejected = 0
          AND NOT EXISTS (SELECT 1 FROM stg.orders o WHERE o.order_name = l.order_name AND o.is_rejected = 0);

        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'LINE_UNKNOWN_SKU', 'stg.order_lines', l.stg_row_id, CONCAT(l.order_name, N'-', l.line_no),
               (SELECT l.order_name, l.line_no, l.lineitem_name, l.sku FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.order_lines l
        WHERE l.is_rejected = 0
          AND NOT EXISTS (SELECT 1 FROM stg.products p WHERE p.sku = l.sku AND NULLIF(p.sku, N'') IS NOT NULL)
          AND NOT EXISTS (SELECT 1 FROM dw.dim_product p WHERE p.sku = l.sku);

        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'LINE_INVALID_QTY', 'stg.order_lines', l.stg_row_id, CONCAT(l.order_name, N'-', l.line_no),
               (SELECT l.order_name, l.line_no, l.quantity FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.order_lines l
        WHERE l.is_rejected = 0 AND ISNULL(TRY_CONVERT(int, l.quantity), 0) <= 0;

        EXEC dq.usp_flag_rejected @batch_id, 'LINE_ORPHAN';
        EXEC dq.usp_flag_rejected @batch_id, 'LINE_UNKNOWN_SKU';
        EXEC dq.usp_flag_rejected @batch_id, 'LINE_INVALID_QTY';
        EXEC dq.usp_record_result @batch_id, 'LINE_ORPHAN', @n;
        EXEC dq.usp_record_result @batch_id, 'LINE_UNKNOWN_SKU', @n;
        EXEC dq.usp_record_result @batch_id, 'LINE_INVALID_QTY', @n;

        /* ---------- ADS_NEGATIVE_SPEND */
        SET @n = (SELECT COUNT(*) FROM stg.ads_daily);
        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'ADS_NEGATIVE_SPEND', 'stg.ads_daily', a.stg_row_id,
               CONCAT(a.platform, N'|', a.campaign_id, N'|', a.report_date),
               (SELECT a.platform, a.report_date, a.campaign_name, a.spend FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM stg.ads_daily a
        WHERE TRY_CONVERT(decimal(18,2), a.spend) < 0;
        EXEC dq.usp_flag_rejected @batch_id, 'ADS_NEGATIVE_SPEND';
        EXEC dq.usp_record_result @batch_id, 'ADS_NEGATIVE_SPEND', @n;

        COMMIT;
        SET @issues = (SELECT COUNT(*) FROM dq.issue WHERE batch_id = @batch_id);
        EXEC etl.usp_step_end @log, @issues;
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
   dq.usp_run_post_load_checks - WARNING rules evaluated on loaded facts
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dq.usp_run_post_load_checks
    @batch_id int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @log int, @n int;
    EXEC etl.usp_step_begin @batch_id, N'dq_post_load_checks', @log OUTPUT;
    BEGIN TRY
        DELETE dq.issue WHERE batch_id = @batch_id AND rule_code = 'COST_MISSING';
        SET @n = (SELECT COUNT(*) FROM dw.fact_sales WHERE batch_id = @batch_id);

        INSERT dq.issue (batch_id, rule_code, source_table, stg_row_id, record_key, record_json)
        SELECT @batch_id, 'COST_MISSING', 'dw.fact_sales', NULL, f.order_line_key,
               (SELECT f.order_line_key, p.sku, f.order_ts_local FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
        FROM dw.fact_sales f
        JOIN dw.dim_product p ON p.product_sk = f.product_sk
        WHERE f.batch_id = @batch_id AND f.cogs_ils IS NULL;
        DECLARE @warnings int = @@ROWCOUNT;
        EXEC dq.usp_record_result @batch_id, 'COST_MISSING', @n;

        EXEC etl.usp_step_end @log, @warnings;
    END TRY
    BEGIN CATCH
        DECLARE @msg nvarchar(4000) = ERROR_MESSAGE();
        EXEC etl.usp_step_end @log, NULL, 'FAILED', @msg;
        THROW;
    END CATCH
END
GO
