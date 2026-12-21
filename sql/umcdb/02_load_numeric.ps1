# =====================================================================
# AmsterdamUMCdb: filter numericitems.csv to the study cohort and load it (run after 01_cohort.sql).
# Usage, from the project root:
#   .\sql\umcdb\02_load_numeric.ps1 -Src "<path to amsterdamUMCdb-1.0.2>"
# Writes data\umcdb_cohort_ids.txt and data\umcdb_numeric_filtered.csv (individual-level data: keep local)
# =====================================================================
param([Parameter(Mandatory = $true)][string]$Src, [switch]$SkipFilter)
$ErrorActionPreference = "Stop"
$env:PGCLIENTENCODING = "UTF8"
$root = Split-Path (Split-Path $PSScriptRoot)
if (Test-Path "$root\local.ps1") { . "$root\local.ps1" }
$psql = if ($env:PSQL) { $env:PSQL } else { "psql" }   # psql 不在 PATH 时设置 $env:PSQL 为其完整路径
$base = @("-w", "-h", "127.0.0.1", "-p", "5442", "-U", "postgres", "-d", "umcdb", "-v", "ON_ERROR_STOP=1", "-q")
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$ids = Join-Path $root "data\umcdb_cohort_ids.txt"
$out = Join-Path $root "data\umcdb_numeric_filtered.csv"

if (-not $SkipFilter) {
    & $psql @base -At -c "SELECT stay_id FROM sofa2_neuro.cohort ORDER BY 1" | Out-File -Encoding ascii $ids
    if ($LASTEXITCODE -ne 0) { throw "cohort id export failed" }
    & python -I (Join-Path $PSScriptRoot "filter_numeric.py") (Join-Path $Src "numericitems.csv") $ids $out
    if ($LASTEXITCODE -ne 0) { throw "filter failed" }
}
$f = $out -replace '\\', '/'
& $psql @base -c "TRUNCATE public.numericitems"
& $psql @base -c "\copy public.numericitems FROM '$f' WITH (FORMAT csv, HEADER true, ENCODING 'WIN1252')"
if ($LASTEXITCODE -ne 0) { throw "load failed" }
& $psql @base -c "CREATE INDEX IF NOT EXISTS numericitems_adm_item ON public.numericitems (admissionid, itemid, measuredat); ANALYZE public.numericitems;"
if ($LASTEXITCODE -ne 0) { throw "index failed" }
"numericitems loaded"
