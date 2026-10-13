# Rebuild the Halyard practice warehouse from scratch.
# Usage (from the repo root):  .\scripts\build.ps1
# Optional:                    .\scripts\build.ps1 -Db other.duckdb

param([string]$Db = "halyard.duckdb")

$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)

if (Test-Path $Db) { Remove-Item $Db }

$steps = "01_setup", "02_dimensions", "03_facts", "04_marts", "05_checks", "07_notebook_views"
foreach ($s in $steps) {
    Write-Host "Running sql/$s.sql"
    duckdb $Db -f "sql/$s.sql" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Build failed on sql/$s.sql" }
}

Write-Host "`nCheck summary:"
duckdb $Db -c "select family, check_name, failing_rows from audit.summary where failing_rows > 0 order by family, check_name;"
Write-Host "Done. Open with:  duckdb -ui $Db"
