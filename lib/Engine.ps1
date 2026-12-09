<#
.SYNOPSIS
    底座引擎抽象层：默认 = Strata 原生 Windows x64（ARM64 上走 x64 模拟，已实机验证可部署 Qwen4）；
    备胎 = 原生 llama.cpp CUDA-Arm64（NVIDIA 一手 pin）。WSL2 路线已整体剔除（跑不通，证据见下）。

.DESCRIPTION
    【底座选择：默认 Strata 原生 Windows x64】（2026-12-09 一手核查，**推翻了本文件旧版本的核心结论**）
     旧版本这里写的是「默认必须是 llama.cpp，Strata 在这台机器上根本没有原生 Windows 版，
     Get-Command strata 不可能存在，正路只有 WSL2 linux-aarch64」。**那是错的**，作废并改正如下。
     （一手源：Niko1221/Strata v0.2.29 的 latest.json / install-manifest.txt / 签名 feed /
      docs/INSTALL.md / docs/QWEN4_35B.md / app/desktop/src-tauri/tauri.conf.json / install.ps1 源码）

      * Strata 的官方一等平台是 **windows-x86_64**。latest.json 的平台键只有三个：
        windows-x86_64 / linux-x86_64 / darwin-aarch64；windows-x86_64 那一行就是
        Strata-0.2.29-windows-x64-setup.exe（104398241 B，sha256 ee51b93df5ef…c72d29）。
        docs/INSTALL.md 原文：
        "Windows: run Strata-0.2.29-windows-x64-setup.exe. It installs for your user and needs no
         administrator rights."
      * RTX Spark 是 ARM64 + Windows 11 on Arm，官方**没有** windows-arm64 资产，但 **x64 版经 Prism
        模拟装上后可以正常跑模型 —— 用户已在这台机器上实测通过**（双击 setup.exe 安装，
        Qwen4 跑在 strata-engine-0.1.73-windows-x86_64-cuda-cuda13 上）。
        旧结论把「没有 arm64 资产」直接当成「不能用」，属于错误外推。
      * 旧结论的第二个错误来源：社区一键脚本 install.ps1 的**架构门禁**。原文（L103-106 语义）：
        $arch 先取 PROCESSOR_ARCHITEW6432、取不到才取 PROCESSOR_ARCHITECTURE，然后
        if ($arch -ne 'AMD64') { Die "this computer ($arch) is a Windows on ARM PC. Strata needs an
        NVIDIA or AMD graphics card and has no engine for ARM processors, so it could not run a model here" }。
        这是**脚本层的判定，不是产品不支持**；作者「ARM 机器没有可用 N/A 卡」的前提对 RTX Spark 不成立。
        它优先读 PROCESSOR_ARCHITEW6432，x64 模拟进程下也可能仍被拒 ⇒ **验证过的路线是官方 setup.exe，
        不是 install.ps1**。⇒ 本套件永远不去跑那个 install.ps1，也永远不照抄它的架构判定。
      * Qwen4 到底用哪个引擎（docs/QWEN4_35B.md 原文）：
        "Qwen4-35B-A3B is the first public model on the qwen4exp architecture at the q4_lite shape."
        同一篇把引擎明确分成两套：
          - **strata**            ← GGUF 构建（Unsloth UD-* / ISTA-DASLab GSQ-RCO-*）
          - **strata-q4-lite**    ← .strata 构建（Compact / Balanced / Ultra）
        ⇒ 本套件下载的是 **UD-* GGUF**，正确引擎是**通用 strata 引擎**
          = strata-engine-0.1.73-windows-x86_64-cuda-cuda13（drv>=580.65，
            archs: sm_75 sm_86 sm_89 sm_120 compute_120 —— **没有 sm_121**，靠 compute_120 PTX JIT，实测可跑），
          与用户实机报告一致。
        ⇒ 旧版本那句「Qwen4 的引擎名是 strata-q4-lite，**没有** strata-engine-* 这种资产」是**双重错误**：
          strata-engine-* 大量存在；strata-q4-lite-* 在 feed 的 **shape_engines** 段（按 shape 的专用引擎），
          通用 engine 段里 windows/cuda13 就是 strata-engine-0.1.73。
      * WSL2 路线**已整体剔除**（用户实测"跑不通" + 下面的铁证）：签名 feed 六个段
        （app/control/engine/shape_engines/dsv41/drafters）里出现过的平台只有
        **linux-x86_64 / windows-x86_64 / macos-arm64** —— **没有任何 aarch64 引擎**。
        control 曾有 linux-aarch64（install-manifest.txt: strata-control-0.1.77-linux-aarch64.tar.gz），
        但**引擎一个都没有** ⇒ WSL2 linux-aarch64 顶多装上 Terminal/Control，**跑不了模型**。
        ⇒ 本套件不再保留任何 WSL2 代码路径：要在这台机器上跑模型，只有原生 Windows 这一条路
          （默认 Strata 原生 x64，备胎 llama.cpp CUDA-Arm64）。
      * 备胎 llama.cpp 依然有价值，不要删：它是这台机器上唯一 **NVIDIA 一手验证**过的推理路径
        （NVIDIA local-ai-inference-recipes 直接 pin llama.cpp b11901、最低 b11370，
         给出 35B-A3B 档完整启动命令 + min_vidmem_gb=34）。Strata 出问题时 -Engine llama 退回它。
        **绝不静默回退** —— 静默回退会让用户以为自己在跑 Strata。

    【Strata 启动的三条硬约束】
      1) 引擎/驱动门槛：windows-x86_64 的 cuda13 引擎 min_driver.nvidia = 580.65，低于它就是起不来。
         Strata 自带的 GPU 检测纯属装饰（nvidia-smi → lspci → system_profiler），**不参与选引擎**，
         也**没有 --cuda 开关**（cuda12/cuda13 由 Control 的 driver_floor.py 自己挑）。
         ⇒ 排查"起不来"先核驱动版本，别信它自己的 GPU 自检输出。
      2) 起步必须小：#8663 (open) —— RTX Spark N1X 上 0.2.28 跑 UD-Q8_K_XL @256K 被加载进
         *Shared* GPU memory，约 96s 时 `strata serve: prefill: the token id buffer (out of memory)`
         （原始报告的环境是 WSL，但"被分到 Shared 段 → prefill OOM"这条机理是统一内存的通病）；
         而且 nvidia-smi 在 Spark 上把空闲显存报得虚高（内存记账另一坑见 #4579：
         "Windows reports about 64 GiB of system RAM while CUDA reports about 110 GiB of VRAM"）。
         ⇒ 本套件的 Strata 路线默认 UD-Q4_K_XL + 64K ctx + k8v4 + --ple q4，并在启动前 Warn；
           显存口径一律以 DXGI 的 DedicatedVideoMemory 为准（见 lib/Hardware.ps1），不信 nvidia-smi。
         【2026-12-09 实机】这个默认档位在 RTX Spark 64GB 上**真的跑通了**：用户回报 UD-Q4_K_XL、
           256K 上下文、约 100 tok/s（单次观测、未记录测量方法 ⇒ 只当参考，**不是承诺**，
           正式数字请自己跑 scripts\06-bench.ps1）。炸的是 Q8@256K，不是 Q4@256K；
           想把默认 64K 抬到 256K 就显式传 -StrataCtx 262144，自己承担 KV 记账。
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
      * Qwen4 + GGUF（UD-*/GSQ-RCO-*）用**通用 strata 引擎**；strata-q4-lite 只服务 .strata 格式
        （Compact/Balanced/Ultra），别拿它跑 GGUF。两套都叫"Qwen4 引擎"，选错就是起不来。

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
    # ---- llama.cpp（**备胎**底座；NVIDIA 一手 pin）----
    PinLlamaBuild = 11901
    MinLlamaBuild = 11370
    CudaVer       = '13.4'

    # ---- Strata 原生 Windows x64（默认底座；2026-12-09 一手核查 + 用户实机验证）----
    StrataWinVersion   = '0.2.29'
    StrataSetupAsset   = 'Strata-0.2.29-windows-x64-setup.exe'
    StrataSetupUrl     = 'https://github.com/Niko1221/Strata/releases/download/v0.2.29/Strata-0.2.29-windows-x64-setup.exe'
    StrataSetupSha256  = 'ee51b93df5ef0d445b1226ab2429ac0eabbe085385381bc356b684cd36c72d29'
    StrataSetupSize    = 104398241
    # 引擎组件（**不是安装器**；docs/INSTALL.md：这些 archive 是 components, not installers）
    StrataEngineAsset  = 'strata-engine-0.1.73-windows-x86_64-cuda-cuda13.tar.gz'
    StrataEngineUrl    = 'https://github.com/Niko1221/Strata/releases/download/v0.2.29/strata-engine-0.1.73-windows-x86_64-cuda-cuda13.tar.gz'
    StrataEngineSha256 = '565f9ef08481ea807edc19f9ea6f9b30356758089c0eb2bf6265e84c3379b186'
    StrataEngineSize   = 513439435
    StrataEngineDriver = '580.65'    # 该引擎的 min_driver.nvidia，低于它就是起不来
    StrataEngineArchs  = 'sm_75 sm_86 sm_89 sm_120 compute_120'   # 无 sm_121 ⇒ 靠 compute_120 PTX JIT
    StrataControlAsset = 'strata-control-0.1.78-windows-x86_64.zip'
    StrataControlSha256= '012ab7bbba0b38a5f1fec7d7a5bf902e6d3828bca35d6c20148a8f5cfc59ec0d'
    StrataControlSize  = 63667055
    # 官方文档给的路径表（INSTALL.md）：桌面状态 ~/.strata 或 STRATA_HOME
    StrataComponentsDir= '%LOCALAPPDATA%\Strata\components'   # 引擎组件（Windows）
    StrataTerminalDir  = '%LOCALAPPDATA%\Strata\terminal'     # Terminal 文件在 components 旁边

    # ---- Strata（通用常量）----
    StrataRepo        = 'Niko1221/Strata'
    StrataCheckedVer  = '0.2.29'          # 核查所用版本；feed 里只有 x86_64/Apple 平台，无任何 aarch64 引擎
    StrataEngineName  = 'strata'          # GGUF（UD-*/GSQ-RCO-*）用通用引擎；.strata 格式才用 strata-q4-lite
    StrataQ4LiteName  = 'strata-q4-lite'  # 只服务 .strata pack（Compact/Balanced/Ultra）
    StrataFamily      = 'qwen4-35b-a3b'   # FAMILY 常量逐字
    StrataPort        = 8080              # 默认端点。**不是 9931** —— 9931 是本套件 llama-server 的端口
    StrataHealthUrl   = 'http://127.0.0.1:8080/health'
    StrataModel       = 'UD-Q4_K_XL'      # 起步档（vram_min_gib 22.0，PLE Q4）
    StrataCtx         = 65536             # 故意不是 256K：#8663 的 Q8/256K prefill OOM 就是 256K 档炸的
                                          # （2026-12-09 实机：UD-Q4_K_XL @256K 可以跑通，所以 256K 不是禁区，
                                          #   只是默认仍走保守的 64K；要抬自己传 -StrataCtx 262144）
    StrataKv          = 'k8v4'            # 故意不是 fp16：64GB 上 fp16 KV 被禁
    StrataPle         = 'q4'              # 64GB 统一内存算不到 Q8_0，钉死 q4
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
# Strata 原生 Windows x64 层：默认底座路径
#   依据（文件头有逐字引用）：Strata 官方一等平台是 windows-x86_64；RTX Spark 是 ARM64 +
#   Windows 11 on Arm，官方没有 windows-arm64 资产，但 x64 版经 Prism 模拟**实机可部署模型**。
#   装的是官方 setup.exe（Tauri NSIS，installMode=currentUser，无需管理员）。
#   永远不要跑社区 install.ps1 —— 它的架构门禁（$arch -ne 'AMD64' 就 Die）会误拒这台机器。
# =====================================================================

function Expand-QwsPath {
    <#
    .SYNOPSIS
        展开 %VAR% 形式的环境变量。常量表里存的是官方文档原文（%LOCALAPPDATA%\Strata\components），
        用的时候才展开 —— 直接 Join-Path 会把 "%LOCALAPPDATA%" 当普通目录名。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)
    return [Environment]::ExpandEnvironmentVariables($Path)
}

function Test-QwsFileDigest {
    <#
    .SYNOPSIS
        校验下载物：先比大小再算 sha256（几百 MB 的包，大小不符就别白算一遍哈希）。
    .DESCRIPTION
        返回 $true/$false，不抛异常；不符时把实际值打出来，方便区分"下坏了"和"上游换了包"。
        上游换包（改了 sha 没改版本号）是真实风险 ⇒ 提示用户去核对官方 latest.json，别自己改常量。
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Sha256,
        [long]$Size = 0
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if ($Size -gt 0) {
        $len = (Get-Item -LiteralPath $Path).Length
        if ($len -ne $Size) {
            Warn "大小不符：$Path 实际 $len B，官方清单 $Size B。多半是下载中断 —— 删掉重下；若重下仍不符，去核对官方 latest.json 是否换了包。"
            return $false
        }
    }
    $h = (Get-FileHash -Path $Path -Algorithm SHA256).Hash
    if ("$h" -ine $Sha256) {
        Warn "SHA256 不符：$Path 实际 $h，官方清单 $Sha256。别用这个文件。"
        return $false
    }
    return $true
}

function Get-QwsStrataCli {
    <#
    .SYNOPSIS
        找 Windows 侧的 strata CLI；找不到返回 $null（不抛，让调用方决定怎么报）。
    .DESCRIPTION
        官方文档只承诺"装完请开新终端"（PATH 由安装器写），**没有**公布固定 exe 名/目录
        ⇒ 只能按来历清楚的候选探测，探不到就明说，绝不假装装好了。
        坑：安装器写的是注册表里的 PATH，**当前进程的 PATH 不会自动更新** ⇒
        必须先合并 HKCU/HKLM 的 Path 再找，否则刚装完一定"找不到"。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$InstallRoot = '')
    $names = @('strata.exe', 'strata.cmd', 'strata')
    foreach ($n in $names) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c -and $c.Source) { return $c.Source }
    }
    $extra = @()
    foreach ($hive in 'HKCU:\Environment', 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment') {
        try {
            $p = (Get-ItemProperty -Path $hive -Name Path -ErrorAction SilentlyContinue).Path
            if ($p) { $extra += @($p -split ';' | Where-Object { $_ }) }
        } catch { }
    }
    foreach ($d in ($extra | Sort-Object -Unique)) {
        foreach ($n in $names) {
            $f = Join-Path $d $n
            if (Test-Path -LiteralPath $f) { return $f }
        }
    }
    # 候选目录：前两条是 INSTALL.md 路径表原文；后面是 Tauri NSIS currentUser 的常规落点
    #（后者本套件未逐字核对 ⇒ TODO 现场核对：确认 strata.exe 的真实名字与目录）
    $cand = @(
        (Expand-QwsPath $script:EngineConst.StrataTerminalDir),
        (Expand-QwsPath $script:EngineConst.StrataComponentsDir),
        (Join-Path $env:LOCALAPPDATA 'Strata\terminal'),
        (Join-Path $env:LOCALAPPDATA 'Strata\components'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Strata'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Strata\terminal')
    )
    if ($InstallRoot) { $cand += (Join-Path $InstallRoot 'strata') }
    foreach ($d in $cand) {
        if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
        foreach ($n in $names) {
            $f = Join-Path $d $n
            if (Test-Path -LiteralPath $f) { return $f }
        }
        $hit = @(Get-ChildItem -LiteralPath $d -Filter 'strata*.exe' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -notmatch 'unins' } | Select-Object -First 1)
        if ($hit.Count) { return $hit[0].FullName }
    }
    return $null
}

function Install-QwsStrataWindows {
    <#
    .SYNOPSIS
        安装 Strata 原生 Windows x64（本套件的默认底座）。
    .DESCRIPTION
        下载官方 Strata-0.2.29-windows-x64-setup.exe → **先验 sha256 + 字节数**（钉死在
        $script:EngineConst 里，一手来自 latest.json）→ 再启动安装。
        安装器里**没有引擎**（docs/INSTALL.md：安装器不含引擎；strata-engine-*/strata-control-*
        这些 archive 是 components, not installers）。首次启动时 app 会显示适配你显卡的引擎
        与大小并给一个 Download 按钮；也支持"I already have the file"离线导入。
        ⇒ 默认把引擎/模型下载交给 Strata 自己；-PrefetchEngine 时本套件只负责**代下并校验**到
        downloads 目录，再由用户在 app 里"I already have the file"指过去 —— 我们**不**把 tar
        直接塞进 components，因为 Strata 用 manifest_sha256 自己记账，硬塞会打乱它的版本管理。
        【2026-12-09 实机】双击装完后**按 Strata 自己的提示下载引擎**即可跑通，但**需要代理**
        （用户原话"需要魔法网络"）⇒ 网络受限时用 -PrefetchEngine 离线代下，或先配好 HTTP(S)_PROXY
        / TUN 模式再点 Download。
    .PARAMETER Silent
        传 NSIS 的 /S 静默安装。Strata v0.2.29 的官方 Tauri 配置和安装器模板确认使用
        NSIS/currentUser，NSIS 官方文档定义 /S 为静默安装；但**未对该 release 安装包实际执行安装**，
        仅有格式/构建源码证据（UNVERIFIED A17）。默认交互式，正是用户实机验证过的那条路。
        静默只影响当前用户安装器 UI，不会提权或绕过系统策略；失败时去掉 -Silent 重试。
    .PARAMETER PrefetchEngine
        顺带把通用 strata 引擎包（GGUF 用的那个）下好并校验 sha256，供 app 离线导入。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [string]$CliOverride = '',
        [switch]$Silent,
        [switch]$Force,
        [switch]$PrefetchEngine,
        [switch]$DryRun
    )
    $ec = $script:EngineConst
    $dl = Join-Path $InstallRoot 'downloads'

    if ($CliOverride) {
        if (-not (Test-Path -LiteralPath $CliOverride)) { Die "-CliOverride 指向的文件不存在：$CliOverride" }
        Ok "使用指定的 strata CLI：$CliOverride"
        return @{ Cli = $CliOverride; Installed = $true; EngineCache = '' }
    }

    $existing = Get-QwsStrataCli -InstallRoot $InstallRoot
    if ($existing -and -not $Force) {
        Ok "已检测到 strata CLI：$existing（要重装加 -Force）"
        return @{ Cli = $existing; Installed = $true; EngineCache = '' }
    }

    $setup = Join-Path $dl $ec.StrataSetupAsset
    if ($DryRun) {
        Write-Host "[DRY] 下载 $($ec.StrataSetupUrl)" -ForegroundColor DarkGray
        Write-Host "[DRY]   -> $setup（验 sha256 $($ec.StrataSetupSha256) 前 12 位 + 大小 $($ec.StrataSetupSize) B）" -ForegroundColor DarkGray
        Write-Host "[DRY] 启动安装器$(if ($Silent) { ' /S（NSIS 格式/源码有依据；release 包级未验证）' } else { '（交互式：用户实机验证过的路线）' })" -ForegroundColor DarkGray
        Write-Host "[DRY] 装完从注册表 PATH + 候选目录里找 strata CLI；引擎由 Strata 首启自下载" -ForegroundColor DarkGray
        return @{ Cli = ''; Installed = $false; EngineCache = '' }
    }

    New-Item -ItemType Directory -Force -Path $dl | Out-Null
    Enable-QwsTls12
    if (-not (Test-QwsFileDigest -Path $setup -Sha256 $ec.StrataSetupSha256 -Size $ec.StrataSetupSize)) {
        Run "下载 $($ec.StrataSetupAsset)（$([Math]::Round($ec.StrataSetupSize/1MB,1)) MB）" {
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $ec.StrataSetupUrl -OutFile $setup -UseBasicParsing
        }
        if (-not (Test-QwsFileDigest -Path $setup -Sha256 $ec.StrataSetupSha256 -Size $ec.StrataSetupSize)) {
            Die "安装器校验不通过，拒绝执行。核对官方清单：gh api repos/$($ec.StrataRepo)/releases/latest（latest.json 的 windows-x86_64 行）。"
        }
    }
    Ok "安装器校验通过：$setup"

    if ($Silent) {
        Warn '即将尝试 Strata NSIS /S 静默安装（当前用户；未执行管理员提权，也未对该 release 包实测此开关）。'
    } else {
        Warn '接下来弹出 Strata 安装窗口：一路下一步即可（装进当前用户目录，不需要管理员）。'
    }
    Warn '安装器里**不含引擎**。装完首次启动时，Strata 会显示适配本机显卡的引擎和大小，点 Download 即可；'
    Warn ("离线场景：用 app 里的 `"I already have the file`" 指向 {0}" -f (Join-Path $dl $ec.StrataEngineAsset))
    $pr = $null
    if ($Silent) {
        $pr = Start-Process -FilePath $setup -ArgumentList '/S' -Wait -PassThru
    } else {
        $pr = Start-Process -FilePath $setup -Wait -PassThru
    }
    if ($pr.ExitCode -ne 0) {
        Warn "安装器退出码 $($pr.ExitCode)。若刚才用了 -SilentInstaller，请去掉该开关重试交互式安装；不要仅凭退出码判断安装成功。"
    }

    $cli = Get-QwsStrataCli -InstallRoot $InstallRoot
    if (-not $cli) {
        Die @"
Strata 安装器已跑完，但没找到 strata CLI。可能原因与对策：
  1) PATH 写进注册表了但当前进程没刷新 —— 请**开一个新终端**（官方文档原话）后重试：
     strata --version
  2) 安装目录不在我们的候选里 —— 用 -CliOverride 直接指给本套件：
     install.ps1 -Stage engine -CliOverride 'C:\...\strata.exe'
  3) 想看官方确切路径：strata 安装器打印过 terminal 目录；文件表见 docs/INSTALL.md
     （引擎组件：%LOCALAPPDATA%\Strata\components，Terminal 在它旁边的 terminal 目录）。
"@
    }
    Ok "strata CLI：$cli"

    $cache = ''
    if ($PrefetchEngine) {
        $tar = Join-Path $dl $ec.StrataEngineAsset
        if (-not (Test-QwsFileDigest -Path $tar -Sha256 $ec.StrataEngineSha256 -Size $ec.StrataEngineSize)) {
            Run "下载引擎 $($ec.StrataEngineAsset)（$([Math]::Round($ec.StrataEngineSize/1MB,1)) MB）" {
                $ProgressPreference = 'SilentlyContinue'
                Invoke-WebRequest -Uri $ec.StrataEngineUrl -OutFile $tar -UseBasicParsing
            }
            if (-not (Test-QwsFileDigest -Path $tar -Sha256 $ec.StrataEngineSha256 -Size $ec.StrataEngineSize)) {
                Die "引擎包校验不通过，拒绝使用：$tar"
            }
        }
        Ok "引擎包已校验备用：$tar"
        Warn ("驱动要求：该引擎 min_driver.nvidia >= {0}（低于它一定起不来）。" -f $ec.StrataEngineDriver)
        Warn ("它编的是 {0} —— 没有 sm_121，靠 compute_120 的 PTX JIT 跑（实测可用）；首次加载会多花 JIT 时间。" -f $ec.StrataEngineArchs)
        Warn "本套件没有把它塞进 components（Strata 用 manifest_sha256 自己记账）。用 app 的 I already have the file 指过去。"
        $cache = $tar
    }
    return @{ Cli = $cli; Installed = $true; EngineCache = $cache }
}

function Get-QwsStrataWindowsLaunchPlan {
    <#
    .SYNOPSIS
        生成 Windows 侧 strata launch 的参数表（**只用官方文档里出现过的旗标**）。
    .DESCRIPTION
        官方文档给过的脚本化用法（docs/INSTALL.md）：
          strata launch --family <FAMILY> --model <档> --plan
          strata launch --family <FAMILY> --model <档> --yes --no-tui
          strata launch --status / --stop / strata connect
        --no-tui 会把服务留在后台（文档原话），所以不需要我们自己 nohup。
        端口：文档只说默认端点 http://127.0.0.1:8080，**没有**给 --port 的文档依据
        ⇒ 我们不改端口，非 8080 一律 Warn 并要求现场核对（TODO 现场核对）。
        绝不混进 llama.cpp 式旗标（--n-gpu-layers/-ot/--flash-attn 在 Strata 上不存在），
        也绝不用 strata-q4-lite 的 no-op 旗标 —— 下面两道拦截会直接报错。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Cli,
        [string]$Model = $script:EngineConst.StrataModel,
        [string]$Family = $script:EngineConst.StrataFamily,
        [string]$DataDir = '',
        [switch]$PlanOnly
    )
    $warns = @()
    foreach ($bad in $script:StrataNotLlamaCpp) {
        if ($Model -eq $bad -or $DataDir -eq $bad) { Die "Strata 上没有 '$bad' 这个旗标（它是 llama.cpp 的习惯），别照抄。" }
    }
    foreach ($bad in $script:StrataNoOpFlags) {
        if ($Model -eq $bad -or $DataDir -eq $bad) { Die "'$bad' 在 Strata 上是被接受的空操作，写进启动命令只会骗自己。" }
    }
    foreach ($bad in $script:StrataNeverOn64Gb) {
        if ($Model -match [regex]::Escape($bad) -or $DataDir -match [regex]::Escape($bad)) {
            Die "'$bad' 在 64GB 统一内存上是禁令（锁 RAM 的大 PLE 表实测 ~9x decode 倒退）。"
        }
    }
    if ($DataDir -and -not (Test-QwsAsciiPath -Path $DataDir)) {
        Die "--data-dir 必须纯 ASCII（当前 '$DataDir'）。见 Niko1221/Strata#8132：PLE DirectFile 打不开非 ASCII 路径。"
    }

    $a = New-Object System.Collections.Generic.List[string]
    $a.Add('launch')
    $a.Add('--family'); $a.Add($Family)
    $a.Add('--model');  $a.Add($Model)
    if ($DataDir) { $a.Add('--data-dir'); $a.Add($DataDir) }
    if ($PlanOnly) {
        $a.Add('--plan'); $a.Add('--output'); $a.Add('json')
        $warns += '只是出计划，不会启动服务。核对 expert/ple/kv/prefill 是否真到了引擎再上线。'
    } else {
        $a.Add('--yes'); $a.Add('--no-tui')
        $warns += '就绪判据只能是 ' + $script:EngineConst.StrataHealthUrl + ' 里的 "loaded": true —— launch 的退出码不算判据（它可以只下完模型就 exit 0）。'
        $warns += ('档位是推导值（UNVERIFIED）：起步 {0} / ctx {1} / kv {2} / ple {3}。先跑一次 --plan 再上线。' -f `
                  $script:EngineConst.StrataModel, $script:EngineConst.StrataCtx, $script:EngineConst.StrataKv, $script:EngineConst.StrataPle)
    }
    # 注意：绝不能叫 $args —— 它是 PowerShell 自动变量，会静默吞掉参数（本套件踩过这个坑）。
    $ArgList = @($a)
    $quoted = ($ArgList | ForEach-Object { if ($_ -match '\s') { "'$_'" } else { $_ } }) -join ' '
    return @{
        Cli        = $Cli
        Args       = $ArgList
        CommandLine = "`"$Cli`" $quoted"
        PlanCommand = "`"$Cli`" launch --family $Family --model $Model$(if ($DataDir) { " --data-dir '$DataDir'" }) --plan --output json"
        HealthUrl  = $script:EngineConst.StrataHealthUrl
        Endpoint   = ("http://127.0.0.1:{0}" -f $script:EngineConst.StrataPort)
        Warnings   = @($warns)
    }
}

function Start-QwsStrataWindows {
    <#
    .SYNOPSIS
        在原生 Windows 上把 Strata 起起来，并**只按 /health 的 "loaded": true** 判就绪。
    .DESCRIPTION
        判据纪律：strata launch 可以只把模型下完就 exit 0 ⇒ 退出码永不作数，只看 /health。
        --no-tui 让服务留在后台（文档原话），所以我们 Start-Process 之后立刻去轮询 /health。
        起之前先 strata launch --status；超时给 strata launch --stop + 日志线索。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Cli,
        [string]$Model = $script:EngineConst.StrataModel,
        [string]$DataDir = '',
        [int]$TimeoutSec = $script:EngineConst.ReadyTimeoutSec,
        [switch]$DryRun
    )
    $plan = Get-QwsStrataWindowsLaunchPlan -Cli $Cli -Model $Model -DataDir $DataDir
    foreach ($w in @($plan.Warnings)) { Warn $w }
    Write-Host "  命令：$($plan.CommandLine)" -ForegroundColor DarkGray
    if ($DryRun) {
        Write-Host "[DRY] 跳过实际启动（就绪判据：$($plan.HealthUrl) 里的 loaded=true）" -ForegroundColor DarkGray
        return @{ Url = $plan.Endpoint; Ready = $false; Cli = $Cli }
    }
    if (-not (Test-QwsStrataHealthWindows -Url $plan.HealthUrl)) {
        Run "strata launch --status（看是否已有实例在跑）" {
            & $Cli launch --status 2>&1 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        }
    } else {
        Ok "已有实例在跑（$($plan.HealthUrl) loaded=true），跳过启动。"
        return @{ Url = $plan.Endpoint; Ready = $true; Cli = $Cli }
    }

    Run '启动 strata launch（--yes --no-tui，服务留在后台）' {
        Start-Process -FilePath $Cli -ArgumentList $plan.Args -WindowStyle Hidden | Out-Null
    }
    Log "等待 $($plan.HealthUrl) 出现 loaded=true（最长 ${TimeoutSec}s；首次要下引擎+模型、读几十 GB，慢是正常的）……"
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-QwsStrataHealthWindows -Url $plan.HealthUrl) {
            Ok "Strata 就绪：$($plan.Endpoint)/v1（OpenAI 兼容；Anthropic 兼容的 /v1/messages 在**根**路径）"
            return @{ Url = $plan.Endpoint; Ready = $true; Cli = $Cli }
        }
        Start-Sleep -Seconds 5
    }
    Die @"
${TimeoutSec}s 内 /health 没出现 loaded=true。按顺序排查：
  1) 看状态   & "$Cli" launch --status
  2) 出计划   & "$Cli" $($plan.PlanCommand -replace '^"[^"]*" ','')
     —— 计划里如果连引擎/模型都没解析出来，说明引擎还没装好（首次要在 app 里点 Download）。
  3) 先停干净 & "$Cli" launch --stop   再重跑本步
  4) 驱动门槛 & nvidia-smi 看驱动是否 >= $($script:EngineConst.StrataEngineDriver)（cuda13 引擎的 min_driver）
  5) 仍无解   退回备胎底座：install.ps1 -Stage engine -Engine llama
（记住：launch 的退出码不是就绪判据。）
"@
}

function Stop-QwsStrataWindows {
    <#
    .SYNOPSIS
        停掉后台的 Strata 服务（文档给的旗标是 strata launch --stop）。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Cli)
    Run 'strata launch --stop' {
        & $Cli launch --stop 2>&1 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    }
    Ok "已请求停止 Strata 服务。"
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

function Test-QwsStrataHealthWindows {
    <#
    .SYNOPSIS
        就绪探针：访问原生 Windows 上 Strata 的 127.0.0.1:8080/health，只有 "loaded": true 才算就绪。
    .DESCRIPTION
        这是 Strata 路线**唯一**的就绪判据（strata launch 的退出码永不作数 —— 它可以在只把模型
        下完的情况下 exit 0）。探针本身要短超时、失败当假处理：模型没加载时 /health 也可能连不上。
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

function Install-QwsEngine {
    <#
    .SYNOPSIS
        安装底座引擎并把实际用到的引擎名写进 profile.json。
    .DESCRIPTION
        两条路径（-Engine 选，默认 strata）：
          strata  原生 Windows x64（**默认**）。官方一等平台 windows-x86_64；本机是 ARM64，
                  经 Prism x64 模拟安装运行，用户已实机验证可部署 Qwen4。见文件头一手引用。
          llama   原生 Windows 的 llama.cpp CUDA-Arm64（**备胎**）：这台机器上唯一 NVIDIA 一手
                  验证过的路径（pin b11901 / 最低 b11370 / min_vidmem_gb=34）。Strata 出问题就退它。
        两条路径互斥、**绝不静默互相回退** —— 静默回退会让用户以为自己在跑 Strata。
        WSL2 路线已整体删除：签名 feed 里没有任何 aarch64 引擎，装上 Terminal 也跑不了模型。
        -Strata / -PreferLlamaCpp 是旧写法的兼容别名（等价 -Engine strata / llama）。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [ValidateSet('auto', 'strata', 'llama')]
        [string]$Engine = 'auto',
        [switch]$PreferLlamaCpp,
        [switch]$Strata,
        [string]$CliOverride = '',
        [switch]$SilentInstaller,
        [switch]$PrefetchEngine,
        [string]$StrataModel = $script:EngineConst.StrataModel,
        [string]$StrataCtx = [string]$script:EngineConst.StrataCtx,
        [string]$StrataKv = $script:EngineConst.StrataKv,
        [switch]$DryRun
    )
    if ($Strata -and $PreferLlamaCpp) {
        Die '-Strata 与 -PreferLlamaCpp 互斥：要么走 Strata，要么走原生 llama.cpp，自己挑一个。'
    }
    # -Engine 显式给了就以它为准；只给旧别名时按别名解析；都没给 = strata（默认底座）。
    $kind = $Engine
    if ($PSBoundParameters.ContainsKey('Engine') -and $Engine -ne 'auto') {
        if ($Strata -and $Engine -ne 'strata') { Die "-Strata 与 -Engine $Engine 冲突。" }
        if ($PreferLlamaCpp -and $Engine -ne 'llama') { Die "-PreferLlamaCpp 与 -Engine $Engine 冲突。" }
    } else {
        $kind = 'strata'
        if ($PreferLlamaCpp) { $kind = 'llama' }
    }
    $stateFile = Join-Path $InstallRoot 'profile.json'
    function SaveEng([hashtable]$kv) {
        if ($DryRun) { return }
        $cur = @{}
        if (Test-Path $stateFile) { try { $o = ConvertFrom-Json (Get-Content $stateFile -Raw -Encoding UTF8); if ($o) { $o.PSObject.Properties | ForEach-Object { $cur[$_.Name] = $_.Value } } } catch { $cur = @{} } }
        foreach ($k in $kv.Keys) { $cur[$k] = $kv[$k] }
        $cur | ConvertTo-Json -Depth 8 | Set-Content -Path $stateFile -Encoding utf8
    }

    if ($kind -eq 'llama') {
        # 备胎底座。不藏进默认路径，也不在 Strata 失败时自动启用 —— 必须用户点名。
        Warn '底座：原生 Windows 的 llama.cpp CUDA-Arm64（NVIDIA 一手验证路径，pin b11901 / 最低 b11370）。'
        Warn '这是备胎。默认底座是 Strata 原生 Windows x64（install.ps1 -Engine strata）；两条路互斥，本套件不做静默回退。'
        $bin = Install-QwsLlamaCpp -InstallRoot $InstallRoot -DryRun:$DryRun
        SaveEng @{ engine = 'llamacpp'; enginePath = $bin; engineKind = 'windows-native' }
        Ok "底座引擎就绪：llama.cpp @ $bin"
        return
    }

    if ($kind -eq 'strata') {
        # 默认底座：Strata 原生 Windows x64。用户实机验证过的路线 = 官方 setup.exe（GUI，无需管理员）。
        Log '底座：Strata 原生 Windows x64（官方一等平台 windows-x86_64；ARM64 上走 x64 模拟，已实机验证可部署模型）。'
        Warn '不去跑社区 install.ps1：它的架构门禁 $arch -ne ''AMD64'' 会误拒这台机器（文件头有原文与原因分析）。'
        $r = Install-QwsStrataWindows -InstallRoot $InstallRoot -CliOverride $CliOverride -Silent:$SilentInstaller `
                                      -PrefetchEngine:$PrefetchEngine -DryRun:$DryRun
        SaveEng @{
            engine          = 'strata-windows'
            engineKind      = 'windows-x86_64-on-arm64'
            enginePath      = $r.Cli
            strataCli       = $r.Cli
            strataEngineCache = $r.EngineCache
            strataSetupAsset = $script:EngineConst.StrataSetupAsset
            strataSetupSha  = $script:EngineConst.StrataSetupSha256
            strataEngineAsset = $script:EngineConst.StrataEngineAsset
            strataEngineSha   = $script:EngineConst.StrataEngineSha256
            strataMinDriver   = $script:EngineConst.StrataEngineDriver
            strataEngineBin   = $script:EngineConst.StrataEngineName
            strataEndpoint    = ("http://127.0.0.1:{0}" -f $script:EngineConst.StrataPort)
            strataHealthUrl   = $script:EngineConst.StrataHealthUrl
            strataModel       = $StrataModel
            strataCtx         = $StrataCtx
            strataKv          = $StrataKv
            strataPle         = 'q4'
            strataVerified    = $false   # 推荐档是推导值 ⇒ 上线前用 --plan --output json 核对
        }
        if ($DryRun) {
            $p = Get-QwsStrataWindowsLaunchPlan -Cli '<strata>' -Model $StrataModel
            Write-Host "[DRY] 后续启动命令：$($p.CommandLine)" -ForegroundColor DarkGray
            Write-Host "[DRY] 就绪判据：$($p.HealthUrl) 里的 loaded=true（不是 launch 的退出码）" -ForegroundColor DarkGray
            return
        }
        Ok "底座引擎就绪：Strata（原生 Windows x64）@ $($r.Cli)"
        Write-Host @"

  下一步：
    计划  & "$($r.Cli)" launch --family $($script:EngineConst.StrataFamily) --model $StrataModel --plan --output json
    启动  pwsh -File install.ps1 -Stage serve          （或直接 Start-QwsStrataWindows -Cli "$($r.Cli)")
    就绪  curl.exe -s -m 5 $($script:EngineConst.StrataHealthUrl) | findstr /c:""loaded"": true
    端点  http://127.0.0.1:$($script:EngineConst.StrataPort)/v1（不是 9931，9931 是备胎 llama-server）
  提醒：首次启动要在 Strata 窗口里点引擎的 Download（或用 -PrefetchEngine 预下后 I already have the file）。
"@ -ForegroundColor Gray
        return
    }

}
