<#
.SYNOPSIS
    Qwen4-35B-A3B on RTX Spark 64GB —— PowerShell 命令行优先安装

.DESCRIPTION
    这是整套件在 Windows 侧的主入口。可命令化的检查、校验下载、模型配置和服务部署都从这里执行：
      0) 前置检查（页面文件 / CUDA 13.4 / ARM64 / 电源 / 磁盘）
      1) 安装底座引擎（默认 = **Strata 原生 Windows x64**：官方一等平台 windows-x86_64，
         本机是 ARM64，经 x64 模拟安装运行，已实机验证可部署 Qwen4。
         -Engine llama 退回 NVIDIA 一手验证过的 llama.cpp CUDA-Arm64 备胎。
         两条路互斥，**绝不静默回退**）
      2) 下载 Qwen4-35B-A3B GGUF（量化档位由 lib/Hardware.ps1 按真实 carveout 推导）
      3) 生成 DeepSeek Harness（dsh）本地配置；**不会安装 DSH Desktop 或注册 dsh 命令**

    需要人工完成的步骤：系统级前置修复需管理员权限并按提示重启；Strata 首次引擎下载/离线导入在
    app 中完成；DSH Desktop 安装包需从官方文档站取得并交互式安装，再从应用菜单安装 dsh 命令。
    Strata 的 -SilentInstaller 仅尝试 NSIS /S（Tauri/NSIS 格式与上游文档有依据，发布包本身未实测）。

    为什么只有 PowerShell：RTX Spark 官方只支持 Windows 11 on Arm64，NVIDIA 明确
    "Linux workloads require WSL2"，而 Strata 的签名发布物里**没有任何 aarch64 引擎**
    ⇒ WSL2 路线装得上 Terminal 也跑不了模型。所以本套件只留 .ps1 一条路径，
    原先的 .sh / WSL2 脚本已整体删除（LoRA 微调脚本除外，那本来就要在 Linux 侧跑）。

    需要 PowerShell 7（pwsh）。社区 install.ps1 在 PowerShell 5.1 上有引号 bug。

.EXAMPLE
    pwsh -File install.ps1 -Stage engine        # 下载并校验 Strata setup，默认交互式当前用户安装
    pwsh -File install.ps1 -Stage engine -SilentInstaller # 可选 NSIS /S；release 包级静默行为未验证
    pwsh -File install.ps1 -Stage engine -PrefetchEngine  # 下载并校验引擎包，之后需在 Strata app 手动导入
    pwsh -File install.ps1                      # 模型、服务与 DSH 配置的完整流程（不安装 DSH Desktop）
    pwsh -File install.ps1 -Stage serve         # 跑到"能起服务"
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
    # 底座选择。默认 strata = Strata 原生 Windows x64（官方一等平台 windows-x86_64，ARM64 上
    # 经 x64 模拟运行，已实机验证可部署 Qwen4）。llama = NVIDIA 一手验证过的 llama.cpp 备胎。
    [ValidateSet('strata', 'llama')]
    [string]$Engine = 'strata',
    # 旧写法兼容别名（等价 -Engine strata）。留着只为不砸老命令，新命令请用 -Engine。
    [switch]$Strata,
    # Strata 细节：CLI 不在 PATH/候选目录里时用 -CliOverride 直接指；-SilentInstaller 尝试 NSIS /S
    # （Tauri/NSIS 格式证据；发布包级未验证）；-PrefetchEngine 预下并校验引擎包供 app 手动离线导入。
    [string]$CliOverride = '',
    [switch]$SilentInstaller,
    [switch]$PrefetchEngine,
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
# -Strata 是老命令的别名；只有用户没显式给 -Engine 时才对它生效。
$engineArg = $Engine
if ($Strata -and -not $PSBoundParameters.ContainsKey('Engine')) { $engineArg = 'strata' }
Install-QwsEngine -InstallRoot $InstallRoot -Engine $engineArg -CliOverride $CliOverride `
                  -SilentInstaller:$SilentInstaller -PrefetchEngine:$PrefetchEngine -DryRun:$DryRun
$engine = Get-State 'engine' 'strata-windows'
Ok "底座引擎：$engine"
# 端口：llama-server 用 9931；Strata 的默认端点是 8080（官方文档）。用户显式给了 -Port 就听用户的。
if ($engine -like 'strata*' -and -not $PSBoundParameters.ContainsKey('Port')) {
    $Port = [int]$script:EngineConst.StrataPort
}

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
$servedUrl = "http://${Host_}:$Port"
switch ($engine) {
    'strata-windows' {
        # 原生 Windows 的 Strata：--no-tui 让服务留在后台，就绪判据只有 /health 的 loaded=true。
        $cli = [string](Get-State 'strataCli' '')
        if (-not $cli -and -not $DryRun) {
            Die "profile.json 里没有 strataCli。先跑 -Stage engine；CLI 不在 PATH 里就加 -CliOverride 'C:\...\strata.exe'。"
        }
        if (-not $cli) { $cli = 'strata' }
        $sr = Start-QwsStrataWindows -Cli $cli -Model $pro.Quant -DryRun:$DryRun
        $servedUrl = $sr.Url
    }
    default {
        Start-QwsServer -ModelDir $ModelDir -ModelRepo $ModelRepo -Quant $pro.Quant -Profile $pro `
                        -Port $Port -BindHost $Host_ -InstallRoot $InstallRoot -DryRun:$DryRun
    }
}

if ($Stage -eq 'serve') {
    Ok "服务已在 $servedUrl/v1 就绪。下一步：pwsh -File install.ps1 -Stage dsh"
    return
}

# =====================================================================
Log "阶段 4/4：生成 DeepSeek Harness 本地配置并接入本地端点"
# =====================================================================
. (Join-Path $ROOT 'lib\Dsh.ps1')
$dshHome = Install-QwsDsh -InstallRoot $InstallRoot -Port $Port -ModelRepo $ModelRepo -Quant $pro.Quant -DryRun:$DryRun
Ok "DSH 本地配置已生成；Desktop 需单独安装并注册 dsh 命令。"

# =====================================================================
Write-Host ''
Ok '全部完成。'
Write-Host @"

  命令行已完成  模型下载、服务部署、端点配置；本脚本不会安装 DSH Desktop
  推理端点     $servedUrl/v1        (OpenAI 兼容)
  DSH Web      dsh --profile web --no-open --port 3080
  DSH 单次任务 dsh --profile headless '你好'
  DSH_HOME     `$env:DSH_HOME = '$dshHome'  （当前终端设置；自定义安装目录请用上方实际路径）
  DSH 本体     仍需从官方文档站取得 Windows 包并交互式安装（无稳定直链；静默首次安装参数未确认）：
               https://deepseek-harness.github.io/deepseek-harness/
               再在应用菜单「管理 dsh 命令… → 安装」，开新终端才能敲到 dsh
  Strata 引擎  首次需在 app 中下载（受限网络配置 HTTP(S)_PROXY/TUN）；离线可 -PrefetchEngine 后手动导入
  权限边界     install.ps1 与 Strata setup 面向当前用户，不提权；只有 00-prep-windows.ps1 -Apply 需管理员
  健康检查     pwsh -File scripts\07-healthcheck.ps1
  基准测试     pwsh -File scripts\06-bench.ps1
  LoRA 微调    bash scripts/10-finetune.sh   (实验性：训练必须在 Linux 侧，产物 GGUF 拷回本机用 Strata 部署)

  实测吞吐请先跑 06-bench.ps1。仓库里所有 tok/s 数字都标了硬件来源，
  不要拿 128GB 机器的数字当预期（见 docs/UNVERIFIED.md）。
"@ -ForegroundColor Gray
