<#
.SYNOPSIS
    模型下载层：从 Hugging Face 拉 Qwen4-35B-A3B GGUF，只下需要的那一档。

.DESCRIPTION
    下载策略上的两个事实：
      1. Qwen4-35B-A3B 的 n-gram/engram 表（~20B 参数）是文件体积的大头。
         UD-Q8_K_XL 整个仓库 62.3GB，其中 engram 单独占 21.8GB。
         所以绝不能 `hf download --all`，必须 `--include` 精确到单个量化文件 + mmproj。
      2. 在 Arm64 Win 上 huggingface_hub 的 Xet 后端容易出问题，DGX 版脚本用
         HF_HUB_DISABLE_XET=1 规避，这里沿用。
#>
Set-StrictMode -Version Latest

# 量化 -> 文件名主干（unsloth/Qwen4-35B-A3B-GGUF 的命名规律）
$script:QuantFileBase = @{
    'UD-Q2_K_XL'  = 'Qwen4-35B-A3B-UD-Q2_K_XL'
    'UD-Q3_K_XL'  = 'Qwen4-35B-A3B-UD-Q3_K_XL'
    'UD-Q4_K_XL'  = 'Qwen4-35B-A3B-UD-Q4_K_XL'
    'UD-Q5_K_XL'  = 'Qwen4-35B-A3B-UD-Q5_K_XL'
    'UD-Q6_K_XL'  = 'Qwen4-35B-A3B-UD-Q6_K_XL'
    'UD-Q8_K_XL'  = 'Qwen4-35B-A3B-UD-Q8_K_XL'
}

function Get-QwsHfCli {
    <#
    .SYNOPSIS
        返回可用的 hf/huggingface-cli 可执行文件路径；都没有则用 pip 装 huggingface_hub[cli]。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([switch]$DryRun)
    foreach ($n in 'hf', 'huggingface-cli') {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { Die '需要 Python（用于 huggingface_hub CLI）。先装 Miniconda Windows-arm64。' }
    Run '安装 huggingface_hub[cli]' {
        & $py.Source -m pip install --quiet --upgrade 'huggingface_hub[cli]'
        if ($LASTEXITCODE -ne 0) { Die "pip 安装 huggingface_hub 失败 (exit $LASTEXITCODE)" }
    }
    foreach ($n in 'hf', 'huggingface-cli') {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    Die "pip 装完后仍找不到 hf/huggingface-cli。检查 Scripts 目录是否在 PATH。"
}

function Install-QwsModel {
    <#
    .SYNOPSIS
        下载指定量化档 + mmproj + tokenizer 相关文件。已存在的文件跳过。
    .OUTPUTS
        返回模型目录路径。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ModelRepo,
        [Parameter(Mandatory)][string]$Quant,
        [Parameter(Mandatory)][string]$ModelDir,
        [switch]$DryRun
    )
    if (-not $script:QuantFileBase.ContainsKey($Quant)) {
        Die "未知量化档 '$Quant'。可用：$($script:QuantFileBase.Keys -join ', ')"
    }
    New-Item -ItemType Directory -Force -Path $ModelDir | Out-Null
    $base = $script:QuantFileBase[$Quant]

    # --include 的每一项都是"必需"，mmproj 用于多模态；engram 单独目录允许混合精度
    $patterns = @(
        "$base.gguf",
        "mmproj-F16.gguf",
        "mmproj-BF16.gguf",
        'tokenizer.model',
        'tokenizer.json',
        'chat_template.jinja',
        'preprocessor_config.json',
        'engram/*'
    )
    # 分片情况（大档可能拆成 *-00001-of-*.gguf）：补一个通配
    $patterns += "$base-*.gguf"

    $hf = Get-QwsHfCli -DryRun:$DryRun
    $env:HF_HUB_DISABLE_XET = '1'

    $args = @('download', $ModelRepo, '--local-dir', $ModelDir)
    foreach ($p in $patterns) { $args += @('--include', $p) }

    Run "下载 $ModelRepo ($Quant) -> $ModelDir" {
        & $hf @args
        if ($LASTEXITCODE -ne 0) { Die "模型下载失败 (exit $LASTEXITCODE)。网络问题可设 HF_ENDPOINT 镜像后重跑。" }
    }

    # 校验：主权重必须存在，否则后面起服务一定失败
    $main = Get-ChildItem -Path $ModelDir -Filter '*.gguf' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "*$($Quant.Replace('UD-',''))*" -and $_.Name -notlike 'mmproj*' } |
            Sort-Object Length -Descending | Select-Object -First 1
    if (-not $main) {
        Die "没在 $ModelDir 找到 $Quant 的主权重 GGUF 文件。"
    }
    $gb = [math]::Round($main.Length / 1GB, 1)
    Ok "主权重：$($main.Name) ($gb GB)"
    return $ModelDir
}

function Get-QwsMainGguf {
    <#
    .SYNOPSIS
        找出模型目录里的主权重 GGUF（排除 mmproj 和分片的非首片）。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ModelDir,
        [string]$Quant = ''
    )
    $all = @(Get-ChildItem -Path $ModelDir -Filter '*.gguf' -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -notlike 'mmproj*' })
    if (-not $all.Count) { Die "$ModelDir 下没有 GGUF 文件。先跑模型下载。" }
    if ($Quant) {
        $tag = $Quant.Replace('UD-', '')
        $hit = @($all | Where-Object { $_.Name -like "*$tag*" })
        if ($hit.Count) { $all = $hit }
    }
    # 分片文件取第一片；非分片取最大的
    $shards = @($all | Where-Object { $_.Name -match '-00001-of-\d+' })
    if ($shards.Count) { return ($shards | Sort-Object Name | Select-Object -First 1).FullName }
    return ($all | Sort-Object Length -Descending | Select-Object -First 1).FullName
}

function Get-QwsMmproj {
    <#
    .SYNOPSIS
        返回 mmproj 文件路径；没有则返回空字符串（纯文本推理不需要它）。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ModelDir)
    $m = Get-ChildItem -Path $ModelDir -Filter 'mmproj*.gguf' -ErrorAction SilentlyContinue |
         Sort-Object Length -Descending | Select-Object -First 1
    if ($m) { return $m.FullName }
    return ''
}
