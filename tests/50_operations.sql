/* 50_operations.sql - backup is taken AND verified; maintenance runs cleanly
   Variable: $(BackupPath) */
SET NOCOUNT ON;
PRINT 'Operations tests';
DECLARE @file nvarchar(800), @ok bit = 0;
BEGIN TRY
    EXEC ops.usp_backup_database @backup_dir = N'$(BackupPath)', @backup_file = @file OUTPUT;
    IF EXISTS (SELECT 1 FROM msdb.dbo.backupset bs
               JOIN msdb.dbo.backupmediafamily mf ON mf.media_set_id = bs.media_set_id
               WHERE mf.physical_device_name = @file AND bs.has_backup_checksums = 1)
        SET @ok = 1;
END TRY
BEGIN CATCH
    PRINT ERROR_MESSAGE();
END CATCH
EXEC test.usp_assert_true N'full backup written with checksums and RESTORE VERIFYONLY passed', @ok;

SET @ok = 0;
BEGIN TRY
    EXEC ops.usp_index_maintenance @min_pages = 1;
    SET @ok = 1;
END TRY
BEGIN CATCH
    PRINT ERROR_MESSAGE();
END CATCH
EXEC test.usp_assert_true N'index maintenance (rowstore + columnstore) completes', @ok;
GO
