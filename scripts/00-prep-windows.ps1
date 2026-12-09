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

    7) 防止休眠（跑一次模型几十分钟，机器一睡就全废）
       把"接通电源时"的 睡眠 / 休眠 / 关闭硬盘 三项超时全部设为「从不」
       （powercfg /change standby-timeout-ac 0 等）。关屏不影响计算，所以默认不动；
       只有接了显示器、又碰上 DGX Spark "HDMI 深睡唤不醒" 的已知问题时才加 -KeepMonitorOn。
       另附 powercfg /requests 的占用者列表，用来解释"改了设置还是睡"。
       依据：RTX Spark 移植指南 Power 章 —— 官方建议推理用 Performance 模式，且 P0 只在 AC 下保证。

    8) GPU carveout（统一内存里真正划给 GPU 的那一段 = 你理解的"显存"）
       这台机器上没有"显存"开关，只有统一内存的 carveout。口径必须用 DXGI 的
       DedicatedVideoMemory：官方明文 cudaMemGetInfo 报的是 dedicated+shared 总预算、
       nvmlDeviceGetMemoryInfo_v2 只报 carveout ⇒ nvidia-smi 的数字不能当"还剩多少显存"。
       本脚本用 lib/Hardware.ps1 读出真实 carveout，并按官方 clamp 公式
       （shared = post-carveout − 16GB，夹到 post-carveout 的 50%~80%）给出派生估算。
       关于"调到 48GB"：NVIDIA 公开的 DGX Spark UEFI 文档只有 Display Reserved Memory
       （Auto/0.5/1/2/4GB），**没有 48GB 这一档**，也没有 NVIDIA 验证过的 48GB 预设
       （64GB 机器的官方预设最高 36GB）。能不能设、怎么设，取决于 OEM 固件 —— 见脚本内提示，
       标了现场核对。

    9) 代理（2026-12-09 实机：下载引擎"需要魔法网络"）
       只做**只读检查**：有没有导出 HTTP_PROXY / HTTPS_PROXY，值里是不是 socks5://（DSH 不支持 SOCKS，
       会静默转直连），URL 里有没有带凭据（密码会到达每条子命令），NO_PROXY 有没有写 CIDR（不生效）。
       一手依据是 DSH 的 docs/user/guide/network-proxy.zh.md：**不存在统一的"系统代理"**，
       Clash 的"系统代理"开关只写 OS 设置、命令行工具永远看不到 ⇒ 要么导出环境变量，要么开 TUN。
       本脚本**不改**任何代理设置；离线机器另有 install.ps1 -Stage engine -PrefetchEngine 兜底。

.NOTES
    需要管理员权限才能 -Apply。默认不带 -Apply 时是纯只读体检，可以放心先跑一遍。
.EXAMPLE
    pwsh -File scripts\00-prep-windows.ps1            # 只体检
    pwsh -File scripts\00-prep-windows.ps1 -Apply     # 体检 + 修复（需管理员）
    pwsh -File scripts\00-prep-windows.ps1 -Apply -KeepMonitorOn   # 连关屏一起关掉
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [int]$Port = 9931,
    [switch]$AllowNonSpark,
    # 默认只关"睡眠/休眠/硬盘断电"，不动关屏（关屏不影响计算）。接了显示器、又碰上
    # DGX Spark "HDMI 深睡唤不醒" 的已知问题时，加这个开关一起把关屏关掉。
    [switch]$KeepMonitorOn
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

# ---- 2b. 防止休眠（推理一跑就是几十分钟，机器一睡全部前功尽弃）----
# 一手依据：docs.nvidia.com/rtx-spark/rtx-spark-porting-guide/latest/power/index.html
#   —— 官方建议 AI 推理用 Performance 模式，且 P0 只在 AC 下保证。睡眠/休眠/硬盘断电
#   三项只要有一个开着，长任务就会被打断，而且醒来后 GPU 状态不一定恢复。
Log '检查睡眠 / 休眠 / 硬盘断电超时（长任务必须全部关掉）'
# powercfg /q 的输出是本地化的（中文系统写"当前交流电源设置索引"），不能按英文字匹配。
# 但输出里带 0x 前缀的只有 AC / DC 两个设置索引（GUID 不带 0x），且 AC 在前 DC 在后，
# 所以取第一个 0x 值就是 AC 超时秒数。
$sleepItems = @(
    @{ Alias = 'STANDBYIDLE';   Sub = 'SUB_SLEEP'; Flag = 'standby-timeout-ac';   Label = '睡眠（接通电源）' }
    @{ Alias = 'HIBERNATEIDLE'; Sub = 'SUB_SLEEP'; Flag = 'hibernate-timeout-ac'; Label = '休眠（接通电源）' }
    @{ Alias = 'DISKIDLE';      Sub = 'SUB_DISK';  Flag = 'disk-timeout-ac';      Label = '关闭硬盘（接通电源）' }
)
foreach ($it in $sleepItems) {
    $q = (powercfg /q SCHEME_CURRENT $it.Sub $it.Alias 2>$null | Out-String)
    $hexes = [regex]::Matches($q, '0x([0-9a-fA-F]{1,8})')
    $acSec = $null
    if ($hexes.Count -ge 1) { try { $acSec = [Convert]::ToUInt64($hexes[0].Groups[1].Value, 16) } catch { $acSec = $null } }
    if ($null -eq $acSec) {
        Warn "$($it.Label)：读不到超时值（powercfg 输出解析失败），按未设置处理。"
    } elseif ($acSec -eq 0) {
        Ok "$($it.Label) = 从不。"
        continue
    }
    if ($null -ne $acSec -and $acSec -ne 0) {
        Bad ("{0} = {1}s。跑一次模型几十分钟，中途睡眠等于白跑。" -f $it.Label, $acSec)
        $script:blockers.Add("$($it.Label) 未关闭")
    }
    if ($Apply) {
        powercfg /change $it.Flag 0 | Out-Null
        Ok "$($it.Label) 已设为「从不」（powercfg /change $($it.Flag) 0）。"
        $script:fixes.Add($it.Label)
    } elseif ($null -eq $acSec -or $acSec -ne 0) {
        Warn "体检模式：加 -Apply 可执行 powercfg /change $($it.Flag) 0。"
    }
}
if ($KeepMonitorOn) {
    # 关屏不影响计算，所以默认不动它。但 DGX Spark 有已知问题：HDMI 深睡后可能唤不醒，
    # 接了显示器的机器建议加 -KeepMonitorOn（现场核对：不接显示器时没必要）。
    powercfg /change monitor-timeout-ac 0 | Out-Null
    Ok '显示器超时已设为「从不」（-KeepMonitorOn）。'
    $script:fixes.Add('显示器超时')
}
# 谁在阻止睡眠（只有管理员能看到完整列表）。这解释的是"改了还是睡"，不是"改了不睡"。
$req = (powercfg /requests 2>$null | Out-String)
$blocked = @($req -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^\s*(DISPLAY|USB|NETWORK| multimedia|ADMIN|CONSENT|AWAYMODE|PRESENTATION|PROG(?:RAM)?|HIGH_PERF|RTCWAKE|GROUP):\s*$' -and $_ -notmatch 'None|无' -and $_ -notmatch '^Available\s+Energy\s+Requests' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($blocked.Count) {
    Warn '当前有进程在持有电源请求（powercfg /requests），它们能让机器保持清醒，也可能掩盖真实设置：'
    $blocked | Select-Object -First 8 | ForEach-Object { Info "  $_" }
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
        # 580.65 是 Strata 的 cuda13 引擎包 manifest 里的 min_driver.nvidia（一手数据）
        Bad "驱动 $drv < 580.65，Strata 的 cuda13 引擎包会拒绝运行（manifest 里 min_driver.nvidia = 580.65）。"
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

# ------------------------------------------------------------------ 8. GPU carveout（统一内存里真正划给 GPU 的那一段）
Log '检查 GPU carveout（"显存"到底分了多少）'
# 一手依据：docs.nvidia.com/rtx-spark/rtx-spark-porting-guide/latest/uma/index.html
#   统一内存分三段：专用 carveout / 共享系统内存 / 仅 CPU 可用；
#   "The nominal shared system memory size is the post-carveout capacity minus 16 GB.
#    That value is clamped to a minimum of 50% and a maximum of 80% of the post-carveout capacity."
# 口径必须是 DXGI：同站 umacuda.html 明说 cudaMemGetInfo 报的是 dedicated+shared 的总预算、
#   nvmlDeviceGetMemoryInfo_v2 只报 carveout ⇒ nvidia-smi 那个数字不能当"还剩多少显存"用。
#   只有 DXGI 的 DedicatedVideoMemory / SharedSystemMemory 给出真实拆分。
. (Join-Path $PSScriptRoot '..\lib\Hardware.ps1')
try { $hwSnap = Get-QwsHardware } catch {
    $hwSnap = $null
    Warn "读 DXGI 失败（$($_.Exception.Message)）。无桌面会话（如纯 SSH）时 DXGI 可能拿不到数据，用 install.ps1 -GpuBudgetGb 手动指定。"
}
if ($hwSnap) {
    $carve = [double]$hwSnap.GpuBudgetGb
    $total = [double]$hwSnap.TotalRamGb
    Info ("DXGI DedicatedVideoMemory ≈ {0}GB / 总内存 {1}GB（来源：{2}）" -f $carve, $total, $hwSnap.BudgetSource)
    if ($carve -gt 0 -and $total -gt $carve) {
        # 下面是按官方 clamp 公式**派生**的估算，不是 NVIDIA 公布过的对照表（现场核对）。
        $post = $total - $carve
        $shared = [math]::Max($post * 0.50, [math]::Min($post * 0.80, $post - 16))
        Info ("派生估算：carveout {0}GB ⇒ 共享段 ≈ {1}GB、仅 CPU 段 ≈ {2}GB（clamp 公式算的，现场核对）" -f `
              $carve, [math]::Round($shared, 1), [math]::Round($post - $shared, 1))
    }
    if ($carve -gt 0 -and $carve -lt 34) {
        Bad ("carveout 只有 {0}GB，低于 NVIDIA 给 35B-A3B 档定的 min_vidmem_gb=34。要么调高 carveout，要么换更小的模型。" -f $carve)
        $script:blockers.Add("carveout $carve GB 不足")
    } elseif ($carve -gt 0 -and $carve -lt 40) {
        Warn ("carveout {0}GB：跑 UD-Q4_K_XL 可以，想上 UD-Q5_K_XL 或更大 ctx 就紧张。" -f $carve)
    } elseif ($carve -gt 0) {
        Ok ("carveout {0}GB，够跑 UD-Q5_K_XL 档。" -f $carve)
    }
    if ($carve -gt 0 -and $carve -lt 48) {
        Warn '想把"显存"调到 48GB：这台机器上唯一能改的就是统一内存的 carveout，别去系统里找"显存"开关。'
        Warn '  改法（**现场核对**）：重启进 UEFI/Firmware 设置找显存保留项，或用 OEM 控制中心的 GPU 内存分配。'
        Warn '  NVIDIA 公开的 DGX Spark UEFI 文档里只有一个 Display Reserved Memory'
        Warn '  （Advanced → Advanced Menu → Display Reserved Memory，Auto/0.5/1/2/4GB，headless 下 Auto=0.5GB），'
        Warn '  **没有 48GB 这一档** ⇒ 能不能设到 48GB 取决于 OEM 固件，本套件没有实机验证过。'
        Warn '  ⚠ 48GB 也不是 NVIDIA 验证过的预设：64GB 机器的官方预设最高 36GB。按 clamp 公式，'
        Warn '  carveout 48GB 时后 carveout 只剩 16GB、共享段约 8GB、仅 CPU 段约 8GB ——'
        Warn '  Windows + Strata + 页面文件挤在 8GB 里，很可能反而更慢甚至分配失败（页面文件那项务必先设够）。'
        Warn '  改完重跑本脚本，确认 DXGI 的 DedicatedVideoMemory 真的变了才算数（nvidia-smi 不算）。'
    }
}

# ------------------------------------------------------------------ 9. 代理（下载引擎/权重要翻墙，只读检查）
Log '检查代理设置（Strata 的引擎下载实机需要代理）'
# 一手依据（DSH 仓库 docs/user/guide/network-proxy.zh.md）：**不存在"系统代理"这个统一入口**，
# 三套互不相干的机制 —— OS 代理设置（只有读 WinHTTP/WinINet 的程序看）、HTTP_PROXY/HTTPS_PROXY
# 环境变量（curl/pip/npm/HF/DSH 读）、TUN 虚拟网卡（所有程序）。Clash/v2rayN 的"系统代理"开关
# **只写第一套** ⇒ 命令行工具永远看不到它。CIDR 不支持；**SOCKS 不支持**（socks5:// 被跳过转直连）。
# 实机结论（2026-12-09）：Strata 双击装完后**按 app 提示下载引擎**这一步"需要魔法网络"，
# 代理没配对的表现就是"卡在下载"，很容易被误判成"装不上"。本节**只读不改**。
$proxyVars = 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY'
$proxySet = @()
foreach ($v in $proxyVars) {
    $val = [Environment]::GetEnvironmentVariable($v, 'Process')
    if (-not $val) { $val = [Environment]::GetEnvironmentVariable($v, 'User') }
    if (-not $val) { $val = [Environment]::GetEnvironmentVariable($v, 'Machine') }
    if ($val) { $proxySet += [pscustomobject]@{ Name = $v; Value = $val } }
}
if ($proxySet.Count -eq 0) {
    Warn '当前没有设置 HTTP_PROXY / HTTPS_PROXY。国内网络下 Strata 的引擎下载与 HF 权重下载大概率卡住。'
    Warn '  两种做法（任选其一）：'
    Warn '    A) 导出变量并用代理软件的 **HTTP** 端口：'
    Warn "       `$env:HTTP_PROXY='http://127.0.0.1:7890'; `$env:HTTPS_PROXY='http://127.0.0.1:7890'"
    Warn '    B) 开代理客户端的 **TUN / 虚拟网卡模式**（对所有程序生效，最省事）。'
    Warn '  只是给 dsh 用的话，可以写进 $DSH_HOME\.env（默认 ~\.dsh\.env），别污染全局环境；'
    Warn '  **导出的环境变量优先于 .env**。'
    Warn '  离线机器：pwsh -File install.ps1 -Stage engine -PrefetchEngine 代下并校验 sha256，'
    Warn '  再在 Strata app 里点 "I already have the file"。'
} else {
    foreach ($p in $proxySet) {
        # 只报主机端口，别把 URL 里的账号密码打印到屏幕上（DSH 官方也提醒密码会到达每条子命令）。
        $shown = ($p.Value -replace '://[^@/]*@', '://***@')
        Info "$($p.Name) = $shown"
        if ($p.Value -match '(?i)^socks(5[h]?)?://') {
            Bad "$($p.Name) 用的是 SOCKS 协议：DSH **不支持 SOCKS**，socks5:// 会被报告并跳过、整条转直连。"
            Bad '  改成代理软件的 HTTP 端口（Clash 默认 http://127.0.0.1:7890）。'
            $script:blockers.Add("$($p.Name) 使用了不受支持的 SOCKS 协议")
        }
        if ($p.Value -match '@') {
            Warn "$($p.Name) 的 URL 里带凭据：代理密码会到达每一条子进程命令，建议换本地无凭据入口。"
        }
    }
    $noProxy = [Environment]::GetEnvironmentVariable('NO_PROXY', 'Process')
    if (-not $noProxy) { $noProxy = [Environment]::GetEnvironmentVariable('NO_PROXY', 'User') }
    if ($noProxy -match '/') {
        Warn "NO_PROXY 里有 CIDR 写法（$noProxy）：DSH 不支持网段，这些条目**不生效**，改用裸域名或 *.example.com。"
    }
    Info '自检（官方方法，30 秒）：dsh --profile headless "fetch https://example.com and tell me the page title"'
}
Info 'DSH 的遥测 OTLP **不走代理**（直连），断外网时它只会一直失败；套件已写 DSH_TELEMETRY_MODE=DISABLED。'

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
