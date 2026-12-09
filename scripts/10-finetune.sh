#!/usr/bin/env bash
# =============================================================================
# 10-finetune.sh —— Qwen4-35B-A3B 的 LoRA/QLoRA 微调（**实验性，64GB 上未验证**）
#
# 只在 Linux 上跑（**任意一台** Linux 机器/容器，Ubuntu 24.04 arm64 最顺）。
#   RTX Spark 本身是 Windows 11 on Arm，而原生 Windows-on-Arm 的 PyTorch+CUDA 不可用：
#   pytorch#190448（CMake 写死 lib/x64、
#   bin/x64、extras/CUPTI/lib/x64）、#208163/#206222（无 MSVC NEON ATen）、
#   #206235（无 CPU 量化引擎）、#154260（PyPI 没有 win-arm64 包）。
#   ⇒ 所以正确姿势是：在另一台 Linux 机器（或容器）上训练，产出的 GGUF 拷回本机，
#     再用本套件的 Strata 路线部署。整套 WSL2 路线已剔除 —— 官方 Strata feed 里
#     没有任何 aarch64 引擎，装得上 Terminal 也跑不了模型（用户实测"跑不通"）。
#
# 为什么走 Unsloth Studio CLI：它是唯一同时满足「支持 Qwen4 + 无头 + 可脚本化 +
#   自动处理 engram 表」的路径。Axolotl 的 QLoRA 要约 90GiB，64GB 放不下；
#   TRL 的 SFTTrainer 有 CI 但没有可脚本化的完整配方；llama.cpp 只能推理
#   （examples/training/README.md 是 FP32/WIP，conversion/qwen.py 里**没有 Qwen4 类**
#   ⇒ 没有 GGUF-LoRA），所以不能"直接改 GGUF"，只能 HF 权重 → 训练 → 导出 GGUF。
#
# 🔴 绝不承诺能跑。Unsloth 原话：**"there is no measured Qwen4 QLoRA minimum."**
#   显存账：engram(PLE) 表 160,003,584 × 128 = 20.48B 参数 = 40.96GB 十进制 = 38.12GiB BF16。
#   Unsloth CI 断言 4bit/bs1/2048tok < 40GB —— 那是 CI 断言、不是 benchmark，而且**不含 engram**。
#   40GB + 38.1GiB ≈ 78GiB > 64GB ⇒ 唯一有依据的组合是把 engram 表落盘
#   （UNSLOTH_FROZEN_TABLE=disk）+ 只训 attention + r<=16 + seq 1024 + bs1 + 4bit。
#   这仍然是**推导**，不是实测。
#
# 数值纪律：本文件的档位必须与 lib/Hardware.ps1 的 Get-QwsFinetuneProfile 逐字一致。
#   改任何数字都要两边一起改，然后跑 tools/selftest.ps1。
#
# 用法:
#   scripts/10-finetune.sh --dataset <路径或数据集名>     # 真跑（先自动 --dry-run 把关）
#   scripts/10-finetune.sh --dataset x --dry-run          # 只打印解析后的 YAML 和环境
#   scripts/10-finetune.sh --dataset x --max-steps 1      # 冒烟（#201023 的 RSS 看门狗会盯着）
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
FT_DIR="${FT_DIR:-$INSTALL_ROOT/finetune}"
mkdir -p "$INSTALL_ROOT" 2>/dev/null || true   # 让后面的 df / 输出目录有确定的落点

log()  { printf '[+ ] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[!!] %s\n' "$*" >&2; }
die()  { printf '[XX] %s\n' "$1" >&2; shift; local h; for h in "$@"; do printf '     %s\n' "$h" >&2; done; exit 1; }
run() { log "\$ $*"; if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi; "$@"; }

# ------------------------------------------------ 档位（= Get-QwsFinetuneProfile，逐字对齐）
QWFT_4BIT=1
QWFT_SEQ=1024          # 总内存 <60GB 时降到 512
QWFT_BS=1
QWFT_ACCUM=4
QWFT_R=16              # 总内存 <60GB 时降到 8
QWFT_ALPHA=16          # ⚠ 是 16 不是 32：与 Hardware.ps1 的 LoraAlpha 一致
QWFT_DROPOUT=0.0
# 数组而不是空格字符串：顶部 IFS=$'\n\t' 不含空格，`for x in $VAR` 不会按空格分词。
QWFT_TARGETS=(q_proj k_proj v_proj o_proj)   # **仅 attention**；router/gate 必须留在 adapter 之外
QWFT_FINETUNE_MLP=false    # 打开要显式 --train-mlp，且没有实测依据
QWFT_VISION=false
QWFT_CKPT=unsloth
QWFT_OPTIM=adamw_8bit
QWFT_LR=0.0002
QWFT_PACKING=false         # packing 需要 PR #17827，这里默认关
QWFT_TRUST_REMOTE=true     # Qwen4 tokenizer 要 reference 实现（win-arm64 还没有 tiktoken 轮子）
QWFT_WARMUP=5
QWFT_WD=0.01
QWFT_SEED=3407
QWFT_MAX_STEPS=30          # 冒烟步数；不是"训练完成"
QWFT_MIN_TOTAL_RAM_GB=60   # 低于这个值就退到 seq512/r8
QWFT_MIN_FREE_DISK_GB=20   # fail-fast 门槛（HF 权重 33 分片要落盘）
# RSS 看门狗：这是**启发式阈值，不是上游实测值**。#201023 的特征是 cudaMalloc 一路吃主机内存
# 直到内核开始驱逐、整机假死，所以用"RSS 单调猛涨"作为可观测信号，而不是等异常抛出。
QWFT_RSS_GROW_LIMIT_MB=8192
QWFT_RSS_WATCH_SECS=180

# 必设环境变量（每条都有出处）
export UNSLOTH_FROZEN_TABLE=disk                # 64GB 上唯一可能可行的表放置
export UNSLOTH_FROZEN_TABLE_PROVENANCE=strict   # adapter 带 frozen_tables.json sidecar，严格校验
export UNSLOTH_DATASET_NUM_PROC=1               # 修数据集预处理的 fork-OOM（#17701）
export PYTORCH_CUDA_ALLOC_CONF=per_process_memory_fraction:0.75   # pytorch#201023：integrated==1 时
#   garbage_collection_threshold 静默失效，必须用 per_process_memory_fraction，否则整机假死
export TOKENIZERS_PARALLELISM=false
export HF_HUB_DISABLE_XET=1

usage() {
  cat <<'EOF'
10-finetune.sh —— Qwen4 LoRA 微调（实验性；64GB 上无人验证过）

必填:
  --dataset NAME|PATH      数据集名（HF hub）或本地 json/jsonl 路径
选项:
  --dry-run                只解析并打印 YAML/环境，不训练
  --max-steps N            冒烟步数（默认 30；1 用于 #201023 的 RSS 观察）
  --output-dir DIR         适配器输出目录（默认 $INSTALL_ROOT/finetune/<时间戳>）
  --train-mlp              连 MoE MLP 一起训（**没有实测依据**，会再红字警告一次）
  --allow-non-spark        跳过 sm_121 检查（只为在别的机器上看 YAML，别真跑）
  --plan-only              只做本地降档推导 + 打印 YAML，完全不碰环境（在开发机上预览配置用）
EOF
}

DATASET=''; DRY_RUN=0; PLAN_ONLY=0; MAX_STEPS="$QWFT_MAX_STEPS"; OUT_DIR=''; TRAIN_MLP=0; ALLOW_NON_SPARK=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dataset)     DATASET="${2:-}"; shift 2 ;;
    --dataset=*)   DATASET="${1#*=}"; shift ;;
    --dry-run)     DRY_RUN=1; export DRY_RUN; shift ;;
    --max-steps)   MAX_STEPS="${2:-}"; shift 2 ;;
    --max-steps=*) MAX_STEPS="${1#*=}"; shift ;;
    --output-dir)  OUT_DIR="${2:-}"; shift 2 ;;
    --train-mlp)   TRAIN_MLP=1; shift ;;
    --allow-non-spark) ALLOW_NON_SPARK=1; shift ;;
    --plan-only)   PLAN_ONLY=1; DRY_RUN=1; export DRY_RUN; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             die "未知参数：$1" "scripts/10-finetune.sh --help" ;;
  esac
done
[[ -n "$DATASET" ]] || die '缺少 --dataset。' '例子：scripts/10-finetune.sh --dataset timdettmers/openassistant-guanaco --max-steps 1'

# 总内存不足就自动降档（与 Hardware.ps1 的 -lt 60 分支一致）
TOTAL_RAM_GB=$(awk '/MemTotal/ {printf "%d", $2/1048576}' /proc/meminfo 2>/dev/null || echo 0)
if [[ "$TOTAL_RAM_GB" -gt 0 && "$TOTAL_RAM_GB" -lt "$QWFT_MIN_TOTAL_RAM_GB" ]]; then
  QWFT_SEQ=512; QWFT_R=8
  warn "总内存 ${TOTAL_RAM_GB}GB < ${QWFT_MIN_TOTAL_RAM_GB}GB：自动降到 seq=512 / r=8。"
  warn "即便降档也只是**提高**不 OOM 的概率，没有任何实测保证。"
fi
if [[ "$TRAIN_MLP" == "1" ]]; then
  QWFT_FINETUNE_MLP=true
  warn '你打开了 MoE MLP 训练：官方没有 64GB 上的可行数据，router/gate 还必须留在 adapter 外。'
  warn '如果这一步 OOM，先退回默认的 attention-only，再谈别的。'
fi

# ---------------------------------------------------------------- 前置检查
# --dry-run 时把"环境类"检查降级为警告（允许在开发机上看 YAML）；真跑必须全过。
hard_fail=0
check() {   # check <说明> <命令...>
  local desc="$1"; shift
  local out rc=0
  out="$("$@" 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]]; then ok "$desc"; else
    if [[ "$DRY_RUN" == "1" ]]; then warn "$desc —— 未通过（dry-run 里只警告）：$out"
    else warn "$desc —— 未通过：$out"; hard_fail=1; fi
  fi
}

log '前置检查（这些都是"白跑几小时"的开关，宁可现在停）'
if [[ "$PLAN_ONLY" == "1" ]]; then
  warn '--plan-only：跳过全部环境检查，只推导档位并打印 YAML。这份配置**没有**经过任何机器验证。'
else
[[ "$(uname -s)" == "Linux" ]] || die '只能在 Linux 里跑（原生 Windows-on-Arm 的 PyTorch+CUDA 不可用，pytorch#190448）。' \
  '在任意一台 Linux（Ubuntu 24.04 arm64 最顺）机器或容器里训练，产出的 GGUF 拷回 RTX Spark 用 Strata 部署。'
# 注意别写成 `grep ... && warn ...`：/proc/version 不存在时整个 && 列表返回非 0，set -e 会当场退出。
if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
  warn '当前在 WSL2 里：本套件已不支持 WSL2（跑不通），建议改用独立 Linux 机器/容器；'
  warn '  另外 WSL2 的 nvidia-smi 在 Spark 上会误报空闲显存（llama.cpp#31670），数字别当真。'
fi
[[ "$(uname -m)" == "aarch64" ]] || warn "CPU 架构是 $(uname -m)，不是 aarch64；NVIDIA OOT 轮子只发了 aarch64。"

py_cmd() { python3 -c "$1"; }
check 'sm_121：torch.cuda.get_device_capability() == (12, 1)' py_cmd '
import sys, torch
if not torch.cuda.is_available(): sys.exit("CUDA 不可用")
c = torch.cuda.get_device_capability()
if tuple(c) != (12, 1): sys.exit("算力是 %s，不是 (12,1)=RTX Spark；很可能装错了 wheel（sm_121 aarch64 由 pytorch#178891 支持）" % (c,))
'
check 'transformers >= 5.26.0' py_cmd '
import sys, transformers
v = tuple(int(x) for x in transformers.__version__.split(".")[:2])
if v < (5, 26): sys.exit("transformers %s 太老，Qwen4MoeForConditionalGeneration 需要 >= 5.26.0（Unsloth DGX Dockerfile 里钉的 4.56.2 不可用）" % transformers.__version__)
'
check 'tiktoken 可导入' py_cmd 'import tiktoken'
check 'unsloth CLI 可用' sh -c 'command -v unsloth >/dev/null'
if [[ "$ALLOW_NON_SPARK" == "1" ]]; then warn '--allow-non-spark：跳过了算力检查，只可用于查看 YAML。'; fi

# 测不出来（df 变体不同、路径还不存在）时**不能**当成"0GB 可用"然后 abort——
# 那等于用一个测量故障去冒充真实故障。测不到就只警告。
DISK_FREE_GB=''
if df_out=$(df -BG --output=avail "$INSTALL_ROOT" 2>/dev/null | tail -n1); then
  DISK_FREE_GB=$(printf '%s' "$df_out" | tr -dc '0-9')
fi
if [[ -z "$DISK_FREE_GB" ]]; then
  warn "读不到 $INSTALL_ROOT 的可用空间，跳过磁盘门槛检查（真跑前请自己确认还剩 ${QWFT_MIN_FREE_DISK_GB}GB 以上）。"
elif [[ "$DISK_FREE_GB" -lt "$QWFT_MIN_FREE_DISK_GB" ]]; then
  # 在下载之前拦：等到下了 33 个分片才发现盘满，浪费的是几十 GB 的带宽和时间。
  if [[ "$DRY_RUN" == "1" ]]; then warn "可用空间 ${DISK_FREE_GB}GB < ${QWFT_MIN_FREE_DISK_GB}GB（dry-run 里只警告）"
  else die "可用空间只有 ${DISK_FREE_GB}GB，低于 ${QWFT_MIN_FREE_DISK_GB}GB。" 'HF 权重要落盘（33 分片），先清盘再来。'; fi
fi
if [[ "$hard_fail" == "1" ]]; then
  die '前置检查没通过，拒绝开始训练。' '先修上面 [!!] 的行；只想看配置就加 --dry-run。' 'PyTorch 安装（NVIDIA OOT，aarch64）：' '  pip install "torch==2.14.0+cu134" "torchvision==0.29.0+cu134" "torchaudio==2.11.0+cu134" --extra-index-url https://pypi.nvidia.com/nvtorch_oot/'
fi
fi   # /PLAN_ONLY

# ---------------------------------------------------------------- 免责声明
warn '================ 免责声明（务必读） ================'
warn '64GB 上的 Qwen4 QLoRA 是**推导出来的可行组合，不是实测**。Unsloth 自己说："there is no measured Qwen4 QLoRA minimum."'
warn 'engram 表 20.48B 参数 = 40.96GB(十进制) = 38.12GiB BF16；CI 断言的 <40GB **不含**它。40+38.1≈78GiB > 64GB。'
warn '所以本脚本强制 UNSLOTH_FROZEN_TABLE=disk。full_finetuning 会把那 38.12GiB 全推上 GPU —— 不可能，脚本不提供。'
warn '另外两条已知坑：cuDNN SDPA 在 sm_120 把 head_dim 截到 128 而 Qwen4 是 256（pytorch#181379，OPEN）⇒ 可能退回 eager 变慢；'
warn 'MTP 在所有框架里都不可训练。'

# ---------------------------------------------------------------- 生成 YAML
mkdir -p "$FT_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
[[ -n "$OUT_DIR" ]] || OUT_DIR="$FT_DIR/lora-$STAMP"
mkdir -p "$OUT_DIR"
YAML="$OUT_DIR/train.yaml"
{
  printf 'model:\n'
  printf '  model_name: Qwen/Qwen4-35B-A3B\n'          # ⚠ 必须是 HF safetensors；GGUF 被排除在训练之外
  printf '  load_in_4bit: true\n'
  printf '  trust_remote_code: true\n'
  printf '  attn_implementation: sdpa\n'                # 只能 sdpa/eager，FA 不行
  printf 'data:\n'
  printf '  dataset: %s\n' "$DATASET"
  printf '  format_type: auto\n'
  printf '  reasoning_effort: "off"\n'                  # 默认 high 会让每个 assistant 轮训一个空 think 块
  printf 'training:\n'
  printf '  max_seq_length: %s\n' "$QWFT_SEQ"
  printf '  batch_size: %s\n' "$QWFT_BS"
  printf '  grad_accumulation_steps: %s\n' "$QWFT_ACCUM"
  printf '  num_train_epochs: 1\n'
  printf '  max_steps: %s\n' "$MAX_STEPS"
  printf '  learning_rate: %s\n' "$QWFT_LR"
  printf '  warmup_steps: %s\n' "$QWFT_WARMUP"
  printf '  weight_decay: %s\n' "$QWFT_WD"
  printf '  seed: %s\n' "$QWFT_SEED"
  printf '  packing: false\n'
  printf '  gradient_checkpointing: %s\n' "$QWFT_CKPT"
  printf '  optim: %s\n' "$QWFT_OPTIM"
  printf '  full_finetuning: false\n'
  printf 'lora:\n'
  printf '  r: %s\n' "$QWFT_R"
  printf '  alpha: %s\n' "$QWFT_ALPHA"
  printf '  dropout: %s\n' "$QWFT_DROPOUT"
  printf '  target_modules: [%s]\n' "$(IFS=,; printf '%s' "${QWFT_TARGETS[*]}")"
  printf '  finetune_mlp_modules: %s\n' "$QWFT_FINETUNE_MLP"
  printf '  finetune_vision_layers: false\n'
  printf 'logging:\n'
  printf '  output_dir: %s\n' "$OUT_DIR"
} > "$YAML"
ok '已生成训练配置：'"$YAML"
sed 's/^/     | /' "$YAML"

# ---------------------------------------------------------------- dry-run 出口
if [[ "$DRY_RUN" == "1" ]]; then
  log '环境变量（真跑时由本脚本导出）：'
  printf '     | %s=%s\n' UNSLOTH_FROZEN_TABLE "$UNSLOTH_FROZEN_TABLE" \
    UNSLOTH_FROZEN_TABLE_PROVENANCE "$UNSLOTH_FROZEN_TABLE_PROVENANCE" \
    UNSLOTH_DATASET_NUM_PROC "$UNSLOTH_DATASET_NUM_PROC" \
    PYTORCH_CUDA_ALLOC_CONF "$PYTORCH_CUDA_ALLOC_CONF" \
    TOKENIZERS_PARALLELISM "$TOKENIZERS_PARALLELISM" HF_HUB_DISABLE_XET "$HF_HUB_DISABLE_XET"
  ok '--dry-run 结束，未训练。'
  exit 0
fi

# ---------------------------------------------------------------- 先 --dry-run 把关
# unsloth 的 --dry-run 会打印解析后的 YAML 并以 0 退出。这一步是**语法闸门**：
# YAML 里任何字段名写错，都会在这里失败，而不是在下载 33 个分片之后才失败。
cfg_ok=0
for form in "$YAML" "--config $YAML"; do
  log "尝试 unsloth train --dry-run $form"
  # shellcheck disable=SC2086
  if unsloth train --dry-run $form >"$OUT_DIR/dryrun.log" 2>&1; then
    cfg_ok=1; CFG_FORM="$form"; ok "CLI 能解析这份 YAML（用 $form）"; break
  fi
done
if [[ "$cfg_ok" != "1" ]]; then
  sed 's/^/     | /' "$OUT_DIR/dryrun.log" >&2
  die 'unsloth train --dry-run 两种传参形式都被拒绝，说明这一版 CLI 的配置入口不是 --<yaml>/--config。' \
    '看上面的报错找出正确写法（unsloth train --help），改本脚本第 CFG 段；或者直接把上面那份 YAML' \
    '贴进 Studio UI（unsloth ui，默认 8888 端口）手跑一次确认字段名。' \
    '我不会猜一个参数名然后让训练在几十 GB 下载之后才崩。'
fi

# ---------------------------------------------------------------- 1 步 RSS 看门狗
# #201023 的失败模式不是抛异常，是把主机内存一路吃到内核开始驱逐、整机假死。
# 所以：先只跑 1 步，盯着 RSS；猛涨就当场杀掉，绝不"信任地"直接开全量。
watch_rss() {   # 后台监视 python 进程树 RSS，超阈值就杀掉整个进程组
  local pid="$1" start_rss cur grow
  # 基线必须和循环里读同一个字段，否则阈值算的是"两套不同数字之差"，看门狗等于没装。
  start_rss=$(awk '/VmRSS/{print $2}' "/proc/$pid/status" 2>/dev/null || echo 0)
  local deadline=$(( $(date +%s) + QWFT_RSS_WATCH_SECS ))
  while (( $(date +%s) < deadline )); do
    kill -0 "$pid" 2>/dev/null || return 0
    # VmRSS 在 status 里是 kB
    cur=$(awk '/VmRSS/{print $2}' "/proc/$pid/status" 2>/dev/null || echo 0)
    grow=$(( ${cur:-0} - start_rss ))
    if (( grow > QWFT_RSS_GROW_LIMIT_MB * 1024 )); then
      warn "RSS 在 ${QWFT_RSS_WATCH_SECS}s 内涨了 $(( grow / 1024 ))MB（阈值 ${QWFT_RSS_GROW_LIMIT_MB}MB）——这是 pytorch#201023 的特征。"
      warn '继续跑会把整机拖到假死，正在杀进程组。'
      kill -TERM -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
      return 42
    fi
    sleep 5
  done
  return 0
}

log '第一步：只跑 1 步，同时盯 RSS（pytorch#201023 的假死是这个流程唯一可观测的前兆）'
setsid unsloth train --max-steps 1 "$CFG_FORM" >"$OUT_DIR/step1.log" 2>&1 &
S1=$!
watch_rss "$S1"; wr=$?
wait "$S1" || s1rc=$?
s1rc="${s1rc:-0}"
if [[ "$wr" == "42" ]]; then
  sed 's/^/     | /' "$OUT_DIR/step1.log" >&2
  die '单步 RSS 异常增长，已中止。' '可选缓解：确认 PYTORCH_CUDA_ALLOC_CONF 已生效；把 --max-seq-length 降到 512；' '把 r 降到 8；或改用 8bit LoRA 的量化档。不要直接开全量。'
fi
if [[ "$s1rc" != "0" ]]; then
  sed 's/^/     | /' "$OUT_DIR/step1.log" >&2
  die "单步就没跑通（退出码 $s1rc），不启动完整训练。" '先看上面日志；64GB 上的 OOM 属于**预期内结果**，不是偶发故障。'
fi
ok '单步通过，RSS 平稳。'

if [[ "$MAX_STEPS" == "1" ]]; then ok '你指定的就是 1 步冒烟，到此为止。输出目录：'"$OUT_DIR"; exit 0; fi

log "第二步：正式训练 max_steps=$MAX_STEPS（这仍然只是冒烟规模，不是训完）"
unsloth train --max-steps "$MAX_STEPS" "$CFG_FORM" 2>&1 | tee "$OUT_DIR/train.log"
ok '训练结束。适配器目录：'"$OUT_DIR"
log '下一步：scripts/11-export-gguf.sh 导出 GGUF，然后把产物拷回 RTX Spark，用 install.ps1 -Stage serve（或 llama 备胎）真加载 + scripts/06-bench.ps1 实测才算数。'
log '提醒：MTP 不可训练；导出后的 GGUF 没有"跑通即成功"这回事。'
