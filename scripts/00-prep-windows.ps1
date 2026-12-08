<#
.SYNOPSIS
    RTX Spark 64GB 的 Windows 侧强制前置修复。默认只报告，加 -Apply 才真正改。

.DESCRIPTION
    这一支脚本存在的理由：下面每一条都是**不做就跑不起来或者慢得莫名其妙**的坑，
    全部来自一手来源，不是通用调优建议。

    1) 页面文件 >= 128GiB（必须重启才生效）
       Windows 上 WDDM 驱动下"GPU 可见显存"是骑在页面文件上的。页面文件不够时会出现
       "内存看着还有很多却 allocation failed"。社区在 Spark 上验证可用的设置是
       Initial 98304MB / Max 131072MB，然后重启。（NVIDIA 论坛 t/389832、t/386453）
       另外 CUDA 分配会消耗**系统提交额度**，即使专用显存写的是 96GiB 也一样，
       所以 64GB 机器上页面文件就是真正的天花板。

    2) 电源计划 = 高性能，且必须插电
       OEM 电源档是一个"隐形的 20%+ 变量"：华硕出厂给的是 Standard=整芯片 45W，
       切到 Performance 后同一份 matmul 从 54.7 TFLOPS 提到 66.4 TFLOPS。
       NVIDIA 官方建议 Performance，且要求 AC 供电下 NVML 处于 P0。
       另外有真实翻车案例：Surface 上 OpenBLAS 全核 FP64 把机器跑到 95°C 掉电 3 倍。

    3) "锁定内存页"(Lock pages in memory / SeLockMemoryPrivilege)
       大页(large pages)能显著降低 KV cache 的 TLB 压力。要用它必须：
       secpol.msc -> 本地策略 -> 用户权限分配 -> 锁定内存页，加上当前用户，
       然后**注销再登录**才生效（不是重启服务就行）。
       如果之后用"任务计划程序"常驻服务，还要勾"使用最高权限运行"，否则受限令牌会丢掉这个权限。

    4) 防火墙规则必须 Profile=Any
       新建网络默认落在 Public 档。如果规则只写 private,domain，它会**静默不匹配**，
       表现是"局域网里别人连不上，但规则明明在"。

    5) 驱动 / CUDA 下限
       CUDA Toolkit 13.4 是**第一个**支持 Windows-on-Arm 的版本（2026-09-09）。
       NVIDIA 自己测 RTX Spark 用的驱动是 620.91。低于 13.4 的 CUDA 在 Arm64 上根本不存在。

    6) 磁盘余量
       UD-Q4_K_XL 全量约 25GB、UD-Q8_K_XL 约 62GB（含 21.8GB 的 engram 分片），
       再加引擎和 LoRA 检查点，留 150GB 才不至于下到一半爆盘。
       注意：出厂 BitLocker(XTS-AES-128) + NTFS 会把 4K 随机读从 1.67M IOPS 打到约 300K IOPS，
       所以任何"把 20GB engram 丢 NVMe 上随机读"的方案都会撞这面墙。

.NOTES
    需要管理员权限才能 -Apply。默认不带 -Apply 时是纯只读体检，可以放心先跑一遍。
.EXAMPLE
    pwsh -File scripts\00-prep-windows.ps1            # 只体检
    pwsh -File scripts\00-prep-windows.ps1 -Apply     # 体检 + 修复（需管理员）
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [int]$Port = 9931,
    [switch]$AllowNonSpark
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Log  { param([string]$m) Write-Host "[+ ] $m" -ForegroundColor Cyan }
function Ok   { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Warn { param([string]$m) Write-Host "[!!] $m" -ForegroundColor Yellow }
function Bad  { param([string]$m) Write-Host "[XX] $m" -ForegroundColor Red }
function Info { param([string]$m) Write-Host "     $m" -ForegroundColor DarkGray }

$script:blockers = New-Object System.Collections.Generic.List[string]
$script:fixes    = New-Object System.Collections.Generic.List[string]

# 页面文件目标值：社区在 Spark 上验证可用的组合
$PF_MIN_MIB   = 98304    # Initial
$PF_TARGET_MIB = 131072  # Max = 128GiB
$DISK_MIN_GB  = 150
$CUDA_MIN     = [version]'13.4'
$DRV_RECOMMENDED = '620.91'   # NVIDIA 自己测 RTX Spark 用的驱动

$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# ------------------------------------------------------------------ 0. 平台
Log '检查平台'
$arch = $env:PROCESSOR_ARCHITECTURE
if (${env:PROCESSOR_ARCHITEW6432}) { $arch = ${env:PROCESSOR_ARCHITEW6432} }
if ($arch -notmatch 'ARM64') {
    Bad "当前不是 ARM64（$arch）。RTX Spark 只有 Windows 11 on Arm64，本脚本的其他检查在这台机器上没有意义。"
    $script:blockers.Add("非 ARM64 平台（$arch）")
} else {
    Ok "ARM64 平台确认。"
}
$os = Get-CimInstance Win32_OperatingSystem
Info "OS Build $($os.BuildNumber) / 总内存 $([math]::Round($os.TotalVisibleMemorySize/1MB,1)) GiB"

if ($Apply -and -not $isAdmin) {
    Bad '-Apply 需要管理员权限（改页面文件 / 电源计划 / 防火墙）。请用管理员终端重跑，或去掉 -Apply 只做体检。'
    exit 1
}

# ------------------------------------------------------------------ 1. 页面文件
Log '检查页面文件（WDDM 下的 GPU 可见显存天花板）'
# Win32_PageFileSetting 在"系统托管"时是**空的**，这不等于"没有页面文件"；
# 已分配大小要读 Win32_PageFileUsage.AllocatedBaseSize。
$usage = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)
$setting = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue)
$managed = ($setting.Count -eq 0)
$maxAlloc = 0
if ($usage.Count) {
    # Measure-Object -Maximum 的结果属性名是 .Maximum，不是 .MaximumAllocatedBaseSize（踩过）
    $maxAlloc = [int](($usage | Measure-Object -Property AllocatedBaseSize -Maximum).Maximum)
}
Info "当前已分配 $maxAlloc MiB，系统托管=$managed"
if ($maxAlloc -lt $PF_TARGET_MIB) {
    Bad "页面文件上限 $maxAlloc MiB < $PF_TARGET_MIB MiB。64GB 统一内存机器上这会导致显存分配失败。"
    $script:blockers.Add("页面文件 $maxAlloc MiB 不足（需 >= $PF_TARGET_MIB MiB）")
    if ($Apply) {
        Log '设置固定页面文件 Initial 98304 / Max 131072'
        # 必须先关掉"系统托管"，否则对 Win32_PageFileSetting 的写入不生效
        $cs = Get-CimInstance Win32_ComputerSystem
        if ($cs.AutomaticManagedPagefile) {
            Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $false }
        }
        $pf = @(Get-CimInstance Win32_PageFileSetting)
        if (-not $pf) {
            New-CimInstance -ClassName Win32_PageFileSetting -Property @{
                Name = "$($env:SystemDrive)\pagefile.sys"; InitialSize = $PF_MIN_MIB; MaximumSize = $PF_TARGET_MIB
            } | Out-Null
        } else {
            Set-CimInstance -InputObject $pf[0] -Property @{ InitialSize = $PF_MIN_MIB; MaximumSize = $PF_TARGET_MIB }
        }
        Ok "页面文件已设为 Initial $PF_MIN_MIB / Max $PF_TARGET_MIB MiB。"
        $script:fixes.Add('页面文件')
        Warn '页面文件改动必须**重启**才生效。重启后再跑一次本脚本确认。'
    } else {
        Warn "体检模式：加 -Apply 可自动设置为 Initial $PF_MIN_MIB / Max $PF_TARGET_MIB（随后需重启）。"
    }
} else {
    Ok "页面文件 $maxAlloc MiB 达标。"
}

# ------------------------------------------------------------------ 2. 电源 / 供电
Log '检查供电与电源计划（OEM 电源档是隐形的 20%+ 性能差）'
$bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
$onAc = $true
if ($bat) { $onAc = ($bat.BatteryStatus -eq 2) }   # 2 = 已插电且在充电/已充满
if ($bat -and -not $onAc) {
    Bad '当前用电池供电。NVIDIA 的实测数据都是在 AC 下取的，电池下 NVML 不一定进 P0，吞吐会明显低于预期。'
    $script:blockers.Add('未插电')
} else {
    Ok 'AC 供电。'
}
$plan = (powercfg /getactivescheme 2>$null | Out-String)
if ($plan -match '([\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12})') { $activeGuid = $Matches[1] } else { $activeGuid = '' }
$highGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'   # High performance
if ($activeGuid -notmatch $highGuid) {
    Warn "当前电源计划不是 High performance。华硕等 OEM 出厂是 Standard(整芯片 45W)，切高性能实测同算子 54.7 -> 66.4 TFLOPS。"
    if ($Apply) {
        powercfg /setactive $highGuid | Out-Null
        Ok '已切到 High performance。'
        $script:fixes.Add('电源计划')
    } else {
        Warn '体检模式：加 -Apply 可自动切换。'
    }
} else {
    Ok '电源计划已是 High performance。'
}

# ------------------------------------------------------------------ 3. 锁定内存页
Log '检查"锁定内存页"权限（大页 / KV cache TLB）'
$priv = (whoami /priv 2>$null | Out-String)
if ($priv -match 'SeLockMemoryPrivilege') {
    Ok '已拥有 SeLockMemoryPrivilege（锁定内存页）。'
} else {
    Warn '缺少 SeLockMemoryPrivilege（SeLockMemoryPrivilege 未在 whoami /priv 中出现）。'
    Warn '  手动开启：secpol.msc -> 本地策略 -> 用户权限分配 -> 锁定内存页 -> 加入当前用户。'
    Warn '  改完必须**注销再登录**才生效，重启服务没用。'
    Warn '  若之后用"任务计划程序"常驻服务，必须勾"使用最高权限运行"，否则受限令牌会丢掉这个权限'
    Warn '  （Strata docs/DETAILS.md 记录：默认设置下模型加载从 1.42 GiB/s 掉到 0.05 GiB/s，28 倍）。'
    $script:fixes.Add('锁定内存页（需手动 secpol + 注销）')
}

# ------------------------------------------------------------------ 4. 防火墙
Log "检查防火墙入站规则（端口 $Port）"
$rule = Get-NetFirewallRule -DisplayName 'Qwen4-RTX-Spark-Serve' -ErrorAction SilentlyContinue
if ($rule) {
    # 关键：新建网络默认 Public。只写 private,domain 的规则会静默不匹配。
    if (($rule.Profile -join ',') -match 'Any') {
        Ok "规则存在且 Profile=Any。"
    } else {
        Warn "规则存在但 Profile=$($rule.Profile -join ',')，公网档下局域网会连不上。"
        if ($Apply) { Set-NetFirewallRule -DisplayName 'Qwen4-RTX-Spark-Serve' -Profile Any | Out-Null; Ok '已改为 Profile=Any。'; $script:fixes.Add('防火墙 Profile') }
    }
} else {
    Warn "没有入站规则。仅监听 127.0.0.1 时不需要；要让局域网其他设备访问就必须加，且 Profile 必须是 Any。"
    if ($Apply) {
        New-NetFirewallRule -DisplayName 'Qwen4-RTX-Spark-Serve' -Direction Inbound -Action Allow `
            -Protocol TCP -LocalPort $Port -Profile Any | Out-Null
        Ok "已创建入站规则（TCP $Port，Profile=Any）。"
        $script:fixes.Add('防火墙规则')
    }
}

# ------------------------------------------------------------------ 5. 驱动 / CUDA
Log "检查 NVIDIA 驱动与 CUDA（Arm64 上 CUDA 最低 $CUDA_MIN）"
$nvidiaSmI = Get-Command nvidia-smi -ErrorAction SilentlyContinue
$drv = ''
if ($nvidiaSmI) {
    $out = (& nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>$null | Out-String).Trim()
    if ($out -match '^[\d.]+') { $drv = $Matches[0] }
}
if (-not $drv) {
    Bad '拿不到驱动版本（nvidia-smi 不可用）。RTX Spark 需要 CUDA 13.4 对应的驱动，NVIDIA 实测用的是 ' + $DRV_RECOMMENDED + '。'
    $script:blockers.Add('驱动版本未知')
} else {
    Info "驱动 $drv（NVIDIA 官方 RTX Spark 实测驱动 $DRV_RECOMMENDED）"
    $drvV = [version]$drv
    if ($drvV -lt [version]'580.65') {
        # 580.65 同时是 WSL2 里 linux-aarch64 CUDA13 引擎的下限
        Bad "驱动 $drv < 580.65，WSL2 侧的 CUDA13 Arm64 引擎会拒绝运行。"
        $script:blockers.Add("驱动 $drv 过旧")
    } else { Ok "驱动 $drv 达标。" }
}
$cuda = Get-Command nvcc -ErrorAction SilentlyContinue
if ($cuda) {
    $cv = ((& nvcc --version 2>$null | Out-String) | Select-String 'release\s+([\d.]+)').Matches[0].Groups[1].Value
    Info "nvcc $cv"
    try { if ([version]$cv -lt $CUDA_MIN) { Bad "CUDA $cv < $CUDA_MIN；Arm64 上 13.4 才是第一个可用版本。"; $script:blockers.Add("CUDA $cv 过旧") } else { Ok "CUDA $cv 达标。" } } catch {}
} else {
    Warn 'PATH 里没有 nvcc。跑 llama.cpp 预编译包不强制要 nvcc，但要自己编译就要装 CUDA Toolkit 13.4。'
}

# ------------------------------------------------------------------ 6. 磁盘
Log '检查磁盘余量'
# 注意：(Get-Item C:\) 是 DirectoryInfo，没有 .Free；严格模式下直接抛异常。
# 可用空间要问 Win32_LogicalDisk 的 FreeSpace（字节）。
$sysId = ($env:SystemDrive -replace '\\','')   # 'C:'
$vol = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$sysId'" -ErrorAction SilentlyContinue
if (-not $vol) { Die "拿不到 $sysId 的磁盘信息。" }
$freeGb = [math]::Round($vol.FreeSpace / 1GB, 1)
Info "$sysId 剩余 $freeGb GB"
if ($freeGb -lt $DISK_MIN_GB) {
    Bad "剩余 $freeGb GB < $DISK_MIN_GB GB。UD-Q8_K_XL 单档就要约 62GB，加上引擎和检查点很容易爆。"
    $script:blockers.Add("磁盘剩余 $freeGb GB 不足")
} else { Ok "磁盘剩余 $freeGb GB 达标。" }
$enc = $null
try { $enc = (Get-BitLockerVolume -MountPoint $sysId -ErrorAction SilentlyContinue).ProtectionStatus } catch {}
if ($enc -eq 'On') {
    Warn '系统盘开着 BitLocker。出厂默认开启，它会把 4K 随机读从 1.67M IOPS 压到约 300K IOPS；'
    Warn '  任何"把 20GB engram 表丢 NVMe 上随机读"的方案都会撞这面墙，优先顺序读或页锁定内存。'
}

# ------------------------------------------------------------------ 7. PowerShell 7
Log '检查 PowerShell 7'
if ($PSVersionTable.PSVersion.Major -ge 7) {
    Ok "PowerShell $($PSVersionTable.PSVersion)。"
} else {
    Warn "当前是 PowerShell $($PSVersionTable.PSVersion)。主入口 install.ps1 要求 PS 7 —— 社区脚本在 5.1 上有引号 bug。"
    if ($Apply) {
        Log '通过 winget 安装 PowerShell 7'
        & winget install --id Microsoft.PowerShell -e --accept-source-agreements --accept-package-agreements
        Warn '装完请**新开一个终端**用 pwsh 运行。'
        $script:fixes.Add('PowerShell 7')
    } else {
        Warn '体检模式：加 -Apply 可通过 winget 安装。'
    }
}

# ------------------------------------------------------------------ 8. WSL2（Strata / DSH / 微调要用）
Log '检查 WSL2（Strata、DeepSeek Harness、LoRA 微调都只能在 Linux 侧跑）'
# 为什么需要它：Strata 的 install.ps1 **明确拒绝** Windows-on-ARM，v0.2.29 也没有
# windows-arm64 资源；它自己的 issue #7395 写着"Via WSL2, Strata already runs ARM-native
# on this machine"。同理 PyTorch 原生 win-arm64 + CUDA 不可用（PyTorch #190448 等仍 open），
# 所以训练必须在 WSL2 Ubuntu-24.04 或裸机 Linux。
$wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
if (-not $wsl) {
    Warn '没有 wsl.exe。Strata / DSH / LoRA 微调三条路都走不了（llama.cpp 原生 Windows 不受影响）。'
    if ($Apply) {
        Log '启用 WSL2（需要重启）'
        & wsl.exe --install --no-launch | Out-Null
        $script:fixes.Add('WSL2（需重启）')
        Warn 'WSL 安装完成后**重启**，再执行：wsl --install -d Ubuntu-24.04'
    }
} else {
    # 不要用 `wsl -l -d` 的输出来判断：wsl.exe 输出是 **UTF-16LE**，PowerShell 按控制台代码页
    # 解会直接变成乱码（实测踩过），而且老版 in-box WSL 不认 `-l -d` 会打印帮助文本。
    # 注册表 Lxss 下的 DistributionName 是最稳的枚举方式；再退回 -l -q 并强制 WSL_UTF8=1。
    $distros = @()
    $lxss = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    if (Test-Path $lxss) {
        $distros = @(Get-ChildItem $lxss -ErrorAction SilentlyContinue | ForEach-Object {
            (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DistributionName
        }) | Where-Object { $_ }
    }
    if (-not $distros) {
        $env:WSL_UTF8 = '1'   # 新版 wsl.exe 支持，强制 UTF-8 输出
        $raw = (& wsl.exe -l -q 2>$null | Out-String)
        $distros = @($raw -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch 'Copyright|Usage|wsl\.exe' })
    }
    # 注意别写 `if ($distros -notmatch ...)`：对空数组它返回空数组 = 假，
    # 会在"一个发行版都没装"时错误地走进"已就绪"分支。必须显式转成布尔。
    $has2404 = (@($distros | Where-Object { $_ -match 'Ubuntu-24\.04' })).Count -gt 0
    if (-not $has2404) {
        Warn "已装发行版：$(if ($distros) { $distros -join ', ' } else { '（无）' })；没有 Ubuntu-24.04。"
        Warn '  linux-aarch64 的 CUDA13 引擎要求 glibc >= 2.39，也就是 Ubuntu 24.04（或 DGX OS 7）。'
        if ($Apply) {
            Log '安装 Ubuntu-24.04'
            & wsl.exe --install -d Ubuntu-24.04 --no-launch | Out-Null
            $script:fixes.Add('Ubuntu-24.04')
        } else {
            Warn '体检模式：加 -Apply 可安装 Ubuntu-24.04。'
        }
    } else {
        Ok 'Ubuntu-24.04 就绪。'
        # WSL2 里的 nvidia-smi 在 Spark 上会**误报**空闲显存（llama.cpp#31670），
        # 所以这里只验证 GPU 可见，不采信它报的数字。
        $smi = (& wsl.exe -d Ubuntu-24.04 -- nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>$null | Out-String).Trim()
        if ($smi -match '\d') { Ok "WSL2 内可见 NVIDIA GPU（$smi）。注意：WSL2 报的显存数字在 Spark 上不可信。" }
        else { Warn 'WSL2 内看不到 nvidia-smi。检查 NVIDIA 驱动是否带 WSL2 支持组件。' }
    }
}

# ------------------------------------------------------------------ 汇总
Write-Host ''
Write-Host ('=' * 62) -ForegroundColor DarkGray
if ($script:fixes.Count) {
    Ok "本轮已修复：$($script:fixes -join '、')"
}
if ($script:blockers.Count) {
    Bad "仍有 $($script:blockers.Count) 个阻塞项："
    $script:blockers | ForEach-Object { Bad "  - $_" }
    Write-Host ('=' * 62) -ForegroundColor DarkGray
    Bad '把这些解决掉再跑 install.ps1。实在要强行继续，install.ps1 有 -AllowNonSpark，但先读懂每一条。'
    exit 1
}
Ok '前置检查全部通过。'
Write-Host ('=' * 62) -ForegroundColor DarkGray
if ($script:fixes.Count -and $Apply) {
    Warn '本轮改过系统设置，建议现在**重启一次**（页面文件必须重启才生效），然后重跑本脚本确认，再跑 install.ps1。'
}
exit 0
