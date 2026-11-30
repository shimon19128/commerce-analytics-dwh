#!/usr/bin/env bash
# Runs inside the SQL Server container (repo mounted at /repo).
# Deploy -> load batch_01 -> test -> reload batch_01 (idempotency) -> load batch_02 -> test
# -> security -> backup/maintenance -> agent jobs -> summary -> export marts.
set -euo pipefail
cd /repo
SQLCMD=(/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "${SA_PASSWORD}" -C -b -I)
DB=CommerceDWH
OUT=${OUT_DIR:-/tmp/out}
mkdir -p "$OUT"

step() { echo; echo "=== $* ==="; }

step "Deploy warehouse"
"${SQLCMD[@]}" -i sql/deploy.sql -v DatabaseName=$DB

step "Install test framework"
"${SQLCMD[@]}" -d $DB -i tests/00_test_framework.sql -v RepoRoot=/repo

run_batch() {
  step "Load $1"
  "${SQLCMD[@]}" -d $DB -Q "EXEC etl.usp_run_pipeline @data_path = N'/repo/data/load/$1/', @source_label = N'$2';"
}

run_batch batch_01 batch_01
"${SQLCMD[@]}" -d $DB -i tests/10_after_batch_01.sql
"${SQLCMD[@]}" -d $DB -i tests/20_idempotency_snapshot.sql
run_batch batch_01 "batch_01 (rerun)"
"${SQLCMD[@]}" -d $DB -i tests/21_idempotency_verify.sql
run_batch batch_02 batch_02
"${SQLCMD[@]}" -d $DB -i tests/30_after_all_batches.sql
"${SQLCMD[@]}" -d $DB -i tests/40_security.sql
"${SQLCMD[@]}" -d $DB -i tests/50_operations.sql -v BackupPath=/var/opt/mssql/data

step "Create SQL Agent jobs"
"${SQLCMD[@]}" -i sql/12_agent_jobs.sql -v DatabaseName=$DB DataPath=/repo/data/load/incoming/ BackupPath=/var/opt/mssql/data/

step "Test summary"
"${SQLCMD[@]}" -d $DB -i tests/99_summary.sql

step "Export mart views"
for v in v_daily_kpi v_product_profitability_monthly v_channel_performance_monthly v_customer_cohorts v_data_quality; do
  "${SQLCMD[@]}" -d $DB -W -s"|" -Q "SET NOCOUNT ON; SELECT * FROM mart.$v;" -o "$OUT/$v.txt"
done
"${SQLCMD[@]}" -d $DB -W -s"|" -Q "SET NOCOUNT ON; SELECT * FROM etl.v_batch_overview; SELECT * FROM test.result;" -o "$OUT/run_report.txt"
step "Mart snapshot (printed for the README dashboard preview)"
q() { echo "##MART $1"; "${SQLCMD[@]}" -d $DB -W -s"|" -h -1 -Q "SET NOCOUNT ON; $2"; echo "##END"; }
q monthly "SELECT year_month, SUM(orders), CAST(SUM(net_revenue_ils) AS int), CAST(SUM(gross_profit_ils) AS int), CAST(SUM(ad_spend_ils) AS int), CAST(SUM(contribution_margin_ils) AS int) FROM mart.v_daily_kpi GROUP BY year_month ORDER BY year_month;"
q products "SELECT sku, SUM(units), CAST(SUM(net_revenue_ils) AS int), CAST(SUM(contribution_margin_ils) AS int) FROM mart.v_product_profitability_monthly GROUP BY sku ORDER BY 3 DESC;"
q channels "SELECT channel_name, SUM(orders), CAST(SUM(net_revenue_ils) AS int), CAST(SUM(ad_spend_ils) AS int), CAST(SUM(platform_conversions) AS int) FROM mart.v_channel_performance_monthly GROUP BY channel_name ORDER BY 3 DESC;"
q demand "SELECT sku, SUM(units_sold_alone), SUM(units_inside_kits) FROM mart.v_component_demand_monthly GROUP BY sku ORDER BY 1;"
q dq "SELECT rule_code, severity, SUM(rows_failed) FROM mart.v_data_quality WHERE source_label <> 'batch_01 (rerun)' GROUP BY rule_code, severity ORDER BY 3 DESC;"
echo "done"
