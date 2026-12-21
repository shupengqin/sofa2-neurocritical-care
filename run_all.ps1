# =====================================================================
# 一键重跑：MIMIC-IV、eICU、AmsterdamUMCdb 全部 SQL -> 导出分析数据 -> R 主分析 -> R 探索性分析
# 用法（PowerShell，在本文件所在目录）：  .\run_all.ps1
# 前提：本地 PostgreSQL（127.0.0.1:5442，用户 postgres）已启动，并已导入 MIMIC-IV、eICU-CRD、AmsterdamUMCdb
# AmsterdamUMCdb 原始数据只需导入一次（不在本脚本中）：sql\umcdb\00_load_raw.ps1，01_cohort.sql 之后 sql\umcdb\02_load_numeric.ps1
# 全部约 6–8 分钟
# =====================================================================
$ErrorActionPreference = "Stop"
Set-Location -Path $PSScriptRoot
$env:PGCLIENTENCODING = "UTF8"
# 本机路径（psql、Rscript）可写在不纳入版本控制的 local.ps1 中，例如 $env:PSQL = "<psql.exe 完整路径>"
if (Test-Path "$PSScriptRoot\local.ps1") { . "$PSScriptRoot\local.ps1" }
$psql = if ($env:PSQL) { $env:PSQL } else { "psql" }   # psql 不在 PATH 时设置 $env:PSQL 为其完整路径
$rscript = if ($env:RSCRIPT) { $env:RSCRIPT } else { "Rscript" }
$base = @("-w", "-h", "127.0.0.1", "-p", "5442", "-U", "postgres", "-v", "ON_ERROR_STOP=1", "-q")

function Invoke-Sql([string]$db, [string]$file, [string[]]$extra = @()) {
    $t = Get-Date
    & $psql @base -d $db @extra -f $file | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "FAILED: $db $file" }
    "{0,-45} {1,6:N0} s" -f "$db  $file", ((Get-Date) - $t).TotalSeconds
}

New-Item -ItemType Directory -Force -Path data, output | Out-Null

"== MIMIC-IV =="
Invoke-Sql "mimiciv31" "sql\01_cohort.sql"
Invoke-Sql "mimiciv31" "sql\02_sedation_delirium.sql"
Invoke-Sql "mimiciv31" "sql\03_brain_score.sql"
Invoke-Sql "mimiciv31" "sql\05_other_organs.sql"
Invoke-Sql "mimiciv31" "sql\06_revision_covariates.sql"

"== eICU-CRD =="
Invoke-Sql "eicu" "sql\eicu\11_cohort.sql"
Invoke-Sql "eicu" "sql\eicu\12_support_sedation_brain.sql"
Invoke-Sql "eicu" "sql\eicu\13_other_organs.sql"
Invoke-Sql "eicu" "sql\eicu\15_sofa1.sql"
Invoke-Sql "eicu" "sql\eicu\16_revision_covariates.sql"

"== AmsterdamUMCdb =="
Invoke-Sql "umcdb" "sql\umcdb\01_cohort.sql"
Invoke-Sql "umcdb" "sql\umcdb\03_support_sedation_brain.sql"
Invoke-Sql "umcdb" "sql\umcdb\04_other_organs.sql"
Invoke-Sql "umcdb" "sql\umcdb\05_revision_covariates.sql"

"== Export analysis data (individual-level; keep local in data\) =="
Invoke-Sql "mimiciv31" "sql\export_analysis_data.sql" @("-v", "db=mimic")
Invoke-Sql "eicu"      "sql\export_analysis_data.sql" @("-v", "db=eicu")
Invoke-Sql "umcdb"     "sql\export_analysis_data.sql" @("-v", "db=umcdb")

"== R analysis =="
# Windows PowerShell 5.1 treats R's stderr warnings as errors under "Stop"; judge success by exit code instead
function Invoke-R([string]$script, [string]$log) {
    $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    & cmd /c "`"$rscript`" $script > $log 2>&1"
    $code = $LASTEXITCODE; $ErrorActionPreference = $old
    if ($code -ne 0) { throw "FAILED: $script (see $log)" }
    "R  $script  ok"
}
Invoke-R "R\analysis.R"    "output\run_log.txt"
Invoke-R "R\explore_cap.R" "output\run_log_explore_cap.txt"
Invoke-R "R\fig1_flowchart.R" "output\run_log_fig1.txt"
Invoke-R "R\umcdb.R" "output\run_log_umcdb.txt"
Invoke-R "R\revision.R" "output\run_log_revision.txt"

"== Done: see output\results_summary.txt, output\explore_cap\summary.txt and output\revision\summary.txt and output\umcdb\summary.txt =="
