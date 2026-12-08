<#
.SYNOPSIS
    推理服务启动层。命令行以 NVIDIA 官方 RTX Spark 启动命令为基准，只替换显存相关的项。

.DESCRIPTION
    官方基准命令（NVIDIA local-ai-inference-recipes，35B-A3B 档位，min_vidmem_gb=34，
    llama.cpp b11901，驱动 620.91）：

        llama-server.exe -hf "unsloth/Qwen3.6-35B-A3B-MTP-GGUF" -hff "Qwen3.6-35B-A3B-UD-Q4_K_M.gguf" `
          --mmproj-url ".../mmproj-F16.gguf" `
          --host 127.0.0.1 --port 9931 --batch-size 4096 --ubatch-size 4096 --ctx-size 262144 `
          --parallel 1 -ngl 999 `
          --spec-type draft-mtp --spec-draft-n-max 2 --spec-draft-backend-sampling `
          --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 --presence-penalty 0.0 --repeat-penalty 1.0

    本层相对官方命令做了三处**有依据**的改动，都是为了 64GB 而不是 128GB：
      1. 用本地文件 -m 而不是 -hf/-hff，避免每次起服务都要联网解析仓库。
      2. batch/ubatch 从 4096 降到 profile 给的值（官方那条命令是按 34GB 显存下限配的，
         64GB 机器上 engram 还要占宿主内存，把 ubatch 降下来能显著压低 prefill 峰值）。
      3. KV 用 fp8（--cache-type-k/v fp8）。**不要用 NVFP4 KV**：sm_120/sm_121 上有
         模型无关的复现证明 NVFP4 KV 会静默损坏 KV cache，修复未合并
         （jethac/vllm-nvfp4-kv-consumer-blackwell-repro）。

    还有一处**必须容忍的红字**：用 DFlash 草稿时 llama.cpp 会先打印
        failed to initialize the context: dflash requires ctx_other to be set
        failed to measure the memory of the extra model, fitting without it
    NVIDIA 明确说这是内存探测的预期行为，不是启动失败。健康检查因此只看 /health。
#>
Set-StrictMode -Version Latest

function Get-QwsServerArgs {
    <#
    .SYNOPSIS
        纯函数：把 profile 映射成 llama-server 参数数组。方便单测与 --dry-run。
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$ModelFile,
        [string]$MmprojFile = '',
        [Parameter(Mandatory)][psobject]$Profile,
        [int]$Port = 9931,
        [string]$BindHost = '127.0.0.1',
        # 采样项：省略则按 profile.Thinking + SmallQuantSampling 取模型卡口径。
        # 不用 [Nullable[bool]] —— 实测它不是可靠的三态（未传时读到 $true，传 $false 也被抬成 $true），
        # 改用 PowerShell 惯用的 -Thinking / -NoThinking 组合。
        [bool]$Thinking = $true,
        [switch]$NoThinking,
        [string]$Temperature = '',
        [string]$TopP = '',
        [string]$TopK = '',
        [string]$MinP = '',
        [string]$PresencePenalty = '',
        [string]$RepeatPenalty = ''
    )
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add('-m'); $a.Add($ModelFile)
    $a.Add('--host'); $a.Add($BindHost)
    $a.Add('--port'); $a.Add([string]$Port)

    # batch/ubatch：官方 4096 是 128GB 档的值，64GB 上按 profile 收
    $a.Add('--batch-size');  $a.Add([string]$Profile.BatchSize)
    $a.Add('--ubatch-size'); $a.Add([string]$Profile.UBatchSize)
    $a.Add('--ctx-size');    $a.Add([string]$Profile.Ctx)
    $a.Add('--parallel');    $a.Add([string]$Profile.Parallel)
    $a.Add('-ngl');          $a.Add([string]$Profile.Ngl)

    # KV 精度：必须翻译成 llama.cpp 自己的类型名。
    # llama.cpp 只接受 f32/f16/bf16/f8_e4m3/q8_0/q4_0/q4_1/iq4_nl/q5_0/q5_1
    # （common/arg.cpp kv_cache_types，非法值直接 throw "Unsupported cache type"）。
    # 注意 'fp8' 是非法的 —— 我们要的 FP8 KV 在 llama.cpp 里叫 f8_e4m3。
    $kvMap = @{
        fp8   = 'f8_e4m3'   # 唯一安全默认：sm_120/121 上 NVFP4 KV 有静默损坏复现
        int8  = 'q8_0'
        k8v4  = 'q8_0'      # llama.cpp 没有 k8v4；K 用 q8_0，V 降 q4_0 表达同一意图
        q4_0  = 'q4_0'
        q8_0  = 'q8_0'
        f16   = 'f16'
        q4_1  = 'q4_1'
        iq4_nl= 'iq4_nl'
    }
    $kvWant = [string]$Profile.KvDtype
    $kTok = $kvMap[$kvWant.ToLowerInvariant()]
    if (-not $kTok) {
        throw "未知的 KV 类型 '$kvWant'。可用：$($kvMap.Keys -join ', ')"
    }
    $vTok = if ($kvWant.ToLowerInvariant() -eq 'k8v4') { 'q4_0' } else { $kTok }
    $a.Add('--cache-type-k'); $a.Add($kTok)
    $a.Add('--cache-type-v'); $a.Add($vTok)

    # engram（PLE）外置策略。两种方式是**互斥**的，不能同时给：
    #   --lazy-mode on        : 按需从磁盘读张量行，不占内存，但吃随机读
    #                           （llama.cpp 文档明确：lazy 需要 mmap 配合）
    #   -ot <name>=CPU        : 整表常驻**主机内存**，随机读快，但和 GPU 抢同一份物理内存
    # 64GB 统一内存下二者抢的是同一块 LPDDR5X，且 CPU STREAM 实测只有 122.1 GB/s
    # （不是宣传的 ~300 GB/s），SoC 位宽就是天花板；再叠加出厂 BitLocker+NTFS 把 4K 随机读
    # 从 1.67M IOPS 压到约 300K IOPS —— 所以默认走 disk + lazy，把 RAM 留给权重和 KV。
    # 'CPU' 是合法 buffer type 名（ggml_backend_cpu_buffer_type 的 get_name 字面返回 "CPU"，
    # 已核 ggml-backend.cpp），不是猜的。
    if ($Profile.EngramMode -eq 'disk') {
        $a.Add('--load-mode'); $a.Add('mmap')
        $a.Add('--lazy-mode'); $a.Add('on')
    } elseif ($Profile.EngramMode -eq 'ram') {
        # 逃生阀：内存确实宽裕（128GB 档）时才考虑整表常驻。
        # Strata 在 DGX Spark 上实测把大表锁进内存会让解码从 1252 tok/s 掉到 137 tok/s（约 9 倍），
        # 所以这条**不是**更快，只是换一种慢法；除非验证过，否则别用。
        $a.Add('--load-mode'); $a.Add('mmap')
        $a.Add('-ot'); $a.Add('per_layer_token_embd=CPU')
    }
    # MoE 权重放不下时，给 MoE 专家留一块 GPU 侧 LRU 缓存能显著改善解码
    # （llama.cpp 文档口径：24GB 下 69-72 -> 131-138 tok/s）。
    # 具体 MiB 数没有任何一手来源，所以只在 profile 明确给出时才发，绝不编一个数。
    if ($Profile.PSObject.Properties['MoeCacheMiB'] -and [int]$Profile.MoeCacheMiB -gt 0) {
        $a.Add('--moe-cache-mib'); $a.Add([string]([int]$Profile.MoeCacheMiB))
    }

    # MTP 投机解码：Qwen4 带 1 层 MTP 头，实测能把吞吐从 ~33 拉到 ~103 tok/s
    if ([int]$Profile.MtpDraftNMax -ge 1) {
        $a.Add('--spec-type'); $a.Add('draft-mtp')
        $a.Add('--spec-draft-n-max'); $a.Add([string]$Profile.MtpDraftNMax)
        $a.Add('--spec-draft-backend-sampling')
    }

    # 采样：按 Thinking + SmallQuantSampling 现算，Qwen4 官方模型卡口径。
    # 不在 profile 里冻结具体值 —— 那样事后改 .Thinking 会留下不一致的采样（实测踩过）。
    # MTP 开着时**必须显式传采样**，否则服务端保持 greedy、草稿一直空发（PolyStrata #3354）。
    $thinking = $true
    $tp = $Profile.PSObject.Properties['Thinking']
    if ($tp -and $null -ne $tp.Value) { $thinking = [bool]$tp.Value }
    # 优先级：-NoThinking > 显式 -Thinking > profile.Thinking > 默认 thinking
    if ($NoThinking) { $thinking = $false }
    elseif ($PSBoundParameters.ContainsKey('Thinking')) { $thinking = [bool]$Thinking }

    if ($thinking) { $dTemp = '1.0'; $dTopP = '0.95'; $dPresence = '0.0' }
    else           { $dTemp = '0.7'; $dTopP = '0.80'; $dPresence = '1.5' }
    # 低 bit 量化官方要求抬 min_p / presence 抑制复读
    if ($Profile.SmallQuantSampling) { $dMinP = '0.01'; $dPresence = '1.5' } else { $dMinP = '0.0' }

    # 优先级：显式参数 > profile 字段 > 模型卡口径。
    # 注意不能用嵌套函数读 $PSBoundParameters —— 嵌套函数里那是它自己的绑定表。
    $spec = @(
        @{ Flag='--temp';             Name='Temperature';     Def=$dTemp }
        @{ Flag='--top-p';            Name='TopP';            Def=$dTopP }
        @{ Flag='--top-k';            Name='TopK';            Def='20' }
        @{ Flag='--min-p';            Name='MinP';            Def=$dMinP }
        @{ Flag='--presence-penalty'; Name='PresencePenalty'; Def=$dPresence }
        @{ Flag='--repeat-penalty';   Name='RepeatPenalty';   Def='1.0' }
    )
    foreach ($s in $spec) {
        $val = $null
        if ($PSBoundParameters.ContainsKey($s.Name)) {
            $candidate = [string]$PSBoundParameters[$s.Name]
            if ($candidate -ne '') { $val = $candidate }
        }
        if ($null -eq $val) {
            $p = $Profile.PSObject.Properties[$s.Name]
            if ($p -and $null -ne $p.Value -and [string]$p.Value -ne '') { $val = [string]$p.Value }
        }
        if ($null -eq $val) { $val = [string]$s.Def }
        $a.Add($s.Flag); $a.Add($val)
    }

    if ($MmprojFile) { $a.Add('--mmproj'); $a.Add($MmprojFile) }

    if (-not $thinking) {
        $a.Add('--chat-template-kwargs'); $a.Add('{"enable_thinking": false}')
    }
    $a.Add('--jinja')
    return ,$a.ToArray()
}

function Start-QwsServer {
    <#
    .SYNOPSIS
        启动 llama-server 并等待 /health 变绿。
    .OUTPUTS
        返回 @{ Url; Pid; LogFile }。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ModelDir,
        [Parameter(Mandatory)][string]$ModelRepo,
        [Parameter(Mandatory)][string]$Quant,
        [Parameter(Mandatory)][psobject]$Profile,
        [int]$Port = 9931,
        [string]$BindHost = '127.0.0.1',
        [Parameter(Mandatory)][string]$InstallRoot,
        [switch]$DryRun
    )
    $engineDir = Join-Path $InstallRoot 'engine'
    $exe = @(Get-ChildItem -Path $engineDir -Recurse -Filter 'llama-server.exe' -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1)
    if (-not $exe) { Die "找不到 llama-server.exe。先跑 engine 阶段。" }

    $main   = Get-QwsMainGguf -ModelDir $ModelDir -Quant $Quant
    $mmproj = Get-QwsMmproj -ModelDir $ModelDir
    $args   = Get-QwsServerArgs -ModelFile $main -MmprojFile $mmproj -Profile $Profile -Port $Port -BindHost $BindHost

    $logFile = Join-Path $InstallRoot ("logs\serve-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Write-Host "  命令：$($exe[0].FullName) $($args -join ' ')" -ForegroundColor DarkGray

    if ($DryRun) {
        Write-Host "[DRY] 跳过实际启动" -ForegroundColor DarkGray
        return @{ Url = "http://${BindHost}:$Port"; Pid = 0; LogFile = $logFile }
    }

    # 已在跑就先停，避免端口占用变成一条看不懂的报错
    Stop-QwsServer -Port $Port

    $p = Start-Process -FilePath $exe[0].FullName -ArgumentList $args `
                       -RedirectStandardOutput $logFile `
                       -RedirectStandardError "$logFile.err" `
                       -PassThru -WindowStyle Hidden
    Ok "llama-server 已启动 (PID $($p.Id))，等待就绪……"

    $url = "http://${BindHost}:$Port"
    $deadline = (Get-Date).AddSeconds(600)
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        if ($p.HasExited) {
            $err = ''
            if (Test-Path "$logFile.err") { $err = (Get-Content "$logFile.err" -Tail 20) -join "`n" }
            Die "llama-server 启动后立即退出 (exit $($p.ExitCode))。日志尾部：`n$err"
        }
        try {
            $r = Invoke-WebRequest -Uri "$url/health" -UseBasicParsing -TimeoutSec 5
            if ($r.StatusCode -eq 200) { $ready = $true; break }
        } catch { Start-Sleep -Seconds 3 }
        Start-Sleep -Seconds 2
    }
    if (-not $ready) { Die "600s 内 /health 没变绿。看 $logFile.err。首次加载要读几十 GB，慢是正常的。" }

    Ok "服务就绪：$url/v1"
    return @{ Url = $url; Pid = $p.Id; LogFile = $logFile }
}

function Stop-QwsServer {
    <#
    .SYNOPSIS
        停掉占用指定端口的 llama-server。
    #>
    [CmdletBinding()]
    param([int]$Port = 9931)
    try {
        $conns = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
        foreach ($c in $conns) {
            $proc = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -like 'llama-server*') {
                Log "停止已在监听的 llama-server (PID $($proc.Id))"
                Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
            }
        }
    } catch { }
}
