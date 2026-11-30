<#
  Windows: deploy and load the warehouse on a local SQL Server instance
  (SQL Server 2019/2022 Developer or Express + sqlcmd), using Windows authentication.

  .\scripts\run_local.ps1 -Server "localhost" -Database "CommerceDWH"

  BULK INSERT reads the CSV files from the SQL Server machine, so the repository
  must be on a disk the SQL Server service account can read.
#>
param(
  [string]$Server   = "localhost",
  [string]$Database = "CommerceDWH",
  [switch]$SkipTests
)
$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot\..").Path
Set-Location $repo
function Invoke-Sql([string[]]$sqlArgs) {
  & sqlcmd -S $Server -E -C -b -I @sqlArgs
  if ($LASTEXITCODE -ne 0) { throw "sqlcmd failed: $sqlArgs" }
}
Write-Host "== Deploy $Database on $Server"
Invoke-Sql @("-i", "sql\deploy.sql", "-v", "DatabaseName=$Database")
if (-not $SkipTests) { Invoke-Sql @("-d", $Database, "-i", "tests\00_test_framework.sql", "-v", "RepoRoot=$repo") }
foreach ($b in @("batch_01", "batch_02")) {
  Write-Host "== Prepare $b (raw exports -> load-ready files)"
  & python "ingest\prepare.py" "data\sample\raw\$b" "data\load\$b"
  if ($LASTEXITCODE -ne 0) { throw "prepare.py failed for $b" }
  Write-Host "== Load $b"
  Invoke-Sql @("-d", $Database, "-Q", "EXEC etl.usp_run_pipeline @data_path = N'$repo\data\load\$b\', @source_label = N'$b';")
  if (-not $SkipTests -and $b -eq "batch_01") { Invoke-Sql @("-d", $Database, "-i", "tests\10_after_batch_01.sql") }
}
if (-not $SkipTests) {
  foreach ($t in @("30_after_all_batches", "40_security", "99_summary")) { Invoke-Sql @("-d", $Database, "-i", "tests\$t.sql") }
}
Invoke-Sql @("-d", $Database, "-Q", "SELECT * FROM etl.v_batch_overview;")
Write-Host "Done. Connect Power BI Desktop to $Server / $Database (schema: mart)."
