#Requires -Version 5.1
<#
.SYNOPSIS
    把推理服务注册成 Windows 计划任务（开机自启 + 无人值守）。

.DESCRIPTION
    支持两个底座（-Engine）：默认 strata = Strata 原生 Windows x64；llama = llama.cpp 备胎。
    为什么必须有这个任务：Strata **没有** `strata service install`，官方也没有任何开机自启注册
    （docs/INSTALL.md 的 CLI 表里没有 service 子命令），所以自启只能自己上 Task Scheduler。
    `strata launch --yes --no-tui` 会把服务留在后台，配合本任务即可无人值守。

    为什么必须改两个设置 —— 这是上游实测数据（Strata docs/DETAILS.md:155-181，
    同一个 binary 同一套参数）：

        双击 / 终端 / SSH 启动        1.42-1.52 GiB/s（约 35s 加载完专家表）
        计划任务用默认设置启动        0.05 GiB/s      （821-841s）← 慢 28 倍
        计划任务 + 下面两项           1.42 GiB/s      （约 35s）

      1) 选项页 **优先级 = Normal**（计划任务默认是 Below normal / IDLE_NORMAL）；
      2) 常规页 **使用最高权限运行** —— 否则进程拿到的是受限 token，连带失去
         SeLockMemoryPrivilege，大页直接失效。

    这两项本脚本会显式设置，**并且注册完再读回来验证**，因为 New-ScheduledTaskSettingsSet
    的 -Priority 是裸数字、传错（比如误传 0=REALTIME，会把整机拖死）不会报错。

    ⚠ 还有一件事脚本做不到：大页需要 **注销再登录** 才生效
      （secpol.msc → 本地策略 → 用户权限分配 → "锁定内存页" 里加上你的账户）。
      上游也提供了助手 terminal\tools\windows\enable_large_pages.ps1。

.EXAMPLE
    pwsh -File services\install-task.ps1 -DryRun          # 只看要干什么
    pwsh -File services\install-task.ps1                   # 注册（默认底座 Strata，端口自动 8080）
    pwsh -File services\install-task.ps1 -Engine llama     # 备胎底座（端口自动 9931）
    pwsh -File services\install-task.ps1 -Unregister       # 删除
#>
[CmdletBinding()]
param(
    [string]$TaskName   = 'Qwen4-RTX-Spark-Inference',
    # 不能在参数默认值里用 $PSScriptRoot：默认值表达式在 param 块绑定之前求值，那时它还是空串，
    # 直接 Split-Path 会抛 "Cannot bind argument ... empty string"。留空，到下面再算。
    [string]$RepoRoot   = '',
    # 底座。必须跟 install.ps1 里记进 profile.json 的一致，否则任务起的是另一个引擎。
    [ValidateSet('strata', 'llama')]
    [string]$Engine     = 'strata',
    # 0 = 不传给 install.ps1，让它按底座选（Strata 8080 / llama 9931）。
    # 注意：Strata 侧我们没有 --port 的文档依据，改端口只会让健康检查指错地方。
    [int]$Port          = 0,
    [double]$GpuBudgetGb = 0,
    # 3 = NORMAL。0=REALTIME 1=HIGH 2=ABOVE_NORMAL 3=NORMAL 4=BELOW_NORMAL
    # 5=IDLE_LOW 6=IDLE_BELOW_NORMAL 7=IDLE_NORMAL（计划任务的默认值，就是那个慢 28 倍的）
    [ValidateRange(1, 4)]
    [int]$Priority      = 3,
    # S4U：不需要存密码、不登录也能跑，但拿不到交互式桌面；Interactive：只在已登录时会活。
    [ValidateSet('S4U', 'Interactive')]
    [string]$LogonType  = 'S4U',
    [switch]$Unregister,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

function Log  { param([string]$m) Write-Host "[+ ] $m" -ForegroundColor Cyan }
function Ok   { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Warn { param([string]$m) Write-Host "[!!] $m" -ForegroundColor Yellow }
function Die  { param([string]$m) Write-Host "[XX] $m" -ForegroundColor Red; throw $m }

# -Priority 是裸数字，这里给回读验证一份可读的名字表，避免"设了但设成 REALTIME 了"这种事故。
$PrioNames = @('REALTIME', 'HIGH', 'ABOVE_NORMAL', 'NORMAL',
               'BELOW_NORMAL', 'IDLE_LOW', 'IDLE_BELOW_NORMAL', 'IDLE_NORMAL')

function Get-PrioName { param([int]$v) if ($v -ge 0 -and $v -lt $PrioNames.Count) { $PrioNames[$v] } else { "UNKNOWN($v)" } }

# ---------------- 删除 ----------------
if ($Unregister) {
    $exist = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $exist) { Warn "没有名为 $TaskName 的任务，无需删除。"; return }
    if ($DryRun) { Warn "[DryRun] 将删除计划任务 $TaskName"; return }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Ok "已删除计划任务 $TaskName"
    return
}

# ---------------- 前置检查 ----------------
$installer = Join-Path $RepoRoot 'install.ps1'
if (-not (Test-Path $installer)) {
    Die "找不到 $installer`n用 -RepoRoot 指向仓库根目录。"
}
$pwsh = Get-Command pwsh.exe -ErrorAction SilentlyContinue
if ($null -eq $pwsh) {
    Die '没找到 pwsh.exe。install.ps1 是 #Requires -Version 7.0，计划任务必须调 PowerShell 7 而不是 5.1。
安装：winget install Microsoft.PowerShell'
}
if ($Port -lt 0) { Die "-Port 不能为负；0 表示按底座自动选端口。" }
if ($Port -gt 0 -and ($Port -lt 1 -or $Port -gt 65535)) { Die "端口 $Port 不合法。" }
# 健康检查/提示用的端口：显式给了就用它，否则按底座取默认值（Strata 8080 / llama 9931）。
$probePort = if ($Port -gt 0) { $Port } elseif ($Engine -like 'strata*') { 8080 } else { 9931 }

# 推理服务是 Start-Process 起的独立子进程，任务本身退出不会带走它 —— 先确认这一点再注册，
# 否则用户会遇到"任务显示已完成、服务却没了"。两个底座各查各的文件。
$serverLibs = @(
    (Join-Path $RepoRoot 'lib\Server.ps1'),   # llama.cpp
    (Join-Path $RepoRoot 'lib\Engine.ps1')    # Strata（Start-QwsStrataWindows）
)
foreach ($lib in $serverLibs) {
    if (-not (Test-Path $lib)) { continue }
    $libText = Get-Content $lib -Raw -Encoding UTF8
    if ($libText -notmatch 'Start-Process[\s\S]{0,200}-PassThru') {
        Warn "$(Split-Path $lib -Leaf) 里没看到 Start-Process -PassThru，任务退出后服务可能随之结束，请人工确认。"
    }
}

$argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Stage serve -Engine {1}' -f $installer, $Engine
if ($Port -gt 0) { $argLine += ' -Port {0}' -f $Port }
if ($GpuBudgetGb -gt 0) { $argLine += ' -GpuBudgetGb {0}' -f $GpuBudgetGb }

Log "任务名   ：$TaskName"
Log "可执行   ：$($pwsh.Source)"
Log "参数     ：$argLine"
Log "优先级   ：$Priority（$(Get-PrioName $Priority)）"
Log "登录类型 ：$LogonType / RunLevel Highest"

if ($DryRun) {
    Warn '[DryRun] 未注册。去掉 -DryRun 即执行。'
    return
}

# ---------------- 注册 ----------------
$action = New-ScheduledTaskAction -Execute $pwsh.Source -Argument $argLine -WorkingDirectory $RepoRoot

# -ExecutionTimeLimit ([TimeSpan]::Zero)：不限时。默认 3 天后任务会被杀。
# -AllowStartIfOnBatteries / -DontStopIfGoingOnBatteries：笔记本形态的 Spark 机型插电策略不该掐服务。
$settings = New-ScheduledTaskSettingsSet `
    -Priority $Priority `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
    -StartWhenAvailable

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -LogonType $LogonType -RunLevel Highest

Register-ScheduledTask -TaskName $TaskName -Action $action -Settings $settings `
    -Principal $principal -Description 'Qwen4-35B-A3B on RTX Spark：推理服务自启（优先级 Normal + 最高权限，缺一不可，详见 services/install-task.ps1 注释）' `
    -Force | Out-Null

# ---------------- 回读验证：这两项没生效就等于白注册 ----------------
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($null -eq $task) { Die "注册后读不到任务 $TaskName。" }

$fail = 0
$actualPrio = [int]$task.Settings.Priority
if ($actualPrio -eq 3) {
    Ok "优先级已确认为 NORMAL（3）。"
} else {
    Warn ("优先级读回是 {0}（{1}），不是 NORMAL！加载速率会掉到 0.05 GiB/s（慢 28 倍）。
      请在「任务计划程序」GUI 的选项页手动把优先级改成 Normal，或检查此机器的 -Priority 取值表。" -f $actualPrio, (Get-PrioName $actualPrio))
    $fail++
}
if ($task.Principal.RunLevel -eq 'Highest') {
    Ok "已确认「使用最高权限运行」，SeLockMemoryPrivilege 可用。"
} else {
    Warn ('RunLevel 读回是 {0}，受限 token 会失去 SeLockMemoryPrivilege，大页失效。' -f $task.Principal.RunLevel)
    $fail++
}

Warn @"

下一步（脚本做不到，必须你本人做）：
  1) secpol.msc → 本地策略 → 用户权限分配 → 「锁定内存页」→ 加入 $env:USERNAME
  2) **注销再登录**（不注销大页不生效），然后 schtasks /run /tn "$TaskName"
  3) 验证：Invoke-RestMethod http://127.0.0.1:$probePort/health   期望 loaded=true
     （$Engine 底座的默认端口就是 $probePort；Strata 是 8080，llama-server 是 9931，别混）
"@

if ($fail -gt 0) {
    Die "计划任务已注册，但有 $fail 项关键设置未生效，先按上面的红字修好再启用。"
}
Ok "计划任务 $TaskName 注册完成并通过回读验证。"
