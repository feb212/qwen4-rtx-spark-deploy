<#
.SYNOPSIS
    DeepSeek Harness (dsh) 安装 + 接入本地端点。

.DESCRIPTION
    dsh 是 deepseek-ai/deepseek-harness（"Everything is a Plugin"），一个 Node.js CLI，
    启动一个由插件包补丁层组成的 profile。关键事实（全部来自仓库一手核查）：

    * 前置：Node ^24.22.3 || >=26.13.1；pnpm 11.28.5（packageManager 钉死，
      `dsh plugin ...` 与从源码构建需要它在 PATH）。
    * profile 只有六个：web(默认 UI 127.0.0.1:3080) / headless / acp / sdk / sdk-minimal /
      base(不可启动)。**没有 `dsh tui`**，也没有 doctor/models/ask/config 子命令，
      最接近的是 --dump-config / --dump-config-schema。
    * 架构：CLI 的 npm 包是纯 JS（无 os/cpu 字段），但**整个仓库没有任何 win-arm64 目标**：
      python/sdk-runtime/platforms.json 只有 linux-x64/arm64、macos arm64/x64、win-x64；
      Desktop 的 README 承认 Windows 在 arm64 主机上仍固定用 x64，
      load_workspace_dependencies 可能拒绝该负载。
      ⇒ RTX Spark 上 dsh 只能走**原生 Windows 的 win-x64 产物（在 ARM64 上经 x64 模拟）**。
        原 WSL2 linux-arm64 路线随 WSL2 一起剔除（Strata 本来就在原生 Windows 上）。
    * 【2026-12-09 实机验证】在 RTX Spark 64GB 上**下载官方 Windows 安装包双击安装**即可用，
      不需要 npm、不需要本机 node。原因是官方 Desktop（Electron + electron-builder NSIS）
      自带运行时：应用菜单「**管理 dsh 命令…** → 安装」把 `dsh` 注册进**当前用户 PATH**，
      开新终端 `dsh --version` 就能用（apps/desktop/README.zh.md「管理 dsh 命令」一节原话：
      "命令复用 Desktop 已安装的运行时和普通 dsh CLI，Desktop 应用关闭后也可以使用"）。
      所以下面探测 node/pnpm 只是**为 npm 备胎路线**服务，Desktop 路线不需要。
      Desktop 的其他实机相关事实：安装面向当前用户；数据在 %APPDATA%\@deepseek-ai\dsh-desktop，
      更新缓存在 %LOCALAPPDATA%\@deepseek-aidsh-desktop-updater，Harness 主目录仍是 ~/.dsh；
      默认监听**系统分配端口**（故不与 Web 的 3080 冲突，可用 webserver.config.port patch 改）；
      Windows 常驻托盘，关窗口只是隐藏、任务继续；卸载走「设置 → 应用」。
      未签名构建的文件名带 -unsigned 后缀（apps/desktop/packaging/README.zh.md）。
    * 配置形态：$DSH_HOME/profiles/<profile>/cordis.patch.yml；
      $DSH_HOME/cordis.patch.yml（home 层）**优先级高于** profile 层。
    * 两个最容易踩的语义：
        (1) 覆盖 config 是**整体替换**，不是深合并；
        (2) 只有 id 命中**内置** provider 才继承地址/模型，其它 id 必须自带 api/baseURL/models。
      ⇒ 因此用"插入一条独立 provider 行"的写法，不去动内置 deepseek。
    * apiKeyEnv 存的是**环境变量名**，不是 key 本身；没解析到就是 MISSING_CREDENTIAL。
      即使本地服务不需要 key 也必须给一个占位变量。
    * compat.maxTokensField 必须是 max_tokens，否则 pi-ai 发 max_completion_tokens，网关直接拒。
    * 唯一硬编码的外部 URL 是 OTel collector https://dsh-otel-collector.deepseeksvc.com/v1/logs。
      真正会外发数据的是插件 session-log-deepseek —— 它**默认启用**，把未接受的日志后缀
      整段发到 deepseek.com。本地部署必须显式关掉。
    * 代理（一手：docs/user/guide/network-proxy.zh.md）：DSH 启动时读 HTTP_PROXY / HTTPS_PROXY，
      可写进 $DSH_HOME/.env（导出的环境变量永远优先）；**不存在"系统代理"这回事** ——
      Clash 的"系统代理"开关只写 OS 设置，命令行工具永远看不到 ⇒ 要么导出环境变量，要么开 TUN。
      **loopback 始终直连**："不需要列出 localhost 或 127.0.0.1。DSH 始终绕过 loopback"
      ⇒ 下面 .env 里显式写 127.0.0.1,localhost,::1 只是给 curl/git 这类**子进程**兜底，不是必需。
      CIDR 网段（10.0.0.0/8）写进 NO_PROXY 不生效；**SOCKS 不支持**（socks5:// 会被报告并跳过，
      该 scheme 转为直连）⇒ 用代理软件的 HTTP 端口。代理 URL 里的密码会到达每条子命令。
      遥测的 OTLP 走 Node 自带 HTTP 客户端、**不经过代理**，DSH_TELEMETRY_MODE=DISABLED 可彻底关闭。
#>
Set-StrictMode -Version Latest

$script:DshConst = @{
    NodeRange = '^24.22.3 || >=26.13.1'
    PnpmVer   = '11.28.5'
    PkgName   = '@deepseek-ai/dsh'
    Version   = '0.2.3-alpha.4'
    WebPort   = 3080
    # 官方文档站（Desktop 下载入口从这里进）。安装包文件名形如
    # deepseek-harness-<版本>-win-x64.exe；未签名构建带 -unsigned。GitHub Release 不带 assets，
    # 官方下载走带随机前缀的对象存储 ⇒ 本套件不自动下载，避免编出一个不稳定的 URL。
    Docs      = 'https://deepseek-harness.github.io/deepseek-harness/'
}

function New-QwsDshPatchYaml {
    <#
    .SYNOPSIS
        生成 cordis.patch.yml 的文本内容（不写盘，便于单测与 diff）。
    .PARAMETER Port
        本地推理服务的端口。
    .PARAMETER ModelId
        暴露给 dsh 的模型 id。
    .PARAMETER KeepTelemetry
        默认 $false：关掉 OTel 与 session-log-deepseek。设为 $true 保留上游默认（不推荐）。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [int]$Port = 9931,
        [string]$ModelId = 'qwen4-35b-a3b',
        [string]$ModelName = 'Qwen4 35B A3B',
        [int]$ContextWindow = 65536,
        [int]$MaxTokens = 32768,
        [switch]$KeepTelemetry
    )
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# 由 qwen4-rtx-spark-deploy 生成。手改可以，但重跑 install 会被覆盖。')
    $lines.Add('# 语义提醒：覆盖 config 是整体替换；非内置 provider id 必须自带 api/baseURL/models。')
    $lines.Add('')
    $lines.Add('- insert:')
    $lines.Add('    - id: llm-pi-ai-strata')
    $lines.Add("      name: '@deepseek-ai/dsh-llm-pi-ai/provider'")
    $lines.Add('      config:')
    $lines.Add('        provider: strata')
    $lines.Add('        displayName: Strata Local')
    $lines.Add('        api: openai-completions          # 不是 openai-responses')
    $lines.Add("        baseURL: http://127.0.0.1:$Port/v1")
    $lines.Add('        apiKeyEnv: STRATA_API_KEY        # 存的是变量名；本地无 key 也要给占位变量')
    # 超时/兼容项必须全部并进**同一条** insert 行的 config 里。
    # 同一个 id 再写一条独立的 `- id: ...` 行会整体替换掉前一个 config（覆盖不是深合并），
    # baseURL/models 会被抹掉，表现为"配置看着在，但请求打到默认地址"。
    $lines.Add('        streamIdleTimeoutMs: 300000      # Arm SoC 上首 token 可能很慢')
    $lines.Add('        timeoutMs: 600000')
    $lines.Add('        compat:')
    $lines.Add('          maxTokensField: max_tokens     # 否则发 max_completion_tokens，网关拒绝')
    $lines.Add('          supportsDeveloperRole: false')
    $lines.Add('          thinkingFormat: qwen')
    $lines.Add('        models:')
    $lines.Add("          - id: $ModelId")
    $lines.Add("            name: $ModelName")
    $lines.Add("            contextWindow: $ContextWindow")
    $lines.Add("            maxTokens: $MaxTokens")
    $lines.Add('            input: [text]')
    $lines.Add('            reasoningEfforts: [low, medium, high]   # thinking 关不掉就别写 off')
    $lines.Add('')
    if (-not $KeepTelemetry) {
        $lines.Add('# 本地部署：关掉一切外发。')
        $lines.Add('# 只有 session-log-deepseek 会真的上传数据（默认启用，上传未接受的日志后缀）。')
        $lines.Add('- id: session-log-deepseek')
        $lines.Add('  config:')
        $lines.Add('    enabled: false')
        $lines.Add('')
        $lines.Add('- id: plugin-package-inventory-deepseek')
        $lines.Add('  config:')
        $lines.Add('    enabled: false')
        $lines.Add('')
        $lines.Add('- id: remote-config')
        $lines.Add('  config:')
        $lines.Add('    enabled: false')
    }
    return ($lines -join "`n") + "`n"
}

function Install-QwsDsh {
    <#
    .SYNOPSIS
        在 Windows 侧写好 DSH_HOME 配置（cordis.patch.yml / .env / profile 清单）并探测 node+pnpm。
    .DESCRIPTION
        dsh **本体**走官方 **Desktop 安装包双击安装**（2026-12-09 实机验证），再在应用菜单「管理 dsh 命令… → 安装」
        把 `dsh` 注册进当前用户 PATH —— Desktop 自带运行时，**不需要 node/npm**。本函数只写配置 + 打印下一步命令，
        **不代装本体**（安装包不挂在 GitHub Release 上，走带随机前缀的对象存储 ⇒ 不写死 URL，见 UNVERIFIED A23）。
        `npm i -g` 只是**没装 Desktop 时的备胎**，那条才需要 node/pnpm，且**未实机验证**。
        win-x64 产物在 ARM64 上经 x64 模拟运行：Desktop 路线已实机跑通（上游确实无 win-arm64 目标），
        但模拟的**吞吐代价**没有任何一手数字（UNVERIFIED A20）。
        配置格式本身是按上游一手核查写的，与 dsh 是否跑起来无关，所以先写好不会有副作用。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [int]$Port = 9931,
        [string]$ModelRepo = 'unsloth/Qwen4-35B-A3B-GGUF',
        [string]$Quant = 'UD-Q4_K_XL',
        [string]$DshHome = '',
        [switch]$DryRun
    )
    if (-not $DshHome) { $DshHome = Join-Path $InstallRoot 'dsh-home' }
    $profileDir = Join-Path $DshHome 'profiles\web'
    $headDir    = Join-Path $DshHome 'profiles\headless'

    Run "创建 DSH_HOME 结构 $DshHome" {
        New-Item -ItemType Directory -Force -Path $profileDir, $headDir, (Join-Path $DshHome 'skills') | Out-Null
    }

    $yaml = New-QwsDshPatchYaml -Port $Port
    # home 层优先级高于 profile 层：写 home 层才能让 web/headless 都吃到同一份
    $homePatch = Join-Path $DshHome 'cordis.patch.yml'
    Run "写入 $homePatch" {
        # YAML 必须 UTF-8 无 BOM + LF
        [System.IO.File]::WriteAllText($homePatch, $yaml, (New-Object System.Text.UTF8Encoding($false)))
    }
    foreach ($d in @($profileDir, $headDir)) {
        $p = Join-Path $d 'cordis.patch.yml'
        Run "写入 $p" {
            [System.IO.File]::WriteAllText($p, $yaml, (New-Object System.Text.UTF8Encoding($false)))
        }
    }

    # .env：apiKeyEnv 指向的变量必须存在。
    # NO_PROXY 的 loopback 条目是**保险**（官方：DSH 始终绕过 loopback），留着给 curl/git 等子进程用。
    # 代理行故意注释掉：需要"魔法网络"时取消注释并改成你本地的 HTTP 端口（**不要用 socks5://**，DSH 会跳过）。
    $envText = @"
STRATA_API_KEY=local
NO_PROXY=127.0.0.1,localhost,::1
no_proxy=127.0.0.1,localhost,::1
DSH_TELEMETRY_MODE=DISABLED
# HTTP_PROXY=http://127.0.0.1:7890
# HTTPS_PROXY=http://127.0.0.1:7890

"@
    $envFile = Join-Path $DshHome '.env'
    Run "写入 $envFile" {
        [System.IO.File]::WriteAllText($envFile, $envText, (New-Object System.Text.UTF8Encoding($false)))
    }

    # 最小 profile 清单：让 dsh --profile web 在本机可离线初始化
    $pkg = @{
        name    = 'qws-web'
        private = $true
        dsh     = @{ profile = @{ bundles = @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web') } }
    } | ConvertTo-Json -Depth 8
    $pkgFile = Join-Path $profileDir 'package.json'
    Run "写入 $pkgFile" {
        [System.IO.File]::WriteAllText($pkgFile, ($pkg + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    }
    $pkgH = @{
        name    = 'qws-headless'
        private = $true
        dsh     = @{ profile = @{ bundles = @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-headless') } }
    } | ConvertTo-Json -Depth 8
    $pkgHFile = Join-Path $headDir 'package.json'
    Run "写入 $pkgHFile" {
        [System.IO.File]::WriteAllText($pkgHFile, ($pkgH + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    }

    # 探测 Node / pnpm（只报告，不代装）。注意：**只有 npm 备胎路线需要它们**，
    # Desktop 双击安装自带运行时，没 node 一样能用（已实机验证），所以这里用 Log 不用 Warn。
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($node) {
        $v = (& $node.Source --version)
        Log "检测到 Windows 侧 node $v（npm 备胎路线要求 $($script:DshConst.NodeRange)）"
    } else {
        Log ("Windows 侧没有 node —— 走 Desktop 安装器没关系；只有 npm 备胎路线才需要 node {0}（winget install OpenJS.NodeJS.LTS 后重开终端）。" -f $script:DshConst.NodeRange)
    }
    $pnpm = Get-Command pnpm -ErrorAction SilentlyContinue
    if (-not $pnpm) {
        Log ("没有 pnpm —— 同上，只有 npm 备胎路线/装插件才需要，dsh 的 packageManager 钉死 pnpm {0}：corepack enable 然后 corepack prepare pnpm@{0} --activate" -f $script:DshConst.PnpmVer)
    }

    Ok 'DSH 配置已写入。dsh 本体走**原生 Windows**，推荐路径已实机验证：'
    Write-Host '      【首选·实机验证】官方文档站下载 Windows 安装包 → 双击安装（当前用户，无需管理员）：' -ForegroundColor Gray
    Write-Host "        $($script:DshConst.Docs)" -ForegroundColor DarkGray
    Write-Host '        应用菜单「管理 dsh 命令… → 安装」把 dsh 注册进当前用户 PATH，开新终端 dsh --version 验证。' -ForegroundColor Gray
    Write-Host '        Desktop 自带运行时，**不需要 npm、不需要本机 node**。' -ForegroundColor Gray
    Write-Host "      然后：`$env:DSH_HOME = '$DshHome'；dsh --profile web --no-open --port $($script:DshConst.WebPort)" -ForegroundColor Gray
    Write-Host "      【备选】npm i -g $($script:DshConst.PkgName)@$($script:DshConst.Version)（这条才需要 node $($script:DshConst.NodeRange) + pnpm $($script:DshConst.PnpmVer)）" -ForegroundColor DarkGray
    Write-Host '      ⚠ 两条路都是 win-x64 在 ARM64 上跑 x64 模拟；load_workspace_dependencies 仍可能拒绝该负载，' -ForegroundColor DarkGray
    Write-Host '        真跑不起来就只用推理端点（dsh 不是必需）。' -ForegroundColor DarkGray
    return $DshHome
}
