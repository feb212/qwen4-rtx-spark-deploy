#!/usr/bin/env bash
# =============================================================================
# 05-autotune.sh —— 按真实 GPU 预算推导「量化档 / ctx / KV / MTP / engram」
#                   这是 lib/Hardware.ps1 里 Get-QwsQuantProfile 的 Bash 等价实现。
#
# ⚠ 数值纪律：本文件的档位表、KV 字节数、各项 reserve 必须与 lib/Hardware.ps1
#   逐字一致。改任何数字都要两边一起改，然后跑 `--tier-matrix` 与
#   tools/selftest.ps1 的对照表比一遍。
#
# 为什么不能照抄 nvidia-smi：RTX Spark 是 UMA，NVML/nvidia-smi 只报 dedicated
#   carveout、不含 shared 段（docs.nvidia.com/rtx-spark porting guide /uma/umacuda.html）。
#   WSL2 里更糟：nvidia-smi 通过 /dev/dxg 报的是 Windows 侧的读数，
#   在 Spark 上会**误报 free VRAM**（llama.cpp#31670）⇒ 这里的预算数字只是"参考值"。
#
# 用法:
#   scripts/05-autotune.sh                        # 探测 + 打印推荐档位
#   scripts/05-autotune.sh --profile balanced     # 指定档位口径
#   scripts/05-autotune.sh --gpu-budget-gb 34     # 手动钉预算（绕过探测）
#   scripts/05-autotune.sh --tier-matrix          # 自检：预算->档位 对照表
#   scripts/05-autotune.sh --output-env            # 输出 QWSP_* 的 export 行（给别的脚本吃）
#
# 被 install.sh source 时只暴露 qws_* 函数与常量，不执行任何动作（见文件末尾的 main 守卫）。
# profile.json 只由 install.sh 写（对齐 install.ps1 里 Save-State 是唯一写入者）。
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------- 常量（逐条标源）
# 档位表 = Strata terminal/strata_control/qwen4_family.py 的 GGUF_QUANTS.vram_min_gib
#        + qwen4_fit.py 的默认 ctx。**数组顺序有意义**：从大到小，第一个装得下的胜出
#        （Hardware.ps1 的 $table 就是这个顺序，改成按 vram_min 排序会选错档）。
# 字段: 量化 | vram_min(单位 0.1GiB) | ple | ple 大小(单位 0.01GiB) | 默认 ctx
# vram_min 是"引擎口径"（已含权重+工作集），不是我自己估的权重大小。
# UD-Q2/Q3_K_XL 不在官方 GGUF_QUANTS 列表里，所以不出现。
# 注意：注释必须独占一行。写在元素同一行时 `IFS='|' read` 会把整行余文（含 # 注释）
# 塞进最后一个字段，得到 "65536  # ..." 这种算术语法错误（我自己踩过）。
QWS_TIERS=(
  # 60.0 GiB —— qwen4_family.py GGUF_QUANTS
  'UD-Q8_K_XL|600|Q8_0|2176|131072'
  # 48.0 GiB
  'UD-Q6_K_XL|480|Q8_0|2176|131072'
  # 31.0 GiB
  'UD-Q5_K_XL|310|Q5_1|1536|98304'
  # 22.0 GiB —— GGUF_BUILD 默认档
  'UD-Q4_K_XL|220|IQ4_NL|1152|65536'
  # 20.0 GiB —— "fits fully on a 24 GB card"
  'UD-IQ4_XS|200|IQ4_NL|1152|65536'
  # 16.0 GiB —— 12–16GB 卡
  'UD-IQ3_XXS|160|IQ4_NL|1152|32768'
  # 18.0 GiB —— ISTA-DASLab GSQ-RCO，backend 只有 cuda/hip
  'GSQ-RCO-IQ3_S|180|Q8_0|2176|65536'
  # 16.0 GiB
  'GSQ-RCO-IQ3_XXS|160|Q8_0|2176|65536'
  # 14.0 GiB —— 表里最后一档 = 最小档，装不下时的兜底
  'GSQ-RCO-IQ2_S|140|Q8_0|2176|32768'
)
QWS_WORK_TENTHS=15          # qwen4_fit.py WORK_GIB = 1.5
QWS_UMA_RESERVE_TENTHS=60   # Hardware.ps1 $umaReserveGb = 6.0（Strata 自己用 UMA_RESERVE_GIB 8.0，这里对齐 .ps1）
# NVIDIA 官方已验证 RTX Spark 预设的显存档位（catalog.json min_vidmem_gb）：8/16/24/28/32/36/78/79。
# 78/79 是 128GB 档专属，64GB 机器上**官方口径的天花板就是 36GB**。
QWS_OFFICIAL_64GB_MAX_TENTHS=360
QWS_MIN_CTX=4096            # ctx 对齐到 2 的幂时的下限（Hardware.ps1 的 $ctx = 4096 起步）

# ---------------------------------------------------------------- 小工具
qws_log()  { printf '[+ ] %s\n' "$*"; }
qws_ok()   { printf '[OK] %s\n' "$*"; }
qws_warn() { printf '[!!] %s\n' "$*" >&2; }
qws_die()  { printf '[XX] %s\n' "$1" >&2; exit 1; }

# 0.1GiB -> "N.M"。自己处理负数：printf '%d.%d' 对负数会打出 "-1.-4" 这种鬼东西。
qws_fmt_gb() {
  local t="$1" sign=''
  if (( t < 0 )); then sign='-'; t=$(( -t )); fi
  printf '%s%d.%d' "$sign" $(( t / 10 )) $(( t % 10 ))
}

# bytes_per_token × ctx -> GiB 的 0.1 倍（整数），等价于 .NET [math]::Round(b*c/1GiB, 1)。
# 为什么用整数：WSL2/Arm64 上 bash 的 $(( )) 是 64 位有符号，最大乘积
# 10560*262144*10 = 2.77e10 远未溢出；不要移植到 32 位 bash 上。
# 舍入方式：.NET 默认"四舍六入五成双"，这里是"四舍五入"；我已逐个核对全部取值
# （3.2224 / 6.4448 / 12.8896 / 25.7793 / 2.4906 / 4.9812 / 9.9624 / 19.9248 /
#  1.7566 / 3.5133 / 7.0266 / 14.0532）都不落在 .05 中点，两种规则结果一致。
qws_kv_tenths() {
  local bytes="$1" ctx="$2"
  printf '%s' $(( (bytes * ctx * 10 + (1 << 29)) >> 30 ))
}

# 档位口径 -> ctx 上限。逐字对齐 Hardware.ps1 的 ctxTry 分支。
qws_ctx_cap() {
  local base="$1" mode="$2"
  case "$mode" in
    safe)     printf '%s' $(( base < 32768  ? base : 32768 )) ;;   # Min(Ctx, 32768)
    balanced) printf '%s' $(( base < 65536  ? base : 65536 )) ;;   # Min(Ctx, 65536)
    max-ctx)  printf '%s' $(( base * 2 < 262144 ? base * 2 : 262144 )) ;;
    *) qws_die "未知 --profile '$mode'。可用：auto | safe | balanced | max-ctx" ;;
  esac
}

# ---------------------------------------------------------------- 预算探测
# 优先级与 Hardware.ps1 一致：手动 > 真实读数 > 夹紧公式；且**只在公式路径上**收 36GB
# （手动值代表用户明确意图，不覆盖）。
qws_probe_budget() {
  # 出参: QWS_BUDGET_TENTHS / QWS_BUDGET_SRC / QWS_RAM_TENTHS
  QWS_WARN=()

  # 总内存（GiB 的 0.1 倍）。/proc/meminfo 的 MemTotal 单位是 kB。
  local kb=0
  if [[ -r /proc/meminfo ]]; then
    kb="$(sed -n -E 's/^MemTotal:[[:space:]]+([0-9]+)[[:space:]]*kB$/\1/p' /proc/meminfo | head -1)"
    [[ -n "$kb" ]] || kb=0
  fi
  QWS_RAM_TENTHS=$(( (kb * 10 + 524288) / 1048576 ))

  if [[ -n "${GPU_BUDGET_GB:-}" ]]; then
    # 只接受 N 或 N.M；更细的精度对这个"参考值"没有意义，直接截断并说明。
    if [[ ! "${GPU_BUDGET_GB}" =~ ^([0-9]+)(\.([0-9]))?$ ]]; then
      qws_die "--gpu-budget-gb 要写成 34 或 33.5 这种形式，收到 '${GPU_BUDGET_GB}'"
    fi
    QWS_BUDGET_TENTHS=$(( BASH_REMATCH[1] * 10 + ${BASH_REMATCH[3]:-0} ))
    QWS_BUDGET_SRC="手动指定 --gpu-budget-gb"
    return 0
  fi

  local miB=''
  if command -v nvidia-smi >/dev/null 2>&1; then
    miB="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d '[:space:]' || true)"
  fi
  if [[ "$miB" =~ ^[0-9]+$ ]] && (( miB > 1024 )); then
    QWS_BUDGET_TENTHS=$(( (miB * 10 + 512) / 1024 ))
    QWS_BUDGET_SRC="nvidia-smi memory.total"
    # llama.cpp#31670：WSL2 下 Spark 的 nvidia-smi 读数不可信。必须喊出来，
    # 否则用户会拿一个假的 110GB 去选 UD-Q8_K_XL，然后在 prefill 阶段爆掉。
    qws_warn "nvidia-smi 给出 $(( QWS_BUDGET_TENTHS / 10 ))GB 只是**参考值**：WSL2 里它报的是 Windows 侧读数，在 RTX Spark 上会误报 free VRAM（llama.cpp#31670）。"
    qws_warn "RTX Spark 是 UMA：CUDA 报的 ~110GiB 与 Windows 报的 64GiB 系统内存都不代表可用量（Strata #4579 原文），必须按本脚本的公式自己算。"
    return 0
  fi

  # 夹紧公式：(容量 - 16GB) 夹到 [50%, 80%]（NVIDIA porting guide 原文）
  local raw=$(( QWS_RAM_TENTHS - 160 ))
  local lo=$(( (QWS_RAM_TENTHS + 1) / 2 ))          # round(总容量*0.50, 1)
  local hi=$(( (QWS_RAM_TENTHS * 8 + 5) / 10 ))     # round(总容量*0.80, 1)
  QWS_BUDGET_TENTHS=$raw
  if (( QWS_BUDGET_TENTHS < lo )); then QWS_BUDGET_TENTHS=$lo; fi
  if (( QWS_BUDGET_TENTHS > hi )); then QWS_BUDGET_TENTHS=$hi; fi
  QWS_BUDGET_SRC="NVIDIA 夹紧公式 (容量-16GB 夹到 [50%,80%])"

  # 64GB 机器上官方已验证预设从不超 36GB；夹紧公式给的 48GB 是乐观值，按官方口径收。
  if (( QWS_RAM_TENTHS < 1000 )) && (( QWS_BUDGET_TENTHS > QWS_OFFICIAL_64GB_MAX_TENTHS )); then
    QWS_BUDGET_TENTHS=$QWS_OFFICIAL_64GB_MAX_TENTHS
    QWS_BUDGET_SRC="${QWS_BUDGET_SRC} -> 官方 64GB 预设上限 36GB"
    qws_warn "64GB SKU 的 GPU 预算已按 NVIDIA 官方口径钉到 36GB（官方 catalog.json 的已验证档位在 36 之后直接跳 78/79，那是 128GB 版专属）。要突破请显式传 --gpu-budget-gb。"
  fi
  return 0
}

# ---------------------------------------------------------------- 核心推导
# 入参（全局）: PROFILE_MODE, KV_DTYPE, QWS_BUDGET_TENTHS, QWS_BUDGET_SRC, QWS_RAM_TENTHS
# 出参（全局）: QWSP_* 一组字段 + QWS_WARN 数组
qws_derive_profile() {
  local mode="$PROFILE_MODE"
  if [[ "$mode" == auto ]]; then
    # Hardware.ps1：预算 >=60 -> balanced，否则 safe（原代码两个分支都是 safe，等价于 <60 一律 safe）
    if (( QWS_BUDGET_TENTHS >= 600 )); then mode=balanced; else mode=safe; fi
  fi
  QWSP_MODE="$mode"

  local kv_bytes
  case "$KV_DTYPE" in
    k8v4)   kv_bytes=8160 ;;   # qwen4_fit.py KV_BYTES_PER_TOKEN.k8v4（更省，但 prompt 慢 2-5%）
    q4_0)   kv_bytes=5760 ;;   # 同上 .q4_0（最省，ppl +8-12%）
    fp8)    kv_bytes=10560 ;;  # 同上 .fp8 —— **默认**。sm_120/121 上 NVFP4 KV 有静默损坏复现，禁用
    int8)   kv_bytes=10560 ;;  # 同上 .int8（与 fp8 同价）
    *)      qws_die "未知 --kv '$KV_DTYPE'。可用：fp8 | int8 | k8v4 | q4_0" ;;
  esac
  QWSP_KV_DTYPE="$KV_DTYPE"
  QWSP_KV_BYTES="$kv_bytes"

  # 可行性判据（与 Hardware.ps1 逐字相同）：
  #   VramMin + kvGb(ctx) + WORK(1.5) + UMA_RESERVE(6.0) <= budget
  local line quant vram ple ple_gb ctx_base cap kv
  local picked=''
  for line in "${QWS_TIERS[@]}"; do
    IFS='|' read -r quant vram ple ple_gb ctx_base <<<"$line"
    cap="$(qws_ctx_cap "$ctx_base" "$mode")"
    kv="$(qws_kv_tenths "$kv_bytes" "$cap")"
    if (( vram + kv + QWS_WORK_TENTHS + QWS_UMA_RESERVE_TENTHS <= QWS_BUDGET_TENTHS )); then
      picked="$line"; QWSP_CTX_CAP="$cap"; QWSP_KV_TENTHS="$kv"
      break
    fi
  done

  if [[ -z "$picked" ]]; then
    # 连最小档都装不下：必须显式报阻塞项，不能让调用方以为拿到了可用档位。
    # Hardware.ps1 同样退回 $table[-1]（GSQ-RCO-IQ2_S）+ ctx 32768。
    picked="${QWS_TIERS[-1]}"
    QWSP_CTX_CAP=32768
    QWSP_KV_TENTHS="$(qws_kv_tenths "$kv_bytes" 32768)"
    IFS='|' read -r quant vram ple ple_gb ctx_base <<<"$picked"
    local need=$(( vram + QWSP_KV_TENTHS + QWS_WORK_TENTHS + QWS_UMA_RESERVE_TENTHS ))
    QWS_WARN+=("GPU 预算 $(qws_fmt_gb "$QWS_BUDGET_TENTHS")GB 放不下 Qwen4-35B-A3B 的最小档 ${quant}（需约 $(qws_fmt_gb "$need")GB）。这是阻塞项：检查 carveout 设置、在 OEM 控制中心调高 GPU 分配，或改用更小的模型。")
  fi
  IFS='|' read -r QWSP_QUANT QWSP_VRAMMIN_TENTHS QWSP_PLE QWSP_PLE_GB_H QWSP_CTX_BASE <<<"$picked"

  # ctx 对齐到 2 的幂（Hardware.ps1: $ctx=4096; while(($ctx*2) -le $ctxCap){...}）
  local ctx=$QWS_MIN_CTX
  while (( ctx * 2 <= QWSP_CTX_CAP )); do ctx=$(( ctx * 2 )); done
  if (( ctx > QWSP_CTX_CAP )); then
    if (( QWSP_CTX_CAP > QWS_MIN_CTX )); then ctx=$QWSP_CTX_CAP; else ctx=$QWS_MIN_CTX; fi
  fi
  QWSP_CTX="$ctx"

  QWSP_BUDGET_TENTHS="$QWS_BUDGET_TENTHS"
  QWSP_BUDGET_SRC="$QWS_BUDGET_SRC"
  QWSP_WEIGHT_CAP_TENTHS=$(( QWS_BUDGET_TENTHS - QWSP_KV_TENTHS - QWS_WORK_TENTHS - QWS_UMA_RESERVE_TENTHS ))
  QWSP_MTP=2                       # max-ctx 时降到 1（草稿树在超长 ctx 上更贵）
  if [[ "$mode" == max-ctx ]]; then QWSP_MTP=1; fi
  QWSP_BATCH=2048                  # 官方那条 35B-A3B 命令是 4096/4096（128GB 档），64GB 上按 .ps1 收
  QWSP_UBATCH=512
  QWSP_PARALLEL=1                  # 统一内存上并发上下文很贵，先跑单流
  QWSP_NGL=999                     # 权重全放 GPU：CPU 侧 STREAM 实测仅 122GB/s

  # 小量化(<=~3bit)官方要求抬 min_p / presence 抑制复读
  if [[ "$QWSP_QUANT" =~ IQ1|IQ2|IQ3 ]]; then
    QWSP_SMALLQ=1; QWSP_MINP='0.01'
  else
    QWSP_SMALLQ=0; QWSP_MINP='0.0'
  fi
  QWSP_TOPK=20
  QWSP_REPEAT='1.0'

  # engram：Strata 的规则是"64GB 的 RAM 算术到不了 Q8_0" ⇒ 钉 IQ4_NL；
  # 且 DGX Spark 实测把大表锁进 RAM 造成 decode 26 vs 39 tok/s 的 ~9× 倒退 ⇒ 一律落盘。
  # （docs/DGX_SPARK_LINUX.md:78-80；137 tok/s 预填充 vs 1,252）
  QWSP_ENGRAM_MODE='disk'
  QWSP_ENGRAM_QUANT='IQ4_NL'; QWSP_ENGRAM_GB='11.52'
  if [[ "$QWSP_PLE" != 'IQ4_NL' ]] && (( QWS_RAM_TENTHS >= 1000 )); then
    QWSP_ENGRAM_QUANT='Q8_0'; QWSP_ENGRAM_GB='21.76'   # qwen4_fit.py GGUF_PLE_BYTES_BY_KIND.Q8_0
  fi

  if (( QWSP_VRAMMIN_TENTHS > QWSP_WEIGHT_CAP_TENTHS )); then
    QWS_WARN+=("${QWSP_QUANT} 的引擎显存下限 $(qws_fmt_gb "$QWSP_VRAMMIN_TENTHS")GiB 已超出可用预算，实际很可能 OOM。")
  fi
  if [[ "$(uname -m)" != 'aarch64' ]]; then
    QWS_WARN+=("当前 CPU 是 $(uname -m) 而不是 aarch64，探测结果仅供参考。RTX Spark 是 Arm64 Grace。")
  fi
  return 0
}

# ---------------------------------------------------------------- 输出
qws_print_report() {
  printf '\n===== GPU 预算（参考值，不是可用量保证）=====\n'
  printf '  总内存      : %s GiB\n' "$(qws_fmt_gb "$QWS_RAM_TENTHS")"
  printf '  GPU 预算    : %s GiB   来源: %s\n' "$(qws_fmt_gb "$QWS_BUDGET_TENTHS")" "$QWS_BUDGET_SRC"
  printf '\n===== 推理最优档位 =====\n'
  printf '  mode        : %s\n' "$QWSP_MODE"
  printf '  量化        : %s   (引擎 vram_min %s GiB)\n' "$QWSP_QUANT" "$(qws_fmt_gb "$QWSP_VRAMMIN_TENTHS")"
  printf '  ctx         : %s   (口径上限 %s)\n' "$QWSP_CTX" "$QWSP_CTX_CAP"
  printf '  KV          : %s  (%s B/token，预留 %s GiB @ ctx=%s)\n' \
         "$QWSP_KV_DTYPE" "$QWSP_KV_BYTES" "$(qws_fmt_gb "$QWSP_KV_TENTHS")" "$QWSP_CTX_CAP"
  printf '  engram      : %s / %s (%s GB)  ← 锁 RAM 有实测 ~9x decode 倒退\n' \
         "$QWSP_ENGRAM_MODE" "$QWSP_ENGRAM_QUANT" "$QWSP_ENGRAM_GB"
  printf '  MTP         : draft-n-max=%s\n' "$QWSP_MTP"
  printf '  batch/ubatch: %s/%s   parallel=%s   -ngl %s\n' "$QWSP_BATCH" "$QWSP_UBATCH" "$QWSP_PARALLEL" "$QWSP_NGL"
  printf '  权重可用上限: %s GiB (= 预算 - KV - WORK 1.5 - UMA_RESERVE 6.0)\n' "$(qws_fmt_gb "$QWSP_WEIGHT_CAP_TENTHS")"
  printf '  采样意图    : top_k=%s min_p=%s repeat=%s  (thinking/non-thinking 由 03-serve 现算)\n' \
         "$QWSP_TOPK" "$QWSP_MINP" "$QWSP_REPEAT"
  local w
  for w in "${QWS_WARN[@]}"; do qws_warn "$w"; done
}

qws_print_env() {
  printf 'export QWSP_MODE=%q\n'                 "$QWSP_MODE"
  printf 'export QWSP_QUANT=%q\n'                "$QWSP_QUANT"
  printf 'export QWSP_VRAMMIN_GB=%q\n'           "$(qws_fmt_gb "$QWSP_VRAMMIN_TENTHS")"
  printf 'export QWSP_CTX=%q\n'                  "$QWSP_CTX"
  printf 'export QWSP_KV_DTYPE=%q\n'             "$QWSP_KV_DTYPE"
  printf 'export QWSP_KV_BYTES=%q\n'             "$QWSP_KV_BYTES"
  printf 'export QWSP_KV_GB=%q\n'                "$(qws_fmt_gb "$QWSP_KV_TENTHS")"
  printf 'export QWSP_MTP=%q\n'                  "$QWSP_MTP"
  printf 'export QWSP_ENGRAM_MODE=%q\n'          "$QWSP_ENGRAM_MODE"
  printf 'export QWSP_ENGRAM_QUANT=%q\n'         "$QWSP_ENGRAM_QUANT"
  printf 'export QWSP_BATCH=%q\n'                "$QWSP_BATCH"
  printf 'export QWSP_UBATCH=%q\n'               "$QWSP_UBATCH"
  printf 'export QWSP_PARALLEL=%q\n'             "$QWSP_PARALLEL"
  printf 'export QWSP_NGL=%q\n'                  "$QWSP_NGL"
  printf 'export QWSP_GPU_BUDGET_GB=%q\n'        "$(qws_fmt_gb "$QWS_BUDGET_TENTHS")"
  printf 'export QWSP_BUDGET_SRC=%q\n'           "$QWS_BUDGET_SRC"
}

# 自检：打印「预算 -> 档位」对照表。数字必须与 tools/selftest.ps1 的 tier matrix 一致。
# 14/18/22 -> GSQ-RCO-IQ2_S(ctx 32768)；26 -> UD-IQ3_XXS；31/36 -> UD-Q4_K_XL
# (safe 32768 / balanced 65536 / max-ctx 131072)；48 -> UD-Q5_K_XL；
# 62/62.5 -> UD-Q6_K_XL；78 -> UD-Q8_K_XL。
qws_tier_matrix() {
  local b m
  printf '%-8s %-9s %-16s %-9s %s\n' BUDGET MODE QUANT CTX NOTE
  for b in 80 140 160 180 220 240 260 310 320 360 480 620 625 780; do
    for m in safe balanced max-ctx; do
      PROFILE_MODE="$m"; KV_DTYPE='fp8'
      QWS_BUDGET_TENTHS="$b"; QWS_BUDGET_SRC='sim'; QWS_RAM_TENTHS=640
      # 矩阵模式下不重复探测，直接算
      QWS_WARN=()
      qws_derive_profile >/dev/null
      printf '%-8s %-9s %-16s %-9s %s\n' \
        "$(qws_fmt_gb "$b")" "$m" "$QWSP_QUANT" "$QWSP_CTX" "$([[ ${#QWS_WARN[@]} -gt 0 ]] && echo '警告x'"${#QWS_WARN[@]}" || echo '-')"
    done
  done
}

# ---------------------------------------------------------------- 参数 / main
PROFILE_MODE="${PROFILE:-auto}"
KV_DTYPE="${KV_DTYPE:-fp8}"
GPU_BUDGET_GB="${GPU_BUDGET_GB:-}"

qws_usage() {
  cat <<'EOF'
按 GPU 预算推导 Qwen4-35B-A3B 的最优档位（lib/Hardware.ps1 的 Bash 等价实现）。

选项:
  --profile MODE       auto | safe | balanced | max-ctx      (默认 auto)
  --kv TYPE            fp8 | int8 | k8v4 | q4_0              (默认 fp8；NVFP4 KV 在 sm_120/121 有静默损坏，禁用)
  --gpu-budget-gb N    手动钉 GPU 预算，绕过探测（nvidia-smi 在 WSL2 上不可信时用）
  --tier-matrix        打印「预算 -> 档位」对照表（自检用）
  --output-env         打印 QWSP_* 的 export 行
  -h|--help            本帮助

环境变量: PROFILE / KV_DTYPE / GPU_BUDGET_GB 与上面等价。
注意: profile.json 只由 install.sh 写；本脚本单独运行只打印，不落盘。
EOF
}

main() {
  local mode='report'
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --profile)       PROFILE_MODE="${2:-}"; shift 2 ;;
      --profile=*)     PROFILE_MODE="${1#*=}"; shift ;;
      --kv)            KV_DTYPE="${2:-}"; shift 2 ;;
      --kv=*)          KV_DTYPE="${1#*=}"; shift ;;
      --gpu-budget-gb) GPU_BUDGET_GB="${2:-}"; shift 2 ;;
      --gpu-budget-gb=*) GPU_BUDGET_GB="${1#*=}"; shift ;;
      --tier-matrix)   mode='matrix'; shift ;;
      --output-env)    mode='env'; shift ;;
      -h|--help)       qws_usage; exit 0 ;;
      *)               qws_die "未知参数: $1（--help 看用法）" ;;
    esac
  done
  if [[ "$mode" == matrix ]]; then qws_tier_matrix; exit 0; fi

  qws_probe_budget
  qws_derive_profile
  if [[ "$mode" == env ]]; then qws_print_env; else qws_print_report; fi
}

# 被 source 时（install.sh 用它复用档位表，正如 install.ps1 dot-source lib/Hardware.ps1）
# 只暴露函数与常量，不执行任何动作。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
