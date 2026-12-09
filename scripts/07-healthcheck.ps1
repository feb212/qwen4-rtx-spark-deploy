<#
.SYNOPSIS
    推理端点体检：底座是 Strata（默认 8080）还是 llama.cpp（默认 9931）都能查。

.DESCRIPTION
    判据纪律（与 lib/Engine.ps1 一致，不重复造轮子）：
      * Strata：唯一权威判据是 /health 响应体里的 "loaded": true。
        启动器的退出码永不作数 —— 它可以只把模型下载完就 exit 0，这时根本没有可用引擎。
      * llama.cpp：/health 返回 200 即就绪（NVIDIA 移植指南明确 400/500 属内存探测的预期行为，
        所以只看状态码，不看 body）。
      * 两个端点都探完再下结论，并且**明确说清楚现在到底是哪一个在服务**，
        免得用户以为自己在跑 Strata 其实在跑备胎。
    最后打一发 1 token 的 /v1/completions，确认不只是"端口活着"而是"真能出字"。

.EXAMPLE
    pwsh -File scripts\07-healthcheck.ps1
    pwsh -File scripts\07-healthcheck.ps1 -Url http://127.0.0.1:8080
    pwsh -File scripts\07-healthcheck.ps1 -FailOnDown     # CI 用：不健康就 exit 1
#>
[CmdletBinding()]
param(
    # 留空 = 自动探测两个默认端点；给了就只查这一个。
    [string]$Url = '',
    [int]$StrataPort = 8080,
    [int]$LlamaPort = 9931,
    [string]$Model = 'qwen4-35b-a3b',
    [switch]$FailOnDown
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Log  { param([string]$m) Write-Host "[+ ] $m" -ForegroundColor Cyan }
function Ok   { param([string]$m) Write-Host "[OK] $m" -ForegroundColor Green }
function Warn { param([string]$m) Write-Host "[!!] $m" -ForegroundColor Yellow }
function Bad  { param([string]$m) Write-Host "[XX] $m" -ForegroundColor Red }
function Info { param([string]$m) Write-Host "     $m" -ForegroundColor DarkGray }

function Get-BodyText($r) {
    # PS 5.1 的 .Content 是 string，PS 7 的是 hashtable ⇒ 统一成文本再匹配
    $b = $r.Content
    if ($b -isnot [string]) { $b = ($b | Out-String) }
    return "$b"
}

# 返回 @{ Alive=$bool; Loaded=$bool; Body=... }；连不上 = Alive=false。
function Probe-Health([string]$base) {
    $out = @{ Alive = $false; Loaded = $false; Body = ''; Err = '' }
    try {
        $r = Invoke-WebRequest -Uri "$base/health" -UseBasicParsing -TimeoutSec 10
        $out.Alive = $true
        $out.Body = (Get-BodyText $r)
        if ($out.Body -match '"loaded"\s*:\s*true') { $out.Loaded = $true }
    } catch { $out.Err = $_.Exception.Message }
    return $out
}

function Probe-Completion([string]$base) {
    $body = @{ model = $Model; prompt = '只回复两个字：好了'; max_tokens = 1; stream = $false } | ConvertTo-Json -Depth 5
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-WebRequest -Uri "$base/v1/completions" -Method POST -ContentType 'application/json' `
                               -Body $body -UseBasicParsing -TimeoutSec 120
        $sw.Stop()
        $txt = Get-BodyText $r
        if ($r.StatusCode -ne 200) { return @{ Ok = $false; Ms = [int]$sw.ElapsedMilliseconds; Msg = "HTTP $($r.StatusCode)" } }
        if ($txt -match '"content"') { return @{ Ok = $true; Ms = [int]$sw.ElapsedMilliseconds; Msg = '' } }
        return @{ Ok = $false; Ms = [int]$sw.ElapsedMilliseconds; Msg = '响应里没有 content 字段' }
    } catch {
        $sw.Stop()
        return @{ Ok = $false; Ms = [int]$sw.ElapsedMilliseconds; Msg = $_.Exception.Message }
    }
}

$candidates = @()
if ($Url) {
    $candidates += @{ Base = $Url.TrimEnd('/'); Kind = 'manual' }
} else {
    $candidates += @{ Base = "http://127.0.0.1:$StrataPort"; Kind = 'strata' }
    $candidates += @{ Base = "http://127.0.0.1:$LlamaPort";  Kind = 'llama' }
}

$alive = @()
foreach ($c in $candidates) {
    Log "探测 $($c.Base)/health（$($c.Kind)）"
    $p = Probe-Health $c.Base
    if (-not $p.Alive) {
        Warn "$($c.Base) 连不上：$($p.Err)"
        if ($c.Kind -eq 'strata') {
            Info 'Strata 没起就用 install.ps1 -Stage serve 起；CLI 不在 PATH 里加 -CliOverride。'
        }
        continue
    }
    if ($c.Kind -eq 'llama') {
        # llama.cpp 的 /health 只看状态码（能走到这里就说明 200）
        Ok "$($c.Base) 在线（llama.cpp /health 200）。"
        $alive += @{ Base = $c.Base; Kind = 'llama'; Loaded = $true }
        continue
    }
    # Strata：loaded=true 才算就绪
    if ($p.Loaded) {
        Ok "$($c.Base) 在线，且 /health 报 loaded=true —— 引擎真的加载好了。"
        $alive += @{ Base = $c.Base; Kind = 'strata'; Loaded = $true }
    } else {
        Bad "$($c.Base) 端口活着但 /health 里没有 \"loaded\": true ⇒ 服务在、模型没加载，不能当就绪用。"
        Info ('响应前 300 字：' + ($p.Body -replace '\s+', ' ').Substring(0, [Math]::Min(300, $p.Body.Length)))
        Info '首次加载要读几十 GB，慢是正常的；也可以 strata runtime verify --profile N --load --wait 300 --output json。'
        $alive += @{ Base = $c.Base; Kind = 'strata'; Loaded = $false }
    }
}

if (-not $alive.Count) {
    Bad '两个默认端点都不在线。没有可用推理服务。'
    Info '起服务：pwsh -File install.ps1 -Stage serve'
    if ($FailOnDown) { exit 1 } else { return }
}

foreach ($a in $alive) {
    if (-not $a.Loaded) { continue }
    Log "试打一发电文（$($a.Base)/v1/completions，max_tokens=1）"
    $c = Probe-Completion $a.Base
    if ($c.Ok) {
        Ok "能出字。单请求往返 $($c.Ms)ms（含首 token，Arm SoC 上首次偏慢是正常的，不代表吞吐）。"
    } else {
        Bad "打电失败（$($c.Ms)ms）：$($c.Msg)"
        Info '常见原因：模型 id 不匹配（试 -Model 指定端点上真实加载的名字）、或 Strata 还没加载完。'
        if ($FailOnDown) { exit 1 }
    }
}

if ($alive.Count -gt 1) {
    Warn "同时有 $($alive.Count) 个端点在线：$(($alive | ForEach-Object { $_.Base }) -join '、')。"
    Warn '  只留一个，否则你不知道 dsh 打到的是哪一路。'
}
Write-Host ''
Ok '体检结束。测吞吐请用 pwsh -File scripts\06-bench.ps1（本脚本不给 tok/s 结论）。'
