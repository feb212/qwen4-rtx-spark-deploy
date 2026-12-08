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
  WSL2 `nvidia-smi` 只报 carve-out 且在 Spark 上**虚报可用值**（llama.cpp #31670）；
  `cudaMemGetInfo` = dedicated+shared；Strata #4579 原话："Windows reports about 64 GiB of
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
- **原因**：5.1 有引号处理 bug（社区确认），本套件只支持 **PowerShell 7（pwsh）**。
- **修法**：`winget install Microsoft.PowerShell` 后用 `pwsh -File install.ps1`。

## 3. Strata（WSL2）专属

### 3.1 `strata launch` 退出码 0，但模型根本没在跑
- **原因**：launch 可能**只完成了下载**就退出 0。退出码不是就绪信号。
- **修法**：唯一就绪判据是 `curl -s -m 5 http://127.0.0.1:8080/health` 里
  **`"loaded": true`**。套件与 healthcheck 脚本都按此把关。另记：**exit 7** = `--yes`
  无法停掉运行中的模型；**exit 8** = `--start-again` 失败。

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

### 3.7 Q8 大 ctx 在 WSL 下 ~96s prefill 后 OOM（`the token id buffer (out of memory)`）
- **原因**：Strata #8663：WSL 下 UD-Q8_K_XL@256K 被加载进 **Shared** 内存。
- **修法**：WSL 路线用 UD-Q4_K_XL / ctx 65536（套件默认）；要 Q8 上原生 Windows llama.cpp 路线。

### 3.8 用 Control UI 改 Q8 PLE 后起不来
- **原因**：Strata #8196：Control 会重规划 Q8 PLE 并失败。
- **修法**：用 CLI `strata launch` 参数化起服务，别在 Control 里改档位。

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

### 4.4 WSL2 里 `nvidia-smi` 显示的可用显存比 Windows 侧乐观
- **原因**：llama.cpp #31670，Spark 上 WSL2 驱动虚报。
- **修法**：见 1.2；一切以真实分配结果为准。

## 5. 下载与模型

### 5.1 下载把整仓 62GB+ 都拉下来了
- **原因**：`--all`。UD-Q8_K_XL 整仓 62.3GB + engram 21.8GB，64GB 机器必爆。
- **修法**：用 `lib\Model.ps1`/`02-download-model.sh` 的精确 `--include` 分片路径；
  永远不要手敲 `--all`。

### 5.2 HF 下载卡在 xet 通道 / 反复断
- **原因**：无以太网口 + Wi-Fi 7 环境下的传输通道问题；xet 后端在弱网下更难恢复。
- **修法**：保持 `HF_HUB_DISABLE_XET=1`（套件默认）；重跑下载脚本续传。

## 6. 微调（WSL2）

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
- **原因**：系统代理劫持 127.0.0.1；且 DSH 的 NO_PROXY **不支持 CIDR 和 SOCKS**。
- **修法**：`NO_PROXY` 逐项写 `127.0.0.1,localhost,::1`。另注意代理密码会以明文传给子命令，
  谨慎设置。

### 7.3 担心日志外传
- **原因**：DSH 的 `session-log-deepseek` 插件**默认开启**，把日志后缀上传到 deepseek.com；
  另有 OTel collector（dsh-otel-collector.deepseeksvc.com/v1/logs）。
- **修法**：用套件生成的配置（显式关 session-log-deepseek、plugin-package-inventory-deepseek、
  remote-config），并用 `dsh --dump-config` 复核。

## 8. 还是不行？

按顺序贴出：`pwsh -File tools\selftest.ps1` 输出、`strata launch ... --plan --output json`
（WSL 路线）、服务 `/health` 或 `/v1/models` 响应、以及你对照本文哪一节失败。
不要先调 batch/ctx 碰运气——先确认页面文件、DXGI 预算读数和就绪判据这三个基本盘。
