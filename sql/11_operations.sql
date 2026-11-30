/* =============================================================================
   11_operations.sql - DBA routines: verified backups and index maintenance
   ============================================================================= */
SET NOCOUNT ON;
GO
/* -----------------------------------------------------------------------------
   ops.usp_backup_database - full backup with CHECKSUM, then RESTORE VERIFYONLY.
   A backup that was never verified is a hope, not a backup.
   Compression is used where the edition supports it (not on Express).
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE ops.usp_backup_database
    @backup_dir      nvarchar(500),
    @backup_file     nvarchar(800) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @db sysname = DB_NAME(),
            @sep nchar(1) = CASE WHEN CHARINDEX(N'/', @backup_dir) > 0 THEN N'/' ELSE N'\' END,
            @compress bit = CASE WHEN CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) LIKE N'Express%' THEN 0 ELSE 1 END,
            @sql nvarchar(max);
    IF RIGHT(@backup_dir, 1) NOT IN (N'/', N'\') SET @backup_dir += @sep;
    SET @backup_file = @backup_dir + @db + N'_FULL_' + FORMAT(SYSUTCDATETIME(), 'yyyyMMdd_HHmmss') + N'.bak';

    SET @sql = N'BACKUP DATABASE ' + QUOTENAME(@db) + N' TO DISK = @f WITH INIT, CHECKSUM'
             + CASE WHEN @compress = 1 THEN N', COMPRESSION' ELSE N'' END
             + N', NAME = @n, STATS = 25;';
    EXEC sys.sp_executesql @sql, N'@f nvarchar(800), @n nvarchar(200)',
         @f = @backup_file, @n = N'CommerceDWH full backup';

    RESTORE VERIFYONLY FROM DISK = @backup_file WITH CHECKSUM;
    PRINT CONCAT(N'Backup verified: ', @backup_file);
END
GO

/* -----------------------------------------------------------------------------
   ops.usp_index_maintenance - fragmentation-driven, not blind rebuilds
     rowstore:    > 30% rebuild, 5-30% reorganize (only indexes > 1,000 pages)
     columnstore: reorganize to compress open delta row groups after loads
   ----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE ops.usp_index_maintenance
    @min_pages int = 1000
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @sql nvarchar(max) = N'';

    SELECT @sql += N'ALTER INDEX ' + QUOTENAME(i.name) + N' ON '
                 + QUOTENAME(SCHEMA_NAME(o.schema_id)) + N'.' + QUOTENAME(o.name)
                 + CASE WHEN ps.avg_fragmentation_in_percent > 30 THEN N' REBUILD;' ELSE N' REORGANIZE;' END
                 + NCHAR(10)
    FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') ps
    JOIN sys.indexes i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
    JOIN sys.objects o ON o.object_id = ps.object_id
    WHERE o.is_ms_shipped = 0 AND i.type IN (1, 2)
      AND ps.page_count >= @min_pages AND ps.avg_fragmentation_in_percent >= 5;

    SELECT @sql += N'ALTER INDEX ' + QUOTENAME(i.name) + N' ON '
                 + QUOTENAME(SCHEMA_NAME(o.schema_id)) + N'.' + QUOTENAME(o.name)
                 + N' REORGANIZE WITH (COMPRESS_ALL_ROW_GROUPS = ON);' + NCHAR(10)
    FROM sys.indexes i JOIN sys.objects o ON o.object_id = i.object_id
    WHERE o.is_ms_shipped = 0 AND i.type = 5;            -- clustered columnstore

    IF @sql <> N''
    BEGIN
        PRINT @sql;
        EXEC sys.sp_executesql @sql;
    END
    EXEC sys.sp_updatestats;
END
GO
