. "$PSScriptRoot\..\lib\Hardware.ps1"
$h = Get-QwsHardware
"GpuDeviceId = " + $h.GpuDeviceId
"GpuName     = " + $h.GpuName
"Budget      = " + $h.GpuBudgetGb + " GB via " + $h.BudgetSource
"FreeRamGb   = " + $h.FreeRamGb
"PfMaxMiB    = " + $h.PagingFileMaxMiB + "  managed=" + $h.PagingFileManaged
"Cuda        = " + $h.CudaVersion + " ok=" + $h.CudaOk
""
"DXGI raw adapters:"
foreach ($a in (Get-QwsDxgiInfo)) {
    "  {0} vend=0x{1:X4} dev=0x{2:X4} dedicated={3} MB shared={4} MB" -f `
        $a.Name, $a.Vendor, $a.Device, [math]::Round($a.Dedicated / 1MB), [math]::Round($a.Shared / 1MB)
}
""
"--- tier matrix (simulated budget -> quant/ctx) ---"
foreach ($b in 8, 16, 24, 32, 36, 62.5, 78) {
    foreach ($m in 'safe', 'balanced', 'max-ctx') {
        $s = [pscustomobject]@{ TotalRamGb = $(if ($b -gt 48) { 128 } else { 64 }); GpuBudgetGb = $b;
                                BudgetSource = 'sim'; BitLockerOnOsDrive = $false; IsArm64 = $true;
                                CudaOk = $true; CudaVersion = '13.4.3'; PagingFileMaxMiB = 131072;
                                AcOnline = $true; FreeDiskGb = 900 }
        $p = Get-QwsQuantProfile -Hw $s -Mode $m
        "  budget={0,-5} mode={1,-8} -> {2,-11} w~{3}GB ctx={4,-7} mtp={5} warns={6}" -f `
            $b, $m, $p.Quant, $p.WeightGbApprox, $p.Ctx, $p.MtpDraftNMax, $p.Warnings.Count
    }
}
''
# ---------------------------------------------------------------- DSH cordis.patch.yml 断言
# 本机没有 node / 真 python（WindowsApps 的 python.exe 是占位 stub），所以不引入 YAML 依赖，
# 改成对"我们自己生成的固定模板"做结构断言。重点守住那个真实踩过的坑：同一个 provider id
# 出现两次时，后一条会**整体替换**前一条的 config（覆盖不是深合并），baseURL/models 被抹掉。
. (Join-Path $PSScriptRoot '..\lib\Dsh.ps1')
Write-Host '--- DSH cordis.patch.yml 结构断言 ---'
$yaml = New-QwsDshPatchYaml -Port 9931
$yl = $yaml -split "`n"
$fail = New-Object System.Collections.Generic.List[string]
# 断言计数由 Check 维护，不写死数字 —— 之前写死"9 项"而实际有 10 条，改断言时没人发现。
$script:checks = 0
function Check([bool]$cond, [string]$msg) {
    $script:checks++
    if (-not $cond) { $fail.Add($msg) }
}

Check (-not ($yaml -match "`t"))                                'YAML 含 Tab 缩进'
Check ($yaml -match 'baseURL: http://127\.0\.0\.1:9931/v1')     'baseURL 端口没替换成 9931'
Check ($yaml -match 'api: openai-completions')                  '缺 api: openai-completions'
Check ($yaml -match 'maxTokensField: max_tokens')               '缺 compat.maxTokensField'

# provider id 只能出现在 insert 行里一次
$idCount = (@($yl | Where-Object { $_ -match '^\s*-?\s*id:\s*llm-pi-ai-strata\s*$' })).Count
Check ($idCount -eq 1) "llm-pi-ai-strata 出现 $idCount 次（应为 1；重复会让 config 被整体替换）"

# 超时项必须缩进在 insert 行的 config 内部（8 空格），不能退成顶层 `- id:`
# 注意：$yl 是数组时 -match 返回"匹配到的行"而不是布尔值，直接喂给 [bool] 会转换失败，
# 必须用 Where-Object + Count 收成标量。（计数器当场抓出这个错，否则会静默少跑两条断言。）
Check (@($yl | Where-Object { $_ -match '^\s{8}timeoutMs: 600000\s*$' }).Count -gt 0) `
      'timeoutMs 没并进 insert 行的 config 里'
Check (@($yl | Where-Object { $_ -match '^\s{8}streamIdleTimeoutMs:' }).Count -gt 0) `
      'streamIdleTimeoutMs 没并进 insert 行的 config 里'

foreach ($p in 'session-log-deepseek', 'plugin-package-inventory-deepseek', 'remote-config') {
    Check ($yaml -match [regex]::Escape($p)) "缺显式关掉的插件：$p"
}

# 服务器参数断言放在 verify-args.ps1 里单独跑，这样改 args 时能只看那一套；
# 但 selftest 必须把它包进来，避免"只跑了半个测试就以为全绿"。
Write-Host "`n--- 服务器启动参数断言（调用 verify-args.ps1）---" -ForegroundColor Cyan
& (Join-Path $PSScriptRoot 'verify-args.ps1')
if ($LASTEXITCODE -ne 0) {
    Write-Host "  FAIL verify-args.ps1 退出码 $LASTEXITCODE" -ForegroundColor Red
    $fail.Add('verify-args.ps1 失败')
    $script:checks++
} else {
    Write-Host '  OK verify-args.ps1' -ForegroundColor Green
    $script:checks++
}

# profile 文件的保存/读回/可行性校验（含随包发布的 example 能否真的被吃进去）
Write-Host "`n--- profile 文件往返与可行性校验 ---" -ForegroundColor Cyan
& (Join-Path $PSScriptRoot 'test-profile.ps1')
if ($LASTEXITCODE -ne 0) {
    Write-Host "  FAIL test-profile.ps1 退出码 $LASTEXITCODE" -ForegroundColor Red
    $fail.Add('test-profile.ps1 失败')
    $script:checks++
} else {
    Write-Host '  OK test-profile.ps1' -ForegroundColor Green
    $script:checks++
}

# 随包发布的 example profile 必须逐个能被 Import 接受；否则用户第一次用就撞墙
Write-Host "`n--- config/profiles/*.example.json 可导入性 ---" -ForegroundColor Cyan
$exDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'config\profiles'
foreach ($f in Get-ChildItem -Path $exDir -Filter '*.example.json' -ErrorAction SilentlyContinue) {
    $json = Get-Content -Raw -Path $f.FullName -Encoding UTF8 | ConvertFrom-Json
    # 用文件自己声明的预算/内存造一个自洽的硬件快照：example 应当在自己的机型上成立
    $ram = if ($json.GpuBudgetGb -ge 48) { 128 } else { 64 }
    $simHw = [pscustomobject]@{ TotalRamGb = $ram; GpuBudgetGb = [double]$json.GpuBudgetGb
                                ; BudgetSource = 'example-check'; GpuName = 'N1X'; IsArm64 = $true }
    try {
        $imp = Import-QwsProfile -Path $f.FullName -Hw $simHw
        Check ($imp.Quant -eq $json.Quant -and $imp.Ctx -eq [int]$json.Ctx) "$($f.Name) 导入后档位不一致"
    } catch {
        Check $false "$($f.Name) 无法导入：$($_.Exception.Message)"
    }
}

# 双实现最常见的事故就是"改了一边忘了另一边"，所以逐行比对 Bash 与 PowerShell 的档位表。
# 注意：找不到 bash 时它 SKIP，这里必须如实报 SKIP 而不是 OK。
Write-Host "`n--- Bash/PowerShell 档位表一致性 ---" -ForegroundColor Cyan
$pmOut = & (Join-Path $PSScriptRoot 'test-matrix-parity.ps1') 2>&1
$pmRc = $LASTEXITCODE
if ($pmRc -ne 0) {
    Write-Host "  FAIL test-matrix-parity.ps1 退出码 $pmRc" -ForegroundColor Red
    $fail.Add('test-matrix-parity.ps1 两侧档位表不一致')
    $script:checks++
} elseif (($pmOut | Out-String) -match 'QWS_SKIP') {
    Write-Host '  SKIP 未找到 bash，本项未执行（设 QWS_BASH 可强制启用）' -ForegroundColor DarkYellow
    $script:checks++
} else {
    Write-Host '  OK test-matrix-parity.ps1' -ForegroundColor Green
    $script:checks++
}

if ($fail.Count) {
    $fail | ForEach-Object { Write-Host "  FAIL $_" -ForegroundColor Red }
    Write-Host "  $($fail.Count)/$($script:checks) 项断言失败" -ForegroundColor Red
    exit 1
}
Write-Host "  PASS ($($script:checks) 项)" -ForegroundColor Green
exit 0
