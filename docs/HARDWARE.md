# RTX Spark（N1X）硬件深潜

只写会改变部署决策的事实。来源标注规则见 README §5；DGX Spark 数据一律带
`[DGX Spark，仅供参考，勿套用]` 标签。

## 1. 这颗芯片到底是什么

- **N1X = Arm Grace CPU + Blackwell RTX 集成 GPU**，计算能力 **12.1 / sm_121**（CUDA GPUs 表）。
- 官方枚举的设备 ID：**0x2E03**（6144 CUDA 核，笔记本）/ **0x2E13**（6144 核，桌面）/
  **0x2E06**（5120 核，笔记本）。`lib\Hardware.ps1` 用这三个 ID 判断"你真的是 RTX Spark 吗"，
  不匹配就要求 `-AllowNonSpark`。**64GB 桌面 SKU 是否存在未核实**（见 UNVERIFIED C）。
- **系统只有 Windows 11 on Arm64**。NVIDIA 官方口径：*"Linux workloads require WSL2"*。
  但这句话只约束"要跑 Linux 程序"的场景 —— **推理不需要 Linux**：Strata 有 `windows-x86_64`
  一等平台（`latest.json` 的 platform 键），llama.cpp 有原生 `win-cuda-...-arm64` 包，
  两者都已在 64GB 机器上实机跑通 Qwen4。所以本套件是**纯 PowerShell 的 Windows 原生部署**；
  WSL2 路线已整体删除（签名 feed 里没有任何 `linux-aarch64` 引擎，装得上 Terminal 也跑不了模型）。
  唯一还在 Linux 侧的是**实验性微调**（`scripts/10-finetune.sh` / `11-export-gguf.sh`，
  在任意 Linux 机器/容器上训练，产物 GGUF 拷回本机部署）——因为 PyTorch 没有可用的 win-arm64 CUDA。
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
| `nvidia-smi` | **只报 carve-out** | 且在 Spark 上**把可用显存报错偏高**（llama.cpp #31670，Strata #8663 同现象）——别拿它规划，别拿它验收 |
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

### 2.1 三个内存区域，以及"显存调到 48GB"到底改了什麼

NVIDIA 端口指南（*Managing Unified Memory Architecture*）把这块统一内存划成三个逻辑区域：

| 区域 | 谁能碰 | 是否需要显存同步 |
|---|---|---|
| dedicated carve-out | GPU 独占 | 否 |
| shared system memory | CPU 与 GPU 都能访问 | **是**（要显式同步才能被 GPU 访问） |
| CPU-only memory | 只有 CPU | —（GPU 不可达） |

官方对 shared 大小的定义是**派生量**，不是可调项（原话）：
> *"The nominal shared system memory size is the post-carveout capacity minus 16 GB.
> That value is clamped to a minimum of 50% and a maximum of 80% of the post-carveout capacity."*

按这条公式自己算出来的数（**派生值，不是 NVIDIA 给的表**）：

| carve-out | 剩余 | shared（算式值→钳位后） | CPU-only |
|---|---|---|---|
| 8 GB | 56 | 40 → 44.8（50% 地板） | 11.2 |
| **36 GB（64GB 机官方最高档）** | 28 | 12 → **14**（50%） | **14** |
| **48 GB（本机目标）** | 16 | 0 → **8**（50% 地板） | **8** |
| 78 GB（128GB 机档位） | 50 | 34 → 40（80% 天花板） | 10 |

三条必须记住的推论：

1. **调高 carve-out 不是白送显存**，它是从 CPU 侧搬走的：48GB 档位下 CPU-only 只剩约 8GB。
   engram mmap、KV offload、以及 OS/page-in 都靠这部分，**调过头反而更慢**。
2. **谁住在 dedicated、谁住在 shared 不由你决定**（*Allocation placement is non-configurable*
   — the driver determines whether memory resides in the dedicated or shared segment）。
3. **口径别混着用**：`cudaMemGetInfo` = dedicated + shared 之和的预算；
   `nvmlDeviceGetMemoryInfo_v2` = 只有 carve-out；DXGI 的两个字段才是真实的物理划分。
   另外官方明确**不建议用 `cudaMallocManaged`**。

调高的正确姿势与风险见 README 的 Tips 小节与 `scripts\00-prep-windows.ps1` 第 8 节。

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

### 4.1 电源模式与"别让机器睡着"

NVIDIA 端口指南 *Power Management* 一节的三个事实：

- 对 **AI 推理吞吐**，官方推荐 **Performance Mode**；**Balanced 也接受**；
  功耗敏感的场景才用 Quiet。
- **P0 状态只在插着交流电时才完全可用**，靠电池时 CPU/GPU 都会降频 ⇒ 本套件的供电检查因此是硬门槛。
- x86_64 程序跑在 ARM64 上本身就有**指令模拟开销**（Prism）——Strata 的 Windows x64 路线就属于这类，
  所以更要给足功耗，别一边用 x64 引擎一边跑 Quiet 档。

睡/休眠则是另一类事故：35B 的权重几十 GB，加载要几十秒到几分钟，中途休眠 = 前功尽弃 +
显存被换出后页文件暴涨；计划任务（`services\install-task.ps1`）配成无人值守后，
"没人动键盘 → 睡着 → 服务消失"尤其常见。`scripts\00-prep-windows.ps1 -Apply` 会自动把
接电时的待机/休眠/硬盘关闭设成"从不"；**显示器关闭故意保留**（掉不了性能，只是省屏幕电），
要连显示器也不关就加 `-KeepMonitorOn`。想自己核对：`powercfg /requests` 看谁在阻止睡眠。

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

## 6. 软件生态的 Arm64 缺口（决定"什么只能在 Linux 侧做"）

- Windows Arm64 Python 轮子缺口，需源码构建：**cryptography、grpcio、PyArrow、tiktoken、OpenCV**。
  tiktoken 要单独点名：Qwen4 参考 tokenizer 依赖它，这也是微调只能留在 Linux 侧的又一个理由。
- PyTorch 原生 win-arm64 CUDA 不可用：pytorch #190448（CMake 硬编码 `lib/x64`，open）、
  #208163/#206222（无 MSVC NEON ATen）、#206235（无 CPU 量化引擎）、#154260（PyPI 无 win-arm64 轮子）。
  ⇒ 微调脚本（实验性）只在 Linux 上跑，产物拷回本机。
- x64 应用/二进制在 Arm64 上靠 Prism 模拟，**Arm64 进程不能加载 x64 DLL**。这条曾经把 Strata
  的 x64 路线判了死刑，**实测推翻了这个推断**：Strata 的 Windows x64 版在 Spark 上安装、
  启动、部署 Qwen4 全部正常（用户实机验证）。Prism 只翻译 CPU 指令，GPU 代码原生执行
  （NVIDIA 端口指南 umacuda 一节），代价是 CPU 侧的模拟开销，**具体吞吐损失没有一手数字**。
  2026-12-09 实机单次回报：UD-Q4_K_XL / 256K ctx / **约 100 tok/s**（未固定 prompt、未预热、
  未记 MTP 开关 ⇒ 只当量级参考，见 UNVERIFIED A20）。想量化模拟代价，用 `-Engine llama`
  （原生 arm64 llama.cpp）跑**同一 prompt 同一轮数**对照，才有意义。
- Strata 原生 Windows 的前置：驱动 **≥580.65**（`strata-engine-0.1.73-windows-x86_64-cuda-cuda13`
  清单里的 `min_driver`），setup.exe 装在当前用户下、**不需要管理员权限**（官方 INSTALL.md）。
  引擎家族两个：`strata`（GGUF）与 `strata-q4-lite`（`.strata` packs）。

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
