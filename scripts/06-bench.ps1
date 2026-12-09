<#
.SYNOPSIS
    本地端点的吞吐/延迟实测。**不给任何预期值**，只报这台机器这次跑出来的数。

.DESCRIPTION
    为什么需要它：仓库里所有 tok/s 数字都标了硬件来源，大多是 128GB 机器的，
    不能拿来当 64GB RTX Spark 的预期（见 docs/UNVERIFIED.md）。想知道自己这台到底多少，
    只能自己测 —— 这个脚本就是干这个的。

    测法：对 /v1/completions 发若干固定 prompt，分别量
      * TTFT 近似值：stream=true 下第一个含 content 的 chunk 到达时间
      * 生成速度：(completion tokens - 1) / (末 token 时间 - 首 token 时间)
        用 stream 里的 usage 或 tiktoken 不现实，这里用响应里的 usage.completion_tokens；
        拿不到 usage 就退化成"字符数估算"并明确标注是估算。
    预热一轮再计统计量，报 min / median / max。

    ⚠ 口径注意：Strata 与 llama.cpp 的调度、批处理、KV 量化都不同，
      跨端点的数字不能直接比；同一端点、同一模型、同一 ctx 下比才有意义。

.EXAMPLE
    pwsh -File scripts\06-bench.ps1
    pwsh -File scripts\06-bench.ps1 -Rounds 5 -MaxTokens 256
    pwsh -File scripts\06-bench.ps1 -Url http://127.0.0.1:9931 -Model qwen4-35b-a3b
#>
[CmdletBinding()]
param(
    [string]$Url = '',
    [int]$StrataPort = 8080,
    [int]$LlamaPort = 9931,
    [string]$Model = 'qwen4-35b-a3b',
    [int]$Rounds = 3,
    [int]$MaxTokens = 128,
    [string]$Prompt = '请用一段话解释什么是 MoE 模型的稀疏激活，尽量写满 100 字。',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# PS 7 自带 HttpClient；5.1 上要显式加载，否则 New-Object 直接报错。
try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch { }

function Log  { param([string]$m) Write-Host "[+ ] $m" -ForegroundColor Cyan }
function Ok   { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Warn { param([string]$m) Write-Host "[!!] $m" -ForegroundColor Yellow }
function Bad  { param([string]$m) Write-Host "[XX] $m" -ForegroundColor Red }
function Info { param([string]$m) Write-Host "     $m" -ForegroundColor DarkGray }

if (-not $Url) {
    # 自动挑在线的那个；两个都在就要求用户明确指定，避免"测了个寂寞"
    $found = @()
    foreach ($p in @($StrataPort, $LlamaPort)) {
        try {
            $null = Invoke-WebRequest -Uri "http://127.0.0.1:$p/health" -UseBasicParsing -TimeoutSec 5
            $found += "http://127.0.0.1:$p"
        } catch { }
    }
    if ($found.Count -eq 0) { Bad '两个默认端点都不在线。先 install.ps1 -Stage serve。'; exit 1 }
    if ($found.Count -gt 1) {
        Bad "两个端点都在线（$($found -join '、')），测出来的数没法归因。请用 -Url 明确指定一个。"
        exit 1
    }
    $Url = $found[0]
}
$Url = $Url.TrimEnd('/')
Log "被测端点：$Url"

function Invoke-StreamRound {
    param([string]$Base)
    $body = @{ model = $Model; prompt = $Prompt; max_tokens = $MaxTokens; stream = $true;
               stream_options = @{ include_usage = $true } } | ConvertTo-Json -Depth 6
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $ttft = -1.0; $last = -1.0; $tokUsage = -1; $chars = 0
    try {
        # 用原生 HTTP client 才能真的边收边算；Invoke-WebRequest 会整体缓冲掉，TTFT 就废了。
        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromSeconds(600)
        $content = New-Object System.Net.Http.StringContent($body, [System.Text.Encoding]::UTF8, 'application/json')
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, "$Base/v1/completions")
        $req.Content = $content
        $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if (-not $resp.IsSuccessStatusCode) {
            return @{ Ok = $false; Msg = "HTTP $([int]$resp.StatusCode) $($resp.ReasonPhrase)" }
        }
        $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $reader = New-Object System.IO.StreamReader($stream)
        while (-not $reader.EndOfStream) {
            $line = $reader.ReadLine()
            if (-not $line -or $line -notmatch '^data:') { continue }
            $payload = $line.Substring(5).Trim()
            if (-not $payload -or $payload -eq '[DONE]') { continue }
            try { $o = $payload | ConvertFrom-Json } catch { continue }
            $txt = $null
            if ($o.choices -and $o.choices[0].text) { $txt = [string]$o.choices[0].text }
            if ($txt) {
                if ($ttft -lt 0) { $ttft = $sw.Elapsed.TotalSeconds }
                $last = $sw.Elapsed.TotalSeconds
                $chars += $txt.Length
            }
            if ($o.usage -and $null -ne $o.usage.completion_tokens) { $tokUsage = [int]$o.usage.completion_tokens }
        }
        $reader.Dispose(); $client.Dispose()
    } catch {
        return @{ Ok = $false; Msg = $_.Exception.Message }
    }
    if ($ttft -lt 0) { return @{ Ok = $false; Msg = '流里没有任何文本内容' } }
    $genSec = [math]::Max($last - $ttft, 0.001)
    $tokKnown = $tokUsage -gt 0
    $toks = if ($tokKnown) { $tokUsage } else { [math]::Max([int][math]::Round($chars / 2.0), 1) }   # 中文约 2 字/token，估算
    return @{
        Ok = $true; Ttft = $ttft; Tps = [math]::Round(($toks - 1) / $genSec, 1)
        Tokens = $toks; TokKnown = $tokKnown; Total = [math]::Round($last, 2)
    }
}

Log "预热 1 轮（不计入统计）"
$w = Invoke-StreamRound -Base $Url
if (-not $w.Ok) { Bad "预热就失败：$($w.Msg)。先跑 scripts\07-healthcheck.ps1 确认端点真的能出字。"; exit 1 }
Info "预热完成，首 token $($([math]::Round($w.Ttft,2)))s"

$rows = @()
for ($i = 1; $i -le $Rounds; $i++) {
    Log "第 $i / $Rounds 轮"
    $r = Invoke-StreamRound -Base $Url
    if (-not $r.Ok) { Bad "第 $i 轮失败：$($r.Msg)"; continue }
    $rows += [pscustomobject]@{
        Round = $i
        TtftSec = [math]::Round($r.Ttft, 2)
        TokPerSec = $r.Tps
        Tokens = $r.Tokens
        TokSource = $(if ($r.TokKnown) { 'usage' } else { 'char/2 估算' })
        TotalSec = $r.Total
    }
    Ok ("  ttft={0}s  {1} tok/s  ({2} tok, {3})" -f $r.Ttft, $r.Tps, $r.Tokens, $(if ($r.TokKnown) { 'usage' } else { '估算' }))
}
if (-not $rows.Count) { Bad '一轮都没成，没有结论可给。'; exit 1 }

$tps = @($rows | ForEach-Object { $_.TokPerSec }) | Sort-Object
$ttft = @($rows | ForEach-Object { $_.TtftSec }) | Sort-Object
$med = { param($a) $a[[int][math]::Floor($a.Count / 2)] }

Write-Host ''
Write-Host ('=' * 62) -ForegroundColor DarkGray
Ok "端点 $Url / 模型 $Model / max_tokens=$MaxTokens / $Rounds 轮"
Info ("TTFT   中位 {0}s  最快 {1}s  最慢 {2}s" -f (& $med $ttft) , $ttft[0], $ttft[-1])
Info ("tok/s  中位 {0}   最低 {1}   最高 {2}" -f (& $med $tps), $tps[0], $tps[-1])
if (($rows | Where-Object { $_.TokSource -ne 'usage' }).Count) {
    Warn '部分轮次拿不到 usage.completion_tokens，token 数按"2 字符≈1 token"估算 ⇒ 这些数字只能看趋势。'
}
Info '这些是**这台机器这次**的数，不是预期值。换 ctx / KV 量化 / 电源档都会变。'
Write-Host ('=' * 62) -ForegroundColor DarkGray

if ($Json) {
    $rows | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path (Get-Location) "bench-$(Get-Date -Format yyyyMMdd-HHmmss).json") -Encoding utf8
    Ok '已写出 JSON 结果。'
}
