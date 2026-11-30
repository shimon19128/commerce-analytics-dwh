/* =============================================================================
   01_database.sql - create the warehouse database and its schemas
   Run through sql/deploy.sql (sqlcmd mode). Variable: $(DatabaseName)
   ============================================================================= */
SET NOCOUNT ON;
USE master;
GO
IF DB_ID(N'$(DatabaseName)') IS NULL
BEGIN
    CREATE DATABASE [$(DatabaseName)];
    PRINT 'Created database $(DatabaseName)';
END
GO
-- SIMPLE for the demo/CI environment. Production would use FULL recovery with
-- log backups (see sql/11_operations.sql for the backup procedure).
ALTER DATABASE [$(DatabaseName)] SET RECOVERY SIMPLE;
ALTER DATABASE [$(DatabaseName)] SET PAGE_VERIFY CHECKSUM;
GO
USE [$(DatabaseName)];
GO
/* Layered schemas - each layer has one responsibility and its own permissions:
     stg   raw landing area, every column as text exactly as delivered
     dq    data-quality rules, check results and the issue / quarantine log
     dw    conformed star schema (dimensions + facts) - the single source of truth
     mart  business-facing views consumed by Power BI
     etl   pipeline procedures, batch and step logging
     ops   operations: backup and index maintenance                          */
IF SCHEMA_ID(N'stg')  IS NULL EXEC(N'CREATE SCHEMA stg');
IF SCHEMA_ID(N'dq')   IS NULL EXEC(N'CREATE SCHEMA dq');
IF SCHEMA_ID(N'dw')   IS NULL EXEC(N'CREATE SCHEMA dw');
IF SCHEMA_ID(N'mart') IS NULL EXEC(N'CREATE SCHEMA mart');
IF SCHEMA_ID(N'etl')  IS NULL EXEC(N'CREATE SCHEMA etl');
IF SCHEMA_ID(N'ops')  IS NULL EXEC(N'CREATE SCHEMA ops');
GO
