#Requires -Version 5.1
<#
.SYNOPSIS
    断言 Bash 侧档位表与 PowerShell 侧 autotuner **逐行一致**。
.DESCRIPTION
    两套实现（lib/Hardware.ps1 与 scripts/05-autotune.sh）各自独立推导同一张表，
    靠人眼对比迟早漂移。这里把 05-autotune.sh --tier-matrix 的输出规范化后与
    Get-QwsQuantProfile 逐行比对，任何一行不一致就退出 1。
    找不到 bash 时输出 SKIP 并退出 0（Windows 用户机上不强制装 Git）。
.EXAMPLE
    pwsh -File tools/test-matrix-parity.ps1
    pwsh -File tools/test-matrix-parity.ps1 -Bash 'D:\Git\bin\bash.exe'
#>
[CmdletBinding()]
param(
    [string]$Bash = '',
    # 比对这些显存预算 × 三种模式；覆盖所有档位边界
    [double[]]$Budgets = @(8, 14, 16, 18, 22, 24, 26, 31, 32, 36, 48, 62, 62.5, 78),
    [string[]]$Modes   = @('safe', 'balanced', 'max-ctx')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ROOT = Split-Path -Parent $PSScriptRoot
$fail = 0

function Die([string]$m) { Write-Host "[XX] $m" -ForegroundColor Red; exit 1 }
function Ok([string]$m)  { Write-Host "[OK] $m" -ForegroundColor Green }
function Warn([string]$m){ Write-Host "[!!] $m" -ForegroundColor Yellow }

# ---------------- 定位 bash ----------------
# 顺序：显式参数 > 环境变量 > PATH > 常见 Git 安装位置。全都找不到就 SKIP。
$candidates = @()
if ($Bash) { $candidates += $Bash }
if ($env:QWS_BASH) { $candidates += $env:QWS_BASH }
$cmd = Get-Command bash.exe -ErrorAction SilentlyContinue
if ($cmd) { $candidates += $cmd.Source }
$candidates += @(
    "$env:ProgramFiles\Git\bin\bash.exe",
    "${env:ProgramFiles(x86)}\Git\bin\bash.exe",
    "$env:LOCALAPPDATA\Programs\Git\bin\bash.exe"
)
$bashExe = $null
foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { $bashExe = $c; break } }
if (-not $bashExe) {
    Warn '找不到 bash（可设 -Bash 或环境变量 QWS_BASH），跳过 Bash/PowerShell 档位一致性检查。'
    # 给聚合器（tools/selftest.ps1）用的机器可读标记。它不能靠抓 Write-Host 来判断，
    # 否则"没跑成"会被打印成 OK —— 那是比失败更糟的结果。
    Write-Output 'QWS_SKIP: 无 bash'
    exit 0
}
Write-Host "[+ ] bash: $bashExe"

# ---------------- 取 PowerShell 侧 ----------------
. (Join-Path $ROOT 'lib\Hardware.ps1')
$psRows = @()
foreach ($b in $Budgets) {
    foreach ($m in $Modes) {
        # TotalRamGb 给足 128，让这一节只考察显存预算这一个变量；
        # 内存不足那条限制由 test-profile.ps1 单独覆盖，别在这里混进来。
        $hw = [pscustomobject]@{
            TotalRamGb = 128; GpuBudgetGb = [double]$b; BudgetSource = 'test'
            GpuName = 'NVIDIA GeForce RTX Spark'; IsArm64 = $true
        }
        $p = Get-QwsQuantProfile -Hw $hw -Mode $m
        # 量化名和上下文长度**都要**比。只比 ctx 会漏掉"同一 ctx 换了量化"这种漂移。
        $psRows += ('{0}|{1}|{2}|{3}' -f [double]$b, $m, $p.Quant, $p.Ctx)
    }
}

# ---------------- 取 Bash 侧 ----------------
$sh = Join-Path $ROOT 'scripts\05-autotune.sh'
if (-not (Test-Path $sh)) { Die "缺少 $sh" }
$raw = & $bashExe $sh --tier-matrix 2>&1
if ($LASTEXITCODE -ne 0) { Die "05-autotune.sh --tier-matrix 退出码 $LASTEXITCODE" }
$bsRows = @()
foreach ($line in $raw) {
    $s = ($line -replace '\s+', ' ').Trim()
    if ($s -notmatch '^\d+(\.\d+)?\s+(safe|balanced|max-ctx)\s+\S+\s+\d+') { continue }
    $p = $s.Split(' ')
    $bsRows += ('{0}|{1}|{2}|{3}' -f [double]$p[0], $p[1], $p[2], $p[3])
}

# ---------------- 比对 ----------------
if ($psRows.Count -ne $bsRows.Count) {
    Die "行数不一致：PowerShell $($psRows.Count) 行，Bash $($bsRows.Count) 行。矩阵的预算/模式列表漂移了。"
}
$diffs = 0
for ($i = 0; $i -lt $psRows.Count; $i++) {
    if ($psRows[$i] -ne $bsRows[$i]) {
        $diffs++
        if ($diffs -le 12) {
            Write-Host ("[XX] 第 {0} 行不一致`n     PS  : {1}`n     BASH: {2}" -f $i, $psRows[$i], $bsRows[$i]) -ForegroundColor Red
        }
    }
}
if ($diffs -gt 0) { Die "Bash 与 PowerShell 档位表有 $diffs 行不一致。改了一边忘了另一边。" }
Ok "Bash / PowerShell 档位表逐行一致（$($psRows.Count) 行）。"
exit 0
