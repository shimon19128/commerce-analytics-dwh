/* =============================================================================
   deploy.sql - deploys the complete warehouse (sqlcmd mode)

   Run from the repository root:
     sqlcmd -S <server> -E -C -b -i sql/deploy.sql -v DatabaseName=CommerceDWH
   (SSMS: Query > SQLCMD Mode, set the variable, execute.)
   Re-runnable: tables are created if missing, code objects are CREATE OR ALTER.
   ============================================================================= */
:on error exit
:r sql/01_database.sql
:r sql/02_etl_framework.sql
:r sql/03_staging.sql
:r sql/04_dw_model.sql
:r sql/05_data_quality.sql
:r sql/06_etl_dimensions.sql
:r sql/07_etl_facts.sql
:r sql/08_pipeline.sql
:r sql/09_marts.sql
:r sql/10_security.sql
:r sql/11_operations.sql
PRINT 'Deployment of $(DatabaseName) completed.';
GO
