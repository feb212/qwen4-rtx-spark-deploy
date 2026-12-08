#!/usr/bin/env bash
# =============================================================================
# 07-healthcheck.sh —— 探活：/health + /v1/models + 一次 1-token 补全
#                     （install.ps1 的 health 阶段镜像）
#
# 退出码（与 DGX 姊妹仓 scripts/06-healthcheck.sh 的约定一致）：
#   0 = 健康
#   1 = 服务不可达
#   2 = /v1/models 异常
#   3 = 补全异常
#   4 = 只在 --strict-log 下：日志里出现了白名单之外的 error 行
#
# 【必须容忍的红字】llama.cpp 启动时会打这两行红字：
#     failed to initialize the context: dflash requires ctx_other to be set
#     failed to measure the memory of the extra model, fitting without it
#   NVIDIA 明确说这是**预期的显存试装探测**（先试着装额外模型、装不下就退回去），
#   不是故障。看到就报 FAIL 是误报，本脚本把它们列进白名单。
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

log()  { printf '[+ ] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[!!] %s\n' "$*" >&2; }
# die [退出码] 主消息 [提示]
die()  { local code=1; if [[ "$1" =~ ^[0-9]+$ ]]; then code="$1"; shift; fi
         printf '[XX] %s\n' "$1" >&2; shift 2>/dev/null || true
         local h; for h in "$@"; do printf '     %s\n' "$h" >&2; done; exit "$code"; }
# fail 与 die 一样打印，但只从当前函数返回（让 main 有机会重试）
fail() { local code="$1"; shift
         printf '[XX] %s\n' "$1" >&2; shift 2>/dev/null || true
         local h; for h in "$@"; do printf '     %s\n' "$h" >&2; done; return "$code"; }

# ---------------------------------------------------------------- 配置
ENGINE="${ENGINE:-llamacpp}"                      # llamacpp | strata
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-9931}"                              # llama.cpp 默认；strata 由 install.sh 传 8080
MODEL_ID="${MODEL_ID:-}"                          # 留空则取 /v1/models 第一个
TIMEOUT="${TIMEOUT:-120}"                         # 单次请求上限秒。Arm 上首 token 可能很慢（120 是我自己的取值）
RETRIES="${RETRIES:-1}"                           # 默认只试一次：安装流程里服务早该就绪，重试是给人手工用的
LOG_FILE="${LOG_FILE:-}"                          # 可选：要扫的服务器日志
STRICT_LOG="${STRICT_LOG:-0}"                     # 1 = 白名单外的 error 行也算失败
DRY_RUN="${DRY_RUN:-0}"; export DRY_RUN

BASE="http://${HOST}:${PORT}"

# 良性红字（NVIDIA：预期的显存试装探测，不是失败）。两行必须**成对**出现才算这一条良性模式。
BENIGN_A='failed to initialize the context: dflash requires ctx_other to be set'
BENIGN_B='failed to measure the memory of the extra model, fitting without it'

usage() {
  cat <<'EOF'
07-healthcheck.sh —— /health + /v1/models + 1-token 补全。

选项:
  --url URL        完整端点（覆盖 HOST/PORT 推导）
  --model NAME     指定模型 id（默认取 /v1/models 第一个）
  --timeout N      单次请求超时秒（默认 120；大模型首 token 可能很慢，放宽别收紧）
  --retries N      整体重试次数，间隔 3s（默认 1）
  --log FILE       额外扫一遍服务器日志，白名单内红字不算故障
  --strict-log     配合 --log：白名单外出现 error 行则以退出码 4 失败
  --dry-run        只打印命令
环境变量: ENGINE HOST PORT MODEL_ID TIMEOUT RETRIES LOG_FILE STRICT_LOG DRY_RUN
EOF
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --url)        BASE="${2%/}"; shift 2 ;;
    --model)      MODEL_ID="$2"; shift 2 ;;
    --timeout)    TIMEOUT="$2"; shift 2 ;;
    --retries)    RETRIES="$2"; shift 2 ;;
    --log)        LOG_FILE="$2"; shift 2 ;;
    --strict-log) STRICT_LOG=1; shift ;;
    --dry-run)    DRY_RUN=1; export DRY_RUN; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die 1 "未知参数：$1" 'bash scripts/07-healthcheck.sh --help' ;;
  esac
done

# ---------------------------------------------------------------- 检查 1：/health
check_health() {
  log "GET ${BASE}/health"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf "[DRY] curl -fsS -m %s %s/health\n" "$TIMEOUT" "$BASE"; return 0; fi
  local rc=0 body=''
  body=$(curl -fsS -m "$TIMEOUT" "${BASE}/health" 2>/dev/null) || rc=$?
  if [[ $rc -ne 0 ]]; then
    fail 1 "GET ${BASE}/health 失败 (exit ${rc})" \
        "确认服务在跑：bash scripts/03-serve.sh；pid 文件见 \$INSTALL_ROOT/logs/" \
        "端口对不对：llama.cpp 9931，Strata 8080（**不是 9931**）"
    return 1
  fi
  if [[ "$ENGINE" == strata ]]; then
    # Strata 的 keyless /health 必须出现 "loaded": true —— 只有进程活着不算数（EXIT-CODE TRAP 同理）
    if ! printf '%s' "$body" | grep -q '"loaded"[[:space:]]*:[[:space:]]*true'; then
      fail 1 "Strata /health 里没有 \"loaded\": true" \
          "响应前 200 字符：${body:0:200}" \
          'strata launch 可能只完成了下载就 exit 0 —— 用 strata runtime verify --profile N --load --wait 300 --output json'
      return 1
    fi
    ok 'Strata /health 报 "loaded": true。'
  else
    ok 'llama.cpp /health 可达（200）。'
  fi
}

# ---------------------------------------------------------------- 检查 2：/v1/models
check_models() {
  log "GET ${BASE}/v1/models"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf "[DRY] curl -fsS -m %s %s/v1/models\n" "$TIMEOUT" "$BASE"; return 0; fi
  local rc=0 body=''
  body=$(curl -fsS -m "$TIMEOUT" "${BASE}/v1/models" 2>/dev/null) || rc=$?
  if [[ $rc -ne 0 ]]; then
    fail 2 "GET ${BASE}/v1/models 失败 (exit ${rc})" \
        '/health 通但 /v1/models 不通 = 服务起来了但没挂 OpenAI 兼容路由；llama.cpp 要有 --model 且带 --jinja'
    return 2
  fi
  if ! printf '%s' "$body" | grep -q '"data"'; then
    fail 2 '/v1/models 返回的不是预期 JSON（没有 data 数组）' "响应前 200 字符：${body:0:200}"
    return 2
  fi
  if [[ -z "$MODEL_ID" ]]; then
    MODEL_ID=$(printf '%s' "$body" | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
  fi
  [[ -n "$MODEL_ID" ]] || { fail 2 '无法从 /v1/models 提取模型 id' "响应前 200 字符：${body:0:200}"; return 2; }
  ok "模型 id：${MODEL_ID}"
}

# ---------------------------------------------------------------- 检查 3：1-token 补全
check_completion() {
  local esc='请只回复两个字'
  local body
  body=$(printf '{"model":"%s","messages":[{"role":"user","content":"%s"}],"max_tokens":1,"stream":false,"temperature":0.0}' \
          "$MODEL_ID" "$esc")
  log "POST ${BASE}/v1/chat/completions (max_tokens=1)"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] curl ... %s/v1/chat/completions -d %s\n' "$BASE" "$body"; return 0; fi
  local rc=0 resp=''
  resp=$(curl -fsS -m "$TIMEOUT" -H 'Content-Type: application/json' -X POST \
            "${BASE}/v1/chat/completions" -d "$body" 2>/dev/null) || rc=$?
  if [[ $rc -ne 0 ]]; then
    fail 3 "chat completion 请求失败/超时 (exit ${rc})" \
        "首 token 可能很慢：--timeout 放宽到 ${TIMEOUT}s 以上" \
        '也可能是显存不够被 OOM 杀了：看 03-serve.sh 的日志，或把预算降一档重跑 05-autotune.sh'
    return 3
  fi
  if ! printf '%s' "$resp" | grep -Eq '"content"[[:space:]]*:[[:space:]]*"[^"]'; then
    fail 3 'chat completion 没返回内容' \
        "响应前 300 字符：${resp:0:300}" \
        'Strata 侧注意 MTP 开着又没传采样参数会被强制 greedy（PolyStrata #3354），永远显式传采样参数'
    return 3
  fi
  ok '补全正常返回内容。'
}

# ---------------------------------------------------------------- 可选：日志扫描
check_log() {
  [[ -n "$LOG_FILE" ]] || return 0
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] 扫描日志 %s\n' "$LOG_FILE"; return 0; fi
  if [[ ! -f "$LOG_FILE" ]]; then
    warn "指定的日志文件不存在：$LOG_FILE（跳过日志扫描）"
    return 0
  fi
  log "扫描日志 $LOG_FILE"
  # 良性红字必须是 A 紧跟 B（同一轮试装探测）。只出现 A 而没有 B = 真没装上下文，另说。
  local pairs=0 only_a=0
  pairs=$(awk -v a="$BENIGN_A" -v b="$BENIGN_B" '
      index($0, a) { seen_a = NR; next }
      index($0, b) { if (seen_a && NR - seen_a <= 5) { c++ ; seen_a = 0 } }   # 5 行窗口：同轮试装的两行之间只夹几行 llama.cpp 自己的输出（我自己的取值）
      END { print c + 0 }' "$LOG_FILE")
  only_a=$(awk -v a="$BENIGN_A" -v b="$BENIGN_B" '
      index($0, a) { seen_a = NR; next }
      index($0, b) { if (seen_a && NR - seen_a <= 5) { seen_a = 0 } }
      END { print (seen_a ? 1 : 0) }' "$LOG_FILE")
  if [[ "$pairs" -gt 0 ]]; then
    ok "忽略 ${pairs} 组 dflash 显存试装红字（NVIDIA：预期的内存拟合探测，不是故障）。"
  fi
  if [[ "$only_a" != 0 ]]; then
    warn "日志里出现了 '${BENIGN_A}' 但**没有**紧跟 '${BENIGN_B}'。"
    warn '  成对出现才是预期探测；只出现前半句说明额外模型真的没装上，值得看一眼上下文。'
  fi
  local -a errlines=()
  while IFS= read -r line; do
    errlines+=("$line")
  done < <(grep -inE 'error|failed|abort|out of memory|OOM' "$LOG_FILE" 2>/dev/null \
             | grep -viF -e "$BENIGN_A" -e "$BENIGN_B" | tail -n 20 || true)
  if [[ ${#errlines[@]} -eq 0 ]]; then
    ok '日志里没有白名单之外的错误行。'
    return 0
  fi
  warn "日志里有 ${#errlines[@]} 行（最多列 20 行）白名单外的错误文本："
  local l
  for l in "${errlines[@]}"; do printf '       %s\n' "$l" >&2; done
  if [[ "$STRICT_LOG" == "1" ]]; then
    die 4 '--strict-log：白名单外的错误行按失败处理' \
        '确认这些是真故障后再修；如果属于新的良性探针，把原文加进本脚本的 BENIGN_A/B 常量。'
  fi
  warn '（默认只警告不失败：红字不等于坏了，上面三项检查才是判据。）'
}

# ---------------------------------------------------------------- 主流程
main() {
  log '===== 阶段 7：健康检查 ====='
  if [[ "${DRY_RUN:-0}" != "1" ]]; then
    command -v curl >/dev/null 2>&1 || die 1 '没有 curl。apt-get install -y curl'
  fi
  log "端点 ${BASE}  引擎 ${ENGINE}"
  local n=0 rc=0
  while true; do
    n=$(( n + 1 ))
    log "第 ${n}/${RETRIES} 次尝试…"
    rc=0
    check_health || rc=$?
    if [[ $rc -eq 0 ]]; then check_models || rc=$?; fi
    if [[ $rc -eq 0 ]]; then check_completion || rc=$?; fi
    if [[ $rc -eq 0 ]]; then break; fi
    # 服务还在加载权重时前几项会连不上；重试只对"不可达/超时"这类有救的失败有意义
    if [[ $n -ge "$RETRIES" ]]; then
      die "$rc" "健康检查失败（已试 ${RETRIES} 次）" '看日志：tail -n 100 "$INSTALL_ROOT/logs/"*.log'
    fi
    warn "第 ${n} 次失败 (exit ${rc})，3s 后重试。"
    sleep 3
  done
  check_log
  printf '\n'
  ok "健康检查全部通过：${BASE}（模型 ${MODEL_ID:-?}）"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
