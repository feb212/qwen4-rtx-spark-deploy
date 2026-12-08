$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSCommandPath
$lib  = Join-Path (Split-Path -Parent $root) 'lib'
. (Join-Path $lib 'Hardware.ps1')
. (Join-Path $lib 'Server.ps1')

function Sim([double]$budget, [double]$ram) {
    [pscustomobject]@{ Os='x'; OsBuild=0; Arch='ARM64'; IsArm64=$true; TotalRamGb=$ram
        FreeRamGb=$ram; GpuName='NVIDIA GeForce RTX Spark N1X'; GpuDeviceId='0x2E03'
        SkuGuess='RTX Spark 64GB'; DriverVersion='620.91'; CudaVersion='13.4'; CudaOk=$true
        GpuBudgetGb=$budget; BudgetSource='sim'; PagingFileMaxMiB=131072
        PagingFileManaged=$false; AcOnline=$true; BitLockerOnOsDrive=$true; FreeDiskGb=800 }
}

# 1) 档位矩阵
Write-Host '=== 档位矩阵（budget GB / mode -> quant ctx mtp kv） ===' -ForegroundColor Cyan
foreach ($b in 14,18,22,26,31,36,48,62) {
    foreach ($m in 'safe','balanced','max-ctx') {
        $p = Get-QwsQuantProfile -Hw (Sim $b 64) -Mode $m
        '{0,3}GB {1,-9} -> {2,-16} vramMin={3,5} ctx={4,6} mtp={5} kv={6}/{7} warns={8}' -f `
            $b, $m, $p.Quant, $p.VramMinGiB, $p.Ctx, $p.MtpDraftNMax, $p.KvDtype, $p.KvBytesPerToken, $p.Warnings.Count
    }
}

# 2) 真实命令行输出
Write-Host ''
Write-Host '=== 64GB/36GB balanced 的完整命令行 ===' -ForegroundColor Cyan
$hw  = Sim 36 64
$pro = Get-QwsQuantProfile -Hw $hw -Mode balanced
$argv = Get-QwsServerArgs -ModelFile 'D:\models\Qwen4-35B-A3B\Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00003.gguf' -Profile $pro -Port 9931
$argv -join ' '

# 3) 回归断言：不能出现空参数、不能出现非法 KV 名
Write-Host ''
Write-Host '=== 断言 ===' -ForegroundColor Cyan
$fail = 0
if ($argv -contains '') { Write-Host 'FAIL: 命令行里有空参数' -ForegroundColor Red; $fail++ }
# 真正的开关型（无值）参数白名单；出现"下一个也是 --开头"只对非开关参数报错
$valueless = @('--jinja','--spec-draft-backend-sampling','--no-mmproj')
foreach ($i in 0..($argv.Count-1)) {
    if ($argv[$i] -like '--*' -and $valueless -notcontains $argv[$i]) {
        if (($i+1) -ge $argv.Count -or $argv[$i+1] -like '--*' -or $argv[$i+1] -eq '') {
            Write-Host ('FAIL: {0} 后面缺值' -f $argv[$i]) -ForegroundColor Red; $fail++
        }
    }
}
$bad = $argv | Where-Object { $_ -in 'fp8','nvfp4','fp4' }
if ($bad) { Write-Host "FAIL: 出现 llama.cpp 不接受的 KV 类型 $($bad -join ',')" -ForegroundColor Red; $fail++ }
$ix = [Array]::IndexOf($argv,'--cache-type-k')
if ($ix -lt 0 -or $argv[$ix+1] -ne 'f8_e4m3') { Write-Host 'FAIL: KV 默认不是 f8_e4m3' -ForegroundColor Red; $fail++ }
$ix = [Array]::IndexOf($argv,'-ngl')
if ($argv[$ix+1] -ne '999') { Write-Host 'FAIL: -ngl 丢了值' -ForegroundColor Red; $fail++ }
foreach ($f in '--temp','--top-p','--top-k','--min-p','--presence-penalty','--repeat-penalty','--ctx-size','--batch-size') {
    $ix = [Array]::IndexOf($argv,$f)
    if ($ix -lt 0) { Write-Host "FAIL: 缺少 $f" -ForegroundColor Red; $fail++; continue }
    if ($argv[$ix+1] -notmatch '^[0-9]') { Write-Host "FAIL: $f 的值不是数字: '$($argv[$ix+1])'" -ForegroundColor Red; $fail++ }
}
# MTP 开着必须显式带采样
if ((($argv -contains '--spec-type')) -and -not ($argv -contains '--temp')) {
    Write-Host 'FAIL: MTP 开启但未显式传采样' -ForegroundColor Red; $fail++
}
# k8v4 要展开成 K=q8_0 / V=q4_0
$p2 = Get-QwsQuantProfile -Hw $hw -Mode balanced -KvDtype k8v4
$a2 = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $p2
$ix = [Array]::IndexOf($a2,'--cache-type-k')
if ($a2[$ix+1] -ne 'q8_0' -or $a2[$ix+2+1] -ne 'q4_0') {
    Write-Host ('FAIL: k8v4 展开错误: {0} {1} {2} {3}' -f $a2[$ix],$a2[$ix+1],$a2[$ix+2],$a2[$ix+3]) -ForegroundColor Red; $fail++
}
# 非法 KV 名必须抛错而不是静默输出
try {
    $p3 = Get-QwsQuantProfile -Hw $hw -Mode balanced
    $p3.KvDtype = 'nvfp4'
    Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $p3 | Out-Null
    Write-Host 'FAIL: 非法 KV 类型没有抛错' -ForegroundColor Red; $fail++
} catch { Write-Host "OK: 非法 KV 类型被拒绝 -> $($_.Exception.Message)" -ForegroundColor Green }
# 非 thinking 模式
$p4 = Get-QwsQuantProfile -Hw $hw -Mode balanced
$p4.Thinking = $false
$a4 = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $p4
if ($a4 -notcontains '--chat-template-kwargs') { Write-Host 'FAIL: 非 thinking 未加 chat-template-kwargs' -ForegroundColor Red; $fail++ }
$it = [Array]::IndexOf($a4,'--temp'); if ($a4[$it+1] -ne '0.7') { Write-Host "FAIL: 非 thinking temp 应为 0.7，实为 $($a4[$it+1])" -ForegroundColor Red; $fail++ }
# 显式参数必须压过 profile 与模型卡口径
$a5 = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $p2 -Temperature 0.3 -NoThinking
$it = [Array]::IndexOf($a5,'--temp')
if ($a5[$it+1] -ne '0.3') { Write-Host "FAIL: 显式 -Temperature 没生效，实为 $($a5[$it+1])" -ForegroundColor Red; $fail++ }
if ($a5 -notcontains '--chat-template-kwargs') { Write-Host 'FAIL: -NoThinking 没触发 non-thinking 分支' -ForegroundColor Red; $fail++ }
# 默认（不传任何采样参数）必须是 thinking 口径
$a7 = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $p2
if ($a7 -contains '--chat-template-kwargs') { Write-Host 'FAIL: 默认应为 thinking，却输出了 chat-template-kwargs' -ForegroundColor Red; $fail++ }
# 低 bit 量化要抬 min_p / presence
$hwSmall = Sim 15 64
$p6 = Get-QwsQuantProfile -Hw $hwSmall -Mode balanced
if (-not $p6.SmallQuantSampling) { Write-Host 'FAIL: 低 bit 档没标 SmallQuantSampling' -ForegroundColor Red; $fail++ }
$a6 = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $p6
$im = [Array]::IndexOf($a6,'--min-p'); $ip = [Array]::IndexOf($a6,'--presence-penalty')
if ($a6[$im+1] -ne '0.01' -or $a6[$ip+1] -ne '1.5') {
    Write-Host ('FAIL: 低 bit 采样修正未生效 min_p={0} presence={1}' -f $a6[$im+1],$a6[$ip+1]) -ForegroundColor Red; $fail++
}

# engram 外置：disk 必须 mmap + lazy on（二者是配套的，lazy 需要 mmap 才能工作）
$pd = Sim 36 64 | ForEach-Object { Get-QwsQuantProfile -Hw $_ -Mode balanced }
if ($pd.EngramMode -ne 'disk') { Write-Host "FAIL: 64GB 档 EngramMode 应为 disk，实为 $($pd.EngramMode)" -ForegroundColor Red; $fail++ }
$ad = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $pd
$il = [Array]::IndexOf($ad,'--load-mode'); $iz = [Array]::IndexOf($ad,'--lazy-mode')
if ($ad[$il+1] -ne 'mmap' -or $ad[$iz+1] -ne 'on') {
    Write-Host ('FAIL: disk 档应为 mmap+lazy on，实为 load={0} lazy={1}' -f $ad[$il+1],$ad[$iz+1]) -ForegroundColor Red; $fail++
}
# disk 档绝不能同时出现 -ot ...=CPU（那是相反的另一种策略）
if ($ad -contains '-ot') { Write-Host 'FAIL: disk 档不该出现 -ot 整表常驻' -ForegroundColor Red; $fail++ }
# ram 档则相反：整表进 CPU buffer，且不得带 --lazy-mode
$pr = $pd | Select-Object *; $pr.EngramMode = 'ram'
$ar = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $pr
if ($ar -notcontains '-ot') { Write-Host 'FAIL: ram 档缺少 -ot' -ForegroundColor Red; $fail++ }
$io = [Array]::IndexOf($ar,'-ot'); if ($ar[$io+1] -ne 'per_layer_token_embd=CPU') { Write-Host "FAIL: -ot 值不对，实为 $($ar[$io+1])" -ForegroundColor Red; $fail++ }
if ($ar -contains '--lazy-mode') { Write-Host 'FAIL: ram 档不应同时给 --lazy-mode（两种策略互斥）' -ForegroundColor Red; $fail++ }
# MoeCacheMiB 未给出时绝不能凭空发 --moe-cache-mib（没有一手来源的数不许编）
if ($ad -contains '--moe-cache-mib') { Write-Host 'FAIL: 未指定 MoeCacheMiB 却发了 --moe-cache-mib' -ForegroundColor Red; $fail++ }
$pm = $pd | Select-Object *; $pm | Add-Member -NotePropertyName MoeCacheMiB -NotePropertyValue 2048 -Force
$am = Get-QwsServerArgs -ModelFile 'a.gguf' -Profile $pm
$ic = [Array]::IndexOf($am,'--moe-cache-mib')
if ($ic -lt 0 -or $am[$ic+1] -ne '2048') { Write-Host 'FAIL: 指定了 MoeCacheMiB 却没发出 --moe-cache-mib 2048' -ForegroundColor Red; $fail++ }

if ($fail -eq 0) { Write-Host '全部断言通过' -ForegroundColor Green; exit 0 }
Write-Host "$fail 项断言失败" -ForegroundColor Red; exit 1
