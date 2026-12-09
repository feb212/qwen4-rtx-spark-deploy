# 故障排查（症状 → 原因 → 修法）

只收录**有出处的坑**（出处见 docs/SOURCES.md 对应条目）。按"症状"搜索即可。

## 1. 内存与分配

### 1.1 `allocation failed` / OOM，但任务管理器明明还有几十 GB 空闲
- **原因**：WDDM 下 GPU 可见内存骑在**页面文件**上，且 CUDA 分配消耗**系统 commit**
  （NVIDIA 论坛 t/389832、t/386453："CUDA allocations consume system commit even with
  96 GiB dedicated GPU memory"）。空闲 RAM ≠ 可用 commit。
- **修法**：页面文件 Initial 98304 / Max 131072 MiB + **重启**。`00-prep-windows.ps1 -Apply`
  会设置；`install.ps1` 会检查 Max ≥131072MiB，不达标直接拒绝安装。

### 1.2 `nvidia-smi` 说显存够用，llama.cpp/Strata 却说装不下（或反过来）
- **原因**：内存口径互相矛盾。NVML `nvmlDeviceGetMemoryInfo_v2` 只报 carve-out；
  `nvidia-smi` 也只报 carve-out 且在 Spark 上**虚报可用值**（llama.cpp #31670）；
  `cudaMemGetInfo` = dedicated+shared 之和的预算（比真实 carve-out 大得多）；
  Strata #4579 原话："Windows reports about 64 GiB of
  system RAM while CUDA reports about 110 GiB of VRAM"。
- **修法**：规划只认 `lib\Hardware.ps1` 的预算链（手动 `-GpuBudgetGb` > DXGI
  `DedicatedVideoMemory` > 官方钳位公式）。验收只认服务自己的健康端点。别看 nvidia-smi。

### 1.3 想显式选"fp8" KV 却报非法参数
- **原因**：llama.cpp 合法 KV 名只有 f32/f16/bf16/**f8_e4m3**/q8_0/q4_0/q4_1/iq4_nl/q5_0/q5_1，
  **"fp8" 不存在**。且 sm_120/121 上 NVFP4 KV 有静默损坏缺陷（jethac repro 仓库，未修）。
- **修法**：用套件默认 k8v4（K=q8_0/V=q4_0）或 `f8_e4m3`；永不手填 NVFP4/fp8。

## 2. 服务与计划任务

### 2.1 模型加载慢 28 倍（~35s → 821~841s，0.05 GiB/s）
- **原因**：Task Scheduler 跑加载时，若任务不是 **Priority=Normal + "Run with highest
  privileges"**，受限令牌会丢掉 `SeLockMemoryPrivilege`，锁页内存失效。
- **修法**：任务属性勾"使用最高权限运行"，常规里设"高于正常/正常"。套件 `services/`
  注册的材料已带上这两项，手建任务时最容易漏。

### 2.2 大页（large pages）开了没效果
- **原因**：`SeLockMemoryPrivilege`/大页授权靠 **secpol.msc**（或 `terminal\tools\windows\
  enable_large_pages.ps1`）授予后，**必须注销并重新登录**才进令牌；重启服务没用。
- **修法**：注销→重登，再验证加载速率回到 ~1.4–1.5 GiB/s 量级。

### 2.3 防火墙规则加了，局域网还是连不上 API
- **原因**：新建网络默认归类 **Public**，只放行 `Profile=Private` 的规则**静默不匹配**。
- **修法**：规则必须 `Profile=Any`（`00-prep-windows.ps1` 生成的规则即如此）。
  验证：`Get-NetFirewallRule -DisplayName '*qwen4*' | Get-NetFirewallProfile` 之类核对。

### 2.4 PowerShell 5.1 跑 install.ps1 报莫名其妙的语法/引号错
- **原因**：5.1 有引号处理 bug（社区确认），`install.ps1` 顶部是 `#Requires -Version 7.0`。
- **修法**：`winget install Microsoft.PowerShell` 后用 `pwsh -File install.ps1`。
  （`scripts\` 与 `tools\` 下的脚本在 5.1 下也能解析，本仓库对编码/语法做了双重约束，
  但**统一按 pwsh 7 出文档**，别混着测。）

### 2.5 服务跑一半消失 / 加载到一半停住 / 早上来就没了
- **原因**：机器睡了或进了休眠。35B 的权重加载要几十秒到几分钟，中途睡眠 = 前功尽弃；
  计划任务无人值守时"没人动键盘 → 待机 → 服务消失"尤其常见。
- **修法**：`pwsh -File scripts\00-prep-windows.ps1 -Apply`（第 2 步的"2b 防止休眠"会把接电时的
  待机/休眠/硬盘关闭全设成"从不"）。想连显示器一起不关：加 `-KeepMonitorOn`。
  排查谁在捣乱：`powercfg /requests`；核对设置：`powercfg /query SCHEME_CURRENT SUB_SLEEP`。
  另外**必须插着交流电** —— 端口指南明确 P0 只在 AC 下完全可用，靠电池会降频。

### 2.6 想"把显存调到 48GB"，或调完之后反而变慢
- **先看清现状**：`pwsh -File scripts\00-prep-windows.ps1` 第 8 步用 DXGI 打印
  `DedicatedVideoMemory` / `SharedSystemMemory` 的真实划分。别信 `nvidia-smi`（见 1.2）。
- **它不是运行时开关**：carve-out 只能重启进固件设置改（OEM 里命名各家不同）。
  NVIDIA 验证过的预设是 8/16/24/28/32/36/78/79GB，**64GB 机器的最高验证档是 36GB**；
  48GB 正好落在"允许、但不在验证预设列表里"的位置。
- **代价是真实的**：按官方共享段公式（post-carveout − 16GB，钳在 50%~80%）推算，
  carve-out 48GB 时 CPU-only 侧只剩约 **8GB**。engram mmap、page-in、OS 都靠这部分，
  调过头会变慢 —— 这不是猜测，是那条公式的直接后果。
- **调坏了怎么办**：进同一个固件页面改回调前的值。**动手前记录原值是前置动作**，
  不同 OEM/批次的可选值与默认值都可能不同（现场核对项）。

## 3. Strata（原生 Windows x64 底座）专属

### 3.1 `strata launch` 退出码 0，但模型根本没在跑
- **原因**：launch 可能**只完成了下载**就退出 0。退出码不是就绪信号。
- **修法**：唯一就绪判据是 `curl.exe -s -m 5 http://127.0.0.1:8080/health` 里
  **`"loaded": true`**（PowerShell 里必须写 `curl.exe`，裸 `curl` 是 `Invoke-WebRequest` 的别名），
  或直接 `pwsh -File scripts\07-healthcheck.ps1 -Strata`。套件与 healthcheck 脚本都按此把关。
  另记：**exit 7** = `--yes` 无法停掉运行中的模型；**exit 8** = `--start-again` 失败。

### 3.2 加了个旗标，Strata 直接 exit 2
- **原因**：`STRATA_SERVE_FLAGS` 是白名单制，白名单外旗标 → **exit 2**。白名单内容本身
  没有可靠一手清单（UNVERIFIED B12），所以套件从不设置它。
- **修法**：只用 `strata launch` 文档化旗标 + `--set key=value`；改完用
  `strata launch ... --plan --output json` 验证旗标真的进了计划。

### 3.3 旗标接受了但像没生效（`--threads`、`--no-mmap`、`--kv-init` 等）
- **原因**：strata-q4-lite 下这些是**accepted-but-ignored 的 no-op**：
  `--threads --no-mmap --ple-ram --spec-min-p --kv-init --conversation-cache-mib
  --draft-mtp-spec --logits-rows`。另外 `--n-gpu-layers/-ngl --override-tensor/-ot
  --flash-attn --tensor-parallel` 根本不是 Strata 旗标（llama.cpp 习惯带过来的）。
- **修法**：从命令里删掉它们，别指望其生效；需要线程/内存控制走 `--set` 通道并 `--plan` 验证。

### 3.4 中文用户名/路径下启动即败（PLE DirectFile error 3 / exit 1）
- **原因**：Strata #8132 —— 非 ASCII `--data-dir` 触发。
- **修法**：显式指一个纯 ASCII 目录，如 `--data-dir D:\strata-data`（套件默认已是）。

### 3.5 prefill 在 3.3 万 token 附近卡死
- **原因**：Strata #5678（open，sm_121）：刚过 32,768 块时 prefill 卡住在 33,372/33,379。
- **修法**：保持套件默认 `--set prefill=4096`；不要学别的机器抄 `--prefill 8192`
  （那个值还会改变长 prompt 的回答）。

### 3.6 MTP 开着但草稿毫无收益 / 输出变复读
- **原因**：Strata #3354（PolyStrata）：MTP on + **未显式传采样参数** ⇒ 服务端按 greedy 跑，
  草稿白白发射。
- **修法**：永远显式传模型卡采样（thinking：temp 1.0/top_p 0.95/top_k 20/min_p 0；
  非 thinking：0.7/0.8/20/0/presence 1.5 + `--chat-template-kwargs '{"enable_thinking": false}'`）。
  套件生成配置时已内置。

### 3.7 Q8 大 ctx 加载 ~96s prefill 后 OOM（`the token id buffer (out of memory)`）
- **原因**：Strata #8663：UD-Q8_K_XL@256K 被放进了 **Shared** 内存段。这不是你能指定的 ——
  NVIDIA 端口指南原话 *"Allocation placement is non-configurable"*，由驱动决定落 dedicated 还是 shared。
- **修法**：用套件默认档位 UD-Q4_K_XL / ctx 65536；要 Q8 或 256K ctx，改用 llama.cpp 备胎路线并自己承担风险。
  先核对真实 carve-out（`pwsh -File scripts\00-prep-windows.ps1` 第 8 节会打印 DXGI 读数）。

### 3.8 用 Control UI 改 Q8 PLE 后起不来
- **原因**：Strata #8196：Control 会重规划 Q8 PLE 并失败。
- **修法**：用 CLI `strata launch` 参数化起服务，别在 Control 里改档位。

### 3.9 官方那条 `install.ps1` 在 Spark 上直接报"不支持的架构"
- **原因**：上游社区安装脚本 L103–106 有架构闸门，非 AMD64 一律拒绝（这是它的**设计**，不是坏了）。
- **修法**：不要用上游社区脚本。用本仓库的 PowerShell 入口下载并校验 Strata 官方 setup：
  `pwsh -File install.ps1 -Stage engine`。默认进入已实机验证的交互式当前用户安装，不需要管理员权限。
  `-SilentInstaller` 会传 NSIS `/S`：Strata v0.2.29 官方 Tauri 配置/模板确认它是 NSIS/currentUser，
  且 NSIS 官方文档定义 `/S` 为静默安装；但这只是格式/构建源码证据，**没有对发布 setup.exe 实际执行过安装**。
  可先 `pwsh -File install.ps1 -Stage engine -SilentInstaller -DryRun` 看计划；需要运行时静默行为时自行选择，
  出问题去掉 `-SilentInstaller` 走 GUI。静默不会提权，也不会绕过组织策略。
  安装器不含推理引擎：首次下载需打开 Strata app；离线可用 `-PrefetchEngine` 校验 tar，再由 app 手动导入。
  完成后再运行 `pwsh -File install.ps1 -Stage all` 下载模型并部署服务。

### 3.10 Strata 是 x64 版，会不会慢得没法用？
- **原因**：x64 二进制在 ARM64 上由 Prism 翻译，**只有 CPU 指令走模拟，GPU 代码原生执行**
  （NVIDIA 端口指南 umacuda 一节）。
- **修法**：推理主要吃 GPU，实测能正常部署（用户实机验证）。但**模拟开销没有一手数字**，
  所以别拿别人的 tok/s 当基线：`pwsh -File scripts\06-bench.ps1` 测你自己的数，
  要对比就把 llama.cpp（原生 arm64）备胎跑同一 prompt 对照。

## 4. llama.cpp（原生 Windows）专属

### 4.1 红色报错 `failed to initialize the context: dflash requires ctx_other to be set`
- **原因**：**良性文本**。是 llama.cpp 的内存拟合探针（随后会打印
  `failed to measure the memory of the extra model, fitting without it`），**不是故障**。
- **修法**：什么都不做。判断服务好坏只看 `/v1/models` 与补全请求，不看红字。

### 4.2 解压后 exe 起不来 / 找不到 DLL
- **原因**：官方发布是**双 zip**（`llama-b11901-bin-win-cuda-13.4-arm64.zip` +
  `cudart-llama-bin-win-cuda-13.4-arm64.zip`），第二个装 CUDA 运行时 DLL。
- **修法**：**两个 zip 解压进同一目录**，CUDA DLL 必须与 exe 同目录。

### 4.3 `--lazy-mode on` 报错
- **原因**：llama.cpp 要求 `--lazy-mode on` 必须配 `--load-mode mmap`。
- **修法**：成对使用（engram 落盘的标准组合就是 `--load-mode mmap --lazy-mode on`）。

### 4.4 `nvidia-smi` 显示的可用显存比真实 carve-out 乐观
- **原因**：llama.cpp #31670（WSL2 场景下发现的驱动虚报）；且 `cudaMemGetInfo` 报的是
  dedicated+shared 之和，比 carve-out 大得多。
- **修法**：见 1.2；一切以真实分配结果为准，规划用 `lib\Hardware.ps1` 的 DXGI 读数。

## 5. 下载与模型

### 5.1 下载把整仓 62GB+ 都拉下来了
- **原因**：`--all`。UD-Q8_K_XL 整仓 62.3GB + engram 21.8GB，64GB 机器必爆。
- **修法**：用 `lib\Model.ps1`（即 `install.ps1 -Stage model`）的精确 `--include` 分片路径；
  永远不要手敲 `--all`。

### 5.2 HF 下载卡在 xet 通道 / 反复断
- **原因**：无以太网口 + Wi-Fi 7 环境下的传输通道问题；xet 后端在弱网下更难恢复。
- **修法**：保持 `HF_HUB_DISABLE_XET=1`（套件默认）；重跑下载脚本续传。

### 5.3 Strata 装好了，但引擎/权重**一直下载不完**（最常见）
- **原因**：**这一步需要代理**。2026-12-09 实机结论：双击装完 setup.exe 后，引擎是**由 Strata app
  自己提示下载**的，用户原话"**需要魔法网络**"。代理没配对，表现就是"卡在下载"，很容易被误判成"装不上"。
- **修法**：按 DSH 官方 `network-proxy.zh.md` 的口径，**"系统代理"对命令行工具不存在**——
  Clash/v2rayN 的"系统代理"开关只写 Windows 那套设置，curl/pip/DSH 全都读不到。两条可选路：
  1. 导出变量（用**HTTP** 端口，**不要用 `socks5://`**，DSH 不支持 SOCKS，会静默转直连）：
     `$env:HTTPS_PROXY='http://127.0.0.1:7890'; $env:HTTP_PROXY='http://127.0.0.1:7890'`；
  2. 或者开客户端的 **TUN / 虚拟网卡模式**（对所有程序生效，最省事）。
- **离线兜底**：`pwsh -File install.ps1 -Stage engine -PrefetchEngine` 由套件代下引擎 tar 并校验
  sha256（`565f9ef0…79b186`）到 `downloads\`，再在 app 里点 **"I already have the file"** 指过去。
- **别做的事**：不要手改 `components\` 目录去"塞"引擎 —— Strata 用 `manifest_sha256` 自己记账，硬塞会打乱版本管理。

## 6. 微调（实验性，在另一台 Linux 机器上）

> `10-finetune.sh` / `11-export-gguf.sh` 是**实验性**路径：原生 Windows-on-Arm 的 PyTorch+CUDA
> 不可用（pytorch #190448 等四个 issue），所以训练必须在**任意一台 Linux 机器/容器**上做，
> 产出的 GGUF 再拷回本机用 Strata 部署。**不要**在本机 WSL2 里跑 —— WSL2 路线已整体剔除。

### 6.1 训练第一步 RSS 疯涨 / OOM
- **原因**：engram 被拉进内存（默认不是磁盘）。
- **修法**：`UNSLOTH_FROZEN_TABLE=disk` + `UNSLOTH_FROZEN_TABLE_PROVENANCE=strict`；
  数据集预处理 fork-OOM 时加 `UNSLOTH_DATASET_NUM_PROC=1`（#17701）。套件的
  `10-finetune.sh` 已注入；且 profile 带 step-1 RSS 增长即中止的 fail-fast。

### 6.2 改了 `PYTORCH_CUDA_ALLOC_CONF=...garbage_collection_threshold...` 后整台机器失联
- **原因**：PyTorch #201023 —— 集成 GPU 上该阈值是 no-op 且可冻机。
- **修法**：只用 `PYTORCH_CUDA_ALLOC_CONF=per_process_memory_fraction:0.75`（套件默认）。

### 6.3 注意力比预期慢
- **原因**：PyTorch #181379 —— sm_120 cuDNN SDPA 限 head_dim≤128，Qwen4 是 256，静默回退 eager。
- **修法**：无解，属已知上游缺陷（UNVERIFIED B17）；规划训练时长时按 eager 算。

## 7. DSH 客户端

### 7.1 DSH 请求被服务端 400 拒绝
- **原因**：默认发 `max_completion_tokens`，本地 llama.cpp/Strata 端点只认 `max_tokens`。
- **修法**：`compat.maxTokensField: max_tokens`（套件生成的 cordis.patch.yml 已设）。
  注意 profile 覆盖是**整份替换**不是深合并，手改时整份带上必需键。

### 7.2 本地 API 调用走了代理 / 超时
- **原因**：全局 `HTTP(S)_PROXY` 把子进程的请求也带走了；另外 DSH 的 `NO_PROXY` **不支持 CIDR**
  （写 `10.0.0.0/8` 不生效）与 **SOCKS**。
- **修法**：官方口径是 **"不需要列出 `localhost` 或 `127.0.0.1`。DSH 始终绕过 loopback"** ⇒ 对 DSH 本身
  这不是必需项；本套件仍写 `NO_PROXY=127.0.0.1,localhost,::1`，只为给 curl/git 这类**子进程**兜底，
  写错也不会让 DSH 变慢。真要按域名放行，用裸域名或 `*.example.com`。
  另注意**代理 URL 里的密码会到达每条子命令** ⇒ 用本地无凭据入口，别用带账号的企业代理。
- **自检**（官方方法）：`dsh --profile headless "fetch https://example.com and tell me the page title"`；
  再 `dsh --dump-config` 复核解析到的地址。

### 7.3 担心日志外传
- **原因**：DSH 的 `session-log-deepseek` 插件**默认开启**，把日志后缀上传到 deepseek.com；
  另有 OTel collector（dsh-otel-collector.deepseeksvc.com/v1/logs）。
- **修法**：用套件生成的配置（显式关 session-log-deepseek、plugin-package-inventory-deepseek、
  remote-config），并用 `dsh --dump-config` 复核。注意**遥测不走代理**（直连），所以在断外网的机器上
  它只会一直失败；想彻底关掉就 `DSH_TELEMETRY_MODE=DISABLED`（套件已写进 `$DSH_HOME\.env`）。

### 7.4 安装 Desktop 后终端里 `dsh` 不是内部或外部命令
- **原因**：Desktop 是 Electron 壳，**安装应用不等于把 `dsh` 命令注册进 PATH**；注册动作在应用菜单里。
- **修法**（2026-12-09 实机验证的顺序）：
  1. 从官方文档站进入下载页取得 Windows 安装包并交互式安装：
     `https://deepseek-harness.github.io/deepseek-harness/`。GitHub Release 不提供安装包 assets，
     对象存储 URL 不固定；本仓库不编造下载直链。
  2. 打开 Desktop → 应用菜单「**管理 dsh 命令… → 安装**」（在「检查更新…」下方；同处还有「修复」）；
  3. **关掉终端、重开一个新终端**（PATH 注册在当前用户环境，旧终端读不到）；
  4. `dsh --version` 有输出即成功；然后 `dsh --profile web --no-open --port 3080`。
  官方原话：*"命令复用 Desktop 已安装的运行时和普通 dsh CLI，**Desktop 应用关闭后也可以使用**"* ⇒
  **不需要装 node/npm**。Windows 是把命令注册到**当前用户 PATH**，所以换用户登录会敲不到。
  运行本仓库生成的配置时，还要把 `DSH_HOME` 指向脚本输出的配置目录；默认安装根目录可用：
  `$env:DSH_HOME = Join-Path $env:LOCALAPPDATA 'qwen4-rtx-spark\dsh-home'`。
  本仓库的 `install.ps1` 只生成 DSH 配置，不安装 Desktop；官方资料提到静默更新，但**没有确认首次安装的静默参数**，
  因此不要猜 `/S`，也不要把 DSH Desktop 当成无人值守步骤。安装面向当前用户，不会自动提权。
- **仍找不到**：检查 `%APPDATA%\@deepseek-ai\dsh-desktop` 是否存在，并在「管理 dsh 命令…」里点「修复」；
  解压类失败看 `%LOCALAPPDATA%\@deepseek-aidsh-desktop-updater\installer-logs\extract-failure-*.log`。
- **备胎**（没装 Desktop 时才用，需 node `^24.22.3 || >=26.13.1`，**未实机验证**）：
  `npm i -g @deepseek-ai/dsh@0.2.3-alpha.4`。
- **下载入口**：官方 `dsh-v*` 的 **GitHub Release 不带 assets**（实测 `assets: 0`），安装包走带随机前缀的
  对象存储 ⇒ 从**文档站** `https://deepseek-harness.github.io/deepseek-harness/` 点进去下，别信搜索引擎
  给出的固定直链（本套件也因此不写死 URL，见 UNVERIFIED A23）。

## 8. 还是不行？

按顺序贴出：`pwsh -File tools\selftest.ps1` 输出、`strata launch ... --plan --output json`
（底座是 Strata 时）、服务 `/health` 或 `/v1/models` 响应、以及你对照本文哪一节失败。
不要先调 batch/ctx 碰运气——先确认页面文件、DXGI 预算读数和就绪判据这三个基本盘。
