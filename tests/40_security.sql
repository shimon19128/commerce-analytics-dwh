/* =============================================================================
   40_security.sql - prove the permission model with EXECUTE AS
   ============================================================================= */
SET NOCOUNT ON;
DECLARE @c bit;
PRINT 'Security tests';
DECLARE @ok bit, @city nvarchar(100);

-- BI reader can read the mart layer
SET @ok = 0;
EXECUTE AS USER = N'demo_bi_reader';
BEGIN TRY
    IF EXISTS (SELECT 1 FROM mart.v_daily_kpi) SET @ok = 1;
END TRY
BEGIN CATCH SET @ok = 0; END CATCH
REVERT;
EXEC test.usp_assert_true N'role_bi_reader can query mart views', @ok;

-- ... but not raw staging
SET @ok = 0;
EXECUTE AS USER = N'demo_bi_reader';
BEGIN TRY
    DECLARE @x int = (SELECT COUNT(*) FROM stg.shopify_orders);
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() = 229 SET @ok = 1;      -- permission denied
END CATCH
REVERT;
EXEC test.usp_assert_true N'role_bi_reader is denied raw staging (contains e-mails)', @ok;

-- ... and not the star schema directly
SET @ok = 0;
EXECUTE AS USER = N'demo_bi_reader';
BEGIN TRY
    DECLARE @y int = (SELECT COUNT(*) FROM dw.dim_customer);
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() = 229 SET @ok = 1;
END CATCH
REVERT;
EXEC test.usp_assert_true N'role_bi_reader cannot bypass the mart layer', @ok;

-- DW reader sees customers, but the city is masked (Dynamic Data Masking)
EXECUTE AS USER = N'demo_dw_reader';
SELECT TOP (1) @city = city FROM dw.dim_customer;
REVERT;
SET @c = CASE WHEN UPPER(@city) = N'XXXX' THEN 1 ELSE 0 END;
EXEC test.usp_assert_true N'role_dw_reader sees customer city masked', @c;

-- no e-mail address stored anywhere in the warehouse
SET @c = (SELECT CASE WHEN NOT EXISTS (
         SELECT 1 FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id
         WHERE SCHEMA_NAME(t.schema_id) = 'dw' AND c.name LIKE N'%mail%') THEN 1 ELSE 0 END);
EXEC test.usp_assert_true N'no column in dw stores an e-mail address', @c;
GO
