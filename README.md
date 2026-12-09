# Qwen4-35B-A3B on NVIDIA RTX Spark 64GB — 可复现部署套件

在 **NVIDIA RTX Spark 64GB**（**Windows 11 on Arm64**，N1X = Arm Grace CPU + Blackwell RTX 集成 GPU，
计算能力 12.1 / sm_121，64GB LPDDR5X 统一内存）上部署
**Qwen/Qwen4-35B-A3B**（35B 总参 / 激活 3B 的 MoE + 20B engram + 2B MTP）的完整脚本与文档。
**只用 PowerShell，一条路走到底**：默认底座 **Strata 原生 Windows x64**（官方一等平台
`windows-x86_64`，在 ARM64 上经 x64 模拟运行，已实机验证可正常部署模型），备胎
**llama.cpp 原生 CUDA-Arm64**（NVIDIA 第一方配方路径）。两条路互斥、**绝不静默回退**。
LoRA 微调脚本是**实验性**功能：训练只能在另一台 Linux 机器/容器上做，产物 GGUF 拷回本机部署。

> ⚠️ **RTX Spark ≠ DGX Spark。** 本仓库所有 RTX Spark 数字来自 NVIDIA 官方配方、CUDA 文档、
> NVIDIA 论坛与真机实测调研；DGX Spark（GB10、273 GB/s、ConnectX-7 200GbE、DGX OS）的数据一律标注
> `[DGX Spark，仅供参考，勿套用]`，绝不作为本机期望值。
>
> ⚠️ **本套件不承诺任何 tok/s。** 目前没有公开可查的 64GB RTX Spark 上 Qwen4-35B-A3B 的吞吐数字
> （见 [docs/UNVERIFIED.md](docs/UNVERIFIED.md) C 节）。性能以 `scripts\06-bench.ps1` 在你机器上实测为准。
>
> 每个数字的出处见 [docs/SOURCES.md](docs/SOURCES.md)；未核实项集中在 [docs/UNVERIFIED.md](docs/UNVERIFIED.md)；
> 出问题时先查 [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)。

---

## TL;DR — 命令行优先

```powershell
# 0) PowerShell 7；先做只读检查（普通用户即可）
pwsh -File scripts\00-prep-windows.ps1

# 1) 仅首次需要：修改页面文件、电源和防火墙（必须在管理员终端运行）
pwsh -File scripts\00-prep-windows.ps1 -Apply
# 页面文件变更需要重启；大页权限变更需要注销并重新登录

# 2) 常规用户终端：下载并校验 Strata 官方安装包，再安装到当前用户
# 若网络需要代理，先按自己的 HTTP 代理端口设置；不需要代理就跳过
$env:HTTPS_PROXY = 'http://127.0.0.1:7890'
$env:HTTP_PROXY  = 'http://127.0.0.1:7890'
pwsh -File install.ps1 -Stage engine

# 可选：尝试 NSIS /S 静默安装；通用 NSIS/Tauri 证据支持该格式开关，
# 但尚未对 Strata 发布包执行安装验证。默认交互式路线证据更强。
pwsh -File install.ps1 -Stage engine -SilentInstaller
```

首次使用 Strata 仍需打开应用并下载引擎。受限网络先设置当前 PowerShell 会话的 HTTP 代理；
离线时可让脚本下载并校验引擎包，再在 Strata 中选择 **I already have the file** 导入。完成后运行：

```powershell
# 在可访问 Strata 下载源的 PowerShell 会话中预取并校验引擎 tar；随后仍需在 Strata app 里手动导入
pwsh -File install.ps1 -Stage engine -PrefetchEngine

# 引擎就绪后：命令化下载模型、部署服务、生成 DSH 配置
pwsh -File install.ps1 -Stage all
pwsh -File scripts\07-healthcheck.ps1
pwsh -File scripts\06-bench.ps1
```

DSH Desktop 仍有一个人工安装环节：从[官方文档站](https://deepseek-harness.github.io/deepseek-harness/)进入下载 Windows 安装包；
Release 没有稳定直链，且官方没有确认静默首次安装参数，所以不要给它猜 `/S`。安装后在应用菜单
「管理 dsh 命令… → 安装」注册当前用户的 `dsh` 命令，再开新终端：

```powershell
# 默认安装目录；若 `install.ps1` 使用了自定义 `-InstallRoot`，改用它输出的 DSH_HOME 路径
$env:DSH_HOME = Join-Path $env:LOCALAPPDATA 'qwen4-rtx-spark\dsh-home'
dsh --profile web --no-open --port 3080  # 浏览器界面（原生 win-x64，ARM64 上跑 x64 模拟）
dsh --profile headless '你好'             # 命令行
```

上面 `-Stage all` 会写入 DSH 配置，**不会安装 DSH Desktop，也不会替它注册 `dsh` 到 PATH**。
系统准备命令需要管理员权限；`install.ps1` 与 Strata 当前用户安装不提权，也不会修改系统级权限。

换底座（两条路互斥，**绝不自动回退**）：

```powershell
pwsh -File install.ps1 -Engine strata    # 默认：Strata 原生 Windows x64（官方一等平台 windows-x86_64）
pwsh -File install.ps1 -Engine llama     # 备胎：llama.cpp CUDA-Arm64（NVIDIA 第一方配方，端口 9931）
pwsh -File install.ps1 -Stage serve      # 分阶段跑：prep | engine | model | serve | dsh | all
```

微调（**实验性**，只能在另一台 Linux 机器/容器上做，产物 GGUF 拷回本机部署）：
`bash scripts/10-finetune.sh` → `bash scripts/11-export-gguf.sh` → 拷回本机 →
`pwsh -File install.ps1 -Stage serve` → `pwsh -File scripts\07-healthcheck.ps1`。

---

## Tips — 先做这三件事，成功率差别很大

前两条是 NVIDIA 一手文档口径，第三条是 2026-12-09 实机踩出来的（出处见下表链接），都不是玄学。

### Tip 1 · Windows 电源管理：把睡眠/休眠彻底关掉

推理一跑就是几十分钟，机器一睡前功尽弃，而且醒来后服务往往已经死了
（见 [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) 2.5）。一条命令搞定：

```powershell
pwsh -File scripts\00-prep-windows.ps1 -Apply                       # 第 2b 节：睡眠/休眠/关闭硬盘 → 「从不」
pwsh -File scripts\00-prep-windows.ps1 -Apply -KeepMonitorOn        # 接了显示器、又碰上"深睡唤不醒"才需要
powercfg /requests                                                  # 还是睡？看谁在持有电源请求
```

默认**不动关屏**（关屏不影响计算）。为什么必须接电源：NVIDIA
[RTX Spark 端口指南 · Power](https://docs.nvidia.com/rtx-spark/rtx-spark-porting-guide/latest/power/index.html)
推荐 AI 推理用 **Performance Mode**（Balanced 可接受），并且原话
*"The P0 state is fully available only when the system is operating on AC power"* ——
**用电池时最高性能档不保证**。脚本会切高性能方案并检查是否 AC 供电。

### Tip 2 · "把显存调到 48GB" = 调统一内存的 carve-out

这台机器上**没有独立显存**，只有 64GB 统一内存里划出来的一段 **carve-out**（专用段）。
它是**固件项、运行时不可改**（官方原话 *"carve-out is not a configurable setting at runtime"*，
要重启进固件）。真实值只认 **DXGI** `DedicatedVideoMemory` —— `nvidia-smi` / `cudaMemGetInfo` 的口径
都不是真实拆分（见 [docs/HARDWARE.md](docs/HARDWARE.md) 2.1）：

```powershell
pwsh -File scripts\00-prep-windows.ps1     # 第 8 节：打印当前 carve-out / 共享段 / 仅 CPU 段
```

按 NVIDIA 的 clamp 公式（*"The nominal shared system memory size is the post-carveout capacity
minus 16 GB. That value is clamped to a minimum of 50% and a maximum of 80% of the post-carveout
capacity."*）**派生**估算（不是官方对照表）：

| carve-out | 共享段 ≈ | 仅 CPU 段 ≈ | 结论 |
|---|---|---|---|
| 8 GB（出厂常见） | 44.8 | 11.2 | 低于官方 `min_vidmem_gb=34`，35B-A3B 档跑不动 |
| **36 GB** | 14 | 14 | **64GB 机器上 NVIDIA 验证过的最高档**，UD-Q4_K_XL 稳 |
| **48 GB（你要调的）** | 8 | 8 | 可上 UD-Q5_K_XL，但**代价自负**，见下 |

⚠️ **48GB 的三条代价，本套件不粉饰**：

1. 官方验证过的预设是 **8/16/24/28/32/36/78/79 GB** —— **48 不在其中**，64GB 机器的验证上限是 **36**
   （78/79 是 128GB 机器的档位）。
2. 调到 48 后，Windows + Strata + 页面文件只能挤在剩下的 **~8GB 共享段 + ~8GB 仅 CPU 段**里，
   很可能**反而更慢甚至 `allocation failed`**。所以页面文件（≥128GiB）**必须先设好**再调 carve-out。
3. NVIDIA 公开的 UEFI 文档里唯一有记录的内存项是 DGX Spark 的 *Display Reserved Memory*
   （Auto/0.5/1/2/4 GB），**既不是 RTX Spark 的 carve-out，也不是 48GB 这个量级** ⇒ 能不能设到 48
   **取决于 OEM 固件**，本套件没有实机验证过（见 [docs/UNVERIFIED.md](docs/UNVERIFIED.md) C14）。

操作纪律：**改前先记下原值**（截图固件菜单 + 存一份 DXGI 读数），改完重跑
`pwsh -File scripts\00-prep-windows.ps1` 确认 DXGI 的 `DedicatedVideoMemory` **真的变了**才算数
（`nvidia-smi` 变了不算），再用 `scripts\06-bench.ps1` 和 36GB 档对比；变慢就调回 36。

### Tip 3 · 网络：引擎和权重下载**要代理**（实机踩坑）

2026-12-09 实机结论：Strata 双击装完、模型/引擎是**按 app 自己的提示下载**的，而这一步
**"需要魔法网络"**——代理不通就卡在下载，看起来像"装不上"。

⚠️ 一个反直觉的点（DSH 官方 `network-proxy.zh.md` 原话）：**"根本不存在一个所有软件都遵循的
'系统代理'"**。Clash/v2rayN 的"系统代理"开关**只写 Windows 那套设置**，而**命令行工具永远看不到它**
（原话 *"Clash、v2rayN 这类客户端的"系统代理"开关只写第一套，命令行工具永远看不到它"*）。三套机制：

| 机制 | 谁读它 | 怎么配 |
|---|---|---|
| Windows「设置 → 网络和 Internet → 代理」 | 只有读 WinHTTP/WinINet 的程序（少数） | 客户端"系统代理"开关 |
| **`HTTP_PROXY` / `HTTPS_PROXY` 环境变量** | `curl`、`pip`、`npm`、HF 下载、**DSH**、多数安装脚本 | **`$env:HTTP_PROXY='http://127.0.0.1:7890'`（推荐）** |
| **TUN / 虚拟网卡模式** | 所有程序，包括不读代理变量的 | 客户端开 TUN（最省事，但要管理员） |

纪律（全部来自官方文档，别自己发明）：

1. **不要用 `socks5://`**。DSH **不支持 SOCKS**——`socks5://` 会在启动时报告并跳过，整个 scheme 的 URL
   **被当直连**。请用你代理客户端的 **HTTP 端口**（Clash 默认 `http://127.0.0.1:7890`）。
2. `NO_PROXY` 支持裸域名和 `*.example.com`，**不支持 CIDR**（写 `10.0.0.0/8` 不生效）。loopback 不必列
   ——*"不需要列出 `localhost` 或 `127.0.0.1`。DSH 始终绕过 loopback"*；本套件仍写上是给 curl/git 兜底。
3. 也可以把变量放 **`$DSH_HOME\.env`**（默认 `~\.dsh\.env`）而不是全局环境，避免污染别的程序；
   **导出的环境变量优先于 `.env`**。
4. **代理 URL 里的密码会到达每一条子命令** ⇒ 别用带凭据的企业代理，用本地无凭据入口。
5. DSH 的**遥测不走代理**（直连 OTLP 收集器）⇒ 不想上报就 `DSH_TELEMETRY_MODE=DISABLED`（本套件已写死）。
6. 断网/离线机兜底：`pwsh -File install.ps1 -Stage engine -PrefetchEngine` 由套件代下引擎 tar 并**校验 sha256**
   到 `downloads\`，再在 Strata app 里点 **"I already have the file"** 指过去。
7. 自检（官方给的方法，30 秒）：`dsh --profile headless "fetch https://example.com and tell me the page title"`。

---

## 1. 硬件现实表（先认清你买的机器）

| 项 | RTX Spark 64GB（本机） | 来源 |
|---|---|---|
| 芯片 | N1X：Arm Grace CPU + Blackwell RTX **集成** GPU | NVIDIA 官方端口指南 |
| 设备 ID | **0x2E03**（6144 CUDA 核笔记本）/ **0x2E13**（6144 核桌面）/ **0x2E06**（5120 核笔记本） | 官方枚举 |
| 算力 | 计算能力 **12.1 / sm_121** | CUDA GPUs 表 |
| 系统 | **仅 Windows 11 on Arm64**；官方口径 "Linux workloads require WSL2"（指 Linux *工作负载*；**推理不需要 Linux** —— Strata x64 与 llama.cpp CUDA-Arm64 都是原生 Windows） | NVIDIA 文档 |
| 内存 | 64GB LPDDR5X（另有 128GB SKU）；256-bit LPDDR5X-9400，标称 **~300 GB/s** | 官方端口指南措辞 |
| 实测内存带宽 | CPU STREAM Triad **122.1 GB/s**、延迟 251 ns（单次实测，勿当定律，见 UNVERIFIED A） | 调研存档实测 |
| CPU 拓扑 | 10× Cortex-X925(P) + 10× Cortex-A725(E)，**E 核先枚举、P/E 交错**；亲和性掩码 E=`0x07C1F`、P=`0xF83E0` | 调研存档实测 |
| 工具链 | **CUDA Toolkit 13.4 = 首个 Windows-on-Arm 版本**（2026-09-09） | CUDA Release Notes |
| 驱动 | **620.91** = NVIDIA 官方配方实测所用驱动（时间线 616.00→617.42→620.91→621.14） | NVIDIA local-ai-inference-recipes |
| llama.cpp | NVIDIA 配方 **pin b11901（最低 b11370）**，双 zip：`llama-b11901-bin-win-cuda-13.4-arm64.zip` + `cudart-llama-bin-win-cuda-13.4-arm64.zip` **必须解压进同一目录** | NVIDIA local-ai-inference-recipes |
| 网络 | MediaTek Wi-Fi 7（MT7925，~2.2 Gbit/s），**无以太网口、无 ConnectX**。对比：`[DGX Spark，仅供参考，勿套用]` ConnectX-7 2×QSFP @200Gb/s、4 台集群 | 官方规格 |
| 功耗 | TDP 45–80W（笔记本）/ 140W（桌面）；**OEM 电源档位是隐藏的 20%+ 变量**（详见 HARDWARE） | 官方规格 + 社区实测 |
| 存储 | 单条 M.2-2280 PCIe Gen5，裸盘 14.1 GB/s 读 / 1.67M IOPS；**NTFS+BitLocker（默认开 XTS-AES-128）把 4K 随机打回 ~300K IOPS** | 社区实测，见 HARDWARE |

`install.ps1` 会硬性核对：ARM64、CUDA ≥13.4、页面文件 Max ≥131072 MiB、交流供电、磁盘 ≥150GB。
不在官方枚举设备 ID 上的机器需要显式 `-AllowNonSpark` 承认风险。

## 2. 两个必须做的 Windows 侧修复（不做必翻车）

1. **页面文件 ≥128GiB**（社区验证值：Initial 98304 / Max 131072 MiB + 重启）。
   原因：WDDM 下 GPU 可见内存**骑在页面文件上**，且 NVIDIA 论坛原话
   "CUDA allocations consume system commit even with 96 GiB dedicated GPU memory"
   （论坛 t/389832、t/386453）。症状是明明还剩几十 GB 内存却 `allocation failed`。
2. **读真实显存预算，不要拿总内存瞎猜**。`lib\Hardware.ps1` 按优先级取预算：
   手动 `-GpuBudgetGb` > **DXGI `DXGI_ADAPTER_DESC1.DedicatedVideoMemory`**（固件 carve-out 的权威读数）
   > NVIDIA 钳位公式（容量−16GB，限制在总内存 50%–80%）。绝不从"总内存 64GB"倒推可用显存，
   因为各种 API 在 Windows 统一内存上口径互相矛盾（见 docs/HARDWARE.md 第 2 节）。

## 3. 64GB 内存预算的算术（本套件"按硬件最优微调"的核心）

**为什么 64GB 机器只按 36GB 规划？** NVIDIA 官方显存预设档位是
**8/16/24/28/32/36/78/79 GB** —— 官方验证过的 64GB 机器上限是 **36GB**，然后直接跳到 78/79GB
（那是 128GB 机器的档位）。两者之间没有官方验证区。所以公式路径下本套件把 64GB 机器钳到 36GB，
并且 64GB 机器上 **禁用 78/79GB 预设**（`ForbidAboveGb=48`），宁可保守也不给你一个没被验证过的档位。
固件 carve-out 的真实值以 DXGI 读数为准，不做推断。

**可行性公式**（`lib\Hardware.ps1` 实际使用的判据，装不下就降一档量化）：

```
VramMin + kvGb + workGb(1.5) + umaReserveGb(6.0) <= budget
```

- `VramMin`：该量化档权重必须进显存的部分（下表）；
- `kvGb`：`KV 字节/token × ctx / 1GiB`；KV 字节/token 表：**k8v4 = 8160**（K=q8_0/V=q4_0）、
  **q4_0 = 5760**、**fp8/int8 = 10560**；
- `workGb 1.5`：计算工作区；`umaReserveGb 6.0`：给系统与 CPU 侧留的量（Strata 官方判据是 pool−8.0，
  本套件取 6.0 属保守推断，见 UNVERIFIED A）；
- engram 在 64GB 上**永远走磁盘**：`--load-mode mmap --lazy-mode on`（`--lazy-mode on` 必须配
  `--load-mode mmap`，否则 llama.cpp 直接报错）。

**量化档位表**（权重体积来自 unsloth GGUF 仓库；VramMin/ple/ctx 为本套件与 NVIDIA 配方对齐值）：

| 量化档 | VramMin (GiB) | PLE 档 | PLE (GiB) | 参考 ctx |
|---|---|---|---|---|
| UD-Q8_K_XL | 60 | Q8_0 | 21.76 | 131072 |
| UD-Q6_K_XL | 48 | — | — | — |
| UD-Q5_K_XL | 31 | Q5_1 | 15.36 | 98304 |
| UD-Q4_K_XL | 22 | IQ4_NL | 11.52 | 65536 |
| UD-IQ4_XS | 20 | — | — | — |
| UD-IQ3_XXS | 16 | — | — | — |
| GSQ-RCO-IQ3_S | 18 | — | — | — |
| GSQ-RCO-IQ3_XXS | 16 | — | — | — |
| GSQ-RCO-IQ2_S | 14 | — | — | 32768 |

**自动选档结果（ladder）**——把上面公式对每个预算跑一遍得到：

| 显存预算 (GB) | 选中量化 |
|---|---|
| 14 / 18 / 22 | GSQ-RCO-IQ2_S（14/18 会带阻塞式警告：官方档里已无更小可行解） |
| 26 | UD-IQ3_XXS |
| **31 / 36（64GB 机器的现实区间）** | **UD-Q4_K_XL** |
| 48 | UD-Q5_K_XL |
| 62 | UD-Q6_K_XL |
| 78 | UD-Q8_K_XL |

配套默认：`safe` 模式 ctx≤32768，`balanced`（预算≥60 才允许）ctx≤65536，`max-ctx` 翻倍到 262144；
MTP `--spec-draft-n-max`：balanced/safe 为 2，max-ctx 为 1；batch 2048 / ubatch 512 / parallel 1 / `-ngl 999`
（batch 值是保守推断——官方示例命令行写 4096，一手依据不足，见 UNVERIFIED A）。
全部可复现：`pwsh -File tools\verify-args.ps1` 会打印同一张档位矩阵。

unsloth 官方权重体积表（不含 engram，用于交叉验证 VramMin 量级）：1bit 10–11 / 2bit 12–16 /
3bit 17–19 / 4bit 21–25 / 5bit 26–28 / 6bit 29–31 / 8bit **41 GB**。
engram = 160,003,584×128 ≈ 20.48B 参数，BF16 **40.96 GB**（=38.12 GiB，unsloth CI 与 Axolotl 口径一致），
Q8_0 21.76 / Q5_1 15.36 / IQ4_NL 11.52 GB。

## 4. 架构决策，说人话版

- **默认底座 = Strata 原生 Windows x64。** Strata 的签名发布清单
  （`latest.json`）里 `windows-x86_64` 是**一等平台**：`Strata-0.2.29-windows-x64-setup.exe`
  （104,398,241 B，sha256 `ee51b93d…`），官方 INSTALL.md 原话
  *"Windows: run Strata-0.2.29-windows-x64-setup.exe. It installs for your user and needs no
  administrator rights."*。本机是 ARM64，x64 版经 Prism 模拟运行（**只翻译 CPU，GPU 代码原生执行**，
  见端口指南 umacuda 页），**用户实机验证可正常部署 Qwen4**。
  引擎侧同源证据：`strata-engine-0.1.73-windows-x86_64-cuda-cuda13.tar.gz`（513,439,435 B，
  sha256 `565f9ef0…`，`min_driver` nvidia **580.65**）。
  ⚠ 两条纪律：① **别跑社区/官方的 `install.ps1`** —— 它在 `arch -ne 'AMD64'` 处直接拒装
  （原话 *"this computer ($arch) is a Windows on ARM PC …"*）。本套件用
  `pwsh -File install.ps1 -Stage engine` 下载并校验官方 setup；默认显示交互式安装器。
  `-SilentInstaller` 传 NSIS `/S`：官方构建配置确认是 NSIS/current-user，NSIS 文档定义了 `/S`，
  但**没有对该 Strata 发布包做静默安装实测**，因此它只是可选尝试，不是已验证的无人值守承诺；
  安装失败或 CLI 未找到时去掉该开关重试交互式。无论是否静默，安装都是当前用户权限，不会提权。
  Strata 首次引擎仍需在 app 中下载，或在脚本 `-PrefetchEngine` 后手动导入；
  ② **别拿 launch 的退出码当就绪判据**，只认 `/health` 里的 `"loaded": true`。
- **备胎 = llama.cpp 原生 CUDA-Arm64。** 这是 **NVIDIA 第一方配方唯一验证过的路径**
  （local-ai-inference-recipes 里 35B-A3B 的命令、`min_vidmem_gb=34`、端口 9931；注意该仓库自带
  "AI-assisted, verify yourself" 免责声明）。Strata 出问题、或你想知道 x64 模拟到底亏了多少吞吐，
  就 `-Engine llama` 跑同一个 prompt 对照。两条路**互斥、绝不静默回退** —— 静默回退会让你以为自己在跑 Strata。
- **为什么把 WSL2 整条路删了。** 决定性证据：签名清单 `platforms` 只有
  `windows-x86_64` / `linux-x86_64` / `darwin-aarch64`，**全 feed 没有任何 `strata-engine-*linux-aarch64` 包**
  （唯一的 aarch64 资产是 `strata-control-0.1.77-linux-aarch64.tar.gz`，Control 不是引擎）⇒ WSL2 里
  装得上 Terminal 也起不了服务。官方 issue #7395 里 *"Via WSL2, Strata already runs ARM-native"* 指的
  是 Terminal。既然原生 Windows 实测可行，留着一条**结构性跑不通**的路径只会坑人，故
  `.sh` / `Makefile` / `00-prep-wsl.sh` / systemd unit 全部删除（详见 docs/UNVERIFIED.md C13）。
- **微调只在另一台 Linux 机器上做（实验性）。** PyTorch 原生 win-arm64 CUDA 不可用
  （pytorch **#190448** open：CMake 硬编码 `lib/x64`；#208163/#206222 无 MSVC NEON ATen；
  #206235 无 CPU 量化引擎；#154260 PyPI 无 win-arm64 轮子）。`scripts/10-finetune.sh` /
  `11-export-gguf.sh` 在任何 Linux 机器/容器上都能跑，产物 GGUF 拷回本机用 Strata 部署。
- **下载绝不 `--all`**：UD-Q8_K_XL 整仓 62.3GB + engram 21.8GB，64GB 机器直接爆盘爆内存；
  `lib\Model.ps1` 精确 `--include` 分片并设 `HF_HUB_DISABLE_XET=1`。
- **DSH（deepseek-harness）Desktop 在 Windows 上需单独安装，2026-12-09 实机可用**：`platforms.json` 只有
  linux-x64/arm64、macos、win-x64，**没有 win-arm64** ⇒ 在 ARM64 上仍是 x64 模拟，但**实测装得上、跑得通**。
  `install.ps1` 负责生成配置，不会下载或安装 Desktop。实机验证的装法是：从官方文档站进入下载页取得 Windows 安装包
  → **交互式安装** → 应用菜单「**管理 dsh 命令… → 安装**」把 `dsh` 注册进当前用户 PATH
  → **开新终端** `dsh --version`。官方未确认静默首次安装参数；GitHub Release 不带安装包资产，
  对象存储 URL 会变化，所以不伪造下载链接。
  Desktop **自带运行时**，
  **不需要 npm / node**；`npm i -g @deepseek-ai/dsh@0.2.3-alpha.4` 只是没装 Desktop 时的**备胎**（需 node 24/26+，未实机验证）。
  **dsh 不是必需**：跑不起来就只用推理端点。
  配置里显式关掉默认开启的遥测与 `session-log-deepseek` 上传插件（详见 docs/SOURCES.md DSH 节与 Dsh.ps1 注释）。

## 5. 为什么这些数字不是我拍的

本仓库拒绝"感觉 64GB 应该能跑 XX"这种写法。README 与 HARDWARE 里的每一个数字，要么指向
[docs/SOURCES.md](docs/SOURCES.md) 里的一行（官方文档/Release Notes/issue 编号/论坛帖号），
要么明确标注"调研存档实测"，要么被隔离进 [docs/UNVERIFIED.md](docs/UNVERIFIED.md) 并附真机验证命令。
两个例外原则：

1. DGX Spark 的数字只允许以 `[DGX Spark，仅供参考，勿套用]` 标签出现（例如 DGX 论坛帖 t/391368
   的 Qwen4 100.2 tok/s——那是 GB10 的数据，和 N1X 无关）。
2. 别的机器的 tok/s 只允许以"别的机器"身份出现：NVIDIA 官方 **36.58 tok/s** 是
   **Qwen3.6-35B-A3B**（不是 Qwen4）在 **128GB** N1X 上、峰值 78GB 的 2026-10-27 记录；
   unsloth 的 **62.8→81.3 tok/s**（MTP）是 **RTX Spark 128GB**。两者都不是本机期望值，本套件
   不把它们印在任何"你将获得"的语境里。
3. **实机观测**只允许以"单次、方法未记录"的身份出现：2026-12-09 用户在同一台 64GB 机器上回报
   **UD-Q4_K_XL、256K 上下文、约 100 tok/s**（模型跑通、`/health` 就绪）。这是本仓库里唯一的 64GB Qwen4
   数字，但它**没有固定 prompt、没有预热、没记 MTP/采样开关**，所以只能当"能跑到什么量级"的参考，
   **不是承诺**，同样不进任何"你将获得"的语境；要数字就自己跑 `scripts\06-bench.ps1`（同 prompt 同轮数才可比）。

## 6. 本套件明确**不**承诺的东西（摘要，全文见 UNVERIFIED C）

- 不承诺任何 tok/s（64GB 机器上没有任何已发表的 Qwen4 吞吐数据）；
- 不承诺能微调"全参"：engram BF16 38.12GiB + 40GB 权重 ≈ 78GiB > 64GB，**全量微调做不到**；
  唯一有依据的是 4bit + attention-only + 短 ctx + engram 落盘的 QLoRA，且 Unsloth 官方原话
  *"there is no measured Qwen4 QLoRA minimum"*；
- 不承诺 MTP 可训练（所有框架都不行）、不承诺 GGUF-LoRA 导出（llama.cpp
  `conversion/qwen.py` 没有 Qwen4 类）、不承诺 Docker 路线（0.2.20-cuda13 镜像没有
  strata-q4-lite 引擎）；
- 不承诺 64GB **桌面** SKU 存在（未核实）。
- 不承诺 **x64 版 Strata 的吞吐代价**：官方只说 Prism 模拟"只翻译 CPU、GPU 代码原生执行"且存在开销，
  **没有任何公开的 64GB + Strata-x64 tok/s**（UNVERIFIED A20）⇒ 想知道亏多少，用 `-Engine llama` 跑同一 prompt 自己比。
- 不承诺 **48GB carve-out 可行**：不在 NVIDIA 验证预设里，且能不能设到 48 取决于 OEM 固件（UNVERIFIED C14）；
  本套件只负责把真实 carve-out 读给你看，**不替你改固件**。
- 不承诺那个**实机回报的 ~100 tok/s**（UD-Q4_K_XL / 256K）：它是**单次观测、测量方法未记录**（UNVERIFIED A20），
  换 prompt、换 ctx、开关 MTP 就完全不同；它的价值只在于证明"这个档位在这台机器上跑得起来"。

## 7. 目录结构

```
qwen4-rtx-spark-deploy/
├── install.ps1                  # 唯一主入口（-Stage prep|engine|model|serve|dsh|all；-Engine strata|llama）
├── lib/
│   ├── Hardware.ps1             # 硬件检测、显存预算（DXGI 权威）、量化 ladder、微调可行性画像
│   ├── Engine.ps1               # Strata 原生 Windows / llama.cpp 安装与参数白名单、启动闸门
│   ├── Model.ps1                # 精确下载（禁 --all）、engram 分片
│   ├── Server.ps1               # llama.cpp 命令行生成（官方命令为基线）
│   └── Dsh.ps1                  # DSH 配置生成（遥测/插件显式关闭）
├── scripts/
│   ├── 00-prep-windows.ps1      # Windows 前置：页面文件/电源+防休眠/锁定内存页/防火墙/驱动/磁盘/PS7/carveout
│   ├── 06-bench.ps1             # 本机吞吐实测（-Rounds -MaxTokens -Prompt -Json）
│   ├── 07-healthcheck.ps1       # 冒烟：/health 的 "loaded": true（-StrataPort 8080 -LlamaPort 9931）
│   ├── 10-finetune.sh           # 实验性：QLoRA 训练（在另一台 Linux 机器/容器上跑）
│   └── 11-export-gguf.sh        # 实验性：LoRA 合并 + GGUF 导出，产物拷回本机部署
├── config/profiles/             # 64gb-safe / 64gb-balanced / 64gb-max-ctx / 128gb-max 示例画像
├── services/
│   └── install-task.ps1         # 开机自启（计划任务）注册，-Engine strata|llama
├── tools/
│   ├── selftest.ps1             # 硬件快照 + 档位矩阵 + DSH YAML 结构断言（不联网）
│   ├── verify-args.ps1          # 命令行回归断言
│   ├── test-profile.ps1         # profile 保存/导入往返 + 装不下必抛错
│   └── fix-encoding.ps1         # 编码规整（.ps1 = UTF-8 BOM+CRLF；其余 UTF-8 无 BOM+LF），-Check 做门禁
└── docs/                        # HARDWARE / SOURCES / TROUBLESHOOTING / UNVERIFIED 四件套
```

原先的 `install.sh` / `Makefile` / `scripts/00-prep-wsl.sh`…`07-healthcheck.sh`（bash 版）/
`services/qwen4-rtx-spark.service` 已随 WSL2 路线**整体删除**（理由见第 4 节与 UNVERIFIED C13）。
老命令对照：

| 老命令 | 现在 |
|---|---|
| `make prep` | `pwsh -File scripts\00-prep-windows.ps1 -Apply` |
| `make install` | `pwsh -File install.ps1` |
| `make serve` | `pwsh -File install.ps1 -Stage serve` |
| `make autotune` | `pwsh -File tools\selftest.ps1`（+ `tools\verify-args.ps1` 看 ladder 矩阵） |
| `make bench` | `pwsh -File scripts\06-bench.ps1` |
| `make healthcheck` | `pwsh -File scripts\07-healthcheck.ps1` |
| `make dsh` | `pwsh -File install.ps1 -Stage dsh` |

## 8. 自检（不联网、不装东西）

```powershell
pwsh -File tools\selftest.ps1     # 期望输出 PASS(N)，exit 0
pwsh -File tools\verify-args.ps1  # 档位矩阵 + 命令行断言
pwsh -File tools\test-profile.ps1 # profile 往返与拒装测试
```

改过文档后跑 `pwsh -File tools\fix-encoding.ps1`，提交前用 `-Check` 门禁（exit 0 才算过）。
