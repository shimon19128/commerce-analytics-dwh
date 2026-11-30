/* =============================================================================
   00_test_framework.sql - minimal assertion framework + expected values
   Every assertion is recorded in test.result; tests/99_summary.sql fails the
   build if any assertion failed (so one run reports every failure, not just
   the first). Expected values come from data/sample/expected.json, produced by
   the independent Python implementation of the DQ rules.
   Variable: $(RepoRoot)
   ============================================================================= */
SET NOCOUNT ON;
GO
IF SCHEMA_ID(N'test') IS NULL EXEC(N'CREATE SCHEMA test');
GO
IF OBJECT_ID(N'test.result', N'U') IS NULL
CREATE TABLE test.result
(
    result_id   int IDENTITY(1,1) PRIMARY KEY,
    test_name   nvarchar(300) NOT NULL,
    passed      bit           NOT NULL,
    expected    nvarchar(200) NULL,
    actual      nvarchar(200) NULL,
    run_at      datetime2(0)  NOT NULL DEFAULT SYSUTCDATETIME()
);
IF OBJECT_ID(N'test.expected', N'U') IS NULL
CREATE TABLE test.expected (doc nvarchar(max) NOT NULL);
IF OBJECT_ID(N'test.snapshot', N'U') IS NULL
CREATE TABLE test.snapshot (metric sysname PRIMARY KEY, value decimal(19,6) NOT NULL);
GO
TRUNCATE TABLE test.expected;
INSERT test.expected (doc)
SELECT BulkColumn FROM OPENROWSET(BULK N'$(RepoRoot)/data/sample/expected.json', SINGLE_CLOB) AS j;
GO
CREATE OR ALTER FUNCTION test.fn_expected (@path nvarchar(400))
RETURNS decimal(19,4)
AS
BEGIN
    RETURN (SELECT TRY_CONVERT(decimal(19,4), JSON_VALUE(doc, @path)) FROM test.expected);
END
GO
CREATE OR ALTER PROCEDURE test.usp_assert_equal
    @test_name nvarchar(300),
    @expected  decimal(19,4),
    @actual    decimal(19,4),
    @tolerance decimal(19,4) = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ok bit = CASE WHEN @expected IS NOT NULL AND @actual IS NOT NULL
                            AND ABS(@expected - @actual) <= @tolerance THEN 1 ELSE 0 END;
    INSERT test.result (test_name, passed, expected, actual)
    VALUES (@test_name, @ok, CONVERT(nvarchar(200), @expected), CONVERT(nvarchar(200), @actual));
    PRINT CONCAT(CASE WHEN @ok = 1 THEN N'  PASS  ' ELSE N'  FAIL  ' END, @test_name,
                 N'  (expected ', @expected, N', actual ', @actual, N')');
END
GO
CREATE OR ALTER PROCEDURE test.usp_assert_true
    @test_name nvarchar(300),
    @condition bit
AS
BEGIN
    SET NOCOUNT ON;
    INSERT test.result (test_name, passed) VALUES (@test_name, ISNULL(@condition, 0));
    PRINT CONCAT(CASE WHEN @condition = 1 THEN N'  PASS  ' ELSE N'  FAIL  ' END, @test_name);
END
GO
