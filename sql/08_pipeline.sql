/* =============================================================================
   08_pipeline.sql - the orchestrator
   One call loads one delivery folder end to end:
     staging -> reference -> data quality -> dimensions -> facts -> post-load DQ
   Any failure marks the batch FAILED with the error, and re-raises it so the
   SQL Agent job fails visibly. Each step is transactional on its own and every
   load is idempotent, so the fix-and-rerun procedure is simply: run it again.
   ============================================================================= */
SET NOCOUNT ON;
GO
CREATE OR ALTER PROCEDURE etl.usp_run_pipeline
    @data_path     nvarchar(1000),
    @source_label  nvarchar(400) = NULL,
    @batch_id      int           = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    INSERT etl.batch (source_label) VALUES (COALESCE(@source_label, @data_path));
    SET @batch_id = SCOPE_IDENTITY();
    BEGIN TRY
        EXEC etl.usp_load_staging        @batch_id, @data_path;
        EXEC etl.usp_load_reference      @batch_id;
        EXEC dq.usp_run_checks           @batch_id;
        EXEC etl.usp_load_dim_product    @batch_id;
        EXEC etl.usp_load_dim_customer   @batch_id;
        EXEC etl.usp_load_dim_campaign   @batch_id;
        EXEC etl.usp_load_fact_sales     @batch_id;
        EXEC etl.usp_load_fact_ad_spend  @batch_id;
        EXEC dq.usp_run_post_load_checks @batch_id;

        UPDATE etl.batch SET status = 'SUCCEEDED', finished_at = SYSUTCDATETIME() WHERE batch_id = @batch_id;
        PRINT CONCAT('Batch ', @batch_id, ' succeeded.');
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        UPDATE etl.batch
           SET status = 'FAILED', finished_at = SYSUTCDATETIME(), error_message = ERROR_MESSAGE()
         WHERE batch_id = @batch_id;
        THROW;
    END CATCH
END
GO
/* Monitoring view: one row per batch with duration and issue counts */
CREATE OR ALTER VIEW etl.v_batch_overview AS
SELECT b.batch_id, b.source_label, b.status, b.started_at, b.finished_at,
       DATEDIFF(second, b.started_at, b.finished_at) AS duration_sec,
       (SELECT COUNT(*) FROM etl.step_log s WHERE s.batch_id = b.batch_id AND s.status = 'FAILED') AS failed_steps,
       (SELECT COUNT(*) FROM dq.issue i JOIN dq.[rule] r ON r.rule_code = i.rule_code
         WHERE i.batch_id = b.batch_id AND r.severity = 'ERROR')   AS quarantined_rows,
       (SELECT COUNT(*) FROM dq.issue i JOIN dq.[rule] r ON r.rule_code = i.rule_code
         WHERE i.batch_id = b.batch_id AND r.severity = 'WARNING') AS warnings,
       b.error_message
FROM etl.batch b;
GO
