# Qwen4-35B-A3B on NVIDIA RTX Spark 64GB — 可复现部署套件

在 **NVIDIA RTX Spark 64GB**（**Windows 11 on Arm64**，N1X = Arm Grace CPU + Blackwell RTX 集成 GPU，
计算能力 12.1 / sm_121，64GB LPDDR5X 统一内存）上部署
**Qwen/Qwen4-35B-A3B**（35B 总参 / 激活 3B 的 MoE + 20B engram + 2B MTP）的完整脚本与文档：
默认 **llama.cpp 原生 Windows 底座**（OpenAI 兼容 API），另给 **WSL2 Strata 路线**和
**WSL2 QLoRA 微调路线**。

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

## TL;DR — 30 秒上手

```powershell
# 0) 以管理员身份运行 PowerShell 7（pwsh，不是 powershell.exe；5.1 会因引号 bug 失败，见 TROUBLESHOOTING）
pwsh -File scripts\00-prep-windows.ps1 -Apply   # 页面文件≥128GiB、大页、防火墙、电源等 Windows 侧前置
# 重启一次（页面文件要重启才生效；大页授权则要注销/重登，见 TROUBLESHOOTING 2.2）
pwsh -File install.ps1                           # 默认 auto 档：检测硬件 → 选量化 → 下载 → 起服务 → 装 DSH
```

跑完后（收尾横幅同样会打印）：

```powershell
# OpenAI 兼容 API: http://127.0.0.1:9931/v1
dsh web --no-open --port 3080          # 浏览器界面
dsh --profile headless '你好'           # 命令行
pwsh -File scripts\07-healthcheck.ps1  # 冒烟
pwsh -File scripts\06-bench.ps1        # 本机实测吞吐（本套件唯一的"性能承诺"就是让你自己量）
```

Strata 底座（仅 WSL2）：`pwsh -File install.ps1 -Strata`（不会静默回退到 llama.cpp，失败就报错）。
微调（仅 WSL2，Linux 侧）：`wsl -d Ubuntu-24.04 -- bash scripts/10-finetune.sh`。

---

## 1. 硬件现实表（先认清你买的机器）

| 项 | RTX Spark 64GB（本机） | 来源 |
|---|---|---|
| 芯片 | N1X：Arm Grace CPU + Blackwell RTX **集成** GPU | NVIDIA 官方端口指南 |
| 设备 ID | **0x2E03**（6144 CUDA 核笔记本）/ **0x2E13**（6144 核桌面）/ **0x2E06**（5120 核笔记本） | 官方枚举 |
| 算力 | 计算能力 **12.1 / sm_121** | CUDA GPUs 表 |
| 系统 | **仅 Windows 11 on Arm64**；官方口径 "Linux workloads require WSL2" | NVIDIA 文档 |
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

- **默认底座 = llama.cpp 原生 Windows**，因为它是 **NVIDIA 第一方配方唯一验证过的路径**
  （local-ai-inference-recipes 里 35B-A3B 的命令、min_vidmem_gb=34、端口 9931；注意该仓库自带
  "AI-assisted, verify yourself" 免责声明）。
- **Strata 在 RTX Spark 上只有 WSL2 一条路。** 这不是风格偏好，是硬事实：Strata 自己的
  `install.ps1` 在 Windows-on-ARM 上**直接拒装**（原话 *"this computer ($arch) is a Windows on ARM PC.
  Strata needs an NVIDIA or AMD graphics card and has no engine for ARM processors"*），
  v0.2.29 发布物里**没有任何 windows-arm64 资产**；官方 issue **#7395** 原话
  *"Via WSL2, Strata already runs ARM-native on this machine"*（#4579 同主题，均 open）。
  所以 `-Strata` 路线是 WSL2 内的 `linux-aarch64` 引擎，且**绝不静默回退**。
  社区移植 `zackyangzeqi-spec/strata-n1x-Zackyzq`（v0.2.8-n1x.1）作者自述 "clean-machine
  installation remain unverified"，签名也没有，不进默认路径。Prism x64 模拟跑 Strata 不推荐。
- **微调只在 Linux 侧（WSL2）做。** 同样的原因：PyTorch 原生 win-arm64 CUDA 不可用
  （pytorch **#190448** open：CMake 硬编码 `lib/x64`；#208163/#206222 无 MSVC NEON ATen；
  #206235 无 CPU 量化引擎；#154260 PyPI 无 win-arm64 轮子）。
- **下载绝不 `--all`**：UD-Q8_K_XL 整仓 62.3GB + engram 21.8GB，64GB 机器直接爆盘爆内存；
  `lib\Model.ps1` 精确 `--include` 分片并设 `HF_HUB_DISABLE_XET=1`。
- **DSH（deepseek-ai/deepseek-harness）也只跑 WSL2**：`platforms.json` 只有
  linux-x64/arm64、macos、win-x64，**没有 win-arm64**。安装时显式关掉默认开启的遥测与
  session-log 上传插件（详见 docs/SOURCES.md DSH 节与 Dsh.ps1 注释）。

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

## 6. 本套件明确**不**承诺的东西（摘要，全文见 UNVERIFIED C）

- 不承诺任何 tok/s（64GB 机器上没有任何已发表的 Qwen4 吞吐数据）；
- 不承诺能微调"全参"：engram BF16 38.12GiB + 40GB 权重 ≈ 78GiB > 64GB，**全量微调做不到**；
  唯一有依据的是 4bit + attention-only + 短 ctx + engram 落盘的 QLoRA，且 Unsloth 官方原话
  *"there is no measured Qwen4 QLoRA minimum"*；
- 不承诺 MTP 可训练（所有框架都不行）、不承诺 GGUF-LoRA 导出（llama.cpp
  `conversion/qwen.py` 没有 Qwen4 类）、不承诺 Docker 路线（0.2.20-cuda13 镜像没有
  strata-q4-lite 引擎）；
- 不承诺 64GB **桌面** SKU 存在（未核实）。

## 7. 目录结构

```
qwen4-rtx-spark-deploy/
├── install.ps1                  # Windows 主入口（stages: prep/engine/model/serve/dsh/all）
├── install.sh                   # WSL2/Linux 镜像入口（Strata 或 llama.cpp）
├── lib/
│   ├── Hardware.ps1             # 硬件检测、显存预算、量化 ladder、微调可行性画像
│   ├── Engine.ps1               # llama.cpp / Strata 安装与参数白名单、启动闸门
│   ├── Model.ps1                # 精确下载（禁 --all）、engram 分片
│   ├── Server.ps1               # llama.cpp 命令行生成（官方命令为基线）
│   └── Dsh.ps1                  # DSH 配置生成（遥测/插件显式关闭）
├── scripts/
│   ├── 00-prep-windows.ps1      # Windows 前置修复（页面文件/大页/防火墙/电源），需 -Apply
│   ├── 00-prep-wsl.sh  01-install-strata.sh  02-download-model.sh  03-serve.sh
│   ├── 04-install-dsh.sh  05-autotune.sh  06-bench.sh  07-healthcheck.sh   # WSL 侧
│   ├── 06-bench.ps1  07-healthcheck.ps1  # Windows 侧（install.ps1 收尾横幅引用）
│   └── 10-finetune.sh  11-export-gguf.sh # WSL 侧 QLoRA / GGUF 导出
├── config/profiles/             # 64gb-safe / 64gb-balanced / 64gb-max-ctx / 128gb-max 示例画像
├── tools/
│   ├── selftest.ps1             # 硬件快照 + 档位矩阵 + DSH YAML 结构断言（不联网）
│   ├── verify-args.ps1          # 命令行回归断言
│   ├── test-profile.ps1         # profile 保存/导入往返 + 装不下必抛错
│   └── fix-encoding.ps1         # 文档编码规整（UTF-8 无 BOM + LF），-Check 做 CI 门禁
├── services/                    # Windows 服务/计划任务注册材料
└── docs/                        # 本文档四件套 + 本 README
```

## 8. 自检（不联网、不装东西）

```powershell
pwsh -File tools\selftest.ps1     # 期望输出 PASS(N)，exit 0
pwsh -File tools\verify-args.ps1  # 档位矩阵 + 命令行断言
pwsh -File tools\test-profile.ps1 # profile 往返与拒装测试
```

改过文档后跑 `pwsh -File tools\fix-encoding.ps1`，提交前用 `-Check` 门禁（exit 0 才算过）。
