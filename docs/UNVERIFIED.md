# 未核实清单（诚实文档）

三档：**A 未验证但低风险**（保守默认值，给验证命令）；**B 有已知缺陷/上游未修**（套件已绕开，
升级前重读）；**C 根本做不到 / 明确不承诺**（别再提需求，先自己验证）。
所有验证命令在 **RTX Spark 64GB / Windows 11 on Arm64** 上执行（标注 WSL 的除外）。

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
| A8 | WSL Strata launch plan 的 `--set prefill=4096 / vram-reserve-mib=512 / resident-budget-gib=24` | 官方帖 *"This is what runs Unsloth's UD-Q4_K_XL on a 64 GB PC"* 的复述值，属**推导值**而非官方 pin | `strata launch ... --plan --output json` 打印引擎实际计划，逐键核对 |
| A9 | `STRATA_PLE_AUTO_MMAP=1 / STRATA_PLE_AUTO_RAM=0` 环境变量绕过 | Strata 文档对默认值自相矛盾（1 vs 0）；套件仅在需要时注入 | 同上 `--plan --output json` 看 PLE 落位是否 direct/mmap 符合预期 |
| A10 | `--effort off|low|high|xhigh`（Qwen4 默认 high）、preserve_thinking 默认 true | 来自 CLI help 字符串，未见独立行为验证 | `strata --help` / `--plan --output json` 对照 |
| A11 | DSH `streamIdleTimeoutMs=300000 / timeoutMs=600000` | 长 prefill 经验值，无上游依据 | 人为 `--ctx-size` 拉满跑长 prompt，观察是否被 300s 掐断 |
| A12 | 模型 21.1GB 冷读 8.77s / 热读 4.47s | 调研存档单机实测（且非 Qwen4） | 重启后首次 `03-serve`/服务启动，从 llama.cpp 日志的 model load 计时对比冷/热两次 |
| A13 | `--moe-cache-mib` 数值收益 | 文档宣传 24GB 下 69-72→131-138 tok/s 来自**别的机器**；MiB 数无一手依据，套件仅在 profile 显式配置时才发 | 自行 A/B：profile 设值前后 `scripts\06-bench.ps1` |
| A14 | `STRATA_PIPED_CONCURRENT=1`（9-33→29-47 tok/s） | 数据来自别的机器/别的模型，不进默认配置 | 同上，自行 A/B 并记录 |
| A15 | 上游 PR #17827（packing）的仓库归属 | 存档只记了编号没记仓库；因此 `packing False` 保险起见 | `gh search prs 17827` 在 unsloth/axolotl 两仓库确认 |
| A16 | 固件 carve-out 在 64GB 机器上的默认值 | 128GB 机实测 ~62.5GB；64GB 无公布值，套件靠 DXGI 实读 | `(Get-CimInstance Win32_VideoController).AdapterRAM` 粗略 + 以 DXGI DedicatedVideoMemory 为准（selftest 打印） |

## B. 有已知缺陷 / 上游未修（套件已绕开，升级前重读本节）

| # | 缺陷 | 影响与规避 | 核实方法 |
|---|---|---|---|
| B1 | Strata **#8663**（open）：WSL 下 UD-Q8_K_XL@256K 加载进 *Shared* 内存，~96s prefill OOM（`the token id buffer (out of memory)`） | WSL 路线从 **UD-Q4_K_XL / ctx 65536** 起步，Q8 大 ctx 只留原生 Windows llama.cpp | `wsl -d Ubuntu-24.04 -- strata launch --family qwen4-35b-a3b --model UD-Q8_K_XL --context 262144 ...` 复现；成功与否看 `/health` |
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
| B13 | llama.cpp **#31670**：WSL2 `nvidia-smi` 在 Spark 上虚报可用显存 | 规划与验收都不看 `nvidia-smi`；看 `/health` 与 llama.cpp 自己的分配日志 | 同 prompt WSL 内外对比 `nvidia-smi` 读数与 `/health` 结果 |
| B14 | NVFP4 KV 在 sm_120/121 静默损坏（`jethac/vllm-nvfp4-kv-consumer-blackwell-repro`，修复未合并） | KV 白名单不含 NVFP4；`Server.ps1` 把语义上的 fp8 请求映射为 `f8_e4m3` | 跑该 repro 仓库复现；或对比 NVFP4 KV vs f8_e4m3 KV 的输出质量 |
| B15 | sm_121 FP8：CUTLASS 不报 sm_121 ⇒ vLLM 静默回退 ChannelWiseTorchFP8ScaledMMLinearKernel | llama.cpp 路线不受影响；vLLM 试验用 `Monash-.../rtx-spark-fp8-kernel`（`--undo` 回滚）+ `VLLM_USE_BREAKABLE_CUDAGRAPH=0` `VLLM_RTX_FP8_FUSED=1` | vLLM 日志里 grep `ChannelWiseTorch` 即见回退 |
| B16 | PyTorch **#201023**：集成 GPU 上 `garbage_collection_threshold` 是 no-op，可**冻机** | 训练侧固定 `PYTORCH_CUDA_ALLOC_CONF=per_process_memory_fraction:0.75`；绝不用该阈值 | 在 WSL 里改用 garbage_collection_threshold 跑训练观察是否失联（**有冻机风险，先存盘**） |
| B17 | PyTorch **#181379**：sm_120 cuDNN SDPA 限 head_dim≤128；Qwen4 head_dim=256 | 注意力静默回退 eager，速度受损但正确性无碍 | 训练日志 grep SDPA/eager 回退信息 |
| B18 | PyTorch #204035/#204021（rowwise FP8 `_scaled_mm` 无 sm_121a 构建）、#203213（cuDNN LSTM 慢 5–40×） | 不用 FP8 rowwise 训练路径；不碰 cuDNN LSTM | `torch._scaled_mm` rowwise 用例在机上直接报错即证 |
| B19 | PyTorch win-arm64：#190448（CMake lib/x64）、#208163/#206222（无 MSVC NEON ATen）、#206235（无 CPU 量化引擎）、#154260（无 PyPI 轮子） | 训练/微调一律 WSL2 | 原生 Windows pip install torch+CUDA 尝试即碰壁 |
| B20 | bitsandbytes 版本：DGX 社区 pin 4.56.2 在本机不可用 | 要求 `bitsandbytes>=0.45.0`，以能在 sm_121 加载为准 | `python -c "import bitsandbytes as b; print(b.__version__)"` + 4bit 加载冒烟 |
| B21 | Strata 视觉旧版：strata-vision 0.1.59 过不了 qwen4 pre-tokenizer | 需 0.2.25+；套件默认 `--vision off` | `strata` 视觉请求返回 pre-tokenizer 错即旧版 |
| B22 | DSH 遥测与 session-log-deepseek **默认开启**（上传日志后缀到 deepseek.com；OTel → dsh-otel-collector.deepseeksvc.com） | 套件显式关闭 session-log-deepseek、plugin-package-inventory-deepseek、remote-config | `dsh --dump-config` 里确认三个开关为 off；抓包核对无外呼 |
| B23 | 无 `strata uninstall`、无 `strata service install`/autostart | 卸载=手删 `~/.strata` 与 `~/.local/{bin,share,state}/strata`；自启靠 Windows 侧计划任务 | `ls ~/.strata ~/.local/bin/strata` 核对删除完整性 |

## C. 根本做不到 / 明确不承诺（要翻案先拿证据）

| # | 不承诺项 | 依据 |
|---|---|---|
| C1 | **原生 Windows 上的 Strata（Arm64）** | install.ps1 硬拒 Windows-on-ARM（原话见 SOURCES C）；v0.2.29 无 windows-arm64 资产；#4579/#7395 均 open。社区移植未签名且自述 "clean-machine installation remain unverified"。唯一正路：WSL2 `linux-aarch64` |
| C2 | **"64GB 上 QLoRA 至少需要 XX GB"这样的承诺** | Unsloth 官方原话：**"there is no measured Qwen4 QLoRA minimum"**。CI 只断言 4bit/bs1/2048tok <40GB 且**不含 engram**。套件按此下限 + engram 落盘做保守规划，失败时 fail-fast（step-1 RSS 增长即中止） |
| C3 | **全参数微调** | BF16 权重 40GB + engram 38.12GiB ≈ **78GiB > 64GB**（unsloth CI 与 Axolotl 口径一致）。数学上就装不下 |
| C4 | **Axolotl QLoRA 在本机** | 其示例口径 47GiB GPU + 41~45GB host ≈ **90GiB**。只能借鉴其配置，不能照跑 |
| C5 | **GGUF-LoRA（训练后直接导出 GGUF）** | llama.cpp `conversion/qwen.py` **没有 Qwen4 类**；llama.cpp 本身 inference-only（#33626 只给推理）。导出只能走 HF 权重 → `convert_hf_to_gguf.py --outtype q4_k` 全量重量化 |
| C6 | **MTP 可训练** | 所有已调研框架（Unsloth/Axolotl/TRL）均不支持 MTP 训练；只能训主模型，MTP 头保持冻结 |
| C7 | **任何本机 tok/s 承诺** | 不存在已发表的 **64GB** RTX Spark Qwen4 tok/s。现存数字全部属于别的机器/别的型号：NVIDIA **36.58 tok/s** = Qwen3.6-35B-A3B（非 Qwen4）@128GB N1X（峰值 78GB，2026-10-27）；unsloth **62.8→81.3 tok/s** = RTX Spark **128GB**；TensorFold ≈103（96GB-assigned MSI）/ 108.80（ProArt P14）等 = RTX Spark **128GB** 机型；`[DGX Spark，仅供参考，勿套用]` 论坛 t/391368 的 100.2 tok/s 是 GB10。NVIDIA 未为 64GB SKU 公布任何 tok/s |
| C8 | **Docker 路线（Strata/Qwen4）** | 0.2.20-cuda13 镜像**没有 strata-q4-lite 引擎**，FAMILY 表也没有 Qwen4 ⇒ 起不来，谈不上验证 |
| C9 | **64GB 桌面 SKU 的存在性** | 官方枚举给了桌面设备 ID（0x2E13），但"是否存在 64GB 桌面机"无一手来源；文档与档位不假设其存在 |
| C10 | **78/79GB 预设用于 64GB 机器** | 官方预设里那是 128GB 机器的档位；64GB 上一律禁用（`ForbidAboveGb=48`），无论用户怎么改 profile 都会被拦 |
| C11 | **在 Windows 原生跑 PyTorch 训练** | B19 的四连 issue；只能 WSL2 |
| C12 | **把 engram 常驻 RAM（64GB 机器）** | BF16 40.96GB + 权重 + KV 必爆；且 `--ple-io ram` / `--ple q8` 在 64GB 禁用清单里（Strata 侧），llama.cpp 侧受 #7714 的 29GiB pin 上限。engram 落盘是唯一被口径一致支持的方案 |
