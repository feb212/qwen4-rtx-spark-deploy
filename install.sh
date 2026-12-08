#!/usr/bin/env bash
# =============================================================================
# install.sh —— Qwen4-35B-A3B on RTX Spark 64GB 一键安装（Linux / WSL2 侧主入口）
#               本文件是 install.ps1 的 Bash 镜像，阶段顺序、参数名、profile.json
#               的键集合都与它一一对应。改语义请两边一起改。
#
# 为什么 Linux 侧还要再来一套：
#   1) Strata **只有 Linux 路径**。install.ps1 硬性拒绝 Windows-on-ARM
#      （"Strata needs an NVIDIA or AMD graphics card and has no engine for ARM
#        processors"），release 里根本没有 windows-arm64 资产（Strata #4579/#7395 open）。
#      官方 issue 原文确认 "Via WSL2, Strata already runs ARM-native on this machine"。
#   2) DeepSeek Harness 仓库里没有任何 win-arm64 目标
#      （python/sdk-runtime/platforms.json 只有 linux-x64/arm64、macos、win-x64）
#      ⇒ dsh 的正路也是 WSL2。
#   3) LoRA 微调在 Windows on Arm 上装不出 CUDA 后端的 PyTorch（pytorch#190448 open）。
#
# 用法:
#   bash install.sh                        # 完整安装（prep->engine->model->serve->dsh）
#   bash install.sh --stage serve          # 只跑到"能起服务"
#   bash install.sh --dry-run              # 只打印将要做什么
#   bash install.sh --engine strata        # 强制 Strata 底座（默认 llama.cpp，见下）
#   bash install.sh --gpu-budget-gb 34     # 手动钉 GPU 预算
#   DRY_RUN=1 bash install.sh              # 环境变量形式同样有效
#
# 底座默认值说明：与 lib/Engine.ps1 一致 —— 检测到 strata 就用 strata，
# 否则用 NVIDIA 官方验证过的 llama.cpp（pin b11901，最低 b11370）。
# 默认端口也不同：llama.cpp 9931（install.ps1 同值），Strata **8080**
# （Strata 服务端默认 http://127.0.0.1:8080，**不是** 9931）。
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- 日志助手
# 每个脚本各自带一份这五个函数（不抽公共 lib 文件），这样单个脚本能独立运行、
# 也不会因为缺一个 source 就整条链崩掉。与 install.ps1 的 Log/Ok/Warn/Die/Run 同语义。
log()  { printf '[+ ] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[!!] %s\n' "$*" >&2; }
die()  { printf '[XX] %s\n' "$1" >&2; shift; local h; for h in "$@"; do printf '     %s\n' "$h" >&2; done; exit 1; }
run() {
  local desc="$1"; shift
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] %s\n' "$desc"
    printf '      $ '
    local a
    for a in "$@"; do printf "'%s' " "$a"; done
    printf '\n'
    return 0
  fi
  log "$desc"
  local rc=0
  "$@" || rc=$?
  if [[ $rc -ne 0 ]]; then die "命令失败 (exit $rc)：$*" "同一份命令手工重跑一遍可以看到完整报错。"; fi
}

# ---------------------------------------------------------------- 参数（对齐 install.ps1 的 param）
STAGE="${STAGE:-all}"
PROFILE="${PROFILE:-auto}"
MODEL_REPO="${MODEL_REPO:-unsloth/Qwen4-35B-A3B-GGUF}"
INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
MODEL_DIR="${MODEL_DIR:-}"
PORT="${PORT:-}"
BIND_HOST="${BIND_HOST:-127.0.0.1}"
GPU_BUDGET_GB="${GPU_BUDGET_GB:-}"
ENGINE="${ENGINE:-auto}"
KV_DTYPE="${KV_DTYPE:-fp8}"
ALLOW_NON_SPARK="${ALLOW_NON_SPARK:-0}"
SKIP_FINETUNE="${SKIP_FINETUNE:-1}"     # 微调只在 Linux 侧、且要单独确认，默认不进主链路
DRY_RUN="${DRY_RUN:-0}"
THINKING="${THINKING:-thinking}"

usage() {
  cat <<'EOF'
Qwen4-35B-A3B on RTX Spark 64GB —— Linux/WSL2 侧一键安装（install.ps1 的 Bash 镜像）。

选项:
  --stage NAME         prep | engine | model | serve | dsh | autotune | bench | health | all
  --profile MODE       auto | safe | balanced | max-ctx        (档位口径)
  --engine NAME        auto | strata | llamacpp               (auto=检测到 strata 就用它)
  --model-repo REPO    HuggingFace 仓库 (默认 unsloth/Qwen4-35B-A3B-GGUF)
  --model-dir DIR      模型目录 (默认 $INSTALL_ROOT/models)
  --install-root DIR   安装根 (默认 ~/.local/share/qwen4-rtx-spark)
  --port N             服务端口 (默认 llamacpp=9931 / strata=8080)
  --host ADDR          监听地址 (默认 127.0.0.1)
  --gpu-budget-gb N    手动钉 GPU 预算（WSL2 的 nvidia-smi 不可信时用）
  --kv TYPE            fp8 | int8 | k8v4 | q4_0               (默认 fp8；禁用 NVFP4 KV)
  --no-thinking        起服务时用 non-thinking 采样口径
  --allow-non-spark    忽略 prep 阶段的阻塞项（先读懂每条再决定）
  --dry-run            只打印将要做什么
  -h|--help            本帮助

环境变量与上面同名大写等价：STAGE / PROFILE / ENGINE / MODEL_REPO / INSTALL_ROOT /
MODEL_DIR / PORT / BIND_HOST / GPU_BUDGET_GB / KV_DTYPE / ALLOW_NON_SPARK / DRY_RUN。
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stage)          STAGE="${2:-}"; shift 2 ;;
    --stage=*)        STAGE="${1#*=}"; shift ;;
    --profile)        PROFILE="${2:-}"; shift 2 ;;
    --profile=*)      PROFILE="${1#*=}"; shift ;;
    --engine)         ENGINE="${2:-}"; shift 2 ;;
    --engine=*)       ENGINE="${1#*=}"; shift ;;
    --model-repo)     MODEL_REPO="${2:-}"; shift 2 ;;
    --model-repo=*)   MODEL_REPO="${1#*=}"; shift ;;
    --model-dir)      MODEL_DIR="${2:-}"; shift 2 ;;
    --model-dir=*)    MODEL_DIR="${1#*=}"; shift ;;
    --install-root)   INSTALL_ROOT="${2:-}"; shift 2 ;;
    --install-root=*) INSTALL_ROOT="${1#*=}"; shift ;;
    --port)           PORT="${2:-}"; shift 2 ;;
    --port=*)         PORT="${1#*=}"; shift ;;
    --host)           BIND_HOST="${2:-}"; shift 2 ;;
    --host=*)         BIND_HOST="${1#*=}"; shift ;;
    --gpu-budget-gb)  GPU_BUDGET_GB="${2:-}"; shift 2 ;;
    --gpu-budget-gb=*) GPU_BUDGET_GB="${1#*=}"; shift ;;
    --kv)             KV_DTYPE="${2:-}"; shift 2 ;;
    --kv=*)           KV_DTYPE="${1#*=}"; shift ;;
    --no-thinking)    THINKING='no-thinking'; shift ;;
    --allow-non-spark) ALLOW_NON_SPARK=1; shift ;;
    --dry-run)        DRY_RUN=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "未知参数: $1" "bash install.sh --help" ;;
  esac
done

# ---------------------------------------------------------------- 引导 / 前置
# 只在 Linux 里跑。git-bash / MSYS 下跑这套只会得到一堆假报错。
if [[ "$(uname -s)" != "Linux" ]]; then
  die "本脚本只在 Linux / WSL2 内运行（当前 uname -s = $(uname -s)）。" \
      "Windows 侧请用：pwsh -File install.ps1" \
      "WSL2 里请先进：wsl -d Ubuntu-24.04 -- bash install.sh"
fi
[[ "$(id -u)" != "0" ]] || warn "正在以 root 运行：Strata/dsh 都设计成只写 \$HOME，用 root 会把文件装到 /root 下，之后普通用户用不到。"

# Strata #8132 (open)：PLE DirectFile 打不开含非 ASCII 字符的路径（error 3，引擎 exit 1）。
# 对中文部署是真实风险（用户名含中文就会中）。这里提前把 INSTALL_ROOT 挡住。
assert_ascii_path() {
  local label="$1" p="$2"
  # 用 tr 判非 ASCII：bash 的正则里没有 [[:ascii:]] 这个字符类（会直接报 invalid regular expression），
  # 所以只能按字节删掉 0x00-0x7F，剩下东西就说明含非 ASCII。与 00/01/02 里的写法保持一致。
  if [[ -n "$(printf '%s' "$p" | tr -d '\000-\177')" ]]; then
    die "${label} 含非 ASCII 字符：$p" \
        "Strata 的 PLE DirectFile 打不开非 ASCII 路径（Niko1221/Strata#8132：error 3，引擎 exit 1）。" \
        "对策：用一个纯 ASCII 的目录，例如 export ${label}/INSTALL_ROOT=\$HOME/qws 然后重跑。"
  fi
}
assert_ascii_path 'INSTALL_ROOT' "$INSTALL_ROOT"
assert_ascii_path 'HOME' "$HOME"
if [[ -n "$MODEL_DIR" ]]; then assert_ascii_path 'MODEL_DIR' "$MODEL_DIR"; fi

case "$STAGE" in
  prep|engine|model|serve|dsh|autotune|bench|health|all) : ;;
  *) die "--stage 只能是 prep|engine|model|serve|dsh|autotune|bench|health|all，收到 '$STAGE'" ;;
esac
case "$PROFILE" in
  auto|safe|balanced|max-ctx) : ;;
  *) die "--profile 只能是 auto|safe|balanced|max-ctx，收到 '$PROFILE'" ;;
esac
case "$ENGINE" in
  auto|strata|llamacpp) : ;;
  *) die "--engine 只能是 auto|strata|llamacpp，收到 '$ENGINE'" ;;
esac

[[ -n "$MODEL_DIR" ]] || MODEL_DIR="${INSTALL_ROOT}/models"
if [[ "$DRY_RUN" != "1" ]]; then
  mkdir -p "$INSTALL_ROOT" "$MODEL_DIR" "${INSTALL_ROOT}/logs" "${INSTALL_ROOT}/tmp"
fi
STATE_FILE="${INSTALL_ROOT}/profile.json"

# ---------------------------------------------------------------- profile.json 状态
# 与 install.ps1 的 Save-State/Get-State 同一角色：脚本之间不共享变量，只共享这个文件。
# 没有 jq 可用（Ubuntu 裸机不保证有），所以写入端用 printf 一行一键，读取端用 sed。
state_write() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] 写 %s\n' "$STATE_FILE"; return 0; fi
  local f="$STATE_FILE"
  {
    printf '{\n'
    printf '  "engine": "%s",\n'            "$ENGINE_RESOLVED"
    printf '  "enginePath": "%s",\n'        "${ENGINE_PATH:-}"
    printf '  "quant": "%s",\n'             "$QWSP_QUANT"
    printf '  "ctx": %s,\n'                 "$QWSP_CTX"
    printf '  "mtp": %s,\n'                 "$QWSP_MTP"
    printf '  "port": %s,\n'                "$PORT"
    printf '  "host": "%s",\n'              "$BIND_HOST"
    printf '  "modelRepo": "%s",\n'         "$MODEL_REPO"
    printf '  "modelDir": "%s",\n'          "$MODEL_DIR"
    printf '  "installRoot": "%s",\n'       "$INSTALL_ROOT"
    printf '  "engramMode": "%s",\n'        "$QWSP_ENGRAM_MODE"
    printf '  "engramQuant": "%s",\n'       "$QWSP_ENGRAM_QUANT"
    printf '  "kvDtype": "%s",\n'           "$QWSP_KV_DTYPE"
    printf '  "gpuBudgetGb": %s,\n'         "$QWS_BUDGET_GB_STR"
    printf '  "budgetSource": "%s",\n'      "$QWS_BUDGET_SRC"
    printf '  "batch": %s,\n'               "$QWSP_BATCH"
    printf '  "ubatch": %s,\n'              "$QWSP_UBATCH"
    printf '  "parallel": %s,\n'            "$QWSP_PARALLEL"
    printf '  "ngl": %s,\n'                 "$QWSP_NGL"
    printf '  "profileMode": "%s",\n'       "$QWSP_MODE"
    printf '  "thinking": "%s",\n'          "$THINKING"
    printf '  "generatedBy": "install.sh",\n'
    printf '  "generatedAt": "%s"\n'        "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '}\n'
  } > "$f"
}

# ---------------------------------------------------------------- 复用 05 的档位表
# 与 install.ps1 dot-source lib/Hardware.ps1 完全同一套做法：档位真值只有一份。
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/scripts/05-autotune.sh"

# =====================================================================
log "阶段 0/4：硬件探测 + 档位推导"
# =====================================================================
# GPU_BUDGET_GB 是 05 里 qws_probe_budget 直接读的全局，这里不转名直接透传
qws_probe_budget
qws_derive_profile
QWS_BUDGET_GB_STR="$(qws_fmt_gb "$QWS_BUDGET_TENTHS")"

# 底座解析（对齐 lib/Engine.ps1 的 Install-QwsEngine：检测到 strata 就用，否则 llama.cpp）
ENGINE_RESOLVED="$ENGINE"
if [[ "$ENGINE" == auto ]]; then
  if command -v strata >/dev/null 2>&1; then
    ENGINE_RESOLVED=strata
  else
    ENGINE_RESOLVED=llamacpp
    warn '未检测到 Strata，使用 NVIDIA 官方验证过的 llama.cpp CUDA-Arm64 构建作为底座。'
    warn 'Strata 在 RTX Spark 的 WSL 下有已知的 prefill OOM（Niko1221/Strata#8663：'
    warn '  UD-Q8_K_XL@256K 被加载进 Shared GPU memory，~96s 时 "prefill: the token id buffer (out of memory)"），'
    warn '  所以 Strata 路线必须从小档 + 短 ctx 起步，别直接上 Q8/256K。'
  fi
fi
# 端口默认值按底座分：Strata 服务端（Python，terminal/serve/server.py）默认 127.0.0.1:8080；
# llama.cpp 这一路沿用 install.ps1 的 9931。
if [[ -z "$PORT" ]]; then
  if [[ "$ENGINE_RESOLVED" == strata ]]; then PORT=8080; else PORT=9931; fi
fi
if [[ "$ENGINE_RESOLVED" == strata ]]; then ENGINE_PATH="$(command -v strata || true)"; else ENGINE_PATH="${INSTALL_ROOT}/engine"; fi

log "推导档位：${QWSP_MODE} / ${QWSP_QUANT} / ctx=${QWSP_CTX} / MTP=${QWSP_MTP} / engram=${QWSP_ENGRAM_MODE}(${QWSP_ENGRAM_QUANT}) / KV=${QWSP_KV_DTYPE}  [预算 ${QWS_BUDGET_GB_STR}GB, 来源 ${QWS_BUDGET_SRC}]"
log "底座：${ENGINE_RESOLVED}   端点：http://${BIND_HOST}:${PORT}/v1"
state_write
if [[ "$DRY_RUN" != "1" ]]; then ok "档位已写入 $STATE_FILE"; fi

script() {   # 调用同目录的阶段脚本，把上下文用环境变量传过去（与 .ps1 传参等价）
  local f="$1"; shift
  local rc=0
  STAGE="$STAGE" PROFILE="$PROFILE" ENGINE="$ENGINE_RESOLVED" \
  MODEL_REPO="$MODEL_REPO" INSTALL_ROOT="$INSTALL_ROOT" MODEL_DIR="$MODEL_DIR" \
  PORT="$PORT" BIND_HOST="$BIND_HOST" GPU_BUDGET_GB="$GPU_BUDGET_GB" KV_DTYPE="$KV_DTYPE" \
  ALLOW_NON_SPARK="$ALLOW_NON_SPARK" DRY_RUN="$DRY_RUN" THINKING="$THINKING" \
  QWSP_QUANT="$QWSP_QUANT" QWSP_CTX="$QWSP_CTX" QWSP_MTP="$QWSP_MTP" \
  QWSP_KV_DTYPE="$QWSP_KV_DTYPE" QWSP_BATCH="$QWSP_BATCH" QWSP_UBATCH="$QWSP_UBATCH" \
  QWSP_PARALLEL="$QWSP_PARALLEL" QWSP_NGL="$QWSP_NGL" \
    bash "${SCRIPT_DIR}/scripts/$f" "$@" || rc=$?
  if [[ $rc -ne 0 ]]; then die "阶段脚本 scripts/$f 失败 (exit $rc)。"; fi
}

case "$STAGE" in
  autotune) script 05-autotune.sh; exit 0 ;;
  bench)    script 06-bench.sh;    exit 0 ;;
  health)   script 07-healthcheck.sh; exit 0 ;;
esac

# =====================================================================
log "阶段 0/4（续）：Linux/WSL2 前置体检"
# =====================================================================
script 00-prep-wsl.sh
if [[ "$STAGE" == prep ]]; then ok 'prep 阶段完成。'; exit 0; fi

# =====================================================================
log "阶段 1/4：安装底座引擎（${ENGINE_RESOLVED}）"
# =====================================================================
if [[ "$ENGINE_RESOLVED" == strata ]]; then
  script 01-install-strata.sh
else
  # llama.cpp 的下载与校验都在 03-serve.sh 里（同一个 ensure 函数，起服务前也会被调用），
  # 这里只是让 --stage engine 能单独把二进制拉下来。
  script 03-serve.sh --ensure-engine-only
fi
if [[ "$STAGE" == engine ]]; then ok 'engine 阶段完成。'; exit 0; fi

# =====================================================================
log "阶段 2/4：下载模型"
# =====================================================================
if [[ "$ENGINE_RESOLVED" == strata ]]; then
  log "Strata 路线：模型由 strata launch 自己从签名 feed 下载，本阶段只做磁盘/ASCII 校验。"
  script 02-download-model.sh --strata-mode
else
  script 02-download-model.sh
fi
ok "模型就绪：$MODEL_DIR"
if [[ "$STAGE" == model ]]; then ok 'model 阶段完成。'; exit 0; fi

# =====================================================================
log "阶段 3/4：启动推理服务"
# =====================================================================
script 03-serve.sh
if [[ "$STAGE" == serve ]]; then
  ok "服务已在 http://${BIND_HOST}:${PORT}/v1 就绪。下一步：bash install.sh --stage dsh"
  exit 0
fi

# =====================================================================
log "阶段 4/4：安装 DeepSeek Harness 并接入本地端点"
# =====================================================================
script 04-install-dsh.sh
ok 'DeepSeek Harness 已接入本地端点。'

printf '\n'
ok '全部完成。'
cat <<EOF

  推理端点     http://${BIND_HOST}:${PORT}/v1        (OpenAI 兼容)
  健康检查     bash scripts/07-healthcheck.sh
  基准测试     bash scripts/06-bench.sh
  重算档位     bash scripts/05-autotune.sh
  DSH 单次任务 dsh --profile headless '你好'
  DSH Web      dsh --profile web --dump-config   然后按需起 web UI

  实测吞吐请先跑 06-bench.sh。**任何 tok/s 预期都不要引用**：
  没有任何公开的 Qwen4-35B-A3B 在 Spark / Arm 设备上的吞吐数字（见 docs/UNVERIFIED.md）。
  LoRA 微调是另一件事，训练必须在 Linux 侧，且默认不在本链路里。
EOF
