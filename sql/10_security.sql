/* =============================================================================
   10_security.sql - least-privilege access model

   role_bi_reader      Power BI / analysts: the mart layer only
   role_dq_analyst     data stewards: mart + dq (to investigate quarantined rows)
   role_dw_reader      engineers: read the star schema; customer city is masked
   role_etl_operator   operations: monitor batches, re-run DQ, read logs

   Raw staging is never readable by report users. Customer e-mails are never
   stored (pseudonymised key), and the city column is protected with Dynamic
   Data Masking for anyone without UNMASK. The demo users below have no login;
   they exist so the test suite can prove the permissions with EXECUTE AS.
   ============================================================================= */
SET NOCOUNT ON;
GO
IF DATABASE_PRINCIPAL_ID(N'role_bi_reader')    IS NULL CREATE ROLE role_bi_reader;
IF DATABASE_PRINCIPAL_ID(N'role_dq_analyst')   IS NULL CREATE ROLE role_dq_analyst;
IF DATABASE_PRINCIPAL_ID(N'role_dw_reader')    IS NULL CREATE ROLE role_dw_reader;
IF DATABASE_PRINCIPAL_ID(N'role_etl_operator') IS NULL CREATE ROLE role_etl_operator;
GO
GRANT SELECT ON SCHEMA::mart TO role_bi_reader;

GRANT SELECT ON SCHEMA::mart TO role_dq_analyst;
GRANT SELECT ON SCHEMA::dq   TO role_dq_analyst;

GRANT SELECT ON SCHEMA::dw   TO role_dw_reader;
GRANT SELECT ON SCHEMA::mart TO role_dw_reader;

GRANT SELECT  ON SCHEMA::etl TO role_etl_operator;
GRANT SELECT  ON SCHEMA::dq  TO role_etl_operator;
GRANT EXECUTE ON OBJECT::dq.usp_run_checks           TO role_etl_operator;
GRANT EXECUTE ON OBJECT::dq.usp_run_post_load_checks TO role_etl_operator;

-- explicit deny: no report-facing role may ever read raw staging
DENY SELECT ON SCHEMA::stg TO role_bi_reader;
DENY SELECT ON SCHEMA::stg TO role_dq_analyst;
DENY SELECT ON SCHEMA::stg TO role_dw_reader;
GO
-- demo principals (no login) used by tests/30_security_tests.sql
IF DATABASE_PRINCIPAL_ID(N'demo_bi_reader') IS NULL CREATE USER demo_bi_reader WITHOUT LOGIN;
IF DATABASE_PRINCIPAL_ID(N'demo_dw_reader') IS NULL CREATE USER demo_dw_reader WITHOUT LOGIN;
ALTER ROLE role_bi_reader ADD MEMBER demo_bi_reader;
ALTER ROLE role_dw_reader ADD MEMBER demo_dw_reader;
GO
