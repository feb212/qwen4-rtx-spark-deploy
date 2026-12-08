#!/usr/bin/env bash
# =============================================================================
# 02-download-model.sh —— 下载 Qwen4-35B-A3B GGUF（lib/Model.ps1 的 Bash 镜像）
#
# 两条硬事实（抄自 lib/Model.ps1 的说明）：
#   1. n-gram/engram 表（约 20B 参数）是体积大头：UD-Q8_K_XL 整仓 62.3GB，
#      光 engram 就占 21.8GB。所以绝不能 hf download --all，
#      必须 --include 精确到单个量化文件 + mmproj + tokenizer。
#   2. Xet 后端在 Arm64 上容易出问题 => HF_HUB_DISABLE_XET=1（DGX 版脚本同源做法）。
#
# 全程不用 sudo：只往 $MODEL_DIR 写。
# 可单独运行：bash scripts/02-download-model.sh --quant UD-Q4_K_XL
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

log()  { printf '[+ ] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[!!] %s\n' "$*" >&2; }
die()  { printf '[XX] %s\n' "$1" >&2; shift; local h; for h in "$@"; do printf '     %s\n' "$h" >&2; done; exit 1; }
run() {
  local desc="$1"; shift
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] %s\n      $ ' "$desc"
    local a; for a in "$@"; do printf "'%s' " "$a"; done; printf '\n'; return 0
  fi
  log "$desc"; local rc=0; "$@" || rc=$?
  [[ $rc -eq 0 ]] || die "命令失败 (exit $rc)：$*" "网络问题可设 HF_ENDPOINT=https://hf-mirror.com 后重跑（本脚本幂等）。"
}

# ---------------------------------------------------------------- 配置
MODEL_REPO="${MODEL_REPO:-unsloth/Qwen4-35B-A3B-GGUF}"
INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
MODEL_DIR="${MODEL_DIR:-${INSTALL_ROOT}/models}"
QUANT="${QWSP_QUANT:-UD-Q4_K_XL}"      # 默认档 = GGUF_BUILD 的默认（lib/Hardware.ps1 档位表）
DRY_RUN="${DRY_RUN:-0}"; export DRY_RUN
STRATA_MODE=0
HF_CLI=''

# 量化 -> 文件名主干。前 6 条逐条来自 lib/Model.ps1 的 $script:QuantFileBase，不要改。
# 后 2 条是我按同一命名规律推的（Model.ps1 的表里没有 IQ3/IQ4_XS）：TODO 现场核对。
quant_file_base() {
  case "$1" in
    UD-Q2_K_XL) printf '%s\n' 'Qwen4-35B-A3B-UD-Q2_K_XL' ;;
    UD-Q3_K_XL) printf '%s\n' 'Qwen4-35B-A3B-UD-Q3_K_XL' ;;
    UD-Q4_K_XL) printf '%s\n' 'Qwen4-35B-A3B-UD-Q4_K_XL' ;;
    UD-Q5_K_XL) printf '%s\n' 'Qwen4-35B-A3B-UD-Q5_K_XL' ;;
    UD-Q6_K_XL) printf '%s\n' 'Qwen4-35B-A3B-UD-Q6_K_XL' ;;
    UD-Q8_K_XL) printf '%s\n' 'Qwen4-35B-A3B-UD-Q8_K_XL' ;;
    UD-IQ3_XXS) printf '%s\n' "${QUANT_FILE_BASE:-Qwen4-35B-A3B-UD-IQ3_XXS}" ;;  # TODO 现场核对
    UD-IQ4_XS)  printf '%s\n' "${QUANT_FILE_BASE:-Qwen4-35B-A3B-UD-IQ4_XS}" ;;   # TODO 现场核对
    GSQ-RCO-*)  printf '%s\n' '' ;;   # 不在 unsloth 仓，见下
    *)          return 1 ;;
  esac
}

# ---------------------------------------------------------------- 小工具
hf_cli() {   # 对齐 lib/Model.ps1 的 Get-QwsHfCli：hf -> huggingface-cli -> pip 装
  local n
  for n in hf huggingface-cli; do
    if command -v "$n" >/dev/null 2>&1; then command -v "$n"; return 0; fi
  done
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf 'hf\n'; return 0; fi
  if ! command -v python3 >/dev/null 2>&1; then
    die '需要 Python（huggingface_hub CLI）。先跑 bash scripts/00-prep-wsl.sh 装 python3-pip。'
  fi
  run '安装 huggingface_hub[cli]' python3 -m pip install --quiet --upgrade 'huggingface_hub[cli]'
  for n in hf huggingface-cli; do
    if command -v "$n" >/dev/null 2>&1; then command -v "$n"; return 0; fi
  done
  die 'pip 装完后仍找不到 hf/huggingface-cli。检查 ~/.local/bin 是否在 PATH。'
}

find_main_gguf() {   # 对齐 Get-QwsMainGguf：分片取 -00001-of- 首片，否则取最大的非 mmproj GGUF
  local d="$1" tag="${2#UD-}" f best='' best_sz=0 sz name
  local -a shards=()
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    name="$(basename "$f")"
    case "$name" in mmproj*) continue ;; esac
    if [[ -n "$tag" ]]; then
      case "$name" in *"$tag"*) : ;; *) continue ;; esac
    fi
    if [[ "$name" =~ -00001-of-[0-9]+ ]]; then shards+=("$f"); fi
    sz="$(stat -c '%s' "$f" 2>/dev/null || printf '0')"
    if (( sz > best_sz )); then best_sz=$sz; best="$f"; fi
  done < <(find "$d" -maxdepth 1 -name '*.gguf' -type f 2>/dev/null | sort)
  if (( ${#shards[@]} > 0 )); then printf '%s\n' "${shards[0]}"; return 0; fi
  if [[ -n "$best" ]]; then printf '%s\n' "$best"; return 0; fi
  return 1
}

# ---------------------------------------------------------------- 参数
usage() {
  cat <<'EOF'
02-download-model.sh —— 下载 Qwen4-35B-A3B GGUF（只下需要的那一档）。

选项:
  --quant Q          UD-Q2_K_XL|UD-Q3_K_XL|UD-Q4_K_XL|UD-Q5_K_XL|UD-Q6_K_XL|UD-Q8_K_XL
                     |UD-IQ3_XXS|UD-IQ4_XS|GSQ-RCO-IQ2_S|GSQ-RCO-IQ3_XXS|GSQ-RCO-IQ3_S
  --model-repo REPO  默认 unsloth/Qwen4-35B-A3B-GGUF
  --model-dir DIR    默认 $INSTALL_ROOT/models
  --strata-mode      只做磁盘/ASCII 校验：Strata 路线由 strata launch 自己从签名 feed 下模型
  --dry-run          只打印命令
环境变量:
  HF_ENDPOINT=https://hf-mirror.com   国内镜像
  MODELSCOPE=1                        改走 ModelScope 镜像（TODO 现场核对，仓库/文件名未验证）
  GSQ_REPO=owner/repo                 GSQ-RCO-* 档必须给（STRATA-FACTS 里仓库全名被截断）
  QUANT_FILE_BASE=...                 覆盖文件名主干（IQ3/IQ4_XS 的命名待现场核对）
EOF
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --quant)        QUANT="${2:-}"; shift 2 ;;
    --quant=*)      QUANT="${1#*=}"; shift ;;
    --model-repo)   MODEL_REPO="${2:-}"; shift 2 ;;
    --model-repo=*) MODEL_REPO="${1#*=}"; shift ;;
    --model-dir)    MODEL_DIR="${2:-}"; shift 2 ;;
    --model-dir=*)  MODEL_DIR="${1#*=}"; shift ;;
    --strata-mode)  STRATA_MODE=1; shift ;;
    --dry-run)      DRY_RUN=1; export DRY_RUN; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "未知参数：$1" "bash scripts/02-download-model.sh --help" ;;
  esac
done

# ---------------------------------------------------------------- 主流程
main() {
  log "===== 阶段 2：模型下载（$QUANT） ====="

  # ASCII 校验：Strata #8132（PLE DirectFile error 3 / exit 1）—— 中文路径会在推理时才炸，提前拦
  local p
  for p in "$MODEL_DIR" "$INSTALL_ROOT" "$HOME"; do
    if [[ -n "$(printf '%s' "$p" | tr -d '\000-\177')" ]]; then
      die "路径含非 ASCII 字符：$p" \
        'Strata 的 PLE DirectFile 打不开非 ASCII 路径（Niko1221/Strata#8132：error 3，引擎 exit 1）。'
    fi
  done

  if (( STRATA_MODE == 1 )); then
    # Strata 路线：模型/engram 由 strata launch 从签名 feed 自己拉，本脚本不该抢它的活。
    log 'Strata 模式：跳过 hf 下载（模型由 strata launch 从签名 feed 获取）。'
    local free_gb
    free_gb="$(df -BG --output=avail "$HOME" 2>/dev/null | tail -n1 | tr -dc '0-9' || true)"
    if [[ -z "$free_gb" ]]; then free_gb="$(df -P "$HOME" | tail -n1 | awk '{printf "%d", $4/1048576}')"; fi
    warn "STRATA_DATA_DIR（默认 ~/.strata）所在磁盘可用 ${free_gb}GB。UD-Q8_K_XL 整仓 62.3GB、engram 单占 21.8GB（lib/Model.ps1），空间不够会下到一半停。"
    ok 'Strata 模式的下载前置检查完成。'
    return 0
  fi

  local base repo
  repo="$MODEL_REPO"
  if ! base="$(quant_file_base "$QUANT")"; then
    die "未知量化档 '$QUANT'。可用：UD-Q{2,3,4,5,6,8}_K_XL, UD-IQ3_XXS, UD-IQ4_XS, GSQ-RCO-IQ2_S, GSQ-RCO-IQ3_XXS, GSQ-RCO-IQ3_S"
  fi
  if [[ -z "$base" ]]; then
    # GSQ-RCO 是 ISTA-DASLab 的仓（backend 只有 cuda/hip），不在 unsloth 仓里。
    # STRATA-FACTS.md 里仓库全名被截断 => 必须由用户显式给，别让我猜。
    if [[ -z "${GSQ_REPO:-}" ]]; then
      die "量化档 $QUANT 属于 ISTA-DASLab 的 GSQ-RCO 仓，不在 ${MODEL_REPO}。" \
        "请显式给仓库全名：GSQ_REPO=ISTA-DASLab/<全名> bash scripts/02-download-model.sh" \
        '（STRATA-FACTS.md 里这个仓库名是截断的，我没有验证过完整名字。）'
    fi
    repo="$GSQ_REPO"
    base="${QUANT_FILE_BASE:-$QUANT}"
    warn "GSQ 档：仓库用 $GSQ_REPO，文件名主干用 '$base' —— 两个都是 TODO 现场核对项。"
  fi

  if [[ "${DRY_RUN:-0}" != "1" ]]; then mkdir -p "$MODEL_DIR"; fi

  # --include 每一项都是必需（前 9 条照抄 lib/Model.ps1 的 $patterns 顺序，最后一条覆盖分片）
  local -a patterns=(
    "$base.gguf"
    'mmproj-F16.gguf'
    'mmproj-BF16.gguf'
    'tokenizer.model'
    'tokenizer.json'
    'chat_template.jinja'
    'preprocessor_config.json'
    'engram/*'
    "$base-*.gguf"
    '*-00001-of-*.gguf'
  )

  local -a args=()
  local pat
  for pat in "${patterns[@]}"; do args+=(--include "$pat"); done

  if [[ "${MODELSCOPE:-0}" == "1" ]]; then
    # TODO 现场核对：ModelScope 上有没有这个仓、参数名是否一致，我都没有验证过。
    if ! command -v modelscope >/dev/null 2>&1; then
      die 'MODELSCOPE=1 但找不到 modelscope 命令（pip install modelscope）。'
    fi
    local -a ms=(modelscope download --model "$repo" --local_dir "$MODEL_DIR")
    for pat in "${patterns[@]}"; do ms+=(--include "$pat"); done
    run "从 ModelScope 下载 $repo ($QUANT) -> $MODEL_DIR" "${ms[@]}"
  else
    HF_CLI="$(hf_cli)"
    # Xet 后端在 Arm64 上不稳（lib/Model.ps1 同因），关掉。
    export HF_HUB_DISABLE_XET=1
    if [[ -n "${HF_ENDPOINT:-}" ]]; then log "HF 镜像：$HF_ENDPOINT"; fi
    if [[ -n "${HF_TOKEN:-}" ]]; then log '检测到 HF_TOKEN，使用授权下载。'; fi
    run "下载 $repo ($QUANT) -> $MODEL_DIR" \
        "$HF_CLI" download "$repo" --local-dir "$MODEL_DIR" "${args[@]}"
  fi

  # 校验：主权重必须存在，否则后面起服务一定失败（lib/Model.ps1 同一条校验）
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] 校验 %s 下存在 %s 的主权重 GGUF\n' "$MODEL_DIR" "$QUANT"
    return 0
  fi
  local main_gguf
  if ! main_gguf="$(find_main_gguf "$MODEL_DIR" "$QUANT")"; then
    die "没在 $MODEL_DIR 找到 $QUANT 的主权重 GGUF。" \
      '可能原因：文件名主干不对（用 QUANT_FILE_BASE=... 覆盖）、或分片命名与我猜的不一样。' \
      "现场看：ls -lh $MODEL_DIR"
  fi
  local gb mm
  gb="$(awk -v s="$(stat -c '%s' "$main_gguf")" 'BEGIN{printf "%.1f", s/1073741824}')"
  ok "主权重：$(basename "$main_gguf") (${gb} GB)"
  mm="$(find "$MODEL_DIR" -maxdepth 1 -name 'mmproj*.gguf' -type f 2>/dev/null | sort -r | head -n1 || true)"
  if [[ -n "$mm" ]]; then
    ok "mmproj：$(basename "$mm")（多模态用；纯文本推理不需要）"
  else
    warn '没有 mmproj —— 纯文本没问题，图像输入会有问题。'
  fi
  if [[ -d "${MODEL_DIR}/engram" ]]; then
    ok 'engram 目录存在。'
  else
    warn 'engram 目录不存在。n-gram 表是体积大头（UD-Q8_K_XL 里占 21.8GB / 62.3GB），缺了它 PLE 就没东西可查。'
  fi
  ok "模型就绪：$MODEL_DIR"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
