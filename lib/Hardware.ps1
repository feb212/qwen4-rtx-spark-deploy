<#
.SYNOPSIS
    RTX Spark 硬件探测 + 最优参数推导（本套件的"根据硬件做最优微调"核心）

.DESCRIPTION
    设计原则（全部来自一手来源，见 docs/SOURCES.md）：

    1) **绝不用总内存决定模型档位。** RTX Spark 是 UMA：NVML/nvidia-smi 只报 dedicated
       carveout，不含 shared 段（docs.nvidia.com/rtx-spark/rtx-spark-porting-guide/latest/uma/umacuda.html）。
       因此本模块按优先级取"GPU 可用预算"：
         a. DXGI_ADAPTER_DESC1.DedicatedVideoMemory（Windows 真实 carveout）
         b. NVIDIA 官方夹紧公式 (容量-16GB) 夹到 [50%,80%]（porting guide 原文）
         c. 兜底：NVIDIA 官方已验证 RTX Spark 预设的上限 36GB
    2) **64GB 版按 34~36GB 预算设计，不按 64GB。** NVIDIA 官方 RTX Spark 已验证预设
       最高只到 36GB（128GB 档才跳 78/79GB）。脚本默认贴这个官方口径。
    3) **engram 必须落盘。** engram = 160,003,584 x 128 = 20.48B 参数，BF16 = 40.96GB，
       单这一项就超过整机预算。Unsloth CI 与 Axolotl 的 ple_cpu_offload(38.1GiB) 两个
       独立来源给出同一数字。
    4) **KV cache 用 FP8，不用 NVFP4。** sm_120/sm_121 存在静默 KV cache 损坏的复现仓库，
       上游修复未合并（github.com/jethac/vllm-nvfp4-kv-consumer-blackwell-repro）。
    5) **不假设 CUDA >= 13.4 可用。** CUDA 13.4 是 Windows on Arm 的首个版本（2026-09-09）。

.NOTES
    供 scripts/*.ps1 dot-source 使用；也可单独运行打印探测结果：
        pwsh -File lib/Hardware.ps1
#>
Set-StrictMode -Version Latest

# ---------- 常量（来源见文件头注释与 docs/SOURCES.md）----------
$script:QwsConst = @{
    # NVIDIA RTX Spark 官方 SKU 的 GPU DeviceID（porting guide / gpu-identification.html）
    KnownDeviceIds = @(
        @{ Id = 0x2E03; Name = 'N1X 6144-core (laptop)' },
        @{ Id = 0x2E13; Name = 'N1X 6144-core (desktop)' },
        @{ Id = 0x2E06; Name = 'N1X 5120-core (laptop)' }
    )
    SmArch          = '121'          # CUDA Capability 12.1（NVIDIA RTX Spark 规格页）
    MinCudaWoA      = '13.4'         # 首个支持 Windows on Arm 的 CUDA
    MinLlamaBuild   = 11370          # NVIDIA RTX Spark recipe 的最低 llama.cpp 版本
    PinLlamaBuild   = 11901          # NVIDIA 官方 pin 的版本
    # NVIDIA 官方已验证 RTX Spark 预设的显存档位（catalog.json min_vidmem_gb）
    OfficialTiers   = @(8, 16, 24, 28, 32, 36, 78, 79)
    # 128GB 档专属，64GB 机器必须禁用
    ForbidAboveGb   = 48
    DefaultGpuBudgetGb64  = 36       # 官方预设上限
    PagingFileMinMiB      = 131072   # 96~128GiB；论坛实测可用 Initial=98304 Max=131072
}

# 量化档位表：来自 Strata terminal/strata_control/qwen4_family.py 的 GGUF_QUANTS，
# VramMin 用的是引擎自己 fit 逻辑里的 vram_min_gib（已含权重 + 引擎工作集），不是我估的。
# 放在文件级是为了让"推导档位"和"校验用户手改的 profile"共用同一张表。
# Ctx 是表内该档的最大建议上下文；GSQ-RCO 系列是 cuda/hip 专用（已核 Unsloth GGUF_QUANTS）。
$script:QwsQuantTable = @(
    @{ Quant = 'UD-Q8_K_XL';        VramMin = 60.0; Ple = 'Q8_0';   PleGb = 21.76; Ctx = 131072 }
    @{ Quant = 'UD-Q6_K_XL';        VramMin = 48.0; Ple = 'Q8_0';   PleGb = 21.76; Ctx = 131072 }
    @{ Quant = 'UD-Q5_K_XL';        VramMin = 31.0; Ple = 'Q5_1';   PleGb = 15.36; Ctx =  98304 }
    @{ Quant = 'UD-Q4_K_XL';        VramMin = 22.0; Ple = 'IQ4_NL'; PleGb = 11.52; Ctx =  65536 }
    @{ Quant = 'UD-IQ4_XS';         VramMin = 20.0; Ple = 'IQ4_NL'; PleGb = 11.52; Ctx =  65536 }
    @{ Quant = 'UD-IQ3_XXS';        VramMin = 16.0; Ple = 'IQ4_NL'; PleGb = 11.52; Ctx =  32768 }
    @{ Quant = 'GSQ-RCO-IQ3_S';     VramMin = 18.0; Ple = 'Q8_0';   PleGb = 21.76; Ctx =  65536 }
    @{ Quant = 'GSQ-RCO-IQ3_XXS';   VramMin = 16.0; Ple = 'Q8_0';   PleGb = 21.76; Ctx =  65536 }
    @{ Quant = 'GSQ-RCO-IQ2_S';     VramMin = 14.0; Ple = 'Q8_0';   PleGb = 21.76; Ctx =  32768 }
)

function Get-QwsDxgiInfo {
    <#
    .SYNOPSIS
        通过 DXGI 读取真实 GPU carveout。必须用 DXGI 而不是 nvidia-smi：
        NVML 在 UMA 上只报 dedicated carveout、且不含 shared 段（官方明文）。
    #>
    [CmdletBinding()]
    [OutputType([psobject])]
    param()
    $src = @'
using System;
using System.Runtime.InteropServices;
using System.Collections.Generic;

// 用手工 vtable 调用而不是 [ComImport] 接口声明：接口声明里少写/多写一个方法就会让
// 后面的所有槽位错位，得到的结果是"能跑但数据是错的"，比直接崩更难查。
// DXGI_ADAPTER_DESC1 布局（x64）：
//   0   WCHAR Description[128]      (256 字节)
//   256 UINT  VendorId
//   260 UINT  DeviceId
//   264 UINT  SubSysId
//   268 UINT  Revision
//   272 SIZE_T DedicatedVideoMemory
//   280 SIZE_T DedicatedSystemMemory
//   288 SIZE_T SharedSystemMemory
//   296 LUID (8 字节)
//   304 DXGI_ADAPTER_FLAG Flags
public static class QwsDxgi {
    [DllImport("dxgi.dll", SetLastError = true)]
    static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr factory);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int EnumAdapters1Fn(IntPtr self, uint idx, out IntPtr adapter);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int GetDesc1Fn(IntPtr self, byte[] desc);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int ReleaseFn(IntPtr self);

    const int OFF_VENDOR = 256, OFF_DEVICE = 260, OFF_DEDICATED = 272, OFF_SHARED = 288;

    public class Adapter { public string Name; public uint Vendor; public uint Device;
                           public ulong Dedicated; public ulong Shared; }
    public static int LastHr = 0;      // 非 0 = 失败原因；调用方必须显式报出来，
    public static int LastAdapterHr = 0;  // 不能静默当成"这台机器没有 GPU"

    static IntPtr Slot(IntPtr obj, int index) {
        IntPtr vtbl = Marshal.ReadIntPtr(obj);
        return Marshal.ReadIntPtr(vtbl, index * IntPtr.Size);
    }

    public static List<Adapter> Probe() {
        var list = new List<Adapter>();
        Guid iid = new Guid("770aae78-5200-4096-97c2-f89fb7760171");   // IID_IDXGIFactory1
        IntPtr fPtr;
        LastHr = CreateDXGIFactory1(ref iid, out fPtr);
        if (LastHr != 0 || fPtr == IntPtr.Zero) return list;
        try {
            var enum1 = (EnumAdapters1Fn)Marshal.GetDelegateForFunctionPointer(
                Slot(fPtr, 6 + 1), typeof(EnumAdapters1Fn));   // 4(IDXGIObject)+2(IDXGIFactory)+1 = slot 7
            for (uint i = 0; i < 16; i++) {
                IntPtr ap;
                int hr = enum1(fPtr, i, out ap);
                LastAdapterHr = hr;
                if (hr != 0 || ap == IntPtr.Zero) break;        // DXGI_ERROR_NOT_FOUND -> 正常结束
                try {
                    var getDesc1 = (GetDesc1Fn)Marshal.GetDelegateForFunctionPointer(
                        Slot(ap, 4 + 3 + 1), typeof(GetDesc1Fn)); // 4(IDXGIObject)+3(IDXGIAdapter)+1 = slot 8
                    byte[] buf = new byte[512];
                    if (getDesc1(ap, buf) != 0) continue;
                    uint vendor = BitConverter.ToUInt32(buf, OFF_VENDOR);
                    uint device = BitConverter.ToUInt32(buf, OFF_DEVICE);
                    ulong ded   = BitConverter.ToUInt64(buf, OFF_DEDICATED);
                    ulong shr   = BitConverter.ToUInt64(buf, OFF_SHARED);
                    string name = System.Text.Encoding.Unicode.GetString(buf, 0, 256).TrimEnd('\0');
                    // 校验偏移：厂商 ID 必须是已知值，否则说明结构体布局读错了，
                    // 与其返回一个看似合理的错误预算，不如直接丢弃。
                    if (vendor == 0 || vendor > 0xFFFF) continue;
                    if (ded == 0 || ded > 512UL * 1024 * 1024 * 1024) continue;
                    list.Add(new Adapter { Name = name, Vendor = vendor, Device = device,
                                           Dedicated = ded, Shared = shr });
                } finally {
                    var rel = (ReleaseFn)Marshal.GetDelegateForFunctionPointer(
                        Slot(ap, 2), typeof(ReleaseFn));
                    rel(ap);
                }
            }
        } finally {
            var rf = (ReleaseFn)Marshal.GetDelegateForFunctionPointer(Slot(fPtr, 2), typeof(ReleaseFn));
            rf(fPtr);
        }
        return list;
    }
}
'@
    try {
        if (-not ('QwsDxgi' -as [type])) { Add-Type -TypeDefinition $src -ErrorAction Stop }
        $adapters = @([QwsDxgi]::Probe())
        if ($adapters.Count -eq 0) {
            # -f 优先级高于 +，必须先把格式化结果括号包起来，否则拼出的字符串里留下 {0:X8}
            $msg = ("DXGI 未返回任何适配器 (CreateDXGIFactory1 hr=0x{0:X8}, EnumAdapters1 hr=0x{1:X8})" -f `
                    [QwsDxgi]::LastHr, [QwsDxgi]::LastAdapterHr)
            Write-Warning "$msg；无桌面会话(service/session 0)下常见。将退回夹紧公式，或手动指定 -GpuBudgetGb。"
        }
        return ,$adapters
    } catch {
        Write-Warning "DXGI 探测失败（$($_.Exception.Message)）；将退回夹紧公式估算 GPU 预算。"
        return ,@()
    }
}
function Get-QwsHardware {
    <#
    .SYNOPSIS
        返回一个硬件快照 PSCustomObject，是所有档位推导的唯一输入。
    .PARAMETER GpuBudgetGb
        手动指定 GPU 可用预算，覆盖自动探测。DXGI 在无桌面会话时拿不到数据，
        或你在 OEM 控制中心手动改过 carveout 时使用。
    #>
    [CmdletBinding()]
    [OutputType([psobject])]
    param(
        [double]$GpuBudgetGb = 0
    )

    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $totalBytes = [int64]$cs.TotalPhysicalMemory
    $totalGb = [math]::Round($totalBytes / 1GB, 1)

    # --- GPU：DXGI 优先，nvidia-smi 仅用于驱动版本交叉验证 ---
    $dxgi = Get-QwsDxgiInfo
    $gpu = $dxgi | Where-Object { $_.Vendor -eq 0x10DE } | Sort-Object Dedicated -Descending | Select-Object -First 1
    if (-not $gpu) { $gpu = $dxgi | Sort-Object Dedicated -Descending | Select-Object -First 1 }

    $devId = if ($gpu) { [int]$gpu.Device } else { 0 }
    $known = $script:QwsConst.KnownDeviceIds | Where-Object { $_.Id -eq $devId } | Select-Object -First 1
    if ($known) { $sku = $known.Name } else { $sku = '未识别（非 RTX Spark 官方 SKU 设备ID）' }

    $driverVer = $null; $smiName = $null
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if ($smi) {
        try {
            $line = (& nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>$null | Select-Object -First 1)
            if ($line) { $parts = $line -split ','; $smiName = $parts[0].Trim(); $driverVer = $parts[1].Trim() }
        } catch { }
    }

    # --- GPU 可用预算：手动 > DXGI > 夹紧公式 ---
    $budgetGb = 0.0; $budgetSrc = ''
    if ($GpuBudgetGb -gt 0) {
        $budgetGb = [math]::Round($GpuBudgetGb, 1); $budgetSrc = '手动指定 -GpuBudgetGb'
    }
    if ($budgetGb -le 0 -and $gpu -and $gpu.Dedicated -gt 1GB) {
        $budgetGb = [math]::Round($gpu.Dedicated / 1GB, 1); $budgetSrc = 'DXGI DedicatedVideoMemory'
    }
    if ($budgetGb -le 0) {
        # NVIDIA 夹紧公式：(容量 - 16GB) 夹到 [50%, 80%]
        $raw = $totalGb - 16
        $lo = [math]::Round($totalGb * 0.50, 1); $hi = [math]::Round($totalGb * 0.80, 1)
        $budgetGb = [math]::Max($lo, [math]::Min($hi, $raw)); $budgetSrc = 'NVIDIA 夹紧公式'
        if ($totalGb -lt 100 -and $budgetGb -gt $script:QwsConst.DefaultGpuBudgetGb64) {
            # 64GB 机器上官方已验证预设从不超 36GB；夹紧公式给的 48GB 是乐观值，按官方口径收。
            # 只在公式路径上收——手动值代表用户明确意图，不覆盖。
            $budgetGb = $script:QwsConst.DefaultGpuBudgetGb64
            $budgetSrc = "$budgetSrc -> 官方 64GB 预设上限 36GB"
        }
    }

    # --- CUDA 版本 ---
    $cuda = $null
    foreach ($c in @(Get-Command nvcc -ErrorAction SilentlyContinue)) {
        try {
            $v = (& $c.Source --version 2>$null | Select-String 'release\s+([\d.]+)' | Select-Object -First 1)
            if ($v) { $cuda = $v.Matches[0].Groups[1].Value }
        } catch { }
    }
    if (-not $cuda) {
        $p = Get-ChildItem 'C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA' -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '^v([\d.]+)$' } | Sort-Object { [version]$_.Name.TrimStart('v') } -Descending |
             Select-Object -First 1
        if ($p) { $cuda = $p.Name.TrimStart('v') }
    }

    # --- 提交限制：WDDM 下 GPU 可见内存吃 commit charge，page file 太小 = 分配失败 ---
    # 系统托管时 Win32_PageFileSetting 是空的（不代表没有 page file），必须看 Usage 的
    # AllocatedBaseSize；PeakUsage 属性在部分版本上不存在，不要依赖它。
    $pf = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue)
    $pfManaged = ($pf.Count -eq 0)
    $pfMaxMiB = 0
    if (-not $pfManaged) {
        $pfMaxMiB = [int](($pf | Measure-Object -Property MaximumSize -Maximum).MaximumSize)
    }
    $pfUsage = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)
    if ($pfUsage.Count) {
        # Measure-Object -Maximum 的结果属性名固定叫 Maximum，不是 Maximum<原属性名>
        $alloc = [int](($pfUsage | Measure-Object -Property AllocatedBaseSize -Maximum).Maximum)
        if ($pfManaged) { $pfMaxMiB = $alloc }                       # 托管：以实际分配量为准
        elseif ($alloc -gt $pfMaxMiB) { $pfMaxMiB = $alloc }
    }

    # --- 电源：NVIDIA 官方要求 AI 推理用 Performance 模式 + 插电 ---
    $acOnline = $false
    try {
        $bat = Get-CimInstance -Namespace root\cimv2\power -ClassName Win32_Battery -ErrorAction SilentlyContinue
        if ($bat) { $acOnline = [bool]($bat | Where-Object { $_.BatteryStatus -in 2 }) } else { $acOnline = $true }
    } catch { $acOnline = $true }

    # --- BitLocker：XTS-AES 让 4K 随机 IOPS 从 1.67M 掉到 ~300K，直接影响 engram 落盘 ---
    $bitlocker = $false
    try {
        $bl = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction SilentlyContinue
        if ($bl -and $bl.ProtectionStatus -ne 'Off') { $bitlocker = $true }
    } catch { }

    return [pscustomobject]@{
        OsName            = $os.Caption
        OsBuild           = $os.BuildNumber
        Arch              = $env:PROCESSOR_ARCHITECTURE
        IsArm64           = ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64')
        TotalRamGb        = $totalGb
        FreeRamGb         = [math]::Round(($os.FreePhysicalMemory / 1MB), 1)   # 该属性单位是 KB
        GpuName           = if ($gpu) { $gpu.Name } elseif ($smiName) { $smiName } else { 'unknown' }
        GpuDeviceId       = '0x{0:X4}' -f $devId
        SkuGuess          = $sku
        DriverVersion     = $driverVer
        CudaVersion       = $cuda
        CudaOk            = ($cuda -and ([version]$cuda -ge [version]$script:QwsConst.MinCudaWoA))
        GpuBudgetGb       = $budgetGb
        BudgetSource      = $budgetSrc
        PagingFileMaxMiB  = $pfMaxMiB
        PagingFileManaged = $pfManaged
        AcOnline          = $acOnline
        BitLockerOnOsDrive= $bitlocker
        FreeDiskGb        = [math]::Round(((Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':'))).Free / 1GB), 1)
    }
}

function Get-QwsQuantProfile {
    <#
    .SYNOPSIS
        核心推导：给定硬件快照，产出最优量化/上下文/卸载/MTP 组合。
    .DESCRIPTION
        权重体积表来自 unsloth 官方 Qwen4 量化表（2026-12-04）：
          1bit 10-11 · 2bit 12-16 · 3bit 17-19 · 4bit 21-25 · 5bit 26-28 · 6bit 29-31 · 8bit 41 GB
        engram 单独计（BF16 40.96 / Q8_0 21.76 / Q5_1 15.36 / IQ4_NL 11.52 GB），
        64GB 机器一律落盘。KV 用 FP8（禁用 NVFP4，见文件头）。
    #>
    [CmdletBinding()]
    [OutputType([psobject])]
    param(
        [psobject]$Hw,
        [ValidateSet('auto', 'safe', 'balanced', 'max-ctx')]
        [string]$Mode = 'auto',
        # int8/fp8 同价(10560 B/token)；k8v4 更省(8160)但 prompt 慢 2-5%；q4_0 最省(5760)但 ppl +8-12%。
        # 没有 nvfp4 KV 这个选项，且 sm_120/121 上 NVFP4 KV 有静默损坏复现。
        [ValidateSet('fp8', 'int8', 'k8v4', 'q4_0')]
        [string]$KvDtype = 'fp8',
        # 采样口径由模型卡决定，放在这里而不是 Server.ps1，保证 profile.json 落盘后自洽
        [bool]$Thinking = $true
    )

    if (-not $Hw) { $Hw = Get-QwsHardware }
    $budget = [double]$Hw.GpuBudgetGb
    if ($Mode -eq 'auto') {
        # 64GB 机统一内存里还要留 OS/桌面/DSH 的余量；官方明文警告"别把 GPU 预算占满"
        if     ($budget -ge 60) { $Mode = 'balanced' }
        elseif ($budget -ge 20) { $Mode = 'safe' }
        else                    { $Mode = 'safe' }
    }

    # 档位表来自 Strata 的 terminal/strata_control/qwen4_family.py GGUF_QUANTS，
    # 是引擎自己 fit 逻辑里的 vram_min_gib（驱动口径），不是我估的权重大小：
    # 它已经把权重 + 引擎工作集一起算进去了。UD-Q2/Q3_K_XL 不在官方列表里，故不出现。
    # KV 用 q4_fit 的 KV_BYTES_PER_TOKEN（Qwen4 是 2 KV head / head_dim 256，这些数字对得上）。
    # 表提到文件级 $script:QwsQuantTable，好让 Import-QwsProfile 用**同一张表**校验用户手改的
    # profile，避免"推导"和"校验"两份表各自漂移。
    $table = $script:QwsQuantTable
    # 统一内存池要留 OS_RESERVE/UMA_RESERVE；Strata 用 8.0 GiB，这里取保守的 6.0 并另加驱动余量
    $umaReserveGb = 6.0
    $workGb       = 1.5                       # qwen4_fit WORK_GIB
    $kvBytesPerToken = switch ($KvDtype) {
        'k8v4' { 8160 } 'q4_0' { 5760 } default { 10560 }   # int8/fp8 同价
    }

    # 可行性判据：budget >= vram_min + kv(ctx) + work + uma_reserve。
    # 从最大档往下找第一个装得下的。
    $pick = $null
    foreach ($cand in $table) {
        $ctxTry = if ($Mode -eq 'safe') { [math]::Min($cand.Ctx, 32768) }
                  elseif ($Mode -eq 'balanced') { [math]::Min($cand.Ctx, 65536) }
                  else { [math]::Min($cand.Ctx * 2, 262144) }
        $kvGb = [math]::Round(($kvBytesPerToken * $ctxTry) / 1GB, 1)
        if (($cand.VramMin + $kvGb + $workGb + $umaReserveGb) -le $budget) {
            $pick = $cand; $ctxCap = $ctxTry; $kvReserveGb = $kvGb; break
        }
    }
    $warns = @()
    if (-not $pick) {
        # 连最小档都装不下：必须显式报错，不能让调用方以为拿到了可用档位
        $smallest = $table[-1]
        $pick = $smallest; $ctxCap = 32768
        $kvReserveGb = [math]::Round(($kvBytesPerToken * $ctxCap) / 1GB, 1)
        $need = [math]::Round($smallest.VramMin + $kvReserveGb + $workGb + $umaReserveGb, 1)
        $warns += "GPU 预算 ${budget}GB 放不下 Qwen4-35B-A3B 的最小档 $($smallest.Quant)（需约 ${need}GB）。这是阻塞项：检查 carveout 设置、在 OEM 控制中心调高 GPU 分配，或改用更小的模型。"
    }
    if ($pick.VramMin -gt ($budget - $kvReserveGb - $workGb - $umaReserveGb)) {
        $warns += "$($pick.Quant) 的引擎显存下限 $($pick.VramMin)GiB 已超出可用预算，实际很可能 OOM。"
    }
    if (-not $Hw.IsArm64) { $warns += '当前主机不是 ARM64，探测结果仅供参考。' }

    $mtp = if ($Mode -eq 'max-ctx') { 1 } else { 2 }

    $ctx = 4096
    while (($ctx * 2) -le $ctxCap) { $ctx *= 2 }
    if ($ctx -gt $ctxCap) { $ctx = [math]::Max(4096, [int]$ctxCap) }

    # 小量化(<=~3bit)官方要求追加 min_p/presence_penalty 抑制复读
    $smallQuant = $pick.Quant -match 'IQ1|IQ2|IQ3'

    # engram：Strata 的规则是"64GB 的 RAM 算术到不了 Q8_0"，所以钉 IQ4_NL；
    # 且 DGX Spark 实测把大表锁进 RAM 会造成 decode 26 vs 39 tok/s 的 ~9× 倒退 ⇒ 落盘。
    $engramQuant = 'IQ4_NL'
    $engramGb    = 11.52
    if ($pick.Ple -ne 'IQ4_NL' -and $Hw.TotalRamGb -ge 100) { $engramQuant = 'Q8_0'; $engramGb = 21.76 }

    return [pscustomobject]@{
        Mode              = $Mode
        GpuBudgetGb       = $budget
        BudgetSource      = $Hw.BudgetSource
        WeightCapGb       = [math]::Round($budget - $kvReserveGb - $workGb - $umaReserveGb, 1)
        Quant             = $pick.Quant
        VramMinGiB        = $pick.VramMin      # 引擎口径的显存下限（含工作集）
        WeightGbApprox    = $pick.VramMin
        Ctx               = $ctx
        MtpDraftNMax      = $mtp
        EngramMode        = 'disk'            # 锁 RAM 有实测 9× decode 倒退
        EngramQuant       = $engramQuant
        EngramGb          = $engramGb
        KvDtype           = $KvDtype
        KvBytesPerToken   = $kvBytesPerToken
        KvReserveGb       = $kvReserveGb
        UmaReserveGb      = $umaReserveGb
        BatchSize         = 2048
        UBatchSize        = 512
        Parallel          = 1                 # 统一内存上并发上下文很贵，先跑单流
        Ngl               = 999               # 权重全放 GPU：CPU 侧 STREAM 实测仅 122GB/s
        SmallQuantSampling= $smallQuant
        # 采样口径由 Server.ps1 按 Thinking + SmallQuantSampling 现算，不在这里冻结具体数值：
        # 否则事后改 .Thinking 会留下不一致的采样值（实测踩过）。这里只记录意图和非模式相关的项。
        #   thinking     = temp 1.0  top_p 0.95 top_k 20 min_p 0    presence 0.0 rep 1.0
        #   non-thinking = temp 0.7  top_p 0.80 top_k 20 min_p 0    presence 1.5 rep 1.0
        Thinking          = $Thinking
        TopK              = 20
        MinP              = $(if ($smallQuant) { 0.01 } else { 0.0 })
        RepeatPenalty     = 1.0
        Warnings          = $warns
    }
}

function Get-QwsFinetuneProfile {
    <#
    .SYNOPSIS
        LoRA/QLoRA 微调档位。64GB 上唯一有依据的组合：4bit + attention-only + 短 ctx + engram 落盘。
    .DESCRIPTION
        依据：Unsloth CI 断言 4bit/bs1/2048tok 需 <40GB（**不含** engram）；engram 38.1GiB
        必须走 UNSLOTH_FROZEN_TABLE=disk。Axolotl 的 QLoRA 是 47GiB GPU + 41~45GB host
        = ~90GiB，64GB 放不下 → 不推荐 Axolotl。
        这是**推断**而非实测，脚本必须打印免责声明。
    #>
    [CmdletBinding()]
    [OutputType([psobject])]
    param(
        [psobject]$Hw,
        [switch]$AllowExperts
    )
    if (-not $Hw) { $Hw = Get-QwsHardware }

    $totalGb = [double]$Hw.TotalRamGb
    $warn = @()
    if ($totalGb -lt 60) {
        $warn += "总内存 ${totalGb}GB < 60GB：Qwen4 LoRA 极可能 OOM，建议先用 --dry-run 看预算。"
    }
    $warn += '无公开的 Qwen4 QLoRA 最小内存实测值；下列档位是按 Unsloth CI 断言(<40GB@4bit,bs1,2048tok,不含engram)推导。'
    $warn += 'engram(38.1GiB) 必须 UNSLOTH_FROZEN_TABLE=disk，否则 ~78GiB 超过整机内存。'
    $warn += 'Windows on Arm 上 PyTorch 无法构建 CUDA 后端(pytorch#190448 open)：训练只能在 Linux 侧做（scripts/10-finetune.sh，实验性）。'

    return [pscustomobject]@{
        LoadIn4Bit            = $true
        MaxSeqLength          = if ($totalGb -ge 60) { 1024 } else { 512 }
        BatchSize             = 1
        GradientAccumulation  = 4
        LoraR                 = if ($totalGb -ge 60) { 16 } else { 8 }
        LoraAlpha             = 16
        LoraDropout           = 0.0
        TargetModules         = @('q_proj', 'k_proj', 'v_proj', 'o_proj')
        FinetuneMlpModules    = [bool]$AllowExperts
        FinetuneVisionLayers  = $false
        GradientCheckpointing = 'unsloth'
        Optim                 = 'adamw_8bit'
        LearningRate          = 2.0e-4
        Packed                = $false
        TrustRemoteCode       = $true          # Qwen4 tokenizer 需要 reference 实现
        FrozenTable           = 'disk'
        Env                   = [ordered]@{
            UNSLOTH_FROZEN_TABLE             = 'disk'
            UNSLOTH_FROZEN_TABLE_PROVENANCE  = 'strict'
            UNSLOTH_DATASET_NUM_PROC         = '1'     # 避免 offload 下 fork OOM
            PYTORCH_CUDA_ALLOC_CONF          = 'per_process_memory_fraction:0.75'  # pytorch#201023 integrated GPU
            TOKENIZERS_PARALLELISM           = 'false'
            HF_HUB_DISABLE_XET               = '1'
        }
        Warnings = $warn
    }
}

function Save-QwsProfile {
    <#
    .SYNOPSIS
        把自动推导出来的档位落成 JSON，方便固化 / 手工微调 / 复现。
    .DESCRIPTION
        autotune 每次都会重新探测硬件；如果用户已经验证过一套组合（或者要对比 A/B），
        需要能把它冻结下来，再用 -ProfileFile 喂回去。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Profile,
        [Parameter(Mandatory)][string]$Path
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # PS 5.1 的 `Set-Content -Encoding UTF8` 会写 BOM，而本仓约定 UTF-8 无 BOM（.gitattributes）。
    # 直接按字节写，不依赖各版本 Set-Content 的编码语义。.NET 的相对路径基于进程 CWD 而不是
    # PowerShell 的位置，所以先自己折成绝对路径。
    $abs = if ([IO.Path]::IsPathRooted($Path)) { $Path }
           else { [IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $Path)) }
    # 只落"会影响启动参数"的字段；探测类字段（GpuName/FreeRamGb…）落进去会误导人以为可移植
    $keep = 'Quant','Ctx','KvDtype','KvBytesPerToken','BatchSize','UBatchSize','Parallel',
           'Ngl','MtpDraftNMax','EngramMode','EngramQuant','Thinking','TopK','MinP',
           'RepeatPenalty','SmallQuantSampling','GpuBudgetGb','Mode'
    $out = [ordered]@{}
    foreach ($k in $keep) {
        if ($Profile.PSObject.Properties[$k]) { $out[$k] = $Profile.$k }
    }
    if ($Profile.PSObject.Properties['MoeCacheMiB']) { $out['MoeCacheMiB'] = $Profile.MoeCacheMiB }
    $out['_Note'] = '由 Save-QwsProfile 生成。手改后 Import-QwsProfile 会用同一张档位表复算可行性。'
    ($out | ConvertTo-Json -Depth 5) | Set-Content -Path $abs -Encoding UTF8
    # 去掉 PS 5.1 Set-Content 可能加上的 BOM，保证与 .gitattributes 的 utf-8 无 BOM 约定一致
    $txt = [IO.File]::ReadAllText($abs)
    [IO.File]::WriteAllText($abs, $txt, (New-Object Text.UTF8Encoding($false)))
    $Path
}

function Import-QwsProfile {
    <#
    .SYNOPSIS
        读取用户给的 profile JSON，并用与 autotune **同一套判据**复算可行性。
    .DESCRIPTION
        存在的意义：手工 profile 最容易犯的错是"写一个装不下的组合"，然后在一堆
        allocation failed 里猜原因。这里在启动前就用同一条公式拦下来，直接告诉用户缺多少 GB。
        64GB SKU 尤其危险：官方已验证预设最高只到 36GB，超过 48GB 一律拒绝（ForbidAboveGb）。
    #>
    [CmdletBinding()]
    [OutputType([psobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [psobject]$Hw
    )
    if (-not (Test-Path $Path)) { throw "找不到 profile 文件：$Path" }
    # 必须显式指定 UTF8：Windows PowerShell 5.1 的 Get-Content 默认按 ANSI 读，
    # 而本仓的 JSON 是 UTF-8 无 BOM（见 .gitattributes）。中文注释里某个多字节字符的
    # 前导字节会把紧随其后的 `"` 一起吞掉，ConvertFrom-Json 就报 "Unterminated string"。
    # PS7 默认就是 UTF-8，所以这个坑只在 5.1 上出现——但 selftest 恰好跑在 5.1 上。
    $o = try { Get-Content -Raw -Path $Path -Encoding UTF8 | ConvertFrom-Json }
          catch { throw "profile 不是合法 JSON：$Path`n$($_.Exception.Message)" }

    $required = 'Quant','Ctx','KvDtype','BatchSize','UBatchSize','Parallel','Ngl',
                'MtpDraftNMax','EngramMode','GpuBudgetGb'
    $missing = @($required | Where-Object { -not $o.PSObject.Properties[$_] })
    if ($missing.Count) { throw "profile 缺字段：$($missing -join ', ')（$Path）" }

    $row = $script:QwsQuantTable | Where-Object { $_.Quant -eq $o.Quant } | Select-Object -First 1
    if (-not $row) {
        $names = ($script:QwsQuantTable | ForEach-Object { $_.Quant }) -join ', '
        throw "profile 里的量化 `$($o.Quant)` 不在受支持档位表里。可用：$names"
    }
    if ($o.KvDtype -notin @('fp8','int8','k8v4','q4_0')) {
        throw "profile 里 KvDtype=`$($o.KvDtype)` 非法。可用：fp8, int8, k8v4, q4_0（llama.cpp 侧没有 nvfp4 KV）"
    }
    if ($o.EngramMode -notin @('disk','ram','gpu')) {
        throw "profile 里 EngramMode=`$($o.EngramMode)` 非法。可用：disk, ram, gpu"
    }
    $ctx = [int]$o.Ctx
    # 超过表内建议上限 2 倍的一律拒绝：max-ctx 档自己也就 *2 封顶（262144），再高没依据
    if ($ctx -lt 1024 -or $ctx -gt ($row.Ctx * 2)) {
        throw "profile 里 Ctx=$ctx 不合理（$($o.Quant) 建议上限 $($row.Ctx)，最多允许 $($row.Ctx * 2)）"
    }
    if ([int]$o.Ngl -lt 0) { throw 'profile 里 Ngl 不能为负' }

    # 预算：以文件里写的为准，但必须和真实硬件对得上，否则等于自欺欺人
    if (-not $Hw) { $Hw = Get-QwsHardware }
    $budget = [double]$o.GpuBudgetGb
    $real   = [double]$Hw.GpuBudgetGb
    $ram    = [double]$Hw.TotalRamGb
    # ForbidAboveGb 是给 **64GB SKU** 设的护栏（官方已验证预设最高 36GB，>48GB 一定是写错），
    # 不能一刀切：128GB 机器合法地能到 78/79GB。判据用总内存，不用 GPU 预算。
    if ($ram -gt 0 -and $ram -lt 96 -and $budget -gt $script:QwsConst.ForbidAboveGb) {
        throw ("profile 要求 GPU 预算 ${budget}GB，但这是 {0}GB 内存的机器，上限 {1}GB。" +
               '64GB SKU 的官方已验证预设只到 36GB。') -f [math]::Round($ram), $script:QwsConst.ForbidAboveGb
    }
    if ($real -gt 0 -and $budget -gt ($real + 1.0)) {
        throw "profile 要求 GPU 预算 ${budget}GB，但本机实测可用只有 ${real}GB（$($Hw.BudgetSource)）。调高 carveout 或改小 profile。"
    }

    # 复算可行性，公式必须与 Get-QwsQuantProfile 完全一致
    $workGb = 1.5; $umaReserveGb = 6.0
    $kvBytes = switch ($o.KvDtype) { 'k8v4' { 8160 } 'q4_0' { 5760 } default { 10560 } }
    $kvGb  = [math]::Round(($kvBytes * $ctx) / 1GB, 1)
    $need  = [math]::Round($row.VramMin + $kvGb + $workGb + $umaReserveGb, 1)
    if ($need -gt $budget) {
        throw ("profile ``$($o.Quant)`` @ctx=$ctx 装不下：需约 ${need}GB" +
               "（权重+引擎 $($row.VramMin) + KV ${kvGb} + 工作集 $workGb + 统一内存保留 $umaReserveGb），" +
               "但预算只有 ${budget}GB。降量化、减 ctx，或调高 GPU carveout。")
    }

    # 补齐 Server.ps1 要读但用户可能没写的采样字段（口径来自模型卡，见 Get-QwsQuantProfile）
    $thinking = if ($o.PSObject.Properties['Thinking']) { [bool]$o.Thinking } else { $true }
    $p = [ordered]@{
        Mode               = if ($o.PSObject.Properties['Mode']) { $o.Mode } else { 'file' }
        Quant              = $o.Quant
        VramMinGiB         = $row.VramMin
        WeightGbApprox     = $row.VramMin
        Ctx                = $ctx
        KvDtype            = $o.KvDtype
        KvBytesPerToken    = $kvBytes
        KvReserveGb        = $kvGb
        UmaReserveGb       = $umaReserveGb
        BatchSize          = [int]$o.BatchSize
        UBatchSize         = [int]$o.UBatchSize
        Parallel           = [int]$o.Parallel
        Ngl                = [int]$o.Ngl
        MtpDraftNMax       = [int]$o.MtpDraftNMax
        EngramMode         = $o.EngramMode
        EngramQuant        = if ($o.PSObject.Properties['EngramQuant']) { $o.EngramQuant } else { $row.Ple }
        EngramGb           = $row.PleGb
        Thinking           = $thinking
        TopK               = if ($o.PSObject.Properties['TopK']) { [int]$o.TopK } else { 20 }
        MinP               = if ($o.PSObject.Properties['MinP']) { $o.MinP } elseif ($thinking) { 0.0 } else { 1.5 }
        RepeatPenalty      = if ($o.PSObject.Properties['RepeatPenalty']) { $o.RepeatPenalty } else { 1.0 }
        SmallQuantSampling = if ($o.PSObject.Properties['SmallQuantSampling']) { [bool]$o.SmallQuantSampling } else { $false }
        GpuBudgetGb        = $budget
        BudgetSource       = 'profile-file'
        Warnings           = @("使用外部 profile：$Path（可行性已按 autotune 同式复算通过）")
    }
    if ($o.PSObject.Properties['MoeCacheMiB']) { $p['MoeCacheMiB'] = [int]$o.MoeCacheMiB }
    [pscustomobject]$p
}

function Show-QwsHardware {
    <#.SYNOPSIS 人类可读地打印探测结果与推荐档位。#>
    [CmdletBinding()]
    param(
        [string]$Mode = 'auto',
        [double]$GpuBudgetGb = 0
    )
    $hw = Get-QwsHardware -GpuBudgetGb $GpuBudgetGb
    $p  = Get-QwsQuantProfile -Hw $hw -Mode $Mode
    $f  = Get-QwsFinetuneProfile -Hw $hw

    Write-Host ''
    Write-Host '===== RTX Spark 硬件快照 =====' -ForegroundColor Cyan
    $hw | Format-List | Out-String -Width 200 | Write-Host

    Write-Host '===== 推理最优档位 =====' -ForegroundColor Cyan
    $p | Format-List | Out-String -Width 200 | Write-Host

    Write-Host '===== 微调最优档位 =====' -ForegroundColor Cyan
    $f | Format-List | Out-String -Width 200 | Write-Host

    foreach ($w in @($p.Warnings) + @($f.Warnings)) { Write-Host "  ! $w" -ForegroundColor Yellow }

    # 硬性前置检查
    $blocks = @()
    if (-not $hw.IsArm64)          { $blocks += '当前不是 ARM64：RTX Spark 是 Windows on Arm，x64 机器上运行本套件请显式加 -AllowNonSpark。' }
    if (-not $hw.CudaOk)           { $blocks += "未检测到 CUDA >= $($script:QwsConst.MinCudaWoA)（当前: $($hw.CudaVersion)）。CUDA 13.4 是 Windows on Arm 的首个版本。" }
    if ($hw.PagingFileMaxMiB -lt $script:QwsConst.PagingFileMinMiB) {
        $blocks += "页面文件不足（当前 $($hw.PagingFileMaxMiB) MiB，要求 >= $($script:QwsConst.PagingFileMinMiB) MiB）。WDDM 下 GPU 可见内存依赖 page file，太小会出现「分配失败但内存看着还空」。"
    }
    if (-not $hw.AcOnline)         { $blocks += '未接电源：NVIDIA 官方要求 AI 推理用 Performance 模式并插电。' }
    if ($hw.FreeDiskGb -lt 150)    { $blocks += "磁盘可用 $($hw.FreeDiskGb)GB < 150GB：模型+engram+KV+缓存需要足够 NVMe 空间。" }

    if ($blocks.Count) {
        Write-Host '===== 阻塞项 =====' -ForegroundColor Red
        foreach ($b in $blocks) { Write-Host "  x $b" -ForegroundColor Red }
    } else {
        Write-Host '前置检查全部通过。' -ForegroundColor Green
    }
    return [pscustomobject]@{ Hw = $hw; Profile = $p; Finetune = $f; Blocks = $blocks }
}

# 直接运行本文件时打印报告
if ($MyInvocation.InvocationName -eq '&') { Show-QwsHardware | Out-Null }
