#!/usr/bin/env bash
# =============================================================================
# 06-bench.sh —— 对已启动的服务做吞吐探测（install.ps1 的 bench 阶段镜像）
#
# 【最重要的一条，先说清楚】
#   目前**没有任何公开可引用的 Qwen4-35B-A3B tokens/s 数字**——不管是在 RTX Spark
#   还是在任何 Arm 设备上都没有。NVIDIA 在 DGX Spark 上公布的数字属于
#   Qwen3.8-Flash-Next，不是 Qwen4，拿过来对比就是自欺。
#   ⇒ 本脚本**不打印任何"预期/基线"数字**，只报告这台机器实测到了多少。
#   如果哪个文档告诉你"应该跑 XXX tok/s"，那个数字没有出处，别信。
#
# 数据来源：只有 OpenAI 兼容接口返回的 usage.completion_tokens + 本地墙钟时间。
# 接口不给 usage 时，本脚本直接说"测不出来"，不会拿字符数去蒙。
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

log()  { printf '[+ ] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[!!] %s\n' "$*" >&2; }
die()  { printf '[XX] %s\n' "$1" >&2; shift; local h; for h in "$@"; do printf '     %s\n' "$h" >&2; done; exit 1; }
run() {   # 只有 DRY_RUN=1 时打印命令（与 -DryRun 语义一致）；否则真正执行
  local desc="$1"; shift
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] %s\n      $ ' "$desc"
    local a; for a in "$@"; do printf "'%s' " "$a"; done; printf '\n'; return 0
  fi
  log "$desc"; local rc=0; "$@" || rc=$?
  [[ $rc -eq 0 ]] || die "命令失败 (exit $rc)：$*"
}

# ---------------------------------------------------------------- 配置
ENGINE="${ENGINE:-llamacpp}"                      # llamacpp | strata（与 profile.json 一致）
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-9931}"                              # llama.cpp 默认；strata 由 install.sh 传 8080
MODEL_ID="${MODEL_ID:-qwen4-35b-a3b}"
PROMPT="${PROMPT:-用一个词回答：天空是什么颜色？}"
MAX_TOKENS="${MAX_TOKENS:-128}"                   # 生成长度；太小则启动开销主导，测不出稳态
ROUNDS="${ROUNDS:-3}"                             # 取最好一轮（Arm SoC 抖动大，均值没意义）
TIMEOUT="${TIMEOUT:-600}"                         # 单次上限秒数。Arm 上首 token 可能很慢，别调小
DRY_RUN="${DRY_RUN:-0}"; export DRY_RUN

BASE="http://${HOST}:${PORT}"

usage() {
  cat <<'EOF'
06-bench.sh —— curl 驱动的吞吐探测（只报实测值，不报基线）。

选项:
  --rounds N       轮数（默认 3，取最好一轮）
  --max-tokens N   每次生成上限（默认 128）
  --prompt TEXT    提示词
  --dry-run        只打印命令
环境变量: ENGINE HOST PORT MODEL_ID PROMPT MAX_TOKENS ROUNDS TIMEOUT DRY_RUN
EOF
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rounds)     ROUNDS="${2:?--rounds 需要数值}"; shift 2 ;;
    --max-tokens) MAX_TOKENS="${2:?--max-tokens 需要数值}"; shift 2 ;;
    --prompt)     PROMPT="${2:?--prompt 需要文本}"; shift 2 ;;
    --dry-run)    DRY_RUN=1; export DRY_RUN; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "未知参数：$1" 'bash scripts/06-bench.sh --help' ;;
  esac
done
[[ "$ROUNDS" =~ ^[0-9]+$ ]] && [[ "$ROUNDS" -ge 1 ]] || die "ROUNDS 要是正整数，现在是 '$ROUNDS'"
[[ "$MAX_TOKENS" =~ ^[0-9]+$ ]] && [[ "$MAX_TOKENS" -ge 1 ]] || die "MAX_TOKENS 要是正整数"

# ---------------------------------------------------------------- 前置检查
preflight() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
  command -v curl >/dev/null 2>&1 || die '没有 curl。apt-get install -y curl'
  local rc=0
  curl -fsS -m 10 "${BASE}/health" >/dev/null 2>&1 || rc=$?   # -m 10：只做可达性预检，我自己的取值
  if [[ $rc -ne 0 ]]; then
    die "${BASE}/health 不通 (exit $rc)。" \
        '先跑：bash scripts/03-serve.sh，再跑 07-healthcheck.sh，最后回来跑本脚本。'
  fi
  ok "${BASE}/health 可达。"
}

# ---------------------------------------------------------------- 单轮探测
# 结果写进全局：RC / ELAPSED / COMPLETION_TOKENS / RESP
probe_once() {
  local body resp rc=0
  # 手工拼 JSON，提示词里的引号/反斜杠会破坏结构 ⇒ 只做最小转义（本脚本的提示词是自己给的）
  local esc="${PROMPT//\\/\\\\}"; esc="${esc//\"/\\\"}"
  body=$(printf '{"model":"%s","messages":[{"role":"user","content":"%s"}],"max_tokens":%s,"stream":false,"temperature":0.0}' \
          "$MODEL_ID" "$esc" "$MAX_TOKENS")   # temperature=0.0：贪心解码，保证轮与轮之间可比（PolyStrata #3354 也是贪心）
  local out
  out=$(curl -sS -m "$TIMEOUT" -w $'\n%{time_total}' \
            -H 'Content-Type: application/json' \
            -X POST "${BASE}/v1/chat/completions" \
            -d "$body" 2>&1) || rc=$?
  if [[ $rc -ne 0 ]]; then RC=$rc; ELAPSED=0; COMPLETION_TOKENS=''; RESP=''; return 0; fi
  ELAPSED="${out##*$'\n'}"                         # curl -w 的 time_total（秒，小数）
  RESP="${out%$'\n'*}"
  # 只有服务端自己报了 usage 才算数；取不到就留空，由调用方明说"测不出来"
  COMPLETION_TOKENS=$(printf '%s' "$RESP" \
      | sed -n 's/.*"completion_tokens"[[:space:]]*:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' | head -n1)
  RC=0
}

# ---------------------------------------------------------------- 主流程
main() {
  log '===== 阶段 6：吞吐探测 ====='
  log "端点 ${BASE}  引擎 ${ENGINE}  轮数 ${ROUNDS}  max_tokens ${MAX_TOKENS}"
  printf '\n'
  warn '没有公开的 Qwen4-35B-A3B tokens/s 基线（RTX Spark / 任何 Arm 设备都没有）。'
  warn 'NVIDIA 在 DGX Spark 上公布的数字属于 Qwen3.8-Flash-Next，不是 Qwen4，不能拿来对比。'
  warn '所以下面只报本机实测值，不报"应该是多少"。'
  printf '\n'

  preflight

  local best_tput='' best_toks='' best_elapsed='' r
  for (( r = 1; r <= ROUNDS; r++ )); do
    log "第 ${r}/${ROUNDS} 轮…"
    probe_once
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      printf '[DRY]   跳过（DRY_RUN）\n'
      return 0
    fi
    if [[ "$RC" -ne 0 ]]; then
      warn "  第 ${r} 轮 curl 失败 (exit ${RC})：${BASE} 可能中途挂了。"
      continue
    fi
    if [[ -z "$COMPLETION_TOKENS" ]]; then
      warn "  第 ${r} 轮：响应里没有 usage.completion_tokens，算不出 tok/s。"
      warn '  llama.cpp 的 /v1/chat/completions 会报；某些精简网关不报。'
      warn '  想看 token 数就自己 POST 一次并把完整响应贴给我，别在这个脚本里编数字。'
      continue
    fi
    if [[ "$COMPLETION_TOKENS" -eq 0 ]]; then
      warn "  第 ${r} 轮：completion_tokens=0（被 max_tokens 卡死或后端异常），丢弃这一轮。"
      continue
    fi
    # tok/s = completion_tokens / time_total；awk 做浮点（bash 只会整数）
    local tput
    tput=$(awk -v t="$COMPLETION_TOKENS" -v s="$ELAPSED" 'BEGIN { if (s+0 > 0) printf "%.1f", t/s; else printf "n/a" }')
    log "  第 ${r} 轮：${COMPLETION_TOKENS} tok / ${ELAPSED}s ≈ ${tput} tok/s"
    local better=1
    if [[ -n "$best_tput" ]]; then
      better=$(awk -v a="$tput" -v b="$best_tput" 'BEGIN { print (a+0 > b+0) ? 1 : 0 }')
    fi
    if [[ "$better" == "1" ]]; then
      best_tput="$tput"; best_toks="$COMPLETION_TOKENS"; best_elapsed="$ELAPSED"
    fi
  done

  printf '\n'
  if [[ -z "$best_tput" ]]; then
    warn '没有一轮拿到可用的 usage.completion_tokens —— 本报告没有 tok/s。'
    warn '先跑 bash scripts/07-healthcheck.sh 确认后端真的在生成，再回来。'
    exit 3                       # 退出码沿用 07 的约定：3 = 补全环节失败
  fi
  ok "最好一轮：${best_toks} tok / ${best_elapsed}s ≈ ${best_tput} tok/s"
  printf '     （只取 %s 轮里最好的一轮；Arm SoC 抖动大，别把单次结果当结论）\n' "$ROUNDS"
  if [[ "$ENGINE" == strata ]]; then
    warn 'Strata 侧：MTP 草稿命中与否会让 tok/s 差几倍，多跑几轮再看趋势。'
    warn '另外 STRATA_SM121_PERF=1 那组环境变量必须和服务进程一致，否则测的不是同一套配置。'
  else
    warn 'llama.cpp 侧：-ngl/-b/-ub 和 KV 类型都会改变结果，改参数后必须重新测。'
  fi
  warn '再强调一次：这个数没有基线可比。它只是"这台机器现在这个样子"的实测值。'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
