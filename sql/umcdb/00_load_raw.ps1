# =====================================================================
# AmsterdamUMCdb v1.0.2 raw import (run once). Usage, from the project root:
#   .\sql\umcdb\00_load_raw.ps1 -Src "<path to amsterdamUMCdb-1.0.2>"
# numericitems.csv (76 GB) is NOT loaded here: run sql\umcdb\01_cohort.sql, then
#   sql\umcdb\filter_numeric.py and sql\umcdb\02_load_numeric.ps1
# =====================================================================
param([Parameter(Mandatory = $true)][string]$Src)
$ErrorActionPreference = "Stop"
$env:PGCLIENTENCODING = "UTF8"
$root = Split-Path (Split-Path $PSScriptRoot)
if (Test-Path "$root\local.ps1") { . "$root\local.ps1" }
$psql = if ($env:PSQL) { $env:PSQL } else { "psql" }   # psql 不在 PATH 时设置 $env:PSQL 为其完整路径
$base = @("-w", "-h", "127.0.0.1", "-p", "5442", "-U", "postgres", "-d", "umcdb", "-v", "ON_ERROR_STOP=1", "-q")

& $psql @base -f "$PSScriptRoot\00_load_raw.sql"
if ($LASTEXITCODE -ne 0) { throw "DDL failed" }

foreach ($t in "admissions", "listitems", "drugitems", "processitems", "procedureorderitems") {
    $t0 = Get-Date
    $f = (Join-Path $Src "$t.csv") -replace '\\', '/'
    & $psql @base -c "\copy public.$t FROM '$f' WITH (FORMAT csv, HEADER true, ENCODING 'WIN1252')"
    if ($LASTEXITCODE -ne 0) { throw "load failed: $t" }
    "{0,-22} {1,6:N0} s" -f $t, ((Get-Date) - $t0).TotalSeconds
}

& $psql @base -c "CREATE INDEX ON public.listitems (itemid); CREATE INDEX ON public.listitems (admissionid, itemid); CREATE INDEX ON public.drugitems (admissionid, itemid); CREATE INDEX ON public.processitems (admissionid); CREATE INDEX ON public.procedureorderitems (admissionid); ANALYZE;"
if ($LASTEXITCODE -ne 0) { throw "index failed" }
"done"
