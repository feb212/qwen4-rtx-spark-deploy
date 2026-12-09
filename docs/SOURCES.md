# 出处清单

规则：**只列在调研输入（官方文档、代码注释、调研存档）里真实出现过的标识符**。
没有 URL 的就只写仓库 + 编号，不编造链接。"证明了什么"一栏只写该来源直接支撑的结论，
不外推。RTX Spark 与 DGX Spark 的条目物理隔离，DGX 条目带标签。

## A. RTX Spark（N1X）硬件

| 来源 | 证明了什么 |
|---|---|
| NVIDIA RTX Spark / N1X 官方端口指南（porting guide） | N1X = Grace CPU + Blackwell iGPU；256-bit LPDDR5X-9400、标称 ~300 GB/s；"Windows 11 on Arm64 only / Linux workloads require WSL2"（只约束 Linux 程序，推理不需要 Linux）；TDP 45–80W 笔记本 / 140W 桌面；设备 ID 0x2E03/0x2E13/0x2E06 与 CUDA 核数；CDMM 默认开 |
| 同上 *Managing Unified Memory Architecture*（`.../porting-guide/latest/uma/index.html`） | 三个逻辑区域：dedicated carve-out / shared system memory / CPU-only memory；*"The nominal shared system memory size is the post-carveout capacity minus 16 GB. That value is clamped to a minimum of 50% and a maximum of 80% of the post-carveout capacity."*；官方验证预设 **8/16/24/28/32/36/78/79 GB**（128GB 机默认 62.5，64GB 机最高 36）；"carve-out is not a configurable setting at runtime"，改它要重启进固件设置 |
| 同上 *UMAs and CUDA Applications*（`.../uma/umacuda.html`） | x64 模拟只翻译 CPU 指令，**GPU 代码原生执行**；*"Allocation placement is non-configurable — the driver determines whether memory resides in the dedicated or shared segment"*；`cudaMemGetInfo` = dedicated+shared 之和的预算、`nvmlDeviceGetMemoryInfo_v2` = 只有 carve-out、DXGI `DedicatedVideoMemory`/`SharedSystemMemory` = 真实物理划分；建议避开 `cudaMallocManaged` |
| 同上 *Power Management*（`.../porting-guide/latest/power/index.html`） | *"Performance Mode is recommended for achieving the highest AI inference throughput"*，Balanced 可接受，Quiet 留给功耗敏感场景；*"The P0 state is fully available only when the system is operating on AC power"*（靠电池 CPU/GPU 降频）；x86_64 on ARM64 有指令模拟开销 |
| DGX Spark 用户指南 *UEFI Settings*（`docs.nvidia.com/dgx/dgx-spark-user-guide/uefi-settings.html`） | **DGX Spark** 唯一有文档的内存相关项是 *Display Reserved Memory*（Advanced → Advanced Menu，Auto/0.5/1/2/4GB，headless 建议 Auto=0.5GB）。⚠ **DGX Spark ≠ RTX Spark**，且这里**没有** 48GB 显存 carve-out 这一项 —— 该值属 OEM 固件能力（UNVERIFIED C14） |
| CUDA GPUs（计算能力表） | sm_121 = 计算能力 12.1 |
| CUDA Toolkit 13.4 Release Notes | **13.4 是首个 Windows-on-Arm 版本**（2026-09-09；当前 13.4.2/13.4.3 GA） |
| NVIDIA 论坛帖 t/389832、t/386453 | 页面文件 Initial 98304 / Max 131072 MiB + 重启是社区验证解；"CUDA allocations consume system commit even with 96 GiB dedicated GPU memory" |
| 调研存档实测（会话 checkpoint） | CPU STREAM Triad 122.1 GB/s / 延迟 251ns；E 核先枚举交错、掩码 E=0x07C1F P=0xF83E0；128GB 机默认固件保留 ~62.5GB（OEM 可调至 96GB）；NVMe 裸盘 14.1GB/s / 1.67M IOPS，BitLocker(XTS-AES-128) 下 4K 随机 ~300K IOPS；21.1GB 模型冷读 8.77s / 热读 4.47s；ASUS "Standard"=45W、Performance 下 matmul 54.7→66.4 TFLOPS；OpenBLAS 压测 95°C/3× 功耗 shutdown 事故；MediaTek MT7925 Wi-Fi 7 ~2.2Gbit/s、无以太网；编译旗标 `/arch:armv8.3 /feature:rcpc`、`-mcpu=cortex-x925+crypto(+dotprod)` |
| worksonwoa.com | Arm64 Windows 软件兼容性查询入口 |

## B. llama.cpp（默认底座）

| 来源 | 证明了什么 |
|---|---|
| NVIDIA/local-ai-inference-recipes（llama.cpp 35B-A3B 配方；仓库自带 "AI-assisted, verify yourself" 免责声明） | pin **b11901（min b11370）**；驱动 **620.91** 实测（时间线 616.00→617.42→620.91→621.14）；min_vidmem_gb=34；端口 9931；batch/ubatch 4096、ctx 262144、parallel 1、-ngl 999；`--spec-type draft-mtp` n=3（unsloth 侧推荐 2）；采样参数（thinking：temp 1.0/top_p 0.95/top_k 20/min_p 0；非 thinking：0.7/0.80/20/0/presence 1.5 + `--chat-template-kwargs '{"enable_thinking": false}'`；≤~3bit 加 min_p 0.01 + presence 1.5）；`--jinja` 必带；Qwen3.6-35B-A3B IQ4_XS MTP n=3 = **36.58 tok/s，128GB N1X**，峰值 78GB（2026-10-27） |
| llama.cpp 发布页（b11901） | 双 zip `llama-b11901-bin-win-cuda-13.4-arm64.zip` + `cudart-llama-bin-win-cuda-13.4-arm64.zip`，CUDA DLL 必须与 exe 同目录（两 zip 解压进同一文件夹） |
| ggml-org/llama.cpp #31670 | （WSL2 场景的历史问题）`nvidia-smi` 在 Spark 上把可用显存报错偏高 ⇒ 规划/验收一律不看 `nvidia-smi` |
| ggml-org/llama.cpp #33626 | Qwen4（qwen4_moe）推理支持已进 llama.cpp |
| llama.cpp 源码 `conversion/qwen.py` | 无 Qwen4 转换类 ⇒ **没有 GGUF-LoRA 合并导出路线** |
| llama.cpp KV 类型枚举（源码/文档） | 合法名只有 f32/f16/bf16/f8_e4m3/q8_0/q4_0/q4_1/iq4_nl/q5_0/q5_1；"fp8" 非法；k8v4 = K q8_0 / V q4_0 |
| `lib\Server.ps1` 注释（对官方行为的实录） | `dflash requires ctx_other to be set` 等红色文本是内存拟合探针，非故障；`--lazy-mode on` 必须配 `--load-mode mmap` |

## C. Strata（原生 Windows x64 路线）

| 来源 | 证明了什么 |
|---|---|
| Strata 签名 feed `latest.json`（v0.2.29） | `platforms` 表只有三个键：**`windows-x86_64` / `linux-x86_64` / `darwin-aarch64`** ⇒ Windows x64 是**一等平台**，ARM64 机器靠 x64 模拟运行；`Strata-0.2.29-windows-x64-setup.exe` 104,398,241 B、sha256 `ee51b93d…c72d29`；`strata-control-0.1.78-windows-x86_64.zip` 63,667,055 B |
| Strata v0.2.29 官方 [Tauri 配置](https://github.com/Niko1221/Strata/blob/v0.2.29/app/desktop/src-tauri/tauri.conf.json) 与 [NSIS 模板](https://github.com/Niko1221/Strata/blob/v0.2.29/app/desktop/src-tauri/nsis/installer.nsi) | Windows bundle targets 包含 `nsis`；NSIS 配置使用自定义模板且 `installMode: currentUser`。这是发布构建的格式/源码证据，不是对 release EXE 执行静默安装的证明 |
| [Tauri Windows installer 文档](https://v2.tauri.app/distribute/windows-installer/) 与 [NSIS 命令行文档](https://nsis.sourceforge.io/Docs/Chapter3.html) | Tauri 文档说明 `-setup.exe` 安装器使用 NSIS；NSIS Installer Usage 明确 `/S` runs the installer silently。仅支持“该格式有此开关”，不外推为 Strata 0.2.29 发布包实测支持 |
| `strata-engine-0.1.73-windows-x86_64-cuda-cuda13.tar.gz` 的 manifest | 513,439,435 B、sha256 `565f9ef0…79b186`；`min_driver` nvidia **580.65**；`archs` = `sm_75 sm_86 sm_89 sm_120 compute_120` —— **没有 sm_121**，在 Spark 上靠 `compute_120` 的 PTX JIT |
| 官方 `INSTALL.md` | 原话 *"Windows: run `Strata-0.2.29-windows-x64-setup.exe`. It installs for your user and needs no administrator rights."*。交互式当前用户安装有用户实机验证；`/S` 仍属 package-level 未验证，见 UNVERIFIED A17 |
| 官方文档 CLI 表 / `--help` | **没有 `--port` 旗标**（不凭空传，默认 8080）；文档化旗标只有 `--family/--model/--plan/--output json/--yes/--no-tui/--status/--stop`；就绪唯一判据 `/health` 的 `"loaded": true`（**不看退出码**） |
| **同一份 feed 的 aarch64 缺席**（本次复核） | 全 feed 只有 `strata-control-0.1.77-linux-aarch64.tar.gz` 一个 aarch64 包，**没有任何 `strata-engine-*linux-aarch64`** ⇒ 经 WSL2 走 linux-aarch64 的路**没有引擎可用**：Terminal 装得上也起不了服务。这是 WSL2 路线被整体删除的直接依据（与用户"跑不通"的实测一致） |
| 上游社区 `install.ps1`（同一发布页） | L103–106 的架构闸门直接拒绝非 AMD64（`$env:PROCESSOR_ARCHITECTURE -ne 'AMD64'`）⇒ 在 ARM64 机器上**不能**用官方安装脚本，只能直接跑 setup.exe（用户实机验证：双击安装即可） |
| 用户实机验证（本仓库的决定性输入） | Strata 0.2.29 **x64 版**可安装在 RTX Spark 上，实测正常部署模型；Qwen4 跑在 `strata-engine-0.1.73-windows-x86_64-cuda-cuda13` 上 ⇒ 套件默认底座 = Strata 原生 Windows |
| Niko1221/Strata **#4579**（open） | "Windows reports about 64 GiB of system RAM while CUDA reports about 110 GiB of VRAM"（内存口径打架的一手证据）。⚠ 该 issue 关于"无原生 arm64 引擎"的结论仍成立，但**"所以 Windows 上跑不了"不成立** —— x64 版可用 |
| Niko1221/Strata **#7395**（open） | 官方口径 *"Via WSL2, Strata already runs ARM-native on this machine"*；v0.2.29 无 windows-arm64 资产。⚠ 这句"能跑"指的是 Terminal，与"引擎能起服务"是两件事（见上一行的 aarch64 缺席） |
| Niko1221/Strata **#8663** | （WSL 场景的历史数据）UD-Q8_K_XL@256K 被加载进 *Shared* 内存、~96s prefill OOM（`strata serve: prefill: the token id buffer (out of memory)`）⇒ 印证"共享段"是真会掉进去的坑；本套件的默认档位（UD-Q4_K_XL / ctx 65536）由此而来 |
| Niko1221/Strata **#8132** | 非 ASCII `--data-dir` 触发 PLE DirectFile error 3 / exit 1（中文用户名中招） |
| Niko1221/Strata **#8748** | `--model-path` 拒收 pin 死的 UD-Q4_K_XL，要改用 `strata downloads add` |
| Niko1221/Strata **#8220** | 启动器静默丢弃 `--parallel` / `--vram-reserve-mib`；不给 `--spec` 时 MTP 空转 |
| Niko1221/Strata **#8752** | 启动器丢 `--mtp-draft-vocab` |
| Niko1221/Strata **#8196** | Control 端对 Q8 PLE 重新规划并失败 |
| Niko1221/Strata **#5678**（open，sm_121） | prefill 在 33,372/33,379 token（刚过 32,768 块）卡死 ⇒ 预填充块取 4096 |
| Niko1221/Strata **#8373** | 524288 上下文处的假 OOD |
| Niko1221/Strata **#7714** | Windows 侧固定 29GiB pin 上限 |
| Niko1221/Strata **#8589** | Desktop Direct Chat 硬编码采样 0.6/0.95/40/1.05 ⇒ 客户端必须走 OpenAI 端点 |
| Niko1221/Strata **#3354**（PolyStrata） | MTP 开 + 不显式传采样参数 ⇒ 服务端 greedy、草稿白发射 ⇒ 永远显式传采样 |
| Strata 官方文档 / CLI `--help`（调研存档） | 引擎名 strata-q4-lite；默认端口 8080（OpenAI /v1、Anthropic /v1/messages 在根）；安装只需 curl/wget+tar+sha256sum、不写 $HOME 之外；就绪唯一判据 `/health` `"loaded": true`；`--yes` 不停运行中模型→exit 7、`--start-again` 失败→exit 8；`STRATA_SERVE_FLAGS` 白名单外→exit 2；no-op 旗标清单（--threads/--no-mmap/--ple-ram/--kv-init/…）；64GB 禁用 `--ple-io ram`/`--ple q8`/`--kv fp16`；QLoRA 侧 `--prefill 0 --kv int8 --mtp off`；无 `strata uninstall`、无 autostart；（Linux 侧另有 glibc ≥2.39 的门槛；Windows 侧的驱动门槛取 windows-x86_64 引擎 manifest 的 `min_driver` nvidia **580.65**）；launch plan（UD-Q4_K_XL/q4/65536/k8v4，即 *"This is what runs Unsloth's UD-Q4_K_XL on a 64 GB PC"* 那段） |
| zackyangzeqi-spec/strata-n1x-Zackyzq | 社区 N1X 移植 v0.2.8-n1x.1；作者自述 "clean-machine installation remain unverified"、未签名 |
| jethac/vllm-nvfp4-kv-consumer-blackwell-repro | sm_120/121 NVFP4 KV 静默损坏的无模型复现；修复未合并 |
| Monash-Neurology-AI-inference-lab/rtx-spark-fp8-kernel | sm_121 FP8 CUTLASS 空窗的社区 Triton 修复（Apache-2.0，`--undo` 回滚）；佐证 vLLM 回退 ChannelWiseTorchFP8ScaledMMLinearKernel 的代价 |
| devjeonghwan/vllm-for-rtx-spark | RTX Spark 上 NVMe 卸载 n-gram 嵌入表的先例（Qwen3.8-Flash-Next-FP4-Local） |

## D. DeepSeek Harness（DSH）

| 来源 | 证明了什么 |
|---|---|
| deepseek-ai/deepseek-harness | Node CLI `@deepseek-ai/dsh` 0.2.3-alpha.4；engines `^24.22.3 \|\| >=26.13.1`、pnpm 11.28.5 pin；六 profile（web/headless/acp/sdk/sdk-minimal/base）；无 `dsh tui`/doctor/models/ask/config 子命令（`--dump-config` 最接近）；`platforms.json` 无 win-arm64（⇒ 在 Spark 上只能走 x64 模拟版）；配置 `$DSH_HOME/cordis.patch.yml` home 层 > profile 层、**整份替换非深合并**；非内置 provider 必须带 api/baseURL/models；apiKeyEnv 存的是变量名；compat.maxTokensField 必须 `max_tokens`；api 用 openai-completions；OTel 上报 https://dsh-otel-collector.deepseeksvc.com/v1/logs；plugin session-log-deepseek 默认开、上传日志到 deepseek.com ⇒ 必须显式关（套件同时关 plugin-package-inventory-deepseek、remote-config） |
| deepseek-ai/deepseek-harness `docs/user/guide/network-proxy.zh.md`（一手） | DSH 启动时读 `HTTP_PROXY`/`HTTPS_PROXY`，可写 `$DSH_HOME/.env`（默认 `~/.dsh/.env`，导出变量优先）；**"系统代理"不存在**——三套互不相干的机制，Clash 的"系统代理"开关只写 OS 设置，**命令行工具永远看不到** ⇒ 导出变量或开 TUN；**"不需要列出 `localhost` 或 `127.0.0.1`。DSH 始终绕过 loopback"**（⇒ 本套件仍显式写，只为 curl/git 等子进程兜底，非必需）；**CIDR 不生效**；**不支持 SOCKS**（`socks5://` 被报告并跳过、该 scheme 转直连）⇒ 用代理的 HTTP 端口；`ALL_PROXY` 可兜底；TLS 拦截代理要 `NODE_EXTRA_CA_CERTS`；代理 URL 里的密码**会到达每条子命令**；遥测 OTLP **不走代理**（直连，禁网环境只会失败），`DSH_TELEMETRY_MODE=DISABLED` 可彻底关；验证法 `dsh --profile headless "fetch https://example.com …"` |
| deepseek-ai/deepseek-harness [Desktop README](https://github.com/deepseek-ai/deepseek-harness/blob/master/apps/desktop/README.zh.md) | **Windows 上装 dsh 的正路**：Desktop 是 Electron 壳，**自带运行时**；应用菜单「**管理 dsh 命令…**」（在「检查更新…」下方）提供安装/修复/移除，"命令复用 Desktop 已安装的运行时和普通 dsh CLI，**Desktop 应用关闭后也可以使用**"；Windows 把命令注册到**当前用户 PATH**，安装后**开新终端** `dsh --version`；⇒ **npm 与本机 node 都不是必需**（npm 只是备胎）。另：Desktop 默认监听**系统分配端口**（不与 Web 的 3080 冲突，`webserver.config.port` patch 可改）；Windows 常驻托盘，关窗口只隐藏、任务继续；DevTools `Ctrl+Shift+I` |
| deepseek-ai/deepseek-harness `docs/user/guide/desktop-uninstall-cleanup.zh.md`（一手） | Windows 卸载走 设置→应用（或 控制面板→程序和功能）；先「管理 dsh 命令… → 移除」再卸载；数据目录 `%APPDATA%\@deepseek-ai\dsh-desktop`、更新缓存 `%LOCALAPPDATA%\@deepseek-aidsh-desktop-updater`、Harness 主目录 `~/.dsh`（设了 `DSH_HOME` 要单独查）；卸载程序保留 Harness 主目录 |
| deepseek-ai/deepseek-harness [Windows packaging README](https://github.com/deepseek-ai/deepseek-harness/blob/master/apps/desktop/packaging/README.zh.md) 与同仓库安装器页面文档 | Windows Desktop 使用自定义 NSIS 页面并按当前用户安装；官方资料提及静默更新路径，但没有文档化静默首次安装参数。**不要把格式或更新行为外推到 fresh install**；本仓库不传 `/S`，见 UNVERIFIED A24。解压失败日志写 `%LOCALAPPDATA%\@deepseek-aidsh-desktop-updater\installer-logs\extract-failure-*.log`；未签名构建命名 `deepseek-harness-<版本>-win-x64-unsigned.exe`（A23） |
| 同一仓库的 `dsh-v0.2.3-alpha.4` Release（本次实测 `gh api`） | **Release `assets: 0`** —— 安装包**不挂在 GitHub Release 上**（body 里也只有 compare 链接），打包文档说发布走对象存储、随机前缀降低可发现性 ⇒ 套件**不写死下载 URL**，只给文档站入口 `https://deepseek-harness.github.io/deepseek-harness/` |
| **用户实机验证（2026-12-09，RTX Spark 64GB）** | ① **DSH 可正常安装**：直接**下载 .exe 双击安装**（Desktop 路线，非 npm）；② Strata **x64 版正常安装**，引擎"装完之后按照 strata 提示下载"，且**需要魔法网络**（代理）；③ 模型跑通：`/health` 就绪，**UD-Q4_K_XL、256K 上下文、约 100 tok/s**——单次观测、未记录测量方法 ⇒ 只作量级参考，**不构成承诺**，正式数字请自跑 `scripts\06-bench.ps1`（详见 UNVERIFIED A20/A21/A23） |

## E. 模型权重与微调（Unsloth / Axolotl / TRL / PyTorch）

| 来源 | 证明了什么 |
|---|---|
| unsloth/Qwen4-35B-A3B-GGUF（官方 GGUF 仓库 + 文档，2026-12 更新） | 权重体积表（1bit 10–11 … 8bit 41GB，不含 engram）；engram 160,003,584×128≈20.48B、BF16 40.96GB、Q8_0 21.76/Q5_1 15.36/IQ4_NL 11.52GB；UD-Q8_K_XL 整仓 62.3GB + engram 21.8GB ⇒ 禁 `--all`；CI 断言 4bit/bs1/2048tok <40GB（**不含 engram**）；原话 **"there is no measured Qwen4 QLoRA minimum"**；RTX Spark **128GB** MTP 62.8→81.3 tok/s（UD-Q4_K_XL，greedy，thinking off）——128GB 机器，非本机期望 |
| Unsloth 微调脚本/文档（`mi.py`/`sui.py --qlora`；调研存档） | 64GB 唯一有依据组合：4bit + attention-only(q,k,v,o) + 短 ctx + engram 落盘（`UNSLOTH_FROZEN_TABLE=disk`、`PROVENANCE=strict`）；`UNSLOTH_DATASET_NUM_PROC=1`（fork-OOM 修复 PR #17701）；`trust_remote_code=True`（参考 tokenizer 依赖 tiktoken）；transformers>=5.26、trl>=0.20.0、bitsandbytes>=0.45.0 |
| Axolotl `examples/qwen4/`（PR #3965，2026-09-01 合并） | QLoRA 示例存在；实测口径 47GiB GPU + 41~45GB host ≈90GiB ⇒ 64GB 机器不可行；engram BF16 38.12GiB 与 unsloth 口径一致；40GB BF16 权重 + 38.1GiB engram ≈78GiB > 64GB ⇒ 全参微调不可行 |
| 上游 PR #17701 / #17827（存档编号） | #17701 = fork-OOM 修复（对应 `UNSLOTH_DATASET_NUM_PROC=1`）；#17827 = packing 支持（未合并 ⇒ 本套件 `packing False`）。两者的**仓库归属在调研存档中未标明**，见 UNVERIFIED A15 |
| TRL `SFTTrainer`（CI 用例，调研存档） | Qwen4 SFT 可行但断言 `.indexer.*` 冻结；FlashAttention 用例 xfail；**MTP 在所有框架均不可训练** |
| pytorch/pytorch **#178891**（2026-04-06 合并） | sm_121 aarch64 构建支持 |
| pytorch/pytorch **#181379** | sm_120 cuDNN SDPA 仅 head_dim≤128；Qwen4 head_dim=256 ⇒ 回退 eager |
| pytorch/pytorch **#201023** | 集成 GPU 上 `garbage_collection_threshold` 是 no-op，可冻机 ⇒ 改用 `PYTORCH_CUDA_ALLOC_CONF=per_process_memory_fraction:0.75` |
| pytorch/pytorch **#190448 / #208163 / #206222 / #206235 / #154260** | 原生 win-arm64 CUDA 不可用（CMake 硬编码 lib/x64；无 MSVC NEON ATen；无 CPU 量化引擎；PyPI 无 win-arm64 轮子）⇒ 训练只能在**另一台 Linux 机器/容器**上做（WSL2 已剔除），产物拷回本机部署 |
| pytorch/pytorch #204035 / #204021 | rowwise FP8 `_scaled_mm` 未对 sm_121a 构建 |
| pytorch/pytorch #203213 | cuDNN LSTM 在 sm_12x 慢 5–40× |

## F. 交叉参照（DGX Spark — 禁止套用）

| 来源 | 证明了什么 |
|---|---|
| `[DGX Spark，仅供参考，勿套用]` DGX 论坛帖 t/391368 | Qwen4 100.2 tok/s 是 **GB10** 的数字，只能说明模型本身能跑，不是 N1X 期望 |
| `[DGX Spark，仅供参考，勿套用]` DGX_SPARK_LINUX.md:78-80 | RAM 锁定 engram 导致 decode 1,252→39 tok/s、4K prompt 137→26 tok/s 的 **28~35× 回退机制**（本套件借用其"engram 别硬塞 RAM"的结论，**不引用其数字** 作本机预期） |
| `[DGX Spark，仅供参考，勿套用]` DGX Spark 官方规格 | GB10、~273 GB/s、ConnectX-7 200GbE、DGX OS、4 节点集群——用于展示两机差异 |
