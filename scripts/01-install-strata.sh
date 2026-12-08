#!/usr/bin/env bash
# =============================================================================
# 01-install-strata.sh —— 安装 Strata 底座（只在 Linux/WSL2 侧存在）
#
# 为什么 Windows 侧没有这一步：install.ps1 硬性拒绝 Windows-on-ARM
# （Strata 需要 NVIDIA/AMD 显卡，且 release 里没有 windows-arm64 资产）。
# 官方 issue 的原话是 "Via WSL2, Strata already runs ARM-native on this machine"。
#
# 安装器契约（来源：files/STRATA-FACTS.md，逐条照抄，不要"改进"它）：
#   - 是 POSIX sh 脚本，`set -eu`，函数体包在 main() 里
#   - 装到 ~/.strata，符号链接 ~/.local/bin/strata
#   - 不用 sudo，不往 $HOME 以外写任何东西
#   - 环境变量旋钮只有三个：STRATA_FEED / STRATA_DATA_DIR / STRATA_BIN_DIR
#   - Arm 检测：Linux-aarch64 | Linux-arm64  ->  linux-aarch64
#   - Qwen4 用的引擎包：strata-q4-lite-0.1.77-linux-aarch64-cuda13.tar.gz（约 629MB）
#     仓库里没有 strata-engine-* 资产，别按那个前缀拼 URL
#   - linux-aarch64 的 CUDA13 包要求：driver >= 580.65 且 glibc >= 2.39（Ubuntu 24.04 / DGX OS 7）
#
# 可单独运行：bash scripts/01-install-strata.sh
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
  [[ $rc -eq 0 ]] || die "命令失败 (exit $rc)：$*" "手工重跑同一条命令看完整报错。"
}

# ---------------------------------------------------------------- 配置 / 常量
INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
SCRATCH_DIR="${INSTALL_ROOT}/tmp"     # 绝不用 /tmp；也不用 cwd（会和仓库自己的 install.sh 撞名）
DRY_RUN="${DRY_RUN:-0}"; export DRY_RUN

# TODO 现场核对：下面是按 "latest release 的固定名资产" 推出来的 URL，未在设备上验证过。
# 上游若改名，用 STRATA_INSTALLER_URL 覆盖，别改脚本。
STRATA_INSTALLER_URL="${STRATA_INSTALLER_URL:-https://github.com/Niko1221/Strata/releases/latest/download/install.sh}"
# 引擎包名来自 STRATA-FACTS.md（已验证存在，约 629MB）。这里只做信息性 HEAD 探测。
STRATA_ENGINE_ASSET="${STRATA_ENGINE_ASSET:-strata-q4-lite-0.1.77-linux-aarch64-cuda13.tar.gz}"
STRATA_FEED_URL="${STRATA_FEED:-}"          # 留空 = 用 Strata 自带的签名 feed，不要乱设
STRATA_MIN_DRIVER='580.65'                  # STRATA-FACTS.md
STRATA_MIN_GLIBC='2.39'                     # STRATA-FACTS.md
BIN_DIR="${STRATA_BIN_DIR:-$HOME/.local/bin}"
DATA_DIR="${STRATA_DATA_DIR:-$HOME/.strata}"
STRATA_BIN=''

ver_ge() {
  [[ "$1" == "$2" ]] && return 0
  local first; first="$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)"
  [[ "$first" == "$2" ]]
}
glibc_version() {
  local v; v="$(getconf GNU_LIBC_VERSION 2>/dev/null || true)"
  if [[ -z "$v" ]]; then v="$(ldd --version 2>/dev/null | head -n1 || true)"; fi
  printf '%s\n' "$v" | grep -oE '[0-9]+\.[0-9]+' | head -n1
}
has_non_ascii() { [[ -n "$(printf '%s' "$1" | tr -d '\000-\177')" ]]; }
nvidia_smi_path() {
  if command -v nvidia-smi >/dev/null 2>&1; then command -v nvidia-smi; return 0; fi
  if [[ -x /usr/lib/wsl/lib/nvidia-smi ]]; then printf '%s\n' /usr/lib/wsl/lib/nvidia-smi; return 0; fi
  return 1
}

# ---------------------------------------------------------------- 前置闸门（fail fast）
preflight() {
  local os arch; os="$(uname -s)"; arch="$(uname -m)"
  [[ "$os" == Linux ]] || die "Strata 只在 Linux 里装（当前 $os）。Windows 请用 install.ps1。"
  case "$arch" in
    aarch64|arm64) ok "架构 $arch -> Strata 包名后缀 linux-aarch64" ;;
    x86_64) warn '架构是 x86_64：这不是 RTX Spark。Strata 能装，但 05-autotune.sh 按 Spark 64GB 推的结论不适用。' ;;
    *)      die "不支持的架构 $arch（安装器的映射是 Linux-aarch64|Linux-arm64 -> linux-aarch64）" ;;
  esac

  # glibc >= 2.39：不满足就 fail fast，别让 629MB 下完才发现跑不起来
  local gl; gl="$(glibc_version || true)"
  [[ -n "$gl" ]] || die '读不到 glibc 版本（getconf / ldd 都失败），无法确认满足 >= 2.39。'
  ver_ge "$gl" "$STRATA_MIN_GLIBC" || die "glibc $gl < $STRATA_MIN_GLIBC" \
    'Strata 的 linux-aarch64 CUDA13 包要求 glibc >= 2.39（Ubuntu 24.04 / DGX OS 7）。' \
    '换 Ubuntu 24.04+ 或 DGX OS 7 再来，别想着打补丁绕过。'
  ok "glibc $gl >= $STRATA_MIN_GLIBC"

  # driver >= 580.65
  local smi drv
  if smi="$(nvidia_smi_path)"; then
    drv="$("$smi" --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
    [[ -n "$drv" ]] || die "$smi 读不到 driver_version。先把 GPU 直通/驱动弄好。"
    ver_ge "$drv" "$STRATA_MIN_DRIVER" || die "NVIDIA 驱动 $drv < $STRATA_MIN_DRIVER" \
      'linux-aarch64 CUDA13 资产要求驱动 >= 580.65（STRATA-FACTS.md）。'
    ok "NVIDIA 驱动 $drv >= $STRATA_MIN_DRIVER"
  else
    die '找不到 nvidia-smi（PATH 与 /usr/lib/wsl/lib 都没有）。' \
        '裸 Linux：装 NVIDIA 驱动；WSL2：装 Windows 侧 580.65+ 驱动并确认 /dev/dxg 存在。'
  fi

  # --data-dir 必须纯 ASCII：Strata #8132（open）PLE DirectFile error 3 / exit 1
  local k v
  for k in DATA_DIR BIN_DIR INSTALL_ROOT; do
    v="$(eval "printf '%s' \"\${$k}\"")"
    if has_non_ascii "$v"; then
      die "${k} 含非 ASCII 字符：$v" \
        'Strata 的 PLE DirectFile 打不开非 ASCII 路径（Niko1221/Strata#8132：error 3，引擎 exit 1）。' \
        '中文主目录会直接命中。对策：export STRATA_DATA_DIR=$HOME/strata-data 之类纯 ASCII 路径后重跑。'
    fi
  done
  ok 'STRATA_DATA_DIR / STRATA_BIN_DIR / INSTALL_ROOT 均为纯 ASCII。'
}

# ---------------------------------------------------------------- 安装
install_strata() {
  STRATA_BIN="${BIN_DIR}/strata"

  if [[ -x "$STRATA_BIN" ]]; then
    ok "已存在可执行的 $STRATA_BIN —— 跳过下载安装器（幂等；要重装请手工删掉 ~/.strata 与它）"
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] 安装 Strata：下载 %s 到 %s/strata-install.sh 后用 sh 执行\n' \
      "$STRATA_INSTALLER_URL" "$SCRATCH_DIR"
    printf '[DRY]   透传环境变量：STRATA_FEED=%s STRATA_DATA_DIR=%s STRATA_BIN_DIR=%s\n' \
      "${STRATA_FEED_URL:-<默认签名 feed>}" "$DATA_DIR" "$BIN_DIR"
    return 0
  fi

  mkdir -p "$SCRATCH_DIR" "$BIN_DIR"
  local pkg="${SCRATCH_DIR}/strata-install.sh"
  # --connect-timeout 15 / --max-time 120 与 install.ps1 里 curl 用的是同一组值，避免网络抖动挂死
  run '下载 Strata 安装器' curl -fsSL --connect-timeout 15 --max-time 120 \
      "$STRATA_INSTALLER_URL" -o "$pkg"
  [[ -s "$pkg" ]] || die "下载到的安装器是空文件：$pkg" "确认 $STRATA_INSTALLER_URL 还存在（用 STRATA_INSTALLER_URL 覆盖）。"

  # 安装器自身是 POSIX sh + set -eu + main()。用 sh 起，绕开 bash/zsh 差异，也尊重上游的 shebang 意图。
  # 全程无 sudo —— 它只写 $HOME。
  local env_args=()
  if [[ -n "$STRATA_FEED_URL" ]]; then env_args+=("STRATA_FEED=$STRATA_FEED_URL"); fi
  env_args+=("STRATA_DATA_DIR=$DATA_DIR" "STRATA_BIN_DIR=$BIN_DIR")
  run '执行 Strata 安装器（只写 $HOME，不用 sudo）' \
      env "${env_args[@]}" sh "$pkg"

  [[ -x "$STRATA_BIN" ]] || die "安装器退出码 0，但 $STRATA_BIN 不存在/不可执行。" \
    'Strata 有"退出码 0 但其实只做了下载"的坑（见 03-serve.sh 的 EXIT-CODE TRAP），' \
    '安装阶段同理：只信"文件真的在、真的可执行"，不信 exit code。' \
    "手工看：ls -l ${BIN_DIR} ；head -40 ${pkg}"
  ok "Strata 已安装：$STRATA_BIN"

  case ":$PATH:" in
    *":$BIN_DIR:"*) : ;;
    *) warn "$BIN_DIR 不在 PATH 里。加一句：export PATH=\"\$HOME/.local/bin:\$PATH\"（写进 ~/.bashrc）" ;;
  esac
}

# ---------------------------------------------------------------- 信息性探测（warn-only）
probe_feed() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] HEAD 探测引擎包 %s\n' "$STRATA_ENGINE_ASSET"; return 0; fi
  if ! command -v curl >/dev/null 2>&1; then warn '没有 curl，跳过引擎包探测。'; return 0; fi
  local url code
  # 引擎包由 strata launch 自己从签名 feed 拉；这里只是提前告诉你"这个包现在下得到吗"。
  # 失败不阻断流程：feed URL 是 Strata 内部细节，脚本不该依赖它。
  url="https://github.com/Niko1221/Strata/releases/download/v0.1.77/${STRATA_ENGINE_ASSET}"
  code="$(curl -sSIL --connect-timeout 10 --max-time 30 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || printf '000')"
  if [[ "$code" == 200 ]]; then
    ok "引擎包可达（HTTP 200）：${STRATA_ENGINE_ASSET}（约 629MB，STRATA-FACTS.md）"
  else
    warn "引擎包 HEAD 探测得到 HTTP $code ：$url"
    warn '  这只说明"我猜的这个 tag 路径不对"，不代表 Strata 装坏了 —— launch 会自己从签名 feed 解析。'
    warn '  真正的判定在 03-serve.sh：/health 里出现 "loaded": true 才算成功。'
  fi
}

usage() {
  cat <<'EOF'
01-install-strata.sh —— 安装 Strata 底座（Linux/WSL2 专用）。

环境变量:
  STRATA_INSTALLER_URL  安装器 URL（默认 latest release 的 install.sh；TODO 现场核对）
  STRATA_FEED           透传给上游安装器的 feed 覆盖（留空 = 用签名 feed，建议别设）
  STRATA_DATA_DIR       Strata 数据目录（默认 ~/.strata，必须纯 ASCII）
  STRATA_BIN_DIR        strata 可执行文件目录（默认 ~/.local/bin）
  INSTALL_ROOT          工作/临时目录根（默认 ~/.local/share/qwen4-rtx-spark）
  DRY_RUN=1             只打印命令
EOF
}

main() {
  case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    '') : ;;
    *) die "未知参数：$1（--help 看用法）" ;;
  esac
  log '===== 阶段 1：Strata 底座 ====='
  preflight
  install_strata
  probe_feed
  ok 'Strata 底座就绪。'
  warn '注意：本脚本不验证模型是否真的载入了。Strata 的 launch 可能只下载就 exit 0，'
  warn '  成功与否只在 03-serve.sh 里以 GET /health 的 "loaded": true 判定。'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
