/* =============================================================================
   12_agent_jobs.sql - SQL Server Agent scheduling (optional, run separately)
     CommerceDWH - Nightly ETL          daily 02:00
     CommerceDWH - Index Maintenance    daily 03:30
     CommerceDWH - Weekly Full Backup   Sunday 04:00
   Variables: $(DatabaseName) $(DataPath) $(BackupPath)
   SQL Agent is not available on Express edition.
   ============================================================================= */
USE msdb;
GO
DECLARE @jobs TABLE (job_name sysname, step_cmd nvarchar(max), freq_interval int, active_start_time int);
INSERT @jobs VALUES
 (N'CommerceDWH - Nightly ETL',        N'EXEC etl.usp_run_pipeline @data_path = N''$(DataPath)'';', 1, 020000),
 (N'CommerceDWH - Index Maintenance',  N'EXEC ops.usp_index_maintenance;',                         1, 033000),
 (N'CommerceDWH - Weekly Full Backup', N'EXEC ops.usp_backup_database @backup_dir = N''$(BackupPath)'';', 1, 040000);

DECLARE @name sysname, @cmd nvarchar(max), @start int, @job_id uniqueidentifier;
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT job_name, step_cmd, active_start_time FROM @jobs;
OPEN c;
FETCH NEXT FROM c INTO @name, @cmd, @start;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @name)
        EXEC msdb.dbo.sp_delete_job @job_name = @name;
    SET @job_id = NULL;
    EXEC msdb.dbo.sp_add_job @job_name = @name, @enabled = 1,
         @description = N'Commerce Analytics DWH - see github.com/shimon19128/commerce-analytics-dwh',
         @job_id = @job_id OUTPUT;
    EXEC msdb.dbo.sp_add_jobstep @job_id = @job_id, @step_name = N'run', @subsystem = N'TSQL',
         @database_name = N'$(DatabaseName)', @command = @cmd, @retry_attempts = 1, @retry_interval = 10;
    IF @name LIKE N'%Weekly%'
        EXEC msdb.dbo.sp_add_jobschedule @job_id = @job_id, @name = N'weekly', @freq_type = 8,
             @freq_interval = 1, @freq_recurrence_factor = 1, @active_start_time = @start;   -- Sunday
    ELSE
        EXEC msdb.dbo.sp_add_jobschedule @job_id = @job_id, @name = N'daily', @freq_type = 4,
             @freq_interval = 1, @active_start_time = @start;
    EXEC msdb.dbo.sp_add_jobserver @job_id = @job_id, @server_name = N'(local)';
    FETCH NEXT FROM c INTO @name, @cmd, @start;
END
CLOSE c; DEALLOCATE c;
SELECT name, enabled FROM msdb.dbo.sysjobs WHERE name LIKE N'CommerceDWH%';
GO
