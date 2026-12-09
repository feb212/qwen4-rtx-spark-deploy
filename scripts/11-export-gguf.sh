#!/usr/bin/env bash
# =============================================================================
# 11-export-gguf.sh —— 把 10-finetune.sh 训出的 adapter 导出成可服务的 GGUF（**实验性**）
#
# 本文件与 10-finetune.sh 都属于实验性路径：在**任意 Linux 机器/容器**上跑，产物拷回本机部署。
#   （RTX Spark 上的 WSL2 路线已整体剔除，不要在这里跑 —— 官方 Strata feed 无 aarch64 引擎。）
#
# 为什么必须有这一步：llama.cpp **只能推理**（PR #33626），`conversion/qwen.py` 里
#   根本没有 Qwen4 类 ⇒ **不存在 GGUF-LoRA**，不能"给现成 GGUF 打个适配器"。
#   唯一路径是 HF safetensors → 训练 → 导出 GGUF。
#
# ⚠ 导出成功 ≠ 模型能用。GGUF 导出这条链路在 Qwen4 上没有任何公开的成功实测，
#   把 GGUF 拷回 RTX Spark 后，必须回到 Windows 侧真加载 + 实测：
#     install.ps1 -Stage serve -Engine strata   （或 llama 备胎）真加载
#     powershell -File scripts\07-healthcheck.ps1      看 /health 的 loaded:true
#     powershell -File scripts\06-bench.ps1            实测
#   三步都过了才允许说"可用"。
#   另外 MTP 头在任何框架都不可训练，导出时按原始权重带上（Q4_K 0.49 ~ BF16 1.72GB）。
#
# 量化名只允许上游文档列出的四个：q4_k_m | q5_k_m | q8_0 | f16
#   （来源：unsloth export --quantization 的取值列表。不自造 q4_k_xl 之类。）
#
# 用法:
#   scripts/11-export-gguf.sh --adapter-dir DIR                # 导出 q4_k_m
#   scripts/11-export-gguf.sh --adapter-dir DIR --quantization q5_k_m
#   scripts/11-export-gguf.sh --list                            # 只看有哪些 checkpoint
#   scripts/11-export-gguf.sh --adapter-dir DIR --dry-run       # 只打印将执行的命令
#   scripts/11-export-gguf.sh --adapter-dir DIR --force         # 允许覆盖已存在的输出
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
FT_DIR="${FT_DIR:-$INSTALL_ROOT/finetune}"

log()  { printf '[+ ] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[!!] %s\n' "$*" >&2; }
die()  { printf '[XX] %s\n' "$1" >&2; shift; local h; for h in "$@"; do printf '     %s\n' "$h" >&2; done; exit 1; }
run() { log "\$ $*"; if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi; "$@"; }

# 必须是数组：脚本顶部设了 IFS=$'\n\t'（不含空格），用空格分隔的字符串写 `for x in $VAR`
# 根本不会分词，整串变成一个元素，白名单永远匹配不上（我实测时才发现，且它会伪装成"参数没传"）。
QWEX_QUANTS=(q4_k_m q5_k_m q8_0 f16)
QWEX_DEFAULT_QUANT=q4_k_m
# 导出后落盘位置的默认约定：和模型目录分开放，避免 find_main_gguf 把导出的文件
# 和官方分片混在一起挑错首片。
QWEX_OUT_ROOT="${MODEL_DIR:-$INSTALL_ROOT/models}/exported"

usage() {
  cat <<'EOF'
11-export-gguf.sh —— adapter -> GGUF（导出后仍须实测才算可用）

选项:
  --adapter-dir DIR      10-finetune.sh 的输出目录（含 adapter/ 与 frozen_tables.json）
  --quantization Q       q4_k_m | q5_k_m | q8_0 | f16（默认 q4_k_m）
  --output FILE          输出 .gguf 路径（默认 $MODEL_DIR/exported/<adapter名>-<quant>.gguf）
  --list                 只列 unsloth list-checkpoints 的结果
  --force                允许覆盖已存在的输出文件
  --dry-run              只打印将要执行的命令
  --push-to-hub REPO     导出后推到 hub（会明确二次确认，默认不推）
EOF
}

ADAPTER=''; QUANT="$QWEX_DEFAULT_QUANT"; OUT=''; FORCE=0; DRY_RUN=0; LIST_ONLY=0; PUSH_REPO=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --adapter-dir)  ADAPTER="${2:-}"; shift 2 ;;
    --adapter-dir=*) ADAPTER="${1#*=}"; shift ;;
    --quantization) QUANT="${2:-}"; shift 2 ;;
    --quantization=*) QUANT="${1#*=}"; shift ;;
    --output)       OUT="${2:-}"; shift 2 ;;
    --output=*)     OUT="${1#*=}"; shift ;;
    --list)         LIST_ONLY=1; shift ;;
    --force)        FORCE=1; shift ;;
    --dry-run)      DRY_RUN=1; export DRY_RUN; shift ;;
    --push-to-hub)  PUSH_REPO="${2:-}"; shift 2 ;;
    --push-to-hub=*) PUSH_REPO="${1#*=}"; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "未知参数：$1" 'scripts/11-export-gguf.sh --help' ;;
  esac
done

# 量化名白名单：不在上游文档的四个里就直接停，别让下游导出一个没人验证过的东西
q_ok=0
for q in "${QWEX_QUANTS[@]}"; do
  # 用 if 而不是 `[[ ... ]] && q_ok=1`：后者在最后一轮不匹配时会让 for 整体返回非 0，set -e 直接退出。
  if [[ "$QUANT" == "$q" ]]; then q_ok=1; fi
done
# 注意 ${ARR[*]} 用**当前 IFS** 连接，而本脚本 IFS=$'\n\t'，直接展开会把提示炸成多行；
# 所以在子 shell 里临时把 IFS 设成逗号再连接。
[[ "$q_ok" == "1" ]] || die "不支持的量化：$QUANT" "允许的值只有：$(IFS=,; printf '%s' "${QWEX_QUANTS[*]}")" '不自造名字（比如 q4_k_xl）——上游 export 没有这个取值。'

# 参数校验放在"工具在不在"之前：拼错参数时，装了 unsloth 与否都该给出同一条有意义的报错
command -v unsloth >/dev/null 2>&1 || die '找不到 unsloth CLI。' '装 Studio CLI：curl -fsSL https://unsloth.ai/install.sh | sh'

# ---------------------------------------------------------------- 只列 checkpoint
if [[ "$LIST_ONLY" == "1" ]]; then
  log 'unsloth list-checkpoints'
  unsloth list-checkpoints || die 'list-checkpoints 失败；确认已在 Linux 里装好 unsloth。'
  exit 0
fi
[[ -n "$ADAPTER" ]] || die '缺少 --adapter-dir（或用 --list 先看有哪些 checkpoint）。'

# ---------------------------------------------------------------- checkpoint 存在性
[[ -d "$ADAPTER" ]] || die "adapter 目录不存在：$ADAPTER" '先跑 scripts/10-finetune.sh；或用 --list 看已有 checkpoint。'
# 目录在不代表训成了：至少要有一个 safetensors / adapter 产物，否则导出只会产出空壳
found_ckpt=0
while IFS= read -r f; do
  if [[ -n "$f" ]]; then found_ckpt=1; fi
done < <(find "$ADAPTER" -maxdepth 2 -type f \
  \( -name '*.safetensors' -o -name 'adapter_config.json' -o -name 'adapter_model.bin' \) 2>/dev/null)
if [[ "$found_ckpt" != "1" ]]; then
  warn "$ADAPTER 下找不到 adapter_config.json / *.safetensors / adapter_model.bin。"
  warn '再用 unsloth list-checkpoints 交叉确认一次；两处都空就说明训练根本没落盘（多半是单步就 OOM 了）。'
  unsloth list-checkpoints || true
  die '没有可导出的 checkpoint，拒绝导出空壳。'
fi
# sidecar 缺失只警告：PROVENANCE=strict 会自己判，我这里不该复制它的判定逻辑再误报
[[ -f "$ADAPTER/frozen_tables.json" ]] \
  || warn '缺少 frozen_tables.json sidecar：engram 表的来源无法校验，UNSLOTH_FROZEN_TABLE_PROVENANCE=strict 可能会拦。'

# ---------------------------------------------------------------- 输出路径
BASE="$(basename "${ADAPTER%/}")"
mkdir -p "$QWEX_OUT_ROOT"
[[ -n "$OUT" ]] || OUT="$QWEX_OUT_ROOT/$BASE-$QUANT.gguf"
if [[ -e "$OUT" && "$FORCE" != "1" ]]; then
  die "输出已存在：$OUT" '要覆盖就加 --force（我不默认覆盖，避免把你上一次实测过的文件悄悄换掉）。'
fi

log "adapter : $ADAPTER"
log "量化    : $QUANT"
log "输出    : $OUT"

# ---------------------------------------------------------------- 导出
# 先 --dry-run 一遍（unsloth 的 --dry-run 打印解析后的配置并以 0 退出），
# 这样参数拼错会在几秒内暴露，而不是在几十 GB 转换中途崩。
log '导出前先用 --dry-run 校验参数'
if ! unsloth export --format gguf --adapter-dir "$ADAPTER" --quantization "$QUANT" --output "$OUT" \
      --dry-run >"${OUT}.dryrun.log" 2>&1; then
  sed 's/^/     | /' "${OUT}.dryrun.log" >&2 || true
  die 'unsloth export --dry-run 失败，未执行真正的导出。' \
    '把上面的报错贴出来看：这一版 CLI 的 export 参数名可能与文档不同，用 unsloth export --help 核对后改本脚本。'
fi
ok '--dry-run 通过'

run unsloth export --format gguf --adapter-dir "$ADAPTER" --quantization "$QUANT" --output "$OUT"

if [[ "$DRY_RUN" == "1" ]]; then ok '--dry-run 结束，未导出。'; exit 0; fi
[[ -f "$OUT" ]] || die "命令返回 0 但没生成 $OUT" '"退出码 0 但没产出东西"正是 Strata launch 踩过的坑，这里同样不当成功。'

SZ=$(du -m "$OUT" 2>/dev/null | cut -f1); SZ=${SZ:-0}
ok "已导出：$OUT（${SZ} MB）"

# ---------------------------------------------------------------- 推 hub（显式确认）
if [[ -n "$PUSH_REPO" ]]; then
  warn '要推到 Hugging Face Hub：这会上传几十 GB，且推上去就是公开可发现的（除非仓库本身是私有的）。'
  if [[ -t 0 ]]; then
    printf '     确认推送 [y/N] ' ; read -r ans
    [[ "$ans" == y || "$ans" == Y ]] || { warn '已取消推送（本地产物保留）。'; PUSH_REPO=''; }
  else
    die '非交互环境里拒绝自动推送。' '确实要推就加上 --push-to-hub 后在终端里交互确认，或自己跑 unsloth export --push-to-hub --repo-id ...'
  fi
  if [[ -n "$PUSH_REPO" ]]; then
    run unsloth export --format gguf --adapter-dir "$ADAPTER" --quantization "$QUANT" --output "$OUT" \
      --push-to-hub --repo-id "$PUSH_REPO"
    ok '已推送：'"$PUSH_REPO"
  fi
fi

# ---------------------------------------------------------------- 下一步
warn '================ 导出完成 ≠ 可用 ================'
warn 'Qwen4 的 GGUF 导出链路没有公开成功实测；下面三步全过才可以说"能用"。'
warn '  1) 把 '"$OUT"' 拷回 RTX Spark，用 install.ps1 -Stage serve 起服务'
warn '  2) powershell -File scripts\07-healthcheck.ps1   （/health 的 loaded:true，别信退出码）'
warn '  3) powershell -File scripts\06-bench.ps1         （实测；64GB 上没有任何公开的 tok/s 参考值）'
log '如果加载就 OOM：换更大胆的量化只会更糟，回到 10-finetune.sh 把 r / seq 降下来重训。'
log '提醒：最后一个 GGUF 文件通常就是 engram 表（BF16 40.96 / Q8_0 21.76 / Q5_1 15.36 / IQ4_NL 11.52GB），'
log '      分片数量不对时优先怀疑这里。'
