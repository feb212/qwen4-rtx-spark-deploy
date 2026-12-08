# RTX Spark（N1X）硬件深潜

只写会改变部署决策的事实。来源标注规则见 README §5；DGX Spark 数据一律带
`[DGX Spark，仅供参考，勿套用]` 标签。

## 1. 这颗芯片到底是什么

- **N1X = Arm Grace CPU + Blackwell RTX 集成 GPU**，计算能力 **12.1 / sm_121**（CUDA GPUs 表）。
- 官方枚举的设备 ID：**0x2E03**（6144 CUDA 核，笔记本）/ **0x2E13**（6144 核，桌面）/
  **0x2E06**（5120 核，笔记本）。`lib\Hardware.ps1` 用这三个 ID 判断"你真的是 RTX Spark 吗"，
  不匹配就要求 `-AllowNonSpark`。**64GB 桌面 SKU 是否存在未核实**（见 UNVERIFIED C）。
- **系统只有 Windows 11 on Arm64**。NVIDIA 官方口径：*"Linux workloads require WSL2"*。
  这条决定了整个套件的形状：原生 Windows 跑 llama.cpp，其它一切（Strata、PyTorch、DSH）进 WSL2。
- CPU：两个簇混布 **Cortex-X925(P) + Cortex-A725(E)**，顶配 10P+10E，L3 不对称。
  **坑：E 核先枚举且 P/E 交错编号**，"前 N 个核"这种直觉全选错。实测亲和性掩码：
  **E = `0x07C1F`，P = `0xF83E0`**（调研存档实测；绑核前先 `pwsh -File tools\selftest.ps1`
  打印硬件快照复核）。
- 编译旗标（自编译时抄这些，别抄 DGX 社区的）：MSVC `/arch:armv8.3 /feature:rcpc`；
  Clang `-mcpu=cortex-x925+crypto`（GEMM 场景加 `+dotprod`）。**避开 armv8.4 目标**。
- 内存管理：Grace-Blackwell 上 CDMM（coherent driver memory management）默认开。
  避免 `cudaMallocManaged`，优先 `cudaHostRegister` / `VirtualAlloc2` 2MB 对齐。
- 网络：**没有以太网口**，也没有 ConnectX（那是 `[DGX Spark，仅供参考，勿套用]` 的
  ConnectX-7 2×QSFP @200Gb/s + 4 台集群）。本机是 MediaTek Wi-Fi 7（MT7925，标称 ~2.2 Gbit/s）。
  意味着：模型下载慢/断流是常态，`lib\Model.ps1` 的断点续传和精确 `--include` 不是锦上添花。
  兼容性查询可用 worksonwoa.com。

## 2. 内存报告的五种口径（Windows 统一内存的重灾区）

同一个 64GB 机器，不同 API 会告诉你五个不同的"可用内存"。**每一个都可能骗你**：

| API | 它报的是什么 | 坑 |
|---|---|---|
| NVML `nvmlDeviceGetMemoryInfo_v2` | **只报 dedicated carve-out** | 你以为 GPU 只有 4GB，其实远不止 |
| WSL2 `nvidia-smi` | **只报 carve-out** | 且在 Spark 上**把可用显存报错偏高**（llama.cpp #31670，Strata #8663 同现象）——别拿它规划，别拿它验收 |
| `cudaMemGetInfo` | dedicated **+ shared** 之和 | 比 NVML "大"，但 shared 部分是系统内存的共享额度，不是白送的 |
| Windows 任务管理器 | 系统内存视角 | 看不见 GPU 侧占用如何吃 commit |
| **DXGI `DXGI_ADAPTER_DESC1.DedicatedVideoMemory`** | **固件 carve-out 的权威读数** | 本套件 `lib\Hardware.ps1` 以此为准，不从总内存推断 |

两条官方/社区原话，说明为什么必须这么谨慎：

- Strata #4579：*"Windows reports about 64 GiB of system RAM while CUDA reports about
  110 GiB of VRAM"*——同一台机器，两个"事实"。
- NVIDIA 论坛（t/389832、t/386453）：*"CUDA allocations consume system commit even with
  96 GiB dedicated GPU memory"*——CUDA 分配消耗**系统 commit**，而 WDDM 下 GPU 可见内存骑在
  页面文件上。这就是页面文件必须 ≥128GiB（Initial 98304 / Max 131072 MiB + 重启，社区验证值）的原因。

**固件 carve-out 的实测参照**：128GB 机器默认固件保留约 **62.5GB**（OEM 允许调到 96GB）。
64GB 机器的默认值没有一手数字，所以套件读 DXGI、不猜。NVIDIA 官方验证过的预设档位是
**8/16/24/28/32/36/78/79 GB**：64GB 机器最高 36GB，**78/79 是 128GB 机器的档位**，
在 64GB 上一律禁用（`ForbidAboveGb=48`）。

## 3. 存储：裸盘很快，BitLocker 让它原形毕露

- 单条 M.2-2280 PCIe Gen5：裸盘实测 **14.1 GB/s 读 / 1.67M IOPS**（社区实测）。
- 但出厂 NTFS + **BitLocker（默认开启，XTS-AES-128）** 把 **4K 随机打到 ~300K IOPS**。
  这个 ~5.5 倍差距直接决定 engram 策略：engram 的 mmap 页入本质是 4K 随机读，
  所以 64GB 机器上 engram（BF16 40.96GB）**绝不整体塞进 RAM**（RAM 常驻会挤掉 KV 和权重），
  而是 `--load-mode mmap --lazy-mode on` 让页缓存替你干活；首次命中慢是预期行为，不是 bug。
- 对照实测（调研存档）：一个 21.1GB 的模型冷读 8.77s、热读 4.47s——顺序读没问题，
  随机小 IO 才是 BitLocker 的靶子。
- `00-prep-windows.ps1` 会探测系统盘 BitLocker 状态并如实报告（不擅自动它）。

## 4. 功耗与散热：OEM 电源档是隐藏的 20%+ 变量

- TDP：**笔记本 45–80W，桌面 140W**（官方规格）。Surface 版实测 64GB 机型 PL2 80W / PL1 60W，
  GPU 80W @ 2545MHz。
- **同一个型号，电源档不同就是两台机器**：ASUS 出厂 "Standard" 档整芯片只给 45W；
  切到 Performance 后同一 matmul 从 **54.7 → 66.4 TFLOPS**（社区实测，约 +21%）。
  所以本套件的 bench 先要求 `install.ps1` 的**交流供电检查**通过，再谈数字。
- 真实事故：OpenBLAS 全核 FP64 压测把两台 Surface 各干 shutdown 三次，**95°C、3 倍功耗**。
  这不是段子，是"别在笔记本上跑满负荷对照实验"的一手证据。
- `[DGX Spark，仅供参考，勿套用]` DGX 侧的 tok/s（如论坛 t/391368 的 Qwen4 100.2 tok/s）
  来自 GB10 + 独立散热方案，与 N1X 笔记本功耗墙无关。

## 5. 计算路径上的两个静默炸弹

1. **NVFP4 KV cache 在 sm_120/121 上静默出错。** 有无模型复现仓库
   `jethac/vllm-nvfp4-kv-consumer-blackwell-repro`，**修复未合并**。表现为输出质量悄悄劣化，
   不报任何错。所以本套件的 KV 量化只发 llama.cpp 合法名
   （f32/f16/bf16/**f8_e4m3**/q8_0/q4_0/q4_1/iq4_nl/q5_0/q5_1；注意 **"fp8" 是非法名**，
   `lib\Server.ps1` 映射到 `f8_e4m3`），永不碰 NVFP4。
2. **sm_121 的 FP8 有 CUTLASS 空窗。** CUTLASS 不报 sm_121 ⇒ vLLM 静默回退到
   `ChannelWiseTorchFP8ScaledMMLinearKernel`（社区原话：这个回退"比 matmul 本身还贵"）。
   社区 Triton 修复：`Monash-Neurology-AI-inference-lab/rtx-spark-fp8-kernel`（Apache-2.0，
   带 `--undo` 可回滚）。相关开关：`VLLM_USE_BREAKABLE_CUDAGRAPH=0`、`VLLM_RTX_FP8_FUSED=1`、
   `PYTHONUTF8=1`。llama.cpp 路线不受此影响，这也是默认选它的原因之一。

## 6. 软件生态的 Arm64 缺口（影响 WSL 之外的所有想法）

- Windows Arm64 Python 轮子缺口，需源码构建：**cryptography、grpcio、PyArrow、tiktoken、OpenCV**。
  tiktoken 要单独点名：Qwen4 参考 tokenizer 依赖它，这也是微调走 WSL 的又一个理由。
- PyTorch 原生 win-arm64 CUDA 不可用：pytorch #190448（CMake 硬编码 `lib/x64`，open）、
  #208163/#206222（无 MSVC NEON ATen）、#206235（无 CPU 量化引擎）、#154260（PyPI 无 win-arm64 轮子）。
- x64 应用/二进制在 Arm64 上靠 Prism 模拟，**Arm64 进程不能加载 x64 DLL**——Strata x64 模拟路线
  因此不推荐，社区原生移植见 README §4。
- Strata WSL2 前置：`linux-aarch64` CUDA13 引擎要求驱动 **≥580.65**、glibc **≥2.39**
  （Ubuntu 24.04 起），引擎名 **strata-q4-lite**（发布物里没有 `strata-engine-*` 这种名字）。

## 7. 套件如何把这些事实变成代码行为

| 事实 | 代码行为 |
|---|---|
| 内存口径互相矛盾 | 预算只信 DXGI DedicatedVideoMemory / 手动值 / 官方钳位公式（Hardware.ps1） |
| 官方预设 64GB 封顶 36GB | 公式路径 64GB 机器钳到 36GB；78/79 档禁用 |
| BitLocker 随机 IO 塌方 | engram 永远 mmap+lazy，绝不 RAM 常驻 |
| WDDM 页面文件依赖 | 页面文件 <131072MiB 直接拒绝安装 |
| 电源档是 20%+ 变量 | 交流供电是安装前置检查；bench 报告记录供电状态 |
| E/P 交错枚举 | 亲和性只允许显式掩码（E=0x07C1F / P=0xF83E0），不搞"前 N 核" |
| NVFP4 KV 静默劣化 | KV 类型白名单，永不发 NVFP4/fp8 非法名 |
