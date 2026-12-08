#requires -Version 5.1
<#
.SYNOPSIS
    提交前规范化：.ps1/.psm1 -> UTF-8 with BOM + CRLF；其余文本 -> UTF-8 无 BOM + LF。

.DESCRIPTION
    为什么需要这个脚本（真实踩坑，不是洁癖）：
      * Windows PowerShell 5.1 读取【无 BOM】的 UTF-8 脚本时按系统 ANSI 代码页解码，
        中文注释/字符串变乱码，并会破坏引号配对导致 ParserError。本仓库带中文，
        所以 .ps1 必须带 BOM（PowerShell 7 有无 BOM 都可以）。
      * .sh 文件如果带 CRLF，在 WSL2/Linux 里报 `bad interpreter: /usr/bin/env bash^M`。
    不用 git 的 working-tree-encoding：它依赖本地 iconv 配置，多数 Windows 机器上
    `git add` 会直接失败。改为提交前运行本脚本。

.EXAMPLE
    pwsh -File tools/fix-encoding.ps1           # 修复并列出改动的文件
    pwsh -File tools/fix-encoding.ps1 -Check    # 只检查不修改，有问题退出码 1（供 CI 用）
#>
[CmdletBinding()]
param(
    [string]$Root,
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
# PS 5.1 在 param 默认值里拿不到 $PSScriptRoot，只能在函数体里取。
# 本脚本位于 <repo>/tools/，所以要上溯两级才是仓库根。
if (-not $Root) { $Root = Split-Path -Parent (Split-Path -Parent $PSCommandPath) }
$fixed = New-Object System.Collections.Generic.List[string]

function Get-Body([byte[]]$Bytes, [ref]$HadBom) {
    $b = $HadBom.Value = ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF)
    $t = [System.Text.Encoding]::UTF8.GetString($Bytes)
    if ($b) { $t = $t.Substring(1) }
    return $t
}

$all = Get-ChildItem -Path $Root -Recurse -File -ErrorAction SilentlyContinue |
       Where-Object { $_.FullName -notmatch '\\\.git\\' }

foreach ($f in $all) {
    # 陷阱：switch 里写 `default { continue }` **不会**跳到 foreach 的下一轮，
    # 只是离开 switch，然后带着上一个文件的 $wantBom/$crlf 继续往下执行。
    # 不重置 + 不显式跳过的话，不匹配任何规则的文件（如 .gitattributes）会被
    # 拿上一次循环的残留判定，永远被误报。必须用哨兵值显式判断。
    $wantBom = $null; $crlf = $null
    switch -Regex ($f.Name) {
        '\.(ps1|psm1)$' { $wantBom = $true;  $crlf = $true }
        '\.(sh|bash)$'  { $wantBom = $false; $crlf = $false }
        '\.(json|jsonc|ya?ml|toml|md|txt|service)$' { $wantBom = $false; $crlf = $false }
        # 无扩展名但必须是 LF 的文本，漏掉的话在 Linux 侧会变成隐形坑
        '^(Makefile|\.gitignore|\.gitattributes|\.env\.example|Dockerfile.*)$' { $wantBom = $false; $crlf = $false }
    }
    if ($null -eq $wantBom) { continue }   # 未知类型：完全跳过
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
    $hadBom = $false
    $text = Get-Body $bytes ([ref]$hadBom)
    $normalized = $text -replace "`r`n", "`n"
    if ($crlf) { $normalized = $normalized -replace "`n", "`r`n" }

    if ($hadBom -ne $wantBom -or $normalized -ne $text) {
        $fixed.Add($f.FullName.Substring($Root.Length).TrimStart('\'))
        if (-not $Check) {
            $enc = New-Object System.Text.UTF8Encoding($wantBom)
            [System.IO.File]::WriteAllText($f.FullName, $normalized, $enc)
        }
    }
}

if ($Check) {
    if ($fixed.Count) {
        Write-Host '编码/换行不合规（运行 tools/fix-encoding.ps1 修复）:' -ForegroundColor Red
        $fixed | ForEach-Object { Write-Host "  $_" }
        exit 1
    }
    Write-Host '编码检查通过。' -ForegroundColor Green
    exit 0
}

if ($fixed.Count) {
    Write-Host "已修复 $($fixed.Count) 个文件:" -ForegroundColor Green
    $fixed | ForEach-Object { Write-Host "  $_" }
} else {
    Write-Host '无需修改。' -ForegroundColor Green
}
