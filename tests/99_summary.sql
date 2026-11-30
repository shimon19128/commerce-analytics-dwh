/* 99_summary.sql - print the report and fail the build if anything failed */
SET NOCOUNT ON;
DECLARE @total int = (SELECT COUNT(*) FROM test.result),
        @failed int = (SELECT COUNT(*) FROM test.result WHERE passed = 0);
PRINT '==========================================================';
PRINT CONCAT('Assertions: ', @total, '   passed: ', @total - @failed, '   failed: ', @failed);
PRINT '==========================================================';
IF @failed > 0
BEGIN
    SELECT test_name, expected, actual FROM test.result WHERE passed = 0;
    THROW 50000, 'One or more warehouse tests failed.', 1;
END
GO
