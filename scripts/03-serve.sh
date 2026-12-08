#!/usr/bin/env bash
# =============================================================================
# 03-serve.sh —— 起推理服务（lib/Server.ps1 + lib/Engine.ps1 的 Bash 镜像）
#
# 两条路线：
#   llamacpp —— NVIDIA 官方验证过的 llama.cpp CUDA-Arm64 构建（pin b11901，min b11370，CUDA 13.4）
#   strata   —— 只有 Linux 侧有的 Strata 底座（launch + 签名 feed）
#
# 命令行以 NVIDIA 官方 RTX Spark 启动命令为基准（见 lib/Server.ps1 文件头），
# 相对官方命令的三处有依据改动同样照搬：本地文件 -m、batch/ubatch 收小、KV 用 fp8。
# 不要用 NVFP4 KV：sm_120/sm_121 上有模型无关的复现证明它会静默损坏 KV cache
# （jethac/vllm-nvfp4-kv-consumer-blackwell-repro，修复未合并）。
#
# 必须容忍的红字（NVIDIA 明确说不是失败）：
#   failed to initialize the context: dflash requires ctx_other to be set
#   failed to measure the memory of the extra model, fitting without it
# 这是 DFlash 草稿的内存探测，健康检查因此只看 /health。
#
# 可单独运行：bash scripts/03-serve.sh          /  bash scripts/03-serve.sh --ensure-engine-only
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
  [[ $rc -eq 0 ]] || die "命令失败 (exit $rc)：$*"
}

# ---------------------------------------------------------------- 配置
INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
MODEL_DIR="${MODEL_DIR:-${INSTALL_ROOT}/models}"
LOG_DIR="${INSTALL_ROOT}/logs"
ENGINE_DIR="${INSTALL_ROOT}/engine"
SCRATCH_DIR="${INSTALL_ROOT}/tmp"
ENGINE="${ENGINE:-auto}"
PORT="${PORT:-}"
BIND_HOST="${BIND_HOST:-127.0.0.1}"
QUANT="${QWSP_QUANT:-UD-Q4_K_XL}"
CTX="${QWSP_CTX:-65536}"
MTP="${QWSP_MTP:-2}"
KV="${QWSP_KV_DTYPE:-fp8}"
BATCH="${QWSP_BATCH:-2048}"     # lib/Hardware.ps1：官方 4096 是 128GB 档的值，64GB 上按 profile 收
UBATCH="${QWSP_UBATCH:-512}"    # 同上
PARALLEL="${QWSP_PARALLEL:-1}"
NGL="${QWSP_NGL:-999}"
ENGRAM_MODE="${QWSP_ENGRAM_MODE:-disk}"
THINKING="${THINKING:-thinking}"
DRY_RUN="${DRY_RUN:-0}"; export DRY_RUN
ENSURE_ONLY=0
HEALTH_WAIT="${HEALTH_WAIT:-600}"   # lib/Server.ps1 Start-QwsServer 的 deadline 是 600s

# llama.cpp 资产名：这两个文件名我**没有**在设备上核对过（上游是否提供 linux+arm64+CUDA 资产都要现场确认）。
# 改名字请改环境变量，不要改脚本。
LLAMA_BUILD="${LLAMA_BUILD:-11901}"                     # lib/Hardware.ps1 PinLlamaBuild
LLAMA_MIN_BUILD="${LLAMA_MIN_BUILD:-11370}"             # lib/Hardware.ps1 MinLlamaBuild
LLAMA_CUDA="${LLAMA_CUDA:-13.4}"                        # lib/Hardware.ps1 MinCudaWoA
LLAMA_BASE_URL="${LLAMA_BASE_URL:-https://github.com/ggml-org/llama.cpp/releases/download/b${LLAMA_BUILD}}"
LLAMA_PKG="${LLAMA_PKG:-llama-b${LLAMA_BUILD}-bin-ubuntu-cuda-${LLAMA_CUDA}-arm64.tar.gz}"  # TODO 现场核对
CUDART_PKG="${CUDART_PKG:-cudart-llama-bin-linux-cuda-${LLAMA_CUDA}-arm64.tar.gz}"          # TODO 现场核对
LLAMA_BIN=''

# Strata 路线
STRATA_BIN="${STRATA_BIN_DIR:-$HOME/.local/bin}/strata"
STRATA_SAVE_PRESET="${STRATA_SAVE_PRESET:-}"    # 非空则加 --save-preset NAME（TODO 现场核对这个 flag 存在）
STRATA_EXTRA_ARGS="${STRATA_EXTRA_ARGS:-}"      # 追加参数，下面有黑名单闸门

# ---------------------------------------------------------------- 参数解析
usage() {
  cat <<'EOF'
03-serve.sh —— 起推理服务。

选项:
  --ensure-engine-only   只把 llama.cpp 二进制准备好，不起服务
  --engine NAME          strata | llamacpp | auto
  --port N               端口（strata 默认 8080，llamacpp 默认 9931）
  --host ADDR            监听地址（默认 127.0.0.1）
  --dry-run              只打印命令
环境变量:
  LLAMA_BUILD / LLAMA_PKG / CUDART_PKG / LLAMA_BASE_URL   覆盖 llama.cpp 资产（文件名待现场核对）
  STRATA_EXTRA_ARGS      追加给 strata launch 的参数（黑名单：--ple-io / --ple q8 / --kv fp16 一律拒绝）
  STRATA_SAVE_PRESET     非空则 --save-preset NAME
  HEALTH_WAIT            /health 等待秒数（默认 600，同 lib/Server.ps1）
EOF
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ensure-engine-only) ENSURE_ONLY=1; shift ;;
    --engine)    ENGINE="${2:-}"; shift 2 ;;
    --engine=*)  ENGINE="${1#*=}"; shift ;;
    --port)      PORT="${2:-}"; shift 2 ;;
    --port=*)    PORT="${1#*=}"; shift ;;
    --host)      BIND_HOST="${2:-}"; shift 2 ;;
    --host=*)    BIND_HOST="${1#*=}"; shift ;;
    --dry-run)   DRY_RUN=1; export DRY_RUN; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           die "未知参数：$1" "bash scripts/03-serve.sh --help" ;;
  esac
done
if [[ -z "$PORT" ]]; then
  if [[ "$ENGINE" == strata ]]; then PORT=8080; else PORT=9931; fi
fi

# ---------------------------------------------------------------- 通用小工具
url_health() { printf 'http://%s:%s/health' "$BIND_HOST" "$PORT"; }
find_main_gguf() {   # 与 02 / Get-QwsMainGguf 同一口径：分片取首片，否则取最大的非 mmproj
  local d="$1" tag="${2#UD-}" f best='' best_sz=0 sz name
  local -a shards=()
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    name="$(basename "$f")"
    case "$name" in mmproj*) continue ;; esac
    if [[ -n "$tag" ]]; then case "$name" in *"$tag"*) : ;; *) continue ;; esac; fi
    if [[ "$name" =~ -00001-of-[0-9]+ ]]; then shards+=("$f"); fi
    sz="$(stat -c '%s' "$f" 2>/dev/null || printf '0')"
    if (( sz > best_sz )); then best_sz=$sz; best="$f"; fi
  done < <(find "$d" -maxdepth 1 -name '*.gguf' -type f 2>/dev/null | sort)
  if (( ${#shards[@]} > 0 )); then printf '%s\n' "${shards[0]}"; return 0; fi
  if [[ -n "$best" ]]; then printf '%s\n' "$best"; return 0; fi
  return 1
}
wait_health() {   # wait_health [需要 "loaded": true]
  local need_loaded="${1:-0}" deadline=$(( $(date +%s) + HEALTH_WAIT )) rc=0 out
  log "等待 /health 就绪（最多 ${HEALTH_WAIT}s；首次加载要读几十 GB，慢是正常的）……"
  while (( $(date +%s) < deadline )); do
    rc=0; out="$(curl -s -m 5 "$(url_health)" 2>/dev/null)" || rc=$?
    if [[ $rc -eq 0 && -n "$out" ]]; then
      if (( need_loaded == 1 )); then
        if printf '%s' "$out" | grep -q '"loaded"[[:space:]]*:[[:space:]]*true'; then
          ok "/health 返回 \"loaded\": true"; return 0
        fi
      else
        ok "/health 有响应"; return 0
      fi
    fi
    sleep 3
  done
  return 1
}
stop_existing() {   # 端口占用先停，避免变成一条看不懂的报错（Stop-QwsServer 的 Linux 版）
  local pf="${LOG_DIR}/serve.pid" pid
  if [[ -r "$pf" ]]; then
    pid="$(head -n1 "$pf" 2>/dev/null || true)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      log "停止已在监听的旧服务 (PID $pid)"
      kill "$pid" 2>/dev/null || true
      sleep 2
    fi
    rm -f "$pf"
  fi
}

# ---------------------------------------------------------------- llama.cpp 引擎准备
ensure_llama_server() {   # 对齐 lib/Engine.ps1：两个包解压进**同一个**目录，再校验 llama-server 存在
  LLAMA_BIN="${ENGINE_DIR}/llama-server"
  if [[ -x "$LLAMA_BIN" ]]; then ok "llama-server 已存在：$LLAMA_BIN"; return 0; fi
  local found
  found="$(find "$ENGINE_DIR" -type f -name llama-server 2>/dev/null | head -n1 || true)"
  if [[ -n "$found" ]]; then   # 上游 tarball 带一层子目录时，提到 engine/ 根（lib/Engine.ps1 同做法）
    chmod +x "$found" 2>/dev/null || true
    ln -sf "$found" "$LLAMA_BIN" 2>/dev/null || cp "$found" "$LLAMA_BIN"
    ok "在子目录里找到 llama-server，已链接到 $LLAMA_BIN"
    return 0
  fi

  if (( LLAMA_BUILD < LLAMA_MIN_BUILD )); then
    die "LLAMA_BUILD=b${LLAMA_BUILD} < 最低要求 b${LLAMA_MIN_BUILD}（lib/Hardware.ps1 MinLlamaBuild）"
  fi
  mkdir -p "$ENGINE_DIR" "$SCRATCH_DIR"
  # 两个包必须解压到同一目录：cudart 包提供 libcudart.so.*，主包靠它才跑得起来
  # （lib/Engine.ps1 的 double-package 规则）。
  local pkg url
  for pkg in "$LLAMA_PKG" "$CUDART_PKG"; do
    url="${LLAMA_BASE_URL}/${pkg}"
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      printf '[DRY] 下载 %s -> 解压进 %s（两个包同一目录）\n' "$url" "$ENGINE_DIR"
      continue
    fi
    run "下载 $(basename "$pkg")" \
        curl -fL --connect-timeout 15 --max-time 1800 -o "${SCRATCH_DIR}/$(basename "$pkg")" "$url"
    run "解压 $(basename "$pkg") 到 $ENGINE_DIR" tar -xzf "${SCRATCH_DIR}/$(basename "$pkg")" -C "$ENGINE_DIR"
  done
  if [[ "${DRY_RUN:-0}" != "1" ]]; then
    found="$(find "$ENGINE_DIR" -type f -name llama-server 2>/dev/null | head -n1 || true)"
    if [[ -z "$found" ]]; then
      die "解压完还是没有 llama-server 可执行文件：$ENGINE_DIR" \
        '十有八九是资产文件名不对（这两个名字是 TODO 现场核对项）：' \
        "  LLAMA_PKG=$LLAMA_PKG" \
        "  CUDART_PKG=$CUDART_PKG" \
        "去 ${LLAMA_BASE_URL%/*}/ 的 release 页面把 linux + arm64 + cuda 的真实资产名抄下来，用环境变量覆盖重跑。"
    fi
    chmod +x "$found" || true
    if [[ "$found" != "$LLAMA_BIN" ]]; then ln -sf "$found" "$LLAMA_BIN" || cp "$found" "$LLAMA_BIN"; fi
    ok "llama-server 就绪：$LLAMA_BIN"
  fi
}

# ---------------------------------------------------------------- llama.cpp 参数装配（Get-QwsServerArgs 的镜像）
kv_tokens() {   # 设置全局 KV_K / KV_V；llama.cpp 只认 f32/f16/bf16/f8_e4m3/q8_0/q4_0/q4_1/iq4_nl/q5_0/q5_1
  case "${KV,,}" in
    fp8)    KV_K='f8_e4m3'; KV_V='f8_e4m3' ;;  # 'fp8' 在 llama.cpp 里是**非法**名，FP8 KV 叫 f8_e4m3
    int8)   KV_K='q8_0';    KV_V='q8_0' ;;
    k8v4)   KV_K='q8_0';    KV_V='q4_0' ;;     # llama.cpp 没有 k8v4：K 用 q8_0、V 降 q4_0 表达同一意图
    q4_0)   KV_K='q4_0';    KV_V='q4_0' ;;
    q8_0)   KV_K='q8_0';    KV_V='q8_0' ;;
    f16)    KV_K='f16';     KV_V='f16' ;;
    q4_1)   KV_K='q4_1';    KV_V='q4_1' ;;
    iq4_nl) KV_K='iq4_nl';  KV_V='iq4_nl' ;;
    *) die "未知的 KV 类型 '$KV'。可用：fp8,int8,k8v4,q4_0,q8_0,f16,q4_1,iq4_nl（llama.cpp common/arg.cpp kv_cache_types）" ;;
  esac
}
llama_args() {   # 把结果按行写 stdout（每行一个参数）
  local model="$1" mmproj="$2" tp topp minp presence
  if [[ "$THINKING" == thinking ]]; then tp='1.0'; topp='0.95'; presence='0.0'
  else tp='0.7'; topp='0.80'; presence='1.5'; fi
  # 低 bit 量化官方要求抬 min_p / presence 抑制复读（lib/Hardware.ps1 SmallQuantSampling）
  if printf '%s' "$QUANT" | grep -qE 'IQ1|IQ2|IQ3'; then minp='0.01'; presence='1.5'; else minp='0.0'; fi

  printf '%s\n' -m "$model" --host "$BIND_HOST" --port "$PORT" \
    --batch-size "$BATCH" --ubatch-size "$UBATCH" --ctx-size "$CTX" \
    --parallel "$PARALLEL" -ngl "$NGL" \
    --cache-type-k "$KV_K" --cache-type-v "$KV_V"
  # engram 外置时走 mmap：CPU STREAM 实测只有 122.1 GB/s（不是宣传的 ~300），放 CPU 常驻会掉速
  if [[ "$ENGRAM_MODE" == disk ]]; then printf '%s\n' --load-mode mmap; fi
  # Qwen4 带 1 层 MTP 头。MTP 开着时**必须**显式传采样，否则服务端保持 greedy、草稿一直空发（PolyStrata #3354）
  if (( MTP >= 1 )); then printf '%s\n' --spec-type draft-mtp --spec-draft-n-max "$MTP" --spec-draft-backend-sampling; fi
  printf '%s\n' --temp "$tp" --top-p "$topp" --top-k 20 --min-p "$minp" \
    --presence-penalty "$presence" --repeat-penalty 1.0
  if [[ -n "$mmproj" ]]; then printf '%s\n' --mmproj "$mmproj"; fi
  if [[ "$THINKING" != thinking ]]; then printf '%s\n' --chat-template-kwargs '{"enable_thinking": false}'; fi
  printf '%s\n' --jinja
}

serve_llama() {
  ensure_llama_server
  kv_tokens
  local model mmproj
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    model="${MODEL_DIR}/Qwen4-35B-A3B-${QUANT}.gguf"; mmproj=''
  else
    if ! model="$(find_main_gguf "$MODEL_DIR" "$QUANT")"; then
      die "找不到 $QUANT 的主权重，先跑 bash scripts/02-download-model.sh"
    fi
    mmproj="$(find "$MODEL_DIR" -maxdepth 1 -name 'mmproj*.gguf' -type f 2>/dev/null | sort -r | head -n1 || true)"
  fi
  local -a args=()
  local a
  while IFS= read -r a; do args+=("$a"); done < <(llama_args "$model" "$mmproj")

  mkdir -p "$LOG_DIR"
  local logf="${LOG_DIR}/serve-llama-$(date +%Y%m%d-%H%M%S).log"
  printf '  命令：%s %s\n' "$LLAMA_BIN" "${args[*]}"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] 跳过实际启动。日志会写到 %s\n' "$logf"
    return 0
  fi

  stop_existing
  log '启动 llama-server ……'
  nohup "$LLAMA_BIN" "${args[@]}" >"$logf" 2>"$logf.err" &
  local pid=$!
  printf '%s\n' "$pid" > "${LOG_DIR}/serve.pid"
  ok "llama-server 已启动 (PID $pid)，日志 $logf"
  if ! wait_health 0; then
    die "${HEALTH_WAIT}s 内 /health 没变绿。看 $logf.err" \
      '红字里如果有 "dflash requires ctx_other to be set" + "fitting without it"，那是预期的内存探测，不是失败原因。' \
      '真正常见的原因：显存预算给大了（用 --gpu-budget-gb 收小后重跑 install.sh）。'
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    die "llama-server (PID $pid) 在 /health 变绿后已退出。日志尾部：" \
        "$(tail -n 20 "$logf.err" 2>/dev/null || true)"
  fi
  ok "服务就绪：http://${BIND_HOST}:${PORT}/v1"
}

# ---------------------------------------------------------------- Strata 路线
serve_strata() {
  if [[ "${DRY_RUN:-0}" != "1" && ! -x "$STRATA_BIN" ]]; then
    die "找不到可执行的 $STRATA_BIN。先跑 bash scripts/01-install-strata.sh"
  fi
  if [[ "${DRY_RUN:-0}" != "1" ]]; then mkdir -p "$LOG_DIR"; fi

  # === EXIT-CODE TRAP（STRATA-FACTS.md）===================================
  # `strata launch` 可能只是把东西下载完就 exit 0。成功与否**只**由下面三条判定：
  #   1) curl -s -m 5 http://127.0.0.1:PORT/health | grep -q '"loaded": true'
  #   2) strata runtime verify --profile N --load --wait 300 --output json
  #   3) strata serve --ready-file
  # 绝不拿 launch 的退出码当成功。exit 7 = --yes 其实没起模型；exit 8 = --start-again 失败。
  # ========================================================================
  local kv_strata ple='q4'
  case "${KV,,}" in
    k8v4) kv_strata='k8v4' ;;
    q4_0) kv_strata='q4_0' ;;
    fp8)  kv_strata='fp8'  ;;
    int8) kv_strata='int8' ;;
    *) die "Strata 路线不认 KV '$KV'（可用 k8v4/q4_0/fp8/int8）。" \
         '永远不要用 --kv fp16（STRATA-FACTS.md 明令禁止）。' ;;
  esac
  # ple 固定 q4：STRATA-FACTS.md 明令 **不要用 --ple q8**（Control 0.1.75.0 会自己重规划成 Q8 PLE，#8196）

  local -a sargs=(launch
    --family qwen4-35b-a3b
    --model "$QUANT"
    --ple "$ple"
    --context "$CTX"
    --kv "$kv_strata"
    --parallel "$PARALLEL"
    --vision off
    --mtp on
    --drafting mtp
    --tune quick
    --yes --no-tui
    --port "$PORT"
    # #8220：launcher 会静默丢掉 --parallel / --vram-reserve-mib；#5678：prefill 刚过 32768 会卡住。
    # 所以这两个值走 --set，prefill 固定 4096。
    --set 'prefill=4096'
    --set 'vram-reserve-mib=512')
  if [[ -n "$STRATA_SAVE_PRESET" ]]; then
    warn '--save-preset 是 TODO 现场核对项：上游若不支持这个 flag，白名单外一律 exit 2。'
    sargs+=(--save-preset "$STRATA_SAVE_PRESET")
  fi
  if [[ -n "$STRATA_EXTRA_ARGS" ]]; then
    # 黑名单闸门：这些值在 STRATA-FACTS.md 里被明令禁止或实测过 9 倍退化。
    if printf '%s' "$STRATA_EXTRA_ARGS" | grep -qE -- '--ple-io|--ple[ =]q8|--kv[ =](fp16|nvfp4)|pin-table|table[ =]pin'; then
      die "STRATA_EXTRA_ARGS 命中禁用项：$STRATA_EXTRA_ARGS" \
        '禁用理由（STRATA-FACTS.md）：--ple-io ram / --ple q8 / --kv fp16 一律不许用；' \
        '把大表钉进内存实测 137 tok/s vs 1252 tok/s（约 9 倍退化）。' \
        '另外 Strata 在 NVIDIA 上会把 --ple-io 直接剥掉（STRATA_SERVE_IGNORED），' \
        '白名单 STRATA_SERVE_FLAGS 之外的任何 flag 都会 exit 2 —— 要调行为请用环境变量，不要加引擎参数。'
    fi
    local -a extra=()
    while IFS= read -r a; do if [[ -n "$a" ]]; then extra+=("$a"); fi; done < <(printf '%s\n' "$STRATA_EXTRA_ARGS")
    sargs+=("${extra[@]}")
  fi

  # 环境变量（不是引擎参数，因此不受 STRATA_SERVE_FLAGS 白名单影响）。
  # 这 5 个变量 + 整条 launch 行是 UNVERIFIED 的 64GB 推荐预置（STRATA-FACTS.md 给的建议，未在设备上验证）。
  # 上游若不认识某个变量，直接忽略它 —— 别删这里的注释。
  local -a senv=(STRATA_SM121_PERF=1 STRATA_PLE_AUTO_RAM=0 STRATA_PLE_AUTO_MMAP=0
                 STRATA_EXPERTS_SEQ_READAHEAD=1 STRATA_PIPED_CONCURRENT=1)

  local logf="${LOG_DIR}/serve-strata-$(date +%Y%m%d-%H%M%S).log"
  printf '  命令：env %s %s %s\n' "${senv[*]}" "$STRATA_BIN" "${sargs[*]}"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] 跳过实际启动。日志会写到 %s\n' "$logf"
    return 0
  fi

  stop_existing
  log 'strata launch ……（退出码不参与判定，见 EXIT-CODE TRAP）'
  local rc=0 pid
  env "${senv[@]}" nohup "$STRATA_BIN" "${sargs[@]}" >"$logf" 2>&1 &
  pid=$!
  printf '%s\n' "$pid" > "${LOG_DIR}/serve.pid"
  sleep 2
  wait "$pid" 2>/dev/null || rc=$?
  case "$rc" in
    0) log 'launch 退出码 0 —— 但这不代表模型已载入，继续查 /health。' ;;
    7) warn 'exit 7：--yes 实际上没有起任何模型（STRATA-FACTS.md）。下面 /health 判定大概率会失败。' ;;
    8) warn 'exit 8：--start-again 失败（STRATA-FACTS.md）。' ;;
    *) warn "launch 退出码 $rc（只作线索，不作判定）。" ;;
  esac

  if ! wait_health 1; then
    die "/health 在 ${HEALTH_WAIT}s 内没有出现 \"loaded\": true。" \
      "看日志：tail -n 80 $logf" \
      '先分清两种情况：(a) 它其实只下载了 —— 重跑本脚本，第二次会快；' \
      '(b) 真 OOM —— WSL 下 Strata 会把模型塞进 Shared GPU memory（Niko1221/Strata#8663：' \
      '    UD-Q8_K_XL@256K 约 96s 时 "prefill: the token id buffer (out of memory)"），' \
      '    用 --profile safe + --gpu-budget-gb 收小，或干脆 --engine llamacpp。'
  fi
  ok "服务就绪：http://${BIND_HOST}:${PORT}/v1"
  warn 'Strata 的 GET /health 是无 key 的，别拿它当鉴权。'
}

# ---------------------------------------------------------------- 主流程
main() {
  log "===== 阶段 3：启动推理服务（engine=$ENGINE, port=$PORT） ====="
  if [[ "$ENGINE" == auto ]]; then
    if command -v strata >/dev/null 2>&1 || [[ -x "$STRATA_BIN" ]]; then ENGINE=strata; else ENGINE=llamacpp; fi
    log "auto -> $ENGINE"
  fi
  mkdir -p "$LOG_DIR" "$SCRATCH_DIR"
  if [[ "$ENSURE_ONLY" == "1" ]]; then
    if [[ "$ENGINE" == strata ]]; then
      die 'Strata 底座由 01-install-strata.sh 负责，--ensure-engine-only 只服务 llama.cpp。'
    fi
    ensure_llama_server
    return 0
  fi
  if [[ "$ENGINE" == strata ]]; then serve_strata; else serve_llama; fi
  printf '\n'
  ok "端点：http://${BIND_HOST}:${PORT}/v1"
  warn '吞吐数字一律以 06-bench.sh 的实测为准：没有任何公开的 Qwen4-35B-A3B tok/s 可用于 Spark/Arm 设备。'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
