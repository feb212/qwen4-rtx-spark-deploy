<#
.SYNOPSIS
    底座引擎抽象层：默认 = 原生 Windows 的 llama.cpp CUDA-Arm64；Strata = 可选的 WSL2 linux-aarch64 路线。

.DESCRIPTION
    【为什么默认底座必须是 llama.cpp，不可能是 Strata】（一手核查 2026-12-08，源：Niko1221/Strata v0.2.29 的
     install.ps1 / release 资产 / docs / issue tracker）
      * Strata 自己的 install.ps1 **硬性拒绝** Windows on ARM，原文：
        "this computer ($arch) is a Windows on ARM PC. Strata needs an NVIDIA or AMD graphics card
         and has no engine for ARM processors"（它检查 PROCESSOR_ARCHITEW6432 / PROCESSOR_ARCHITECTURE）。
      * v0.2.29 的 release 资产里**没有任何 windows-arm64 行** —— control / engine / feed 都没有。
        #4579 (open) [Engine] ARM64 Windows (RTX Spark) 无原生引擎；#7395 (open) 无 Windows ARM64 桌面 app。
      * ⇒ 本机（RTX Spark 64GB = N1X / sm_121 / Windows 11 on Arm64 / 64GB LPDDR5X 统一内存）上
        `Get-Command strata`、`%LOCALAPPDATA%\Programs\Strata\strata.exe` 这些东西**根本不可能存在**。
        旧版本 Engine.ps1 探测它们属于死代码，只会给用户"装了但没用"的错觉，已全部删除。
      * ⇒ RTX Spark 上 Strata 的正路**只有 WSL2 linux-aarch64**（#7395 原文：
        "Via WSL2, Strata already runs ARM-native on this machine"）。Prism x64 模拟不推荐；
        社区移植 zackyangzeqi-spec/strata-n1x-Zackyzq（preview v0.2.8-n1x.1）**未签名**、
        control 层仍是模拟 x64 Python、"clean-machine installation remain unverified" ⇒ 不进默认路径。
      * llama.cpp 是这台机器上唯一 NVIDIA 一手验证过的推理路径：NVIDIA local-ai-inference-recipes
        直接 pin llama.cpp b11901（最低 b11370），并给出 35B-A3B 档完整启动命令 + min_vidmem_gb=34。
        所以 llama.cpp 是默认底座，这一点不许回退。

    【Strata（WSL2）路线的三条硬约束】
      1) 前提：linux-aarch64 CUDA13 引擎要求 NVIDIA 驱动 >= 580.65 且 glibc >= 2.39
         （Ubuntu 24.04 / DGX OS 7）。缺任一条直接报中文错并写明补法，**绝不静默回退**。
         Strata 安装本身只要 curl|wget + tar + sha256sum，**不需要管理员权限，不写 $HOME 之外**；
         它自带的 GPU 检测纯属装饰（nvidia-smi → lspci → system_profiler），**不参与选引擎**，
         也**没有 --cuda 开关**（cuda12/cuda13 由 Control 的 driver_floor.py 自己挑）。
      2) 起步必须小：#8663 (open, 阻塞) —— RTX Spark N1X 的 WSL 下 0.2.28 跑 UD-Q8_K_XL @256K
         被加载进 *Shared* GPU memory，约 96s 时 `strata serve: prefill: the token id buffer (out of memory)`；
         而且 WSL2 的 nvidia-smi 在 Spark 上把空闲显存报得虚高（内存记账另一坑见 #4579：
         "Windows reports about 64 GiB of system RAM while CUDA reports about 110 GiB of VRAM"）。
         ⇒ 本套件的 Strata 路线默认 UD-Q4_K_XL + 64K ctx + k8v4 + --ple q4，并在启动前 Warn。
      3) 就绪判据只能是 /health 里的 "loaded": true（或 `strata runtime verify --profile N --load
         --wait 300 --output json`、`strata serve --ready-file`）。
         **永远不许拿 strata launch 的退出码当就绪判据** —— 它可以只把模型下载完就 exit 0，
         这时根本没有可用引擎。另外 --yes 永不停运行中的模型（exit 7），--start-again 失败 exit 8。

    【Strata 不是 llama.cpp，别照抄参数】
      * --n-gpu-layers / --override-tensor(-ot) / --flash-attn 在 Strata 上**不存在**；
        对应物是 --expert-frac / --vram-budget / --layer-split / --gpu-roles 和 STRATA_ATTN_* env。
      * --threads / --no-mmap / --ple-ram / --spec-min-p / --kv-init / --conversation-cache-mib /
        --draft-mtp-spec / --logits-rows 在 strata-q4-lite 上是**被接受的空操作** ⇒ 不能对外宣传它们有效。
      * STRATA_SERVE_FLAGS 是 strata-q4-lite --serve 的**白名单**，白名单外任何 flag 直接 exit 2
        （terminal/strata_control/qwen4_family.py:732-738）。白名单具体内容一手核查**没有逐字列出 ⇒ UNVERIFIED**，
        所以本套件**默认完全不写**这个环境变量，改走 run-config 的 env / user_args。
      * --ple-io 在 STRATA_SERVE_IGNORED 里 —— Control 会把它从 serve 启动里剥掉（除非 AMD 的 STRATA_HALO_Q4=1）。
        NVIDIA 侧对策：run-config env 用 STRATA_PLE_AUTO_MMAP=1 / STRATA_PLE_AUTO_RAM=0，
        并用 `strata launch ... --plan --output json` 核对它**真的到了引擎**。
      * Qwen4 的引擎名是 **strata-q4-lite**（**没有** strata-engine-* 这种资产）。

    【64GB 统一内存上的三条禁令】
      --ple-io ram / --ple q8 / --kv fp16 一律禁止。DGX Spark（GB10，**与本机不同机器**）的实测铁证：
      把大 PLE 表锁进 RAM "measured 137 tok/s on a 4K prompt and 26 tok/s decode, against 1,252 and 39 without"
      （docs/DGX_SPARK_LINUX.md:78-80）⇒ ~9x decode 倒退。Control 的统一内存池判据
      "Q8 if weights+ple+WORK+kv <= pool-8.0 else Q4" 在 64GB 上永远算不到 Q8_0 ⇒ --ple 钉死 q4。
      这里只借 GB10 的"锁 RAM 会掉速"这一条机理，**不搬它的任何 tok/s 数字**。

    【仍未证实的东西（别当保证）】
      * 本文件给出的推荐档位（UD-Q4_K_XL / 64K / k8v4 / resident-budget-gib=24 / 所有 --set 键名 …）
        是**推导值，非官方发布配置 ⇒ UNVERIFIED**，必须用 `--plan --output json` 核对是否真到了引擎。
      * **没有任何 Spark / Arm 设备公布过 Qwen4-35B-A3B 的 tok/s** ⇒ 本文件不写任何吞吐预期。
        DGX Spark 公布的 IQ3_S 45.5-46.5 decode 是 Qwen3.8-Flash-Next 的数字，不是 Qwen4 的。
      * Strata 卸载无文档（没有 strata uninstall）⇒ UNVERIFIED；Linux 侧全在 $HOME
        （~/.strata、~/.local/{bin,share,state}/strata），要清就自己删。
      * Strata **没有** `strata service install`，也没有任何开机自启注册 ⇒ 要自启只能自己上
        Task Scheduler / systemd（`strata runtime start --profile NAME` 只是后台形态，不是服务）。
      * Docker 镜像 0.2.20-cuda13 里没有 strata-q4-lite、FAMILY 列表不含 Qwen4 ⇒ 本套件不走 Docker。
#>
#Requires -Version 5.1
Set-StrictMode -Version Latest

$script:EngineConst = @{
    # ---- llama.cpp（默认底座；NVIDIA 一手 pin）----
    PinLlamaBuild = 11901
    MinLlamaBuild = 11370
    CudaVer       = '13.4'

    # ---- Strata（只走 WSL2 linux-aarch64）----
    StrataRepo        = 'Niko1221/Strata'
    StrataCheckedVer  = '0.2.29'          # 核查所用版本；该版本无任何 windows-arm64 资产
    StrataInstallSh   = 'https://github.com/Niko1221/Strata/releases/latest/download/install.sh'
    StrataEngineName  = 'strata-q4-lite'  # Qwen4 的引擎；不存在 strata-engine-* 资产
    StrataFamily      = 'qwen4-35b-a3b'   # FAMILY 常量逐字
    StrataPort        = 8080              # 默认端点。**不是 9931** —— 9931 是本套件 llama-server 的端口
    StrataHealthUrl   = 'http://127.0.0.1:8080/health'
    StrataModel       = 'UD-Q4_K_XL'      # 起步档（vram_min_gib 22.0，PLE Q4）
    StrataCtx         = 65536             # 故意不是 256K：#8663 WSL 下 Q8/256K prefill OOM
    StrataKv          = 'k8v4'            # 故意不是 fp16：64GB 上 fp16 KV 被禁
    StrataPle         = 'q4'              # 64GB 统一内存算不到 Q8_0，钉死 q4
    WslDistroDefault  = 'Ubuntu-24.04'
    MinWslDriver      = '580.65'          # linux-aarch64 CUDA13 引擎的驱动下限
    MinGlibc          = '2.39'            # Ubuntu 24.04 / DGX OS 7
    ReadyTimeoutSec   = 900               # 首次要读几十 GB，慢是正常的
    HealthProbeSec    = 5                 # 对应事实里那条 curl -s -m 5
}

# strata-q4-lite 上"能被解析但什么都不做"的 flag。列在这里只用于**拦截用户手滑**，
# 绝不允许出现在我们生成的命令里，也不允许在文档里被宣传成有效开关。
$script:StrataNoOpFlags = @(
    '--threads', '--no-mmap', '--ple-ram', '--spec-min-p',
    '--kv-init', '--conversation-cache-mib', '--draft-mtp-spec', '--logits-rows'
)

# 从 llama.cpp 抄过来的习惯用法，Strata 里根本不存在 —— 出现就该报错，而不是让引擎静默忽略。
$script:StrataNotLlamaCpp = @(
    '--n-gpu-layers', '-ngl', '--override-tensor', '-ot', '--flash-attn', '--tensor-parallel'
)

# 64GB 统一内存上的禁令（DGX Spark 实测 ~9x decode 倒退 + 统一内存池推导式）
$script:StrataNeverOn64Gb = @(
    '--ple-io ram', '--ple-io=ram', '--ple q8', '--ple=q8', '--kv fp16', '--kv=fp16'
)

# STRATA_SERVE_FLAGS 是 --serve 的白名单，白名单外任何 flag 直接 exit 2；白名单具体内容 UNVERIFIED，
# 所以**保持为空**：需要调参就走 run-config 的 env / user_args，并用 --plan --output json 验证。
$script:StrataServeFlags = @()

# run-config 的 env（NVIDIA 侧绕过 --ple-io 被 Control 剥掉的对策）。
# 注意：一手核查文档里 STRATA_PLE_AUTO_MMAP 一处写 1（绕过 --ple-io 剥离）、一处写 0（推荐预置段），
# 两者不一致 ⇒ 取 1 并在运行时用 --plan --output json 核对。整组值都是 UNVERIFIED。
$script:StrataRunConfigEnv = @(
    'STRATA_PLE_AUTO_MMAP=1',    # --ple-io 会被 STRATA_SERVE_IGNORED 剥掉，用 env 代替
    'STRATA_PLE_AUTO_RAM=0',     # 绝不自动把大 PLE 表锁进 RAM（~9x decode 倒退）
    'STRATA_EXPERTS_SEQ_READAHEAD=1',  # Linux 文件层：MADV_SEQUENTIAL（公布数字来自别的机器 ⇒ UNVERIFIED）
    'STRATA_PIPED_CONCURRENT=1'        # 长 prefill 不再饿死并发解码（数字同样 UNVERIFIED）
)
# 明确**不**照搬的一串：那是 Control 在 GB10（DGX Spark）上自动写的
# STRATA_SM121_PERF / STRATA_PREFILL_NVFP4=w4a4 / STRATA_HC_UPMIX …。GB10 与本机 N1X 是不同机器，
# 不搬 —— 需要时先用 --plan --output json 单独验证，别默认打开。

# PS 5.1 的 .NET 默认可能不含 TLS 1.2，GitHub 会直接拒握手。
function Enable-QwsTls12 {
    [CmdletBinding()]
    param()
    try {
        $cur = [Net.ServicePointManager]::SecurityProtocol
        [Net.ServicePointManager]::SecurityProtocol = $cur -bor [Net.SecurityProtocolType]::Tls12
    } catch { }
}

function Get-QwsEngineDir {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$InstallRoot)
    return (Join-Path $InstallRoot 'engine')
}

function Install-QwsLlamaCpp {
    <#
    .SYNOPSIS
        下载并解压 NVIDIA pin 的 llama.cpp Windows/CUDA13.4/Arm64 构建（默认底座）。
    .DESCRIPTION
        两个包必须解压进**同一个目录**：主包 llama-b<N>-bin-win-cuda-13.4-arm64.zip 只有 exe，
        CUDA 运行时 DLL 在 cudart-llama-bin-win-cuda-13.4-arm64.zip 里（NVIDIA catalog.json 明写）。
        分开发到两个目录 = exe 起不来。
    .PARAMETER Force
        已存在时强制重新下载。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [int]$Build = $script:EngineConst.PinLlamaBuild,
        [switch]$Force,
        [switch]$DryRun
    )
    $dir = Get-QwsEngineDir -InstallRoot $InstallRoot
    $bin = Join-Path $dir "llama-b$Build"
    if ((Test-Path (Join-Path $bin 'llama-server.exe')) -and -not $Force) {
        Ok "llama.cpp b$Build 已存在，跳过下载。"
        return $bin
    }
    $base = "https://github.com/ggml-org/llama.cpp/releases/download/b$Build"
    $pkgs = @(
        "llama-b$Build-bin-win-cuda-13.4-arm64.zip",
        'cudart-llama-bin-win-cuda-13.4-arm64.zip'
    )
    if ($DryRun) {
        foreach ($pkg in $pkgs) { Write-Host "[DRY] 下载 $base/$pkg -> $bin（两个包同一个目录）" -ForegroundColor DarkGray }
        return $bin
    }
    if ($Build -lt $script:EngineConst.MinLlamaBuild) {
        Warn "指定的是 b$Build，低于 NVIDIA 认可的最低 b$($script:EngineConst.MinLlamaBuild)（pin 是 b$($script:EngineConst.PinLlamaBuild)）。"
    }
    New-Item -ItemType Directory -Force -Path $bin | Out-Null
    Enable-QwsTls12
    $prevProgress = $ProgressPreference
    foreach ($pkg in $pkgs) {
        $zip = Join-Path $env:TEMP $pkg
        $url = "$base/$pkg"
        Run "下载 $pkg" {
            # PS 5.1 的进度条能把几百 MB 的下载拖慢一个数量级，关掉。
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
        }
        Ok "已下载 $pkg"
        Run "解压 $pkg -> $bin" {
            Expand-Archive -Path $zip -DestinationPath $bin -Force
        }
        Remove-Item $zip -ErrorAction SilentlyContinue
    }
    $ProgressPreference = $prevProgress

    if (-not (Test-Path (Join-Path $bin 'llama-server.exe'))) {
        # 有的构建把 exe 放在子目录里。注意 cudart 包解出的 DLL 常在**另一个**子目录，
        # 只上移 llama-server.exe 所在目录会漏掉 CUDA 运行时 DLL，所以遍历所有子目录。
        $sub = @(Get-ChildItem -Path $bin -Recurse -File -Include '*.exe', '*.dll' -ErrorAction SilentlyContinue |
                 Where-Object { $_.DirectoryName -ne $bin })
        if ($sub.Count) {
            Warn "llama-server.exe / CUDA 运行时 DLL 位于子目录，统一上移到 $bin"
            foreach ($f in $sub) { Move-Item -Path $f.FullName -Destination $bin -Force -ErrorAction SilentlyContinue }
        }
    }
    if (-not (Test-Path (Join-Path $bin 'llama-server.exe'))) {
        Die "解压后没找到 llama-server.exe，检查 $bin 的内容。"
    }
    return $bin
}

# =====================================================================
# WSL2 层：Strata 在 RTX Spark 上唯一的落点
# =====================================================================

function Invoke-QwsWsl {
    <#
    .SYNOPSIS
        在指定 WSL 发行版里跑一条 sh 命令，返回 @{ ExitCode; Out; Err; Lines }。
    .DESCRIPTION
        三个真实坑都在这里兜住：
          1) wsl.exe 默认输出 UTF-16LE，PowerShell 抓回来是"字 间 夹 NUL"的乱码。新版（2.0.4+）认
             WSL_UTF8=1；in-box 版不认 ⇒ 再兜一层把 NUL 剔掉。中文行仍可能乱码，所以我们只解析
             ASCII 字段（发行版名 / 版本号 / 路径），乱码行只当辅助信息。
          2) install.ps1 里 $ErrorActionPreference='Stop'，而原生命令往 stderr 写一行就会被包成
             ErrorRecord 抛出来 —— nvidia-smi / strata 的告警恰好走 stderr。这里临时降到 Continue，
             把 stdout/stderr 分开收，由调用方看 ExitCode。
          3) 命令一律经 `sh -lc`，这样 /etc/profile + ~/.profile 的 PATH（含 ~/.local/bin）才生效。
             **不要在 Command 里写双引号**：PS 5.1 把内嵌双引号传给原生 exe 时会被弄坏。
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Distro,
        [Parameter(Mandatory)][string]$Command
    )
    $exe = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $exe) {
        Die '没找到 wsl.exe。先启用 WSL2 并装 Ubuntu 24.04：wsl --install --web-download 然后 wsl --install -d Ubuntu-24.04。'
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $env:WSL_UTF8 = '1'
    $raw = @()
    $code = -1
    try {
        $raw = & $exe.Source -d $Distro -- sh -lc $Command 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $so = New-Object System.Collections.Generic.List[string]
    $se = New-Object System.Collections.Generic.List[string]
    foreach ($l in @($raw)) {
        if ($null -eq $l) { continue }
        $s = ("$l") -replace "`0", ''
        if ($l -is [System.Management.Automation.ErrorRecord]) { $se.Add($s) } else { $so.Add($s) }
    }
    return [pscustomobject]@{
        ExitCode = $code
        Lines    = $so.ToArray()
        Out      = ($so.ToArray() -join "`n").Trim()
        Err      = ($se.ToArray() -join "`n").Trim()
    }
}

function Get-QwsWslDistroList {
    <#
    .SYNOPSIS
        返回本机已安装的 WSL 发行版（Name/State/Version）；没有 wsl 或一个都没装则返回空数组。
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param()
    $exe = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $exe) { return @() }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $env:WSL_UTF8 = '1'
    $raw = @()
    $code = -1
    try {
        $raw = & $exe.Source -l -v 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) { return @() }   # 一个发行版都没有 / WSL 未启用时 wsl.exe 返回非 0 并打帮助
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($line in @($raw)) {
        $s = ("$line") -replace "`0", ''
        if ($s -notmatch '\S') { continue }
        if ($s -match '^\s*Name\s+State\s+Version') { continue }
        $c = @($s -split '\s{2,}' | Where-Object { $_ -match '\S' })
        if ($c.Count -lt 3) { continue }
        $ver = 0
        [void][int]::TryParse($c[2].Trim(), [ref]$ver)
        $list.Add([pscustomobject]@{ Name = $c[0].Trim(); State = $c[1].Trim(); Version = $ver })
    }
    return $list.ToArray()
}

function Test-QwsVersionAtLeast {
    <#
    .SYNOPSIS
        纯函数：比较点分版本号（'580.65.06' vs '580.65'）。解析不出来一律算不满足。
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [string]$Actual,
        [string]$Minimum
    )
    if ([string]::IsNullOrWhiteSpace($Actual)) { return $false }
    if ([string]::IsNullOrWhiteSpace($Minimum)) { return $true }
    $ma = [regex]::Match($Actual, '\d+(\.\d+)*')
    $mm = [regex]::Match($Minimum, '\d+(\.\d+)*')
    if (-not $ma.Success) { return $false }
    if (-not $mm.Success) { return $false }
    $va = New-Object Version $ma.Value
    $vb = New-Object Version $mm.Value
    return ($va -ge $vb)
}

function Test-QwsAsciiPath {
    <#
    .SYNOPSIS
        路径是否纯 ASCII。用于 --data-dir：Niko1221/Strata#8132 (open) —— PLE DirectFile 打不开
        含非 ASCII 字符的路径（error 3，引擎 exit 1）。中文用户名会直接踩中，必须提前拦住。
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    if ($Path -notmatch '\S') { return $false }
    return [bool][regex]::IsMatch($Path, '^[A-Za-z0-9._/\-]+$')
}

function Test-QwsWslStrataPrereq {
    <#
    .SYNOPSIS
        Strata 走 WSL2 之前的真实体检：WSL 在不在、发行版在不在、架构是不是 aarch64、
        glibc >= 2.39、WSL 里能不能看到 NVIDIA GPU、驱动 >= 580.65、安装器依赖齐不齐。
    .OUTPUTS
        @{ Ok; Distro; Arch; Glibc; Driver; GpuName; Reasons }。Reasons 里每条都是能直接照做的中文。
    .NOTES
        WSL2 的 nvidia-smi 在 Spark 上把空闲显存报得虚高（#8663），所以这里**只用** nvidia-smi
        判断"看不看得到卡 + 驱动版本"，绝不拿它的 memory.free 做任何档位决策。
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$Distro = ''
    )
    $reasons = New-Object System.Collections.Generic.List[string]
    $want = $Distro
    if (-not $want) { $want = $script:EngineConst.WslDistroDefault }

    $info = [pscustomobject]@{
        Ok = $false; Distro = $want; Arch = ''; Glibc = ''; Driver = ''; GpuName = '';
        Reasons = $reasons.ToArray()
    }
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        $reasons.Add('没有 wsl.exe：RTX Spark 上 Strata 只能跑在 WSL2 linux-aarch64（Strata 自己的 install.ps1 硬性拒绝 Windows on ARM，v0.2.29 也没有任何 windows-arm64 资产）。先执行 wsl --install --web-download，再 wsl --install -d Ubuntu-24.04。')
        $info.Reasons = $reasons.ToArray()
        return $info
    }

    $dists = @(Get-QwsWslDistroList)
    if ($dists.Count -eq 0) {
        $reasons.Add('WSL 里没有任何发行版（或 WSL 未启用）。执行 wsl --install -d Ubuntu-24.04 —— 必须是 24.04 这一档：linux-aarch64 CUDA13 引擎要求 glibc >= 2.39（Ubuntu 24.04 / DGX OS 7）且驱动 >= 580.65。')
        $info.Reasons = $reasons.ToArray()
        return $info
    }
    $pick = @($dists | Where-Object { $_.Name -eq $want }) | Select-Object -First 1
    if (-not $pick) { $pick = @($dists | Where-Object { $_.Name -match 'ubuntu' }) | Select-Object -First 1 }
    if (-not $pick) { $pick = @($dists) | Select-Object -First 1 }
    $info.Distro = $pick.Name
    if ($pick.Version -lt 2) {
        $reasons.Add("发行版 $($pick.Name) 是 WSL$($pick.Version)。WSL1 用 Windows 内核翻译层，看不到 /dev/dri 里的 GPU，必须 WSL2：wsl --set-version $($pick.Name) 2。")
    }

    $arch = Invoke-QwsWsl -Distro $pick.Name -Command 'uname -m'
    $info.Arch = $arch.Out
    if ($arch.ExitCode -ne 0) {
        $reasons.Add("在 WSL 里执行 uname -m 失败（$($arch.Err)）。先跑一次 wsl -d $($pick.Name) 确认发行版能正常起来。")
    } elseif ($arch.Out -ne 'aarch64') {
        $reasons.Add("$($pick.Name) 的架构是 $($arch.Out)，不是 aarch64。Strata 只有 linux-aarch64 引擎（RTX Spark 的 N1X 是 Arm64 SoC），x86_64 发行版走 Prism 模拟不推荐、且 clean-machine 安装未验证。重装一个 Arm64 的 Ubuntu 24.04：wsl --install -d Ubuntu-24.04。")
    }

    $gl = Invoke-QwsWsl -Distro $pick.Name -Command 'ldd --version | head -1'
    $gm = [regex]::Match($gl.Out, '\d+\.\d+')
    if ($gm.Success) { $info.Glibc = $gm.Value }
    if (-not (Test-QwsVersionAtLeast -Actual $info.Glibc -Minimum $script:EngineConst.MinGlibc)) {
        $reasons.Add("$($pick.Name) 的 glibc 是 '$($info.Glibc)'（读不到就算不合格），低于 $script:EngineConst.MinGlibc。CUDA13 的 linux-aarch64 引擎明确要求 glibc >= 2.39，也就是 Ubuntu 24.04 / DGX OS 7。用 wsl --install -d Ubuntu-24.04 换一个发行版，别在 22.04 上硬装。")
    }

    $smi = Invoke-QwsWsl -Distro $pick.Name -Command 'nvidia-smi --query-gpu=name,driver_version --format=csv,noheader'
    if ($smi.ExitCode -ne 0 -or $smi.Out -notmatch '\S') {
        $reasons.Add("WSL 里看不到 NVIDIA GPU（nvidia-smi 失败：$($smi.Err.Trim())）。驱动在 Windows 侧：装/升级到 >= $script:EngineConst.MinWslDriver 的 RTX Spark 驱动，它会自带 WSL 的 libcuda 与 /dev/dri 支持；**不要**在 WSL 里安装 Linux 版驱动，那会盖掉注入的库。装完 wsl --shutdown 再试。")
    } else {
        $parts = @($smi.Lines[0] -split ',')
        if ($parts.Count -ge 1) { $info.GpuName = $parts[0].Trim() }
        if ($parts.Count -ge 2) { $info.Driver = $parts[1].Trim() }
        if (-not (Test-QwsVersionAtLeast -Actual $info.Driver -Minimum $script:EngineConst.MinWslDriver)) {
            $reasons.Add("WSL 里 nvidia-smi 报的驱动是 '$($info.Driver)'，低于 linux-aarch64 CUDA13 引擎要求的 $script:EngineConst.MinWslDriver。在 Windows 侧升级 NVIDIA 驱动（不要装 Linux 驱动），然后 wsl --shutdown 重开。")
        }
        # 只提示，不参与判定：WSL2 的 nvidia-smi 在 Spark 上把空闲显存报虚高（#8663）
    }

    $dep = Invoke-QwsWsl -Distro $pick.Name -Command 'for c in curl tar sha256sum grep; do command -v $c >/dev/null 2>&1 || echo MISSING:$c; done'
    $missing = @($dep.Lines | Where-Object { $_ -match '^MISSING:' } | ForEach-Object { $_.Substring(8) })
    if ($missing.Count) {
        $reasons.Add("$($pick.Name) 里缺安装器依赖：$($missing -join ', ')。执行 sudo apt-get update && sudo apt-get install -y curl coreutils grep（Strata 的 install.sh 只依赖 curl|wget + tar + sha256sum，不要管理员权限，也不写 `$HOME 之外）。")
    }

    $info.Reasons = $reasons.ToArray()
    $info.Ok = ($reasons.Count -eq 0)
    return $info
}

function Get-QwsStrata {
    <#
    .SYNOPSIS
        Strata 是否可用 —— 在 RTX Spark 上这**只可能**是 WSL2 里的 linux-aarch64 版。
    .OUTPUTS
        WSL 内 strata 的绝对路径（install.sh 会软链到 $BIN_DIR/strata，默认 ~/.local/bin/strata）；
        没有则 $null。
    .NOTES
        以前这个函数在 Windows 侧找 `strata` / `strata.exe` / %LOCALAPPDATA%\Programs\Strata\strata.exe。
        那三条在本机上永远为假：Strata 自己的 install.ps1 硬性拒绝 Windows on ARM，v0.2.29 也
        没有任何 windows-arm64 资产（#4579 / #7395）。若 Windows PATH 上真冒出一个 strata，
        只能是未签名的社区移植或 x64 模拟件（"clean-machine installation remain unverified"），
        一律不认，只提示。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Distro = '',
        [switch]$Quiet
    )
    foreach ($n in 'strata', 'strata.exe') {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) {
            if (-not $Quiet) {
                Warn "Windows 侧存在 $n（$($c.Source)）——RTX Spark 上 Strata 不可能有原生 Windows 版（Strata install.ps1 硬性拒绝 Windows on ARM；v0.2.29 无 windows-arm64 资产，#4579/#7395）。那只能是未签名社区移植或 x64 模拟件，本套件不使用它。"
            }
        }
    }
    $d = $Distro
    if (-not $d) {
        $d = $script:EngineConst.WslDistroDefault
        $dists = @(Get-QwsWslDistroList)
        $hit = @($dists | Where-Object { $_.Name -eq $d }) | Select-Object -First 1
        if (-not $hit) {
            $any = @($dists | Where-Object { $_.Name -match 'ubuntu' }) | Select-Object -First 1
            if (-not $any) { $any = @($dists) | Select-Object -First 1 }
            if ($any) { $d = $any.Name }
        }
    }
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return $null }
    $r = Invoke-QwsWsl -Distro $d -Command 'command -v strata'
    if ($r.ExitCode -eq 0 -and $r.Out -match '^/\S+$') { return $r.Out }
    # PATH 里没有不代表没装：非登录 shell 可能没带上 ~/.local/bin
    $r2 = Invoke-QwsWsl -Distro $d -Command 'test -x $HOME/.local/bin/strata && readlink -f $HOME/.local/bin/strata'
    if ($r2.ExitCode -eq 0 -and $r2.Out -match '^/\S+$') { return $r2.Out }
    return $null
}

function Get-QwsStrataHome {
    <#
    .SYNOPSIS
        取 WSL 里的 $HOME（--data-dir 要按它算，并且必须过 ASCII 检查）。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Distro)
    $r = Invoke-QwsWsl -Distro $Distro -Command 'printf %s $HOME'
    if ($r.ExitCode -ne 0 -or $r.Out -notmatch '^/\S+$') {
        Die "拿不到 WSL 发行版 $Distro 的 `$HOME（$($r.Err.Trim())）。先手动跑一次 wsl -d $Distro 完成初始化。"
    }
    return $r.Out
}

function Install-QwsStrataWsl {
    <#
    .SYNOPSIS
        在 WSL 发行版里装 Strata 的 Terminal(Control)：官方 Linux 一行式安装器。
    .DESCRIPTION
        逐字照抄事实里的一行式：
          curl -fsSL --connect-timeout 15 --max-time 120 <install.sh> -o install.sh && sh install.sh
        install.sh 是 POSIX sh + set -eu、整个 body 在 main() 内 ⇒ 下载被截断会成语法错误而不是半装；
        它会取 install-manifest.txt、下载 Terminal 包、做 SHA-256 校验、解到 $DATA_DIR/terminal/<version>，
        再用签名 feed 自检（strata update --check --no-engine --feed），失败即删并退出。
        它**不要管理员权限、不写 $HOME 之外**。装完只是 Terminal(Control)；
        engine（strata-q4-lite）+ model 是之后 `strata launch` 按检测到的卡从签名 feed 下的。
        安装器的 GPU 检测纯属装饰，**不选引擎**，也**没有 --cuda 参数**（cuda12/13 由 Control 的
        driver_floor.py 自己按驱动版本挑）。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Distro,
        [switch]$Force,
        [switch]$DryRun
    )
    $existing = Get-QwsStrata -Distro $Distro -Quiet
    if ($existing -and -not $Force) {
        $v = Invoke-QwsWsl -Distro $Distro -Command "$existing --version"
        Ok "Strata 已在 $Distro 里：$existing（核查版本 $($script:EngineConst.StrataCheckedVer)；version 输出：$(($v.Out -split "`n")[0])）"
        return $existing
    }
    if ($DryRun) {
        Write-Host "[DRY] wsl -d $Distro -- sh -lc 'curl -fsSL --connect-timeout 15 --max-time 120 $($script:EngineConst.StrataInstallSh) -o install.sh && sh install.sh'" -ForegroundColor DarkGray
        Write-Host '[DRY] 装完只得到 Terminal(Control)；strata-q4-lite 引擎与模型由后续 strata launch 从签名 feed 下载' -ForegroundColor DarkGray
        return $null
    }
    Log "在 $Distro 里安装 Strata（安装器只要 curl/tar/sha256sum，无需管理员，不写 `$HOME 之外）"
    $sh = "curl -fsSL --connect-timeout 15 --max-time 120 $($script:EngineConst.StrataInstallSh) -o install.sh && sh install.sh"
    $r = Invoke-QwsWsl -Distro $Distro -Command $sh
    if ($r.ExitCode -ne 0) {
        Die "Strata 安装失败（WSL $Distro，exit $($r.ExitCode)）。安装器是 set -eu，失败前不会留下半成品。stderr 尾部：`n$($r.Err)"
    }
    $p = Get-QwsStrata -Distro $Distro -Quiet
    if (-not $p) {
        Die "安装器返回 0 但 WSL 里找不到 strata。检查 $Distro 的 `$HOME/.local/bin 与 `$HOME/.strata（安装器把软链放 `$BIN_DIR，默认 ~/.local/bin）。"
    }
    Ok "Strata 已安装：$Distro -> $p"
    return $p
}

function Get-QwsStrataLaunchPlan {
    <#
    .SYNOPSIS
        纯函数：拼出 Strata 在 RTX Spark 上的启动计划（便于单测与 --dry-run）。
    .DESCRIPTION
        起点是"64GB 推荐预置"，而那是**推导值、非官方发布配置 ⇒ UNVERIFIED**；
        所有 --set 的键名都要用 `strata launch ... --plan --output json` 核对是否真到了引擎。
        刻意保守（不是 Q8_K_XL、不是 256K ctx）：#8663 在 WSL 下 Q8/256K 会 prefill OOM，
        而 WSL2 的 nvidia-smi 又把空闲显存报虚高。
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$Distro = '',
        [string]$Model = $script:EngineConst.StrataModel,
        [string]$Ctx = [string]$script:EngineConst.StrataCtx,
        [string]$Kv = $script:EngineConst.StrataKv,
        [string]$Ple = $script:EngineConst.StrataPle,
        [int]$Port = $script:EngineConst.StrataPort,
        [string]$DataDir = '',
        [string[]]$ExtraArgs = @()
    )
    $warns = New-Object System.Collections.Generic.List[string]
    $d = $Distro
    if (-not $d) { $d = $script:EngineConst.WslDistroDefault }

    # 模型档：GGUF_QUANTS 里的 Unsloth 档 + 原生 pack 三档，别的直接拒
    $ok = @('UD-Q2_K_XL', 'UD-Q3_K_XL', 'UD-Q4_K_XL', 'UD-Q5_K_XL', 'UD-Q6_K_XL', 'UD-Q8_K_XL',
            'Compact', 'Balanced', 'Ultra')
    if ($ok -notcontains $Model) {
        Die "未知 Strata 模型档 '$Model'。可用：$($ok -join ', ')（Unsloth UD-* 走 GGUF，Compact/Balanced/Ultra 是 strata-q4-lite 的原生 pack）。"
    }
    # 64GB 禁令：Q8_K_XL 不在这里硬拒（用户可能自己算过预算），但 --ple q8 / --kv fp16 一定拒
    if ($Model -eq 'UD-Q8_K_XL') {
        $warns.Add('UD-Q8_K_XL 的 vram_min_gib 是 60.0，且 #8663 就是 WSL 下 Q8/256K 的 prefill OOM（加载进了 Shared GPU memory）。真要用就从更短的 ctx 起，并盯着是否 OOM。')
    }
    if ($Ple -ne 'q4') {
        Die "64GB 统一内存上 --ple 只能是 q4（Control 的判据 Q8 if weights+ple+WORK+kv <= pool-8.0 else Q4 在这台机器上永远算不到 Q8_0）。已拒绝 --ple $Ple。"
    }
    if ($Kv -eq 'fp16') {
        Die "64GB 上禁用 --kv fp16（相对 int8 还会改变若干答案）。可用：int8 / q4_0 / k8v4。"
    }
    if ($Ctx -match '^\d+$' -and [int]$Ctx -gt 131072) {
        Die "context=$Ctx 太大：起步档是 $($script:EngineConst.StrataCtx)，#8663 的 WSL OOM 就发生在 256K。确认能稳定跑起来之后再往上抬。"
    }

    # 拦截 llama.cpp 习惯用法与"接受但什么都不做"的空操作
    foreach ($x in @($ExtraArgs)) {
        $t = $x.Trim()
        if (-not $t) { continue }
        $head = ($t -split '\s+')[0]
        if ($script:StrataNotLlamaCpp -contains $head) {
            Die "$head 在 Strata 里不存在（Strata 不是 llama.cpp）。用 --expert-frac / --vram-budget / --layer-split / --gpu-roles 表达分层，注意力后端用 STRATA_ATTN_* env。"
        }
        if ($script:StrataNoOpFlags -contains $head) {
            Die "$head 在 strata-q4-lite 上是被接受的空操作，别写进启动命令（写了只会让人以为它有效）。"
        }
        foreach ($b in $script:StrataNeverOn64Gb) {
            if ($t -eq $b) { Die "64GB 统一内存上禁止 '$b'（DGX Spark 实测锁 RAM 的大 PLE 表造成 ~9x decode 倒退）。" }
        }
        if ($t -notmatch '^[A-Za-z0-9._=/\-]+$') {
            Die "额外参数 '$t' 含不安全字符，无法安全地交给 sh 执行。"
        }
    }

    # --data-dir 必须纯 ASCII（#8132：PLE DirectFile 打不开非 ASCII 路径，error 3 / exit 1）
    if ($DataDir) {
        if (-not (Test-QwsAsciiPath -Path $DataDir)) {
            Die "--data-dir 必须纯 ASCII（当前 '$DataDir'）。Niko1221/Strata#8132 (open)：PLE DirectFile 打不开含非 ASCII 字符的路径，报 error 3、引擎 exit 1。中文用户名会直接踩中 —— 显式指一个纯 ASCII 目录，例如 /strata-data 或 /home/strata/data。"
        }
    }

    $a = New-Object System.Collections.Generic.List[string]
    $a.Add('strata'); $a.Add('launch')
    $a.Add('--family'); $a.Add($script:EngineConst.StrataFamily)   # qwen4-35b-a3b（FAMILY 常量逐字）
    $a.Add('--model'); $a.Add($Model)
    $a.Add('--ple'); $a.Add('q4')                                   # 64GB 钉死 q4
    $a.Add('--context'); $a.Add($Ctx)
    $a.Add('--kv'); $a.Add($Kv)
    $a.Add('--parallel'); $a.Add('1')      # 单并发：#8220 说 launcher 会静默丢掉 --parallel，下面另用 --set 兜
    $a.Add('--vision'); $a.Add('off')
    $a.Add('--mtp'); $a.Add('on')
    $a.Add('--drafting'); $a.Add('mtp')    # DFlash2 在 Spark 上比 MTP 慢（37 vs 45 tok/s，别的机器/别的模型 ⇒ UNVERIFIED）
    $a.Add('--tune'); $a.Add('quick')
    $a.Add('--yes')                        # 注意：--yes 永不停运行中的模型（exit 7）
    $a.Add('--no-tui')
    $a.Add('--port'); $a.Add([string]$Port)
    if ($DataDir) { $a.Add('--data-dir'); $a.Add($DataDir) }
    # 这些 --set 的键名全部 UNVERIFIED（含 prefill / vram-reserve-mib / resident-budget-gib），
    # 必须用 --plan --output json 核对是否真到了引擎；#8220 已证明 launcher 会静默丢 flag。
    $a.Add('--set'); $a.Add('prefill=4096')          # Control 固定 4096；--prefill 8192 会改变长 prompt 的答案
    $a.Add('--set'); $a.Add('vram-reserve-mib=512')
    $a.Add('--set'); $a.Add('resident-budget-gib=24') # 文档逐字："This is what runs Unsloth's UD-Q4_K_XL on a 64 GB PC."
    # 避开刚过 32768 的 prefill：#5678 sm_121 统一内存在 33,372/33,379 token 卡住
    foreach ($x in @($ExtraArgs)) {
        $t = $x.Trim()
        if ($t) { $a.Add($t) }
    }
    $warns.Add("这是**保守起步档**：$Model / ctx=$Ctx / kv=$Kv / --ple q4。#8663 表明 WSL 下直接上 UD-Q8_K_XL @256K 会 prefill OOM（进了 Shared GPU memory），且 WSL2 的 nvidia-smi 在 Spark 上把空闲显存报虚高 ⇒ 别拿它的 memory.free 做判断。跑稳了再逐档往上试。")
    $warns.Add('所有 --set 键名与这整套预置都是**推导值 ⇒ UNVERIFIED**（不是官方发布配置）。跑之前先 ' +
               'strata launch ... --plan --output json 核对参数真到了引擎（#8220 已证明 launcher 会静默丢掉 --parallel 和 --vram-reserve-mib）。')
    $warns.Add('就绪只能看 /health 的 "loaded": true（或 strata runtime verify / strata serve --ready-file）；' +
               'strata launch 可以只把模型下载完就 exit 0，退出码不是就绪判据。')
    $warns.Add("$($script:EngineConst.StrataPort) 是 Strata 的默认端点，**不是** llama-server 的 9931；两者不要混。")

    $cmd = ($a.ToArray() -join ' ')
    return [pscustomobject]@{
        Distro    = $d
        Args      = $a.ToArray()
        CommandLine = $cmd
        PlanCommand = "$cmd --plan --output json"
        Env       = $script:StrataRunConfigEnv
        UserArgs  = @('ple-io=direct', 'mtp-q4=all', 'mtp-hnorm=stream', 'spec=4')
        HealthUrl = $script:EngineConst.StrataHealthUrl
        Warnings  = $warns.ToArray()
    }
}

function Test-QwsStrataHealth {
    <#
    .SYNOPSIS
        权威就绪判据：事实文件里那一行 curl | grep '"loaded": true'，在 WSL 里跑。
    .DESCRIPTION
        /health 免 key（localhost 任意 key 都行）。绝不能用 strata launch 的退出码。
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Distro,
        [string]$Url = $script:EngineConst.StrataHealthUrl,
        [int]$ProbeSeconds = $script:EngineConst.HealthProbeSec
    )
    $r = Invoke-QwsWsl -Distro $Distro -Command ("curl -s -m {0} {1}" -f $ProbeSeconds, $Url)
    if ($r.Out -match '"loaded"\s*:\s*true') { return $true }
    return $false
}

function Test-QwsStrataHealthWindows {
    <#
    .SYNOPSIS
        辅助判据：从 Windows 侧访问 WSL2 里那个 127.0.0.1:8080。
    .DESCRIPTION
        WSL2 的 localhost 转发在 NAT 模式下通常可用但不是保证（镜像网络/策略会影响），
        所以这只作为第二路探针；**权威**判据是 Test-QwsStrataHealth。
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Url = $script:EngineConst.StrataHealthUrl)
    Enable-QwsTls12
    try {
        $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $script:EngineConst.HealthProbeSec
        # PS 5.1 的 .Content 是 string，PS 7 的是 hashtable ⇒ 统一成文本再匹配
        $body = $r.Content
        if ($body -isnot [string]) { $body = ($body | Out-String) }
        if ("$body" -match '"loaded"\s*:\s*true') { return $true }
    } catch { }
    return $false
}

function Wait-QwsStrataReady {
    <#
    .SYNOPSIS
        轮询到 /health 出现 "loaded": true 为止；超时返回 $false（不抛异常，让调用方决定怎么报）。
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Distro,
        [string]$Url = $script:EngineConst.StrataHealthUrl,
        [int]$TimeoutSec = $script:EngineConst.ReadyTimeoutSec,
        [int]$IntervalSec = 5
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-QwsStrataHealth -Distro $Distro -Url $Url) { return $true }
        if (Test-QwsStrataHealthWindows -Url $Url) { return $true }
        Start-Sleep -Seconds $IntervalSec
    }
    return $false
}

function Start-QwsStrataWsl {
    <#
    .SYNOPSIS
        在 WSL 里把 Strata 起起来，并**只按 /health 的 "loaded": true** 判就绪。
    .DESCRIPTION
        这里刻意不看 strata launch 的退出码：它可以只把模型下载完就 exit 0。
        后台形态首选是文档里的 `strata runtime start --profile NAME`（关终端不死），但它要先存 preset；
        Strata **没有** `strata service install`、也没有开机自启注册 ⇒ 要自启只能自己上
        Task Scheduler / systemd。这里先用 nohup 起，够安装期用。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Distro,
        [string]$Model = $script:EngineConst.StrataModel,
        [string]$Ctx = [string]$script:EngineConst.StrataCtx,
        [string]$Kv = $script:EngineConst.StrataKv,
        [string]$DataDir = '',
        [int]$Port = $script:EngineConst.StrataPort,
        [switch]$DryRun
    )
    $pre = Test-QwsWslStrataPrereq -Distro $Distro
    foreach ($r in @($pre.Reasons)) { Die "WSL2 前置检查未通过：$r" }
    $strata = Get-QwsStrata -Distro $Distro -Quiet
    if (-not $strata) { Die "$Distro 里没有 strata。先 Install-QwsStrataWsl -Distro $Distro。" }

    $plan = Get-QwsStrataLaunchPlan -Distro $Distro -Model $Model -Ctx $Ctx -Kv $Kv -Port $Port -DataDir $DataDir
    foreach ($w in @($plan.Warnings)) { Warn $w }
    Write-Host "  WSL 命令：$($plan.CommandLine)" -ForegroundColor DarkGray
    Write-Host "  run-config env：$($plan.Env -join ' ')" -ForegroundColor DarkGray
    Write-Host "  run-config user_args：$($plan.UserArgs -join ' ')" -ForegroundColor DarkGray
    if ($DryRun) {
        Write-Host "[DRY] 跳过实际启动（就绪判据：$($plan.HealthUrl) 里的 `"loaded`": true）" -ForegroundColor DarkGray
        return @{ Url = ($plan.HealthUrl -replace '/health$', ''); Ready = $false }
    }

    # 先看 --plan 怎么说（UNVERIFIED 的 --set 键名只能这样验）。plan 失败不阻断，只 Warn。
    $pl = Invoke-QwsWsl -Distro $Distro -Command $plan.PlanCommand
    if ($pl.ExitCode -ne 0) {
        Warn "strata launch --plan --output json 返回 $($pl.ExitCode)，无法核对参数是否真到了引擎（$($pl.Err.Trim())）。请手工跑一次那条命令再上线：$($plan.PlanCommand)"
    } else {
        Ok "--plan 已生成。请人工核对 expert/ple/kv/prefill 是否落到了 strata-q4-lite（键名 UNVERIFIED）。"
    }

    $log = '$HOME/.qws-strata-serve.log'
    $sh = "nohup $($plan.CommandLine) > $log 2>&1 < /dev/null &"
    Run "在 $Distro 里后台启动 strata launch" {
        Invoke-QwsWsl -Distro $Distro -Command $sh | Out-Null
    }
    Log "等待 $($plan.HealthUrl) 出现 loaded=true（最长 $($script:EngineConst.ReadyTimeoutSec)s；首次要下模型+读几十 GB）……"
    if (-not (Wait-QwsStrataReady -Distro $Distro -Url $plan.HealthUrl)) {
        $t = Invoke-QwsWsl -Distro $Distro -Command "tail -40 $log"
        Die "$($script:EngineConst.ReadyTimeoutSec)s 内 /health 没出现 loaded=true。WSL 侧日志尾部：`n$($t.Out)`n$($t.Err)`n（记住：launch 的退出码不算就绪判据；也可试 strata runtime verify --profile NAME --load --wait 300 --output json）"
    }
    $url = "http://127.0.0.1:$Port"
    Ok "Strata 就绪：$url/v1（OpenAI 兼容；/v1/messages 是 Anthropic 兼容，客户端要指向**根**路径）"
    return @{ Url = $url; Ready = $true; LogFile = $log; Distro = $Distro }
}

function Install-QwsEngine {
    <#
    .SYNOPSIS
        安装底座引擎并把实际用到的引擎名写进 profile.json。
    .DESCRIPTION
        默认（也是唯一 NVIDIA 一手验证过的）路径：原生 Windows 的 llama.cpp CUDA-Arm64 构建。
        Strata 是**opt-in** 的 WSL2 路线，必须显式 -Strata；它会先做真实 WSL 体检，
        缺什么就报中文错并给出补法，**绝不静默回退到 llama.cpp**（静默回退会让用户以为自己在跑 Strata）。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [switch]$PreferLlamaCpp,
        [switch]$Strata,
        [string]$WslDistro = '',
        [string]$StrataModel = $script:EngineConst.StrataModel,
        [string]$StrataCtx = [string]$script:EngineConst.StrataCtx,
        [string]$StrataKv = $script:EngineConst.StrataKv,
        [string]$StrataDataDir = '',
        [switch]$DryRun
    )
    if ($Strata -and $PreferLlamaCpp) {
        Die '-Strata 与 -PreferLlamaCpp 互斥：要么走 WSL2 的 Strata 路线，要么走原生 llama.cpp，自己挑一个。'
    }
    $stateFile = Join-Path $InstallRoot 'profile.json'
    function SaveEng([hashtable]$kv) {
        if ($DryRun) { return }
        $cur = @{}
        if (Test-Path $stateFile) { try { $o = ConvertFrom-Json (Get-Content $stateFile -Raw -Encoding UTF8); if ($o) { $o.PSObject.Properties | ForEach-Object { $cur[$_.Name] = $_.Value } } } catch { $cur = @{} } }
        foreach ($k in $kv.Keys) { $cur[$k] = $kv[$k] }
        $cur | ConvertTo-Json -Depth 8 | Set-Content -Path $stateFile -Encoding utf8
    }

    if (-not $Strata) {
        # 默认底座。不做任何 Windows 侧 Strata 探测 —— 那条路径在这台机器上不可能存在。
        Warn '默认底座：原生 Windows 的 llama.cpp CUDA-Arm64（NVIDIA 一手验证路径，pin b11901 / 最低 b11370）。'
        Warn 'Strata 在 RTX Spark 上**没有**原生 Windows 版：它的 install.ps1 硬性拒绝 Windows on ARM，v0.2.29 也没有任何 windows-arm64 资产（#4579/#7395）。想要 Strata 只能走 WSL2 linux-aarch64：install.ps1 -Stage engine -Strata。'
        $bin = Install-QwsLlamaCpp -InstallRoot $InstallRoot -DryRun:$DryRun
        SaveEng @{ engine = 'llamacpp'; enginePath = $bin; engineKind = 'windows-native' }
        Ok "底座引擎就绪：llama.cpp @ $bin"
        return
    }

    # ---------- Strata：只可能是 WSL2 linux-aarch64 ----------
    $distroName = $WslDistro
    if (-not $distroName) { $distroName = $script:EngineConst.WslDistroDefault }
    Log "Strata 路线：WSL2 $distroName（RTX Spark 上 Strata 的唯一真实路径；#7395：Via WSL2, Strata already runs ARM-native on this machine）"
    $pre = Test-QwsWslStrataPrereq -Distro $distroName
    if (-not $pre.Ok) {
        foreach ($r in @($pre.Reasons)) { Write-Host "  x $r" -ForegroundColor Red }
        Die "WSL2 前置检查未通过（$(@($pre.Reasons).Count) 项），Strata 路线停止。修好后重跑 install.ps1 -Stage engine -Strata；要退回默认底座就去掉 -Strata —— 本套件不做静默回退。"
    }
    Ok "WSL2 体检通过：$($pre.Distro) / $($pre.Arch) / glibc $($pre.Glibc) / 驱动 $($pre.Driver) / GPU '$($pre.GpuName)'"
    Warn 'WSL2 的 nvidia-smi 在 Spark 上把空闲显存报得虚高，档位决策不参考它（#8663 / #4579）。'

    # 注意：局部变量不能叫 $strata —— PowerShell 变量名大小写不敏感，它会撞上 param 里的
    # [switch]$Strata（强类型 SwitchParameter），赋值时直接抛 ConvertToFinalInvalidCastException。
    $strataBin = Install-QwsStrataWsl -Distro $pre.Distro -DryRun:$DryRun
    if ($DryRun) {
        $plan = Get-QwsStrataLaunchPlan -Distro $pre.Distro -Model $StrataModel -Ctx $StrataCtx -Kv $StrataKv -DataDir $StrataDataDir
        foreach ($w in @($plan.Warnings)) { Warn $w }
        Write-Host "[DRY] 后续启动命令：wsl -d $($pre.Distro) -- sh -lc `"$($plan.CommandLine)`"" -ForegroundColor DarkGray
        Write-Host "[DRY] 就绪判据：$($plan.HealthUrl) 里的 loaded=true（不是 launch 的退出码）" -ForegroundColor DarkGray
        return
    }
    if (-not $strataBin) { Die 'Strata 安装后仍找不到可执行文件，见上一条错误。' }

    $dataDir = $StrataDataDir
    if (-not $dataDir) {
        $h = Get-QwsStrataHome -Distro $pre.Distro
        $cand = "$h/.strata"
        if (-not (Test-QwsAsciiPath -Path $cand)) {
            # 中文用户名会在这里炸：#8132 PLE DirectFile 打不开非 ASCII 路径（error 3 / exit 1）
            Die "$cand 不是纯 ASCII 路径。--data-dir 必须纯 ASCII（Niko1221/Strata#8132：PLE DirectFile 打不开含非 ASCII 字符的路径，error 3、引擎 exit 1）。加 -StrataDataDir /strata-data 这类纯 ASCII 目录重跑。"
        }
        $dataDir = $cand
    }
    if (-not (Test-QwsAsciiPath -Path $dataDir)) {
        Die "--data-dir 必须纯 ASCII（当前 '$dataDir'）。见 Niko1221/Strata#8132。"
    }

    $plan = Get-QwsStrataLaunchPlan -Distro $pre.Distro -Model $StrataModel -Ctx $StrataCtx -Kv $StrataKv -DataDir $dataDir
    foreach ($w in @($plan.Warnings)) { Warn $w }

    SaveEng @{
        engine          = 'strata-wsl'
        enginePath      = $strataBin
        engineKind      = 'wsl2-linux-aarch64'
        strataDistro    = $pre.Distro
        strataArch      = $pre.Arch
        strataGlibc     = $pre.Glibc
        strataDriver    = $pre.Driver
        strataEndpoint  = "http://127.0.0.1:$($script:EngineConst.StrataPort)"
        strataHealthUrl = $script:EngineConst.StrataHealthUrl
        strataModel     = $StrataModel
        strataCtx       = $StrataCtx
        strataKv        = $StrataKv
        strataPle       = 'q4'
        strataDataDir   = $dataDir
        strataEngineBin = $script:EngineConst.StrataEngineName
        strataVerified  = $false   # 推荐档是推导值 ⇒ 跑之前用 --plan --output json 核对
    }
    Ok "底座引擎就绪：Strata（WSL2 $($pre.Distro)）@ $strataBin"
    Write-Host @"

  下一步（安装期只装了 Terminal/Control；strata-q4-lite 引擎与模型由 strata launch 现下）：
    计划  wsl -d $($pre.Distro) -- sh -lc '$($plan.PlanCommand)'
    启动  powershell -File install.ps1 -Stage serve -Strata     或直接 Start-QwsStrataWsl -Distro $($pre.Distro)
    就绪  curl -s -m 5 $($script:EngineConst.StrataHealthUrl) | grep -q '"loaded": true'
    端点  http://127.0.0.1:$($script:EngineConst.StrataPort)/v1（不是 9931，9931 是 llama-server）
  提醒：Strata 没有 strata service install，不能开机自启；要自启只能自己上 Task Scheduler/systemd。
"@ -ForegroundColor Gray
}
