<#
.SYNOPSIS
    Qwen4-35B-A3B on RTX Spark 64GB —— 一键安装（Windows on Arm 原生路径）

.DESCRIPTION
    这是整套件在 Windows 侧的主入口。按顺序做四件事，任何一步失败都立即停下并说明原因：
      0) 前置检查（页面文件 / CUDA 13.4 / ARM64 / 电源 / 磁盘）
      1) 安装底座引擎（默认 = 官方 llama.cpp CUDA-Arm64 构建；只有 -Strata 才走 WSL2 linux-aarch64 的 Strata 路线，
         因为 Strata 在 RTX Spark 上根本没有原生 Windows 版 —— 它的 install.ps1 硬性拒绝 Windows on ARM）
      2) 下载 Qwen4-35B-A3B GGUF（量化档位由 lib/Hardware.ps1 按真实 carveout 推导）
      3) 安装 DeepSeek Harness（dsh）并写好指向本地端点的 provider 配置

    为什么默认是 PowerShell 而不是 bash：RTX Spark 官方只支持 Windows 11 on Arm64，
    NVIDIA 明确"Linux workloads require WSL2"。所以 .ps1 是主路径，.sh 是 WSL2 次路径。

    需要 PowerShell 7（pwsh）。社区 install.ps1 在 PowerShell 5.1 上有引号 bug。

.EXAMPLE
    pwsh -File install.ps1                      # 完整安装
    pwsh -File install.ps1 -Stage serve         # 只跑到"能起服务"
    pwsh -File install.ps1 -DryRun              # 只打印将要做什么
    pwsh -File install.ps1 -GpuBudgetGb 34      # 手动指定 GPU 预算（DXGI 拿不到时用）
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('prep', 'engine', 'model', 'serve', 'dsh', 'all')]
    [string]$Stage = 'all',

    [ValidateSet('auto', 'safe', 'balanced', 'max-ctx')]
    [string]$Profile = 'auto',

    [string]$ModelRepo = 'unsloth/Qwen4-35B-A3B-GGUF',
    [string]$InstallRoot = "$env:LOCALAPPDATA\qwen4-rtx-spark",
    [string]$ModelDir = '',
    [int]$Port = 9931,
    [string]$Host_ = '127.0.0.1',
    [double]$GpuBudgetGb = 0,
    # 固化/手工档位：-SaveProfile 把本次 autotune 结果落成 JSON；-ProfileFile 读回并复算可行性。
    # 有了这一对，autotune 就不是"每次重新赌一次"，验证过的组合可以冻结、可以 A/B。
    [string]$SaveProfile = '',
    [string]$ProfileFile = '',
    [switch]$AllowNonSpark,
    [switch]$SkipFinetune,
    # 可选底座：Strata 只可能跑在 WSL2 linux-aarch64（它自己的 install.ps1 硬性拒绝 Windows on ARM，
    # v0.2.29 也没有 windows-arm64 资产）。默认不开，缺 WSL 前提时直接报中文错，不静默退回 llama.cpp。
    [switch]$Strata,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ROOT = $PSScriptRoot

# ---------------- 日志助手 ----------------
function Log  { param([string]$m) Write-Host "[+ ] $m" -ForegroundColor Cyan }
function Ok   { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Warn { param([string]$m) Write-Host "[!!] $m" -ForegroundColor Yellow }
function Die  { param([string]$m) Write-Host "[XX] $m" -ForegroundColor Red; throw $m }
function Run  {
    param([string]$desc, [scriptblock]$action)
    if ($DryRun) { Write-Host "[DRY] $desc" -ForegroundColor DarkGray; return $null }
    Log $desc
    & $action
}

# ---------------- 引导 ----------------
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Die "需要 PowerShell 7。当前 $($PSVersionTable.PSVersion)。用 winget install Microsoft.PowerShell 安装后用 pwsh 运行本脚本。"
}

. (Join-Path $ROOT 'lib\Hardware.ps1')

if (-not $ModelDir) { $ModelDir = Join-Path $InstallRoot 'models' }
New-Item -ItemType Directory -Force -Path $InstallRoot, $ModelDir, (Join-Path $InstallRoot 'logs') | Out-Null

# 把推导出的档位写进会话状态文件，供后续 0x-*.ps1 复用（脚本之间不共享变量）
$stateFile = Join-Path $InstallRoot 'profile.json'

function Save-State([hashtable]$kv) {
    $cur = @{}
    if (Test-Path $stateFile) {
        try { $cur = (Get-Content $stateFile -Raw | ConvertFrom-Json) | ForEach-Object { $_.PSObject.Properties } |
                    ForEach-Object { [pscustomobject]@{ k = $_.Name; v = $_.Value } } |
                    ForEach-Object -Begin { $h = @{} } -Process { $h[$_.k] = $_.v } -End { $h } }
        catch { $cur = @{} }
    }
    foreach ($k in $kv.Keys) { $cur[$k] = $kv[$k] }
    if (-not $DryRun) { $cur | ConvertTo-Json -Depth 8 | Set-Content -Path $stateFile -Encoding utf8 }
}
function Get-State([string]$key, $default = $null) {
    if (-not (Test-Path $stateFile)) { return $default }
    try {
        $o = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ($o.PSObject.Properties[$key]) { return $o.$key }
    } catch { }
    return $default
}

# =====================================================================
Log "阶段 0/4：硬件探测 + 前置检查"
# =====================================================================
$report = Show-QwsHardware -Mode $Profile -GpuBudgetGb $GpuBudgetGb
$hw  = $report.Hw
$pro = $report.Profile

if ($ProfileFile) {
    # 外部 profile 覆盖 autotune，但仍要经过同一套可行性判据（Import 内部复算），
    # 并且把 autotune 的答案一起打出来，方便发现"手改的其实更差"。
    $auto = $pro
    $pro = Import-QwsProfile -Path $ProfileFile -Hw $hw
    Warn ("已使用外部 profile：{0}（autotune 本来会给 {1}/ctx={2}，现在 {3}/ctx={4}）" -f `
          (Split-Path -Leaf $ProfileFile), $auto.Quant, $auto.Ctx, $pro.Quant, $pro.Ctx)
}
if ($SaveProfile) {
    $null = Save-QwsProfile -Profile $pro -Path $SaveProfile
    Ok "档位已导出：$SaveProfile（改完可用 -ProfileFile 喂回来）"
}

if ($report.Blocks.Count) {
    if (-not $AllowNonSpark) {
        Die "前置检查有阻塞项（见上方红字）。确认无误后可加 -AllowNonSpark 跳过，但先读懂每一条再决定。"
    }
    Warn "-AllowNonSpark 已指定，忽略上述阻塞项继续。"
}

Log ("推导档位：{0} / {1} / ctx={2} / MTP={3} / engram={4}({5}) / KV={6}  [预算 {7}GB, 来源 {8}]" -f `
     $pro.Mode, $pro.Quant, $pro.Ctx, $pro.MtpDraftNMax, $pro.EngramMode, $pro.EngramQuant, `
     $pro.KvDtype, $pro.GpuBudgetGb, $pro.BudgetSource)

Save-State @{
    quant = $pro.Quant; ctx = $pro.Ctx; mtp = $pro.MtpDraftNMax; port = $Port
    host = $Host_; modelRepo = $ModelRepo; modelDir = $ModelDir; installRoot = $InstallRoot
    engramMode = $pro.EngramMode; engramQuant = $pro.EngramQuant; kvDtype = $pro.KvDtype
    gpuBudgetGb = $pro.GpuBudgetGb; batch = $pro.BatchSize; ubatch = $pro.UBatchSize
    profileMode = $pro.Mode; generatedAt = (Get-Date).ToString('o')
}
Ok "档位已写入 $stateFile"

if ($Stage -eq 'prep') { Ok "prep 阶段完成。"; return }

# =====================================================================
Log "阶段 1/4：安装底座引擎"
# =====================================================================
. (Join-Path $ROOT 'lib\Engine.ps1')
Install-QwsEngine -InstallRoot $InstallRoot -Strata:$Strata -DryRun:$DryRun
$engine = Get-State 'engine' 'llamacpp'
Ok "底座引擎：$engine"

if ($Stage -eq 'engine') { Ok "engine 阶段完成。"; return }

# =====================================================================
Log "阶段 2/4：下载模型"
# =====================================================================
. (Join-Path $ROOT 'lib\Model.ps1')
Install-QwsModel -ModelRepo $ModelRepo -Quant $pro.Quant -ModelDir $ModelDir -DryRun:$DryRun
Ok "模型就绪：$ModelDir"

if ($Stage -eq 'model') { Ok "model 阶段完成。"; return }

# =====================================================================
Log "阶段 3/4：启动推理服务"
# =====================================================================
. (Join-Path $ROOT 'lib\Server.ps1')
Start-QwsServer -ModelDir $ModelDir -ModelRepo $ModelRepo -Quant $pro.Quant -Profile $pro `
                -Port $Port -BindHost $Host_ -InstallRoot $InstallRoot -DryRun:$DryRun

if ($Stage -eq 'serve') {
    Ok "服务已在 http://${Host_}:$Port/v1 就绪。下一步：pwsh -File install.ps1 -Stage dsh"
    return
}

# =====================================================================
Log "阶段 4/4：安装 DeepSeek Harness 并接入本地端点"
# =====================================================================
. (Join-Path $ROOT 'lib\Dsh.ps1')
Install-QwsDsh -InstallRoot $InstallRoot -Port $Port -ModelRepo $ModelRepo -Quant $pro.Quant -DryRun:$DryRun
Ok "DeepSeek Harness 已接入本地端点。"

# =====================================================================
Write-Host ''
Ok '全部完成。'
Write-Host @"

  推理端点     http://${Host_}:$Port/v1        (OpenAI 兼容)
  DSH Web      dsh web --no-open --port 3080
  DSH 单次任务 dsh --profile headless '你好'
  健康检查     pwsh -File scripts\07-healthcheck.ps1
  基准测试     pwsh -File scripts\06-bench.ps1
  LoRA 微调    wsl -d Ubuntu-24.04 -- bash scripts/10-finetune.sh   (训练必须在 Linux 侧)

  实测吞吐请先跑 06-bench.ps1。仓库里所有 tok/s 数字都标了硬件来源，
  不要拿 128GB 机器的数字当预期（见 docs/UNVERIFIED.md）。
"@ -ForegroundColor Gray
