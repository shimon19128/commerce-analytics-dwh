/* =============================================================================
   02_etl_framework.sql - batch control and step-level audit logging
   Every pipeline run is a batch; every procedure logs a step with timing,
   row counts and the error message on failure. This is what an operator
   looks at first when something goes wrong at 02:00.
   ============================================================================= */
SET NOCOUNT ON;
GO
IF OBJECT_ID(N'etl.batch', N'U') IS NULL
CREATE TABLE etl.batch
(
    batch_id       int IDENTITY(1,1) NOT NULL CONSTRAINT pk_etl_batch PRIMARY KEY,
    source_label   nvarchar(400)     NOT NULL,
    started_at     datetime2(0)      NOT NULL CONSTRAINT df_etl_batch_started DEFAULT SYSUTCDATETIME(),
    finished_at    datetime2(0)      NULL,
    status         varchar(20)       NOT NULL CONSTRAINT df_etl_batch_status DEFAULT 'RUNNING'
                   CONSTRAINT ck_etl_batch_status CHECK (status IN ('RUNNING','SUCCEEDED','FAILED')),
    error_message  nvarchar(4000)    NULL,
    started_by     sysname           NOT NULL CONSTRAINT df_etl_batch_user DEFAULT ORIGINAL_LOGIN()
);
GO
IF OBJECT_ID(N'etl.step_log', N'U') IS NULL
CREATE TABLE etl.step_log
(
    step_log_id    int IDENTITY(1,1) NOT NULL CONSTRAINT pk_etl_step_log PRIMARY KEY,
    batch_id       int               NOT NULL CONSTRAINT fk_step_log_batch REFERENCES etl.batch (batch_id),
    step_name      sysname           NOT NULL,
    started_at     datetime2(3)      NOT NULL CONSTRAINT df_step_log_started DEFAULT SYSUTCDATETIME(),
    finished_at    datetime2(3)      NULL,
    rows_affected  int               NULL,
    status         varchar(20)       NOT NULL CONSTRAINT df_step_log_status DEFAULT 'RUNNING'
                   CONSTRAINT ck_step_log_status CHECK (status IN ('RUNNING','SUCCEEDED','FAILED')),
    error_message  nvarchar(4000)    NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'ix_step_log_batch')
    CREATE INDEX ix_step_log_batch ON etl.step_log (batch_id) INCLUDE (step_name, status);
GO

CREATE OR ALTER PROCEDURE etl.usp_step_begin
    @batch_id     int,
    @step_name    sysname,
    @step_log_id  int OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    INSERT etl.step_log (batch_id, step_name) VALUES (@batch_id, @step_name);
    SET @step_log_id = SCOPE_IDENTITY();
END
GO

CREATE OR ALTER PROCEDURE etl.usp_step_end
    @step_log_id    int,
    @rows_affected  int            = NULL,
    @status         varchar(20)    = 'SUCCEEDED',
    @error_message  nvarchar(4000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE etl.step_log
       SET finished_at   = SYSUTCDATETIME(),
           rows_affected = @rows_affected,
           status        = @status,
           error_message = @error_message
     WHERE step_log_id = @step_log_id;
END
GO
