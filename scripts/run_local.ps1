<#
  Windows: deploy, load and test the warehouse on a local SQL Server instance
  (SQL Server 2019/2022 Developer or Express) with Windows authentication.

    .\scripts\run_local.ps1                       # auto-detects the local instance
    .\scripts\run_local.ps1 -Server "localhost\SQLEXPRESS" -Database CommerceDWH

  BULK INSERT reads the load files from the SQL Server machine with the SQL Server
  service account, so keep the repository outside your user profile (e.g. C:\dwh).
#>
param(
  [string]$Server   = "",
  [string]$Database = "CommerceDWH",
  [switch]$SkipTests,
  [switch]$KeepExisting      # by default the demo database is rebuilt from scratch
)
$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot\..").Path
Set-Location $repo

# ---- tools -------------------------------------------------------------------
$sqlcmd = (Get-Command sqlcmd -ErrorAction SilentlyContinue).Source
if (-not $sqlcmd) {
  $sqlcmd = Get-ChildItem "C:\Program Files\Microsoft SQL Server", "C:\Program Files (x86)\Microsoft SQL Server" `
              -Recurse -Filter SQLCMD.EXE -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $sqlcmd) { throw "sqlcmd not found. Install it with: winget install sqlcmd" }

$python = $null
foreach ($cand in @("py -3", "python", "python3")) {
  $c = @($cand -split " ")
  $pre = @($c | Select-Object -Skip 1)
  try { & $c[0] @pre -c "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)" 2>$null; if ($LASTEXITCODE -eq 0) { $python = $c; break } } catch {}
}
if (-not $python) { throw "Python 3.9+ not found." }
function Invoke-Python([string[]]$a) {
  $pre = @($python | Select-Object -Skip 1)
  & $python[0] @pre @a
  if ($LASTEXITCODE -ne 0) { throw "python failed: $a" }
}

# ---- instance ------------------------------------------------------------------
if (-not $Server) {
  $svc = Get-Service | Where-Object { $_.Name -eq "MSSQLSERVER" -or $_.Name -like 'MSSQL$*' } | Sort-Object { $_.Status -ne "Running" }, Name | Select-Object -First 1
  if (-not $svc) { throw "No local SQL Server instance found." }
  if ($svc.Status -ne "Running") { throw "SQL Server service '$($svc.Name)' is not running - start it in SQL Server Configuration Manager." }
  $Server = if ($svc.Name -eq "MSSQLSERVER") { "localhost" } else { "localhost\" + $svc.Name.Substring(6) }
}
Write-Host "== Using $Server, sqlcmd: $sqlcmd, python: $($python -join ' ')"
function Invoke-Sql([string[]]$sqlArgs) {
  & $sqlcmd -S $Server -E -C -b -I @sqlArgs
  if ($LASTEXITCODE -ne 0) { throw "sqlcmd failed: $sqlArgs" }
}

# ---- run -----------------------------------------------------------------------
if (-not $KeepExisting) {
  Write-Host "== Drop existing $Database (clean demo run)"
  Invoke-Sql @("-Q", "IF DB_ID(N'$Database') IS NOT NULL BEGIN ALTER DATABASE [$Database] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Database]; END")
}
Write-Host "== Deploy $Database"
Invoke-Sql @("-i", "sql\deploy.sql", "-v", "DatabaseName=$Database")
# sqlcmd reads scripting variables from the environment (a -v value containing "C:" is rejected)
$env:RepoRoot = $repo
if (-not $SkipTests) { Invoke-Sql @("-d", $Database, "-i", "tests\00_test_framework.sql") }

foreach ($b in @("batch_01", "batch_02")) {
  Write-Host "== Prepare $b (raw exports -> load-ready files)"
  Invoke-Python @("ingest\prepare.py", "data\sample\raw\$b", "data\load\$b")
  Write-Host "== Load $b"
  Invoke-Sql @("-d", $Database, "-Q", "EXEC etl.usp_run_pipeline @data_path = N'$repo\data\load\$b\', @source_label = N'$b';")
  if (-not $SkipTests -and $b -eq "batch_01") { Invoke-Sql @("-d", $Database, "-i", "tests\10_after_batch_01.sql") }
}
if (-not $SkipTests) {
  foreach ($t in @("30_after_all_batches", "40_security", "99_summary")) { Invoke-Sql @("-d", $Database, "-i", "tests\$t.sql") }
}
Invoke-Sql @("-d", $Database, "-W", "-Q", "SET NOCOUNT ON; SELECT batch_id, source_label, status, duration_sec, quarantined_rows, warnings FROM etl.v_batch_overview;")
Write-Host ""
Write-Host "Done. Open SSMS, connect to $Server and explore database $Database (start with the mart schema)."
