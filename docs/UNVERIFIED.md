# 未核实清单（诚实文档）

三档：**A 未验证但低风险**（保守默认值，给验证命令）；**B 有已知缺陷/上游未修**（套件已绕开，
升级前重读）；**C 根本做不到 / 明确不承诺**（别再提需求，先自己验证）。
所有验证命令在 **RTX Spark 64GB / Windows 11 on Arm64** 上执行（标注"Linux 侧"的除外 ——
那属于实验性微调路径，在另一台 Linux 机器/容器上跑）。

## A. 未验证但低风险（保守默认，可自行验证）

| # | 项 | 现状与理由 | 核实方法 |
|---|---|---|---|
| A1 | batch 2048 / ubatch 512 | NVIDIA 配方示例命令行写 4096，但无一手来源说明该值对 64GB 是最优；套件取更小值，属保守推断 | 改 `config/profiles/*.json` 的 `BatchSize/UBatchSize` 后 `pwsh -File scripts\06-bench.ps1` 对比两档 |
| A2 | `umaReserveGb = 6.0` | Strata 官方判据是 pool−8.0；llama.cpp 侧 6.0 是套件的保守推断，无官方背书 | 观察是否 OOM/降速；`pwsh -File tools\verify-args.ps1` 看不同 reserve 下的选档变化 |
| A3 | CPU STREAM Triad 122.1 GB/s、延迟 251ns | 单次真机实测，非 NVIDIA 公布值；不同机器/电源档会漂移 | 复跑 STREAM（或厂商诊断）；先在 OEM 控制台把电源档固定，再对比 |
| A4 | BitLocker 下 4K 随机 ~300K IOPS（裸盘 1.67M） | 社区实测，单一样本 | `winsat disk -drive c` 或厂商工具对比开/关 BitLocker（**先备份、暂停保护再测，勿裸删**） |
| A5 | 亲和性掩码 E=`0x07C1F` / P=`0xF83E0` | 顶配 10P+10E 的实测值；5120 核 SKU（0x2E06）可能不同 | `pwsh -File tools\selftest.ps1` 打印 CPU 快照；用 Get-Process 亲和性 API 复核后覆盖 |
| A6 | KV 字节/token 表（k8v4 8160 / q4_0 5760 / fp8-int8 10560） | 由模型几何+KV 类型推导并被代码用作判据，未见 NVIDIA 同口径公布 | 用 `--ctx-size` 试装：若 llama.cpp 报 KV 分配失败说明估算偏小，回报 issue |
| A7 | engram PLE 用 IQ4_NL、engram mmap 落盘的档位选择 | unsloth 给了 Q8_0/Q5_1/IQ4_NL 三档体积，选 IQ4_NL 是容量推导结果，质量影响未做对照 | 同 prompt 集对比 IQ4_NL vs Q5_1 输出；`tools\selftest.ps1` 不覆盖此项 |
| A8 | Strata launch plan 的 `--set prefill=4096 / vram-reserve-mib=512 / resident-budget-gib=24` | 官方帖 *"This is what runs Unsloth's UD-Q4_K_XL on a 64 GB PC"* 的复述值，属**推导值**而非官方 pin；那段话的机器口径也未标明 | `strata launch ... --plan --output json` 打印引擎实际计划，逐键核对 |
| A9 | `STRATA_PLE_AUTO_MMAP=1 / STRATA_PLE_AUTO_RAM=0` 环境变量绕过 | Strata 文档对默认值自相矛盾（1 vs 0）；套件仅在需要时注入 | 同上 `--plan --output json` 看 PLE 落位是否 direct/mmap 符合预期 |
| A10 | `--effort off|low|high|xhigh`（Qwen4 默认 high）、preserve_thinking 默认 true | 来自 CLI help 字符串，未见独立行为验证 | `strata --help` / `--plan --output json` 对照 |
| A11 | DSH `streamIdleTimeoutMs=300000 / timeoutMs=600000` | 长 prefill 经验值，无上游依据 | 人为 `--ctx-size` 拉满跑长 prompt，观察是否被 300s 掐断 |
| A12 | 模型 21.1GB 冷读 8.77s / 热读 4.47s | 调研存档单机实测（且非 Qwen4） | 重启后首次服务启动，从引擎日志的 model load 计时对比冷/热两次 |
| A13 | `--moe-cache-mib` 数值收益 | 文档宣传 24GB 下 69-72→131-138 tok/s 来自**别的机器**；MiB 数无一手依据，套件仅在 profile 显式配置时才发 | 自行 A/B：profile 设值前后 `scripts\06-bench.ps1` |
| A14 | `STRATA_PIPED_CONCURRENT=1`（9-33→29-47 tok/s） | 数据来自别的机器/别的模型，不进默认配置 | 同上，自行 A/B 并记录 |
| A15 | 上游 PR #17827（packing）的仓库归属 | 存档只记了编号没记仓库；因此 `packing False` 保险起见 | `gh search prs 17827` 在 unsloth/axolotl 两仓库确认 |
| A16 | 固件 carve-out 在 64GB 机器上的默认值 | 128GB 机实测 ~62.5GB；64GB 无公布值，套件靠 DXGI 实读 | `(Get-CimInstance Win32_VideoController).AdapterRAM` 粗略 + 以 DXGI DedicatedVideoMemory 为准（selftest 打印） |
| A17 | `Strata-0.2.29-windows-x64-setup.exe /S` 静默安装 | Strata v0.2.29 官方 Tauri 配置声明 `nsis` + `installMode=currentUser`，并公开其 NSIS 安装器模板；Tauri 文档确认 `-setup.exe` 使用 NSIS，NSIS 官方命令行文档定义 `/S` 为静默安装。**证据层级：格式与构建源码支持；未对发布 EXE 实际执行安装**。交互式安装已由用户实机验证；脚本默认 GUI，`-SilentInstaller` 仅是可选尝试。当前用户安装不提权、不绕过组织策略 | `pwsh -File install.ps1 -Stage engine -SilentInstaller -DryRun` 只检查命令计划，不验证安装器行为。要验证实际行为，使用隔离 VM/一次性 Windows 用户和官方签名/哈希核对后的安装包；不要在日常环境中用安装/卸载试验 |
| A18 | setup.exe 装完后 `strata.exe` 的**绝对路径/文件名** | 套件按 `%LOCALAPPDATA%\Programs\Strata` 等候选探测（`Get-QwsStrataCli`），未实机确认（2026-12-09 实机装成功但**没回报路径**，探测逻辑仍未被证实命中） | `Get-Command strata`；没有就用 `install.ps1 -Stage engine -CliOverride 'C:\...\strata.exe'` 并回报真实路径 |
| A19 | setup.exe **是否自动下载引擎**（`strata-engine-...-windows-x86_64-cuda-cuda13`） | **已实机验证（2026-12-09）**：装完后**由 Strata app 提示下载**引擎即可跑通，用户原话"**需要魔法网络**"⇒ 下载走官方 CDN，网络受限环境必须挂代理（HTTP(S)_PROXY 或 TUN），否则卡在这一步 | 断代理复现一次失败，再用 `-PrefetchEngine` 离线代下 + app 的 "I already have the file" 走通 |
| A20 | x64 版在 ARM64 上的**吞吐代价** | 端口指南只说 x64 模拟有开销、GPU 代码原生执行，**官方没给数字**。目前唯一知道的 64GB + Strata-x64 数据是 **2026-12-09 用户实机单次回报：UD-Q4_K_XL / 256K ctx / 约 100 tok/s**——**单次观测、未记录 prompt 与预热方法、未上 MTP**，只能当"能跑到什么量级"的参考，不能当承诺，也不能与其他机器的数字混用 | `pwsh -File scripts\06-bench.ps1` 测自己的数（固定 prompt/rounds，才可与那 100 对照）；再用 llama.cpp（原生 arm64）备胎跑同 prompt 对照，回报差值 |
| A21 | DSH 在原生 Windows（win-x64 + Prism）上能否跑起来 | **已实机验证（2026-12-09）：可以**。走的是**官方 Desktop 安装包双击安装**这条路，**不是** npm；Desktop 自带运行时，应用菜单「管理 dsh 命令… → 安装」把 `dsh` 注册进当前用户 PATH。npm 备胎路线（需 node/pnpm）**仍未实机验证** | Desktop 路线：装完开**新终端** `dsh --version`，再 `dsh --profile web --no-open --port 3080`；npm 路线才需要 `npm i -g @deepseek-ai/dsh@0.2.3-alpha.4`。失败就把报错贴 issue（`load_workspace_dependencies` 那类坑优先） |
| A22 | 48GB carve-out 下的实际表现 | 官方验证预设不含 48；共享段/CPU-only 的 8GB/8GB 是按官方公式**推导**的 | 改完固件后跑 `pwsh -File scripts\00-prep-windows.ps1` 复核 DXGI 读数，再用 `scripts\06-bench.ps1` 对比 36GB 档；变慢就调回 |
| A23 | **DSH Desktop Windows 安装包的确切下载地址与文件名** | 官方 `dsh-v*` 的 **GitHub Release 不带任何 assets**（实测 `assets: 0`），下载走带随机前缀的对象存储 ⇒ URL 不稳定，本套件**不写死** URL，只给文档站入口。文件名按打包文档推为 `deepseek-harness-<版本>-win-x64.exe`（未签名版带 `-unsigned`），**签名发布版的真实文件名未实机核对** | 把你浏览器实际下载到的文件名与域名贴回来，补进 README/SOURCES；顺手核对 sha256 是否有官方公布 |
| A24 | DSH Desktop 首次安装是否支持静默参数 | 官方 Desktop 文档/打包资料确认 Windows 使用自定义 NSIS 页面并按当前用户安装，也描述了静默更新行为；**没有确认 fresh install 的静默开关或其行为**。因此本仓库不传 `/S`，不自动下载/运行 DSH 安装包；人工步骤仍是从官方页面取得安装包、交互式安装、在应用菜单注册 `dsh` 命令。不要把“静默更新”外推成“静默首次安装” | 等官方明确记录首次安装开关，或在一次性 VM/用户配置中按官方指引验证；不要对日常账户尝试未经确认的开关 |

## B. 有已知缺陷 / 上游未修（套件已绕开，升级前重读本节）

| # | 缺陷 | 影响与规避 | 核实方法 |
|---|---|---|---|
| B1 | Strata **#8663**（open）：UD-Q8_K_XL@256K 被放进 *Shared* 内存段，~96s prefill OOM（`the token id buffer (out of memory)`） | 默认档 **UD-Q4_K_XL / ctx 65536**；Q8 大 ctx 不承诺。放置由驱动决定，**不可配置**（端口指南 umacuda 原话），所以只能靠档位规避 | 本机 `strata launch --family qwen4-35b-a3b --model UD-Q8_K_XL` 后看 `/health` 与 DXGI 占用；成功与否只看 `/health` |
| B2 | Strata **#8132**：非 ASCII `--data-dir` → PLE DirectFile error 3 / exit 1 | 中文用户名/路径中招；套件强制 ASCII 数据目录 | 用户名为中文时显式 `--data-dir D:\strata-data` 即恢复 |
| B3 | Strata **#8748**：`--model-path` 拒收 pin 死的 UD-Q4_K_XL | 改用 `strata downloads add`；套件已走 downloads | `strata downloads add <repo/rev>` 成功、`--model-path` 报错即复现 |
| B4 | Strata **#8220 / #8752**：启动器静默丢 `--parallel`、`--vram-reserve-mib`、`--mtp-draft-vocab`；无 `--spec` 时 MTP 空转 | 关键参数改走 `--set` / 白名单内通道；就绪后核对实际计划 | `strata launch ... --plan --output json` 里查 parallel/vram-reserve 是否等于所传值 |
| B5 | Strata **#8196**：Control 端重规划 Q8 PLE 后失败 | 不在 Control 里改 Q8 PLE；用 CLI launch plan | 复现：Control UI 改 PLE Q8 → 失败；CLI 同参数 → 成功 |
| B6 | Strata **#5678**（open，sm_121）：prefill 在 33,372/33,379 token（刚过 32,768 块）卡死 | 预填充块固定 4096（`--set prefill=4096`） | 提交 >32K prompt 看是否卡 33K；卡则贴 issue |
| B7 | Strata **#8373**：524288 上下文假 OOD | max-ctx 场景警惕无端 OOD 报错；默认档不触发 | ctx 拉到 524288 提交正常 prompt 复测 |
| B8 | Strata **#7714**：Windows 侧固定 29GiB pin 上限 | 任何"把大表 pin 进内存"的想法在 Windows 侧都过不了这道墙；engram 走 mmap | 尝试 RAM 常驻 >29GiB 表 → 失败即证 |
| B9 | Strata **#8589**：Desktop Direct Chat 硬编码采样 0.6/0.95/40/1.05 | 客户端一律走 OpenAI 端点（DSH 已配 openai-completions） | Desktop 端发 thinking prompt 对比 OpenAI 端点输出，采样差异可见 |
| B10 | Strata **#3354**（PolyStrata）：MTP 开 + 不显式传采样 ⇒ 服务端 greedy、草稿白发射 | 套件永远显式传采样参数（模型卡 MODEL_CARD_SAMPLING["qwen4exp"]） | 删掉采样参数重跑，`/health`/日志里看采样配置是否变 greedy |
| B11 | Strata 白名单外旗标 **exit 2**；no-op 旗标（`--threads --no-mmap --ple-ram --spec-min-p --kv-init --conversation-cache-mib --draft-mtp-spec --logits-rows`）被**接受但忽略** | 套件只用白名单内旗标；no-op 清单贴在 TROUBLESHOOTING | `STRATA_SERVE_FLAGS="--threads 8"` 后看引擎日志里线程数是否变化（不变=no-op） |
| B12 | `STRATA_SERVE_FLAGS` 白名单**内容本身**未见可靠一手清单 | 套件从不设置该变量；需要时先 `--plan --output json` 验证旗标真的生效 | 同 B11 |
| B13 | llama.cpp **#31670**：Spark 上 `nvidia-smi` 虚报可用显存（该 issue 是 WSL2 场景报的） | 规划与验收都不看 `nvidia-smi`；看 `/health` 与引擎自己的分配日志，规划用 DXGI | 同 prompt 下对比 `nvidia-smi` 读数与 `/health`/实际分配结果 |
| B14 | NVFP4 KV 在 sm_120/121 静默损坏（`jethac/vllm-nvfp4-kv-consumer-blackwell-repro`，修复未合并） | KV 白名单不含 NVFP4；`Server.ps1` 把语义上的 fp8 请求映射为 `f8_e4m3` | 跑该 repro 仓库复现；或对比 NVFP4 KV vs f8_e4m3 KV 的输出质量 |
| B15 | sm_121 FP8：CUTLASS 不报 sm_121 ⇒ vLLM 静默回退 ChannelWiseTorchFP8ScaledMMLinearKernel | llama.cpp 路线不受影响；vLLM 试验用 `Monash-.../rtx-spark-fp8-kernel`（`--undo` 回滚）+ `VLLM_USE_BREAKABLE_CUDAGRAPH=0` `VLLM_RTX_FP8_FUSED=1` | vLLM 日志里 grep `ChannelWiseTorch` 即见回退 |
| B16 | PyTorch **#201023**：集成 GPU 上 `garbage_collection_threshold` 是 no-op，可**冻机** | 训练侧固定 `PYTORCH_CUDA_ALLOC_CONF=per_process_memory_fraction:0.75`；绝不用该阈值 | 在 Linux 训练机上改用 garbage_collection_threshold 跑训练观察是否失联（**有冻机风险，先存盘**） |
| B17 | PyTorch **#181379**：sm_120 cuDNN SDPA 限 head_dim≤128；Qwen4 head_dim=256 | 注意力静默回退 eager，速度受损但正确性无碍 | 训练日志 grep SDPA/eager 回退信息 |
| B18 | PyTorch #204035/#204021（rowwise FP8 `_scaled_mm` 无 sm_121a 构建）、#203213（cuDNN LSTM 慢 5–40×） | 不用 FP8 rowwise 训练路径；不碰 cuDNN LSTM | `torch._scaled_mm` rowwise 用例在机上直接报错即证 |
| B19 | PyTorch win-arm64：#190448（CMake lib/x64）、#208163/#206222（无 MSVC NEON ATen）、#206235（无 CPU 量化引擎）、#154260（无 PyPI 轮子） | 训练/微调**不在本机跑**：在任意一台 Linux 机器/容器上做，产物 GGUF 拷回本机部署（`scripts/10-finetune.sh`、`11-export-gguf.sh`，实验性） | 原生 Windows `pip install torch` + CUDA 尝试即碰壁 |
| B20 | bitsandbytes 版本：DGX 社区 pin 4.56.2 在本机不可用 | 要求 `bitsandbytes>=0.45.0`，以能在 sm_121 加载为准 | `python -c "import bitsandbytes as b; print(b.__version__)"` + 4bit 加载冒烟 |
| B21 | Strata 视觉旧版：strata-vision 0.1.59 过不了 qwen4 pre-tokenizer | 需 0.2.25+；套件默认 `--vision off` | `strata` 视觉请求返回 pre-tokenizer 错即旧版 |
| B22 | DSH 遥测与 session-log-deepseek **默认开启**（上传日志后缀到 deepseek.com；OTel → dsh-otel-collector.deepseeksvc.com） | 套件显式关闭 session-log-deepseek、plugin-package-inventory-deepseek、remote-config | `dsh --dump-config` 里确认三个开关为 off；抓包核对无外呼 |
| B23 | 无 `strata uninstall`、无 `strata service install`/autostart | 卸载=手删 `~/.strata` 与 `~/.local/{bin,share,state}/strata`；自启靠 Windows 侧计划任务 | `ls ~/.strata ~/.local/bin/strata` 核对删除完整性 |

## C. 根本做不到 / 明确不承诺（要翻案先拿证据）

| # | 不承诺项 | 依据 |
|---|---|---|
| C1 | **Strata 的原生 arm64 构建**（注意：这条**不再是**"原生 Windows 跑不了 Strata"） | ~~本表旧版本写的是"原生 Windows 上的 Strata 做不到，唯一正路 WSL2"~~ —— **已被实测推翻并改正**：`latest.json` 有 `windows-x86_64` 一等平台，用户实机在 Spark 上安装 x64 版并正常部署模型，故套件默认底座 = Strata 原生 Windows。仍然成立的部分：官方**没有** windows-arm64 资产（#4579/#7395 仍 open），所以跑的是 x64 版靠 Prism 模拟；社区原生移植未签名且自述 "clean-machine installation remain unverified" |
| C2 | **"64GB 上 QLoRA 至少需要 XX GB"这样的承诺** | Unsloth 官方原话：**"there is no measured Qwen4 QLoRA minimum"**。CI 只断言 4bit/bs1/2048tok <40GB 且**不含 engram**。套件按此下限 + engram 落盘做保守规划，失败时 fail-fast（step-1 RSS 增长即中止） |
| C3 | **全参数微调** | BF16 权重 40GB + engram 38.12GiB ≈ **78GiB > 64GB**（unsloth CI 与 Axolotl 口径一致）。数学上就装不下 |
| C4 | **Axolotl QLoRA 在本机** | 其示例口径 47GiB GPU + 41~45GB host ≈ **90GiB**。只能借鉴其配置，不能照跑 |
| C5 | **GGUF-LoRA（训练后直接导出 GGUF）** | llama.cpp `conversion/qwen.py` **没有 Qwen4 类**；llama.cpp 本身 inference-only（#33626 只给推理）。导出只能走 HF 权重 → `convert_hf_to_gguf.py --outtype q4_k` 全量重量化 |
| C6 | **MTP 可训练** | 所有已调研框架（Unsloth/Axolotl/TRL）均不支持 MTP 训练；只能训主模型，MTP 头保持冻结 |
| C7 | **任何本机 tok/s 承诺** | 不存在已发表的 **64GB** RTX Spark Qwen4 tok/s。现存数字全部属于别的机器/别的型号：NVIDIA **36.58 tok/s** = Qwen3.6-35B-A3B（非 Qwen4）@128GB N1X（峰值 78GB，2026-10-27）；unsloth **62.8→81.3 tok/s** = RTX Spark **128GB**；TensorFold ≈103（96GB-assigned MSI）/ 108.80（ProArt P14）等 = RTX Spark **128GB** 机型；`[DGX Spark，仅供参考，勿套用]` 论坛 t/391368 的 100.2 tok/s 是 GB10。NVIDIA 未为 64GB SKU 公布任何 tok/s |
| C8 | **Docker 路线（Strata/Qwen4）** | 0.2.20-cuda13 镜像**没有 strata-q4-lite 引擎**，FAMILY 表也没有 Qwen4 ⇒ 起不来，谈不上验证 |
| C9 | **64GB 桌面 SKU 的存在性** | 官方枚举给了桌面设备 ID（0x2E13），但"是否存在 64GB 桌面机"无一手来源；文档与档位不假设其存在 |
| C10 | **78/79GB 预设用于 64GB 机器** | 官方预设里那是 128GB 机器的档位；64GB 上一律禁用（`ForbidAboveGb=48`），无论用户怎么改 profile 都会被拦 |
| C11 | **在 Windows 原生跑 PyTorch 训练** | B19 的四连 issue；训练只能换到 Linux 机器/容器上做 |
| C13 | **WSL2 路线（`wsl --install` + `linux-aarch64` 引擎）** | **已整体删除**。决定性证据：签名 feed 的 `platforms` 里只有 `windows-x86_64` / `linux-x86_64` / `darwin-aarch64`，全 feed **没有任何 `strata-engine-*linux-aarch64` 包**（唯一 aarch64 资产是 `strata-control-0.1.77-linux-aarch64.tar.gz`，Control 不是引擎）⇒ WSL2 里装得上 Terminal 也起不了服务。与用户实测"跑不通"一致。#7395 里 *"Via WSL2, Strata already runs ARM-native"* 指的是 Terminal，不是能跑模型的引擎。**别再提 WSL2 相关 PR**；若哪天官方真的发了 linux-aarch64 引擎，再单独立项评估 |
| C14 | **"把显存调到 48GB"的具体固件路径** | NVIDIA 文档里唯一有记录的内存相关固件项是 DGX Spark 的 *Display Reserved Memory*（0.5–4GB），**不是** RTX Spark 的显存 carve-out，也不是 48GB 量级；RTX Spark 端口指南只说 carve-out 在固件设置、并给了官方验证预设 8/16/24/28/32/36/78/79（**48 不在其中**，64GB 机最高验证档 36）。⇒ 48GB 属 **OEM 固件能力**，菜单命名与可选值按机器现场核对；`00-prep-windows.ps1` 只读取当前值并给风险提示，**不替你改固件** |
| C12 | **把 engram 常驻 RAM（64GB 机器）** | BF16 40.96GB + 权重 + KV 必爆；且 `--ple-io ram` / `--ple q8` 在 64GB 禁用清单里（Strata 侧），llama.cpp 侧受 #7714 的 29GiB pin 上限。engram 落盘是唯一被口径一致支持的方案 |
