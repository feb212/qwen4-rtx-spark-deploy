$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\lib\Hardware.ps1')

function Sim([double]$budget, [double]$ram) {
    [pscustomobject]@{ TotalRamGb = $ram; GpuBudgetGb = $budget; BudgetSource = 'test';
                       GpuName = 'N1X'; IsArm64 = $true }
}
$fail = 0
$tmp = Join-Path $env:TEMP 'qws-profile-test.json'

# 1) 正常往返：autotune -> Save -> Import，关键字段必须一致
$hw = Sim 36 64
$p  = Get-QwsQuantProfile -Hw $hw -Mode balanced
$null = Save-QwsProfile -Profile $p -Path $tmp
$p2 = Import-QwsProfile -Path $tmp -Hw $hw
foreach ($k in 'Quant','Ctx','KvDtype','BatchSize','UBatchSize','Parallel','Ngl','MtpDraftNMax','EngramMode') {
    if ($p.$k -ne $p2.$k) { Write-Host "FAIL: 往返后 $k 变了 $($p.$k) -> $($p2.$k)" -ForegroundColor Red; $fail++ }
}
if ($p2.BudgetSource -ne 'profile-file') { Write-Host 'FAIL: BudgetSource 没标 profile-file' -ForegroundColor Red; $fail++ }
Write-Host "OK: 往返 $($p2.Quant) ctx=$($p2.Ctx) kv=$($p2.KvDtype)"

# 2) 导入的对象必须能直接喂给 Server（否则等于白做）
. (Join-Path $PSScriptRoot '..\lib\Server.ps1')
$a = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $p2
if (-not $a -or $a -notcontains '--ctx-size') { Write-Host 'FAIL: 导入的 profile 喂不进 Server' -ForegroundColor Red; $fail++ }
else { Write-Host 'OK: 导入 profile 可用于启动参数' }

# 3) 手改成一个装不下的组合 -> 必须抛错，且说清缺多少
$bad = Get-Content -Raw -Encoding UTF8 $tmp | ConvertFrom-Json
$bad.Quant = 'UD-Q8_K_XL'; $bad.Ctx = 131072
$bad | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding UTF8
$caught = $false
try { $null = Import-QwsProfile -Path $tmp -Hw $hw }
catch { $caught = $true; Write-Host "OK: 拦下装不下的组合 -> $($_.Exception.Message.Split("`n")[0])" }
if (-not $caught) { Write-Host 'FAIL: 装不下的组合竟然通过了！' -ForegroundColor Red; $fail++ }

# 4) 非法量化名 -> 抛错并列出可用
$bad2 = Get-Content -Raw -Encoding UTF8 $tmp | ConvertFrom-Json; $bad2.Quant = 'UD-Q9_ZZZ'
$bad2 | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding UTF8
$caught = $false
try { $null = Import-QwsProfile -Path $tmp -Hw $hw }
catch { $caught = ($_.Exception.Message -like '*不在受支持档位表*') }
if (-not $caught) { Write-Host 'FAIL: 非法量化名没被拦住' -ForegroundColor Red; $fail++ }
else { Write-Host 'OK: 非法量化名被拦住' }

# 5) 缺字段 -> 抛错
'{"Quant":"UD-Q4_K_XL"}' | Set-Content -Path $tmp -Encoding UTF8
$caught = $false
try { $null = Import-QwsProfile -Path $tmp -Hw $hw }
catch { $caught = ($_.Exception.Message -like '*缺字段*') }
if (-not $caught) { Write-Host 'FAIL: 缺字段没被拦住' -ForegroundColor Red; $fail++ }
else { Write-Host 'OK: 缺字段被拦住' }

# 6) 非法 JSON -> 抛错而不是裸崩
'{not json' | Set-Content -Path $tmp -Encoding UTF8
$caught = $false
try { $null = Import-QwsProfile -Path $tmp -Hw $hw }
catch { $caught = ($_.Exception.Message -like '*合法 JSON*') }
if (-not $caught) { Write-Host 'FAIL: 非法 JSON 没给出友好错误' -ForegroundColor Red; $fail++ }
else { Write-Host 'OK: 非法 JSON 给出友好错误' }

# 7) 64GB SKU 却写 60GB 预算 -> 拒绝（护栏只对 64GB 机器生效）
$null = Save-QwsProfile -Profile $p -Path $tmp
$j = Get-Content -Raw -Encoding UTF8 $tmp | ConvertFrom-Json; $j.GpuBudgetGb = 60
$j | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding UTF8
$caught = $false
try { $null = Import-QwsProfile -Path $tmp -Hw (Sim 60 64) }
catch { $caught = ($_.Exception.Message -like '*上限*') }
if (-not $caught) { Write-Host 'FAIL: 64GB 机器写 60GB 预算竟然通过了' -ForegroundColor Red; $fail++ }
else { Write-Host 'OK: 64GB SKU 的超预算被拒' }

# 7b) 128GB 机器给 78GB 预算 + UD-Q8_K_XL 必须**放行**，否则护栏一刀切挡死了合法配置
$hw128 = Sim 78 128
$p8 = Get-QwsQuantProfile -Hw $hw128 -Mode balanced
$null = Save-QwsProfile -Profile $p8 -Path $tmp
$j8 = Get-Content -Raw -Encoding UTF8 $tmp | ConvertFrom-Json
if ($j8.Quant -ne 'UD-Q8_K_XL') { Write-Host "FAIL: 78GB 预算应给 UD-Q8_K_XL，实为 $($j8.Quant)" -ForegroundColor Red; $fail++ }
$ok = $true
try { $null = Import-QwsProfile -Path $tmp -Hw $hw128 } catch { $ok = $false; Write-Host "FAIL: 128GB 合法配置被误拦 -> $($_.Exception.Message)" -ForegroundColor Red }
if (-not $ok) { $fail++ } else { Write-Host 'OK: 128GB 的 78GB 预算 + UD-Q8_K_XL 正常放行' }

Remove-Item $tmp -Force -ErrorAction SilentlyContinue
if ($fail) { Write-Host "$fail 项失败" -ForegroundColor Red; exit 1 }
Write-Host 'profile 文件往返/校验 全部通过' -ForegroundColor Green; exit 0
