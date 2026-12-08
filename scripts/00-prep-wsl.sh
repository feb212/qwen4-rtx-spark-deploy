#!/usr/bin/env bash
# =============================================================================
# 00-prep-wsl.sh —— Linux / WSL2 前置体检（install.ps1 里 00-prep 阶段的 Linux 镜像）
#
# 职责：把"装到一半才发现环境不对"的所有情况提前挡死。
# 只有这个脚本和 04-install-dsh.sh 会碰 apt/sudo —— 模型下载链路里绝不出现 sudo。
#
# 可单独运行：  bash scripts/00-prep-wsl.sh
# 被 install.sh 调用时，上下文通过环境变量传入（STAGE/ENGINE/INSTALL_ROOT/DRY_RUN...）
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------- 日志助手（每脚本一份）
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

# ---------------------------------------------------------------- 常量（每条都标了来源）
STRATA_MIN_DRIVER='580.65'   # Strata linux-aarch64 CUDA13 资产要求（STRATA-FACTS.md：driver >= 580.65）
STRATA_MIN_GLIBC='2.39'      # 同上：glibc >= 2.39，等价 Ubuntu 24.04 / DGX OS 7
MIN_RAM_GB=60                # 64GB SKU 的可用下限（低于 60GB 说明不是目标机器或已被占）
# 120GB = 22.0(UD-Q4_K_XL 权重, lib/Hardware.ps1 档位表) + 11.52(engram IQ4_NL, 同表)
#         + 0.62(Strata q4-lite 引擎包 ~629MB, STRATA-FACTS.md) + 下载缓存约一份副本
#         + llama.cpp 引擎 ~1GB + 日志/余量。是我算出来的推导值，不是厂商公布值。
MIN_DISK_GB=120
REQUIRED_PKGS=(curl ca-certificates python3-pip git xz-utils tar)  # apt 包，只在下面 apt 段落用

INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
ENGINE="${ENGINE:-auto}"
ALLOW_NON_SPARK="${ALLOW_NON_SPARK:-0}"
DRY_RUN="${DRY_RUN:-0}"
export DRY_RUN

BLOCKERS=()   # 阻塞项；ALLOW_NON_SPARK=1 才允许带着它们继续

# ---------------------------------------------------------------- 小工具
ver_ge() {  # ver_ge A B  => A >= B（按版本号语义比较）
  [[ "$1" == "$2" ]] && return 0
  local first
  first="$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)"
  [[ "$first" == "$2" ]]
}
has_non_ascii() {  # 含非 ASCII 字符则返回 0
  [[ -n "$(printf '%s' "$1" | tr -d '\000-\177')" ]]
}
glibc_version() {
  local v
  v="$(getconf GNU_LIBC_VERSION 2>/dev/null || true)"
  if [[ -z "$v" ]]; then v="$(ldd --version 2>/dev/null | head -n1 || true)"; fi
  printf '%s\n' "$v" | grep -oE '[0-9]+\.[0-9]+' | head -n1
}
nvidia_smi_path() {
  # WSL2 里 nvidia-smi 由 /usr/lib/wsl/lib 提供，不在默认 PATH 上也算正常
  if command -v nvidia-smi >/dev/null 2>&1; then command -v nvidia-smi; return 0; fi
  if [[ -x /usr/lib/wsl/lib/nvidia-smi ]]; then printf '%s\n' /usr/lib/wsl/lib/nvidia-smi; return 0; fi
  return 1
}

# ---------------------------------------------------------------- 主流程
main() {
  log '===== 阶段 0：Linux / WSL2 前置体检 ====='

  # ---- 1. 操作系统 / 架构 -----------------------------------------------
  local os arch; os="$(uname -s)"; arch="$(uname -m)"
  [[ "$os" == Linux ]] || die "不是 Linux（uname -s = $os）" \
    "Windows 侧请用 install.ps1；Strata 没有 windows-arm64 资产，Windows-on-ARM 装不了。"
  if [[ "$arch" == aarch64 || "$arch" == arm64 ]]; then
    ok "CPU 架构 $arch（RTX Spark 的 Grace 是 Arm64）"
  else
    BLOCKERS+=("CPU 架构是 $arch，不是 aarch64 —— 这台机器不是 RTX Spark，Strata 的引擎包只有 linux-aarch64")
  fi

  # ---- 2. WSL2 判定与专属注意事项 ---------------------------------------
  if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
    warn '检测到 WSL2。WSL 下的 Strata/llama.cpp 有两个已知坑，现场必须自己复现确认：'
    warn '  1) Niko1221/Strata#8663：WSL 下模型被加载进 "Shared GPU memory"，'
    warn '     UD-Q8_K_XL@256K 在约 96s 时 "prefill: the token id buffer (out of memory)"。'
    warn '     ⇒ 小档 + 短 ctx 起步，别直接上 Q8/256K。'
    warn '  2) ggml-org/llama.cpp#31670：WSL2 的 nvidia-smi 把空闲显存报错值，'
    warn '     ⇒ 下面读到的显存数字只当参考，真要钉预算用 --gpu-budget-gb。'
  else
    log '本机是裸 Linux（非 WSL2）。'
  fi

  # ---- 3. 发行版 / glibc ------------------------------------------------
  local pretty='未知'
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    pretty="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-未知}")"
  fi
  log "发行版：$pretty"
  local gl; gl="$(glibc_version || true)"
  if [[ -z "$gl" ]]; then
    BLOCKERS+=('读不到 glibc 版本（getconf GNU_LIBC_VERSION 与 ldd --version 都失败）')
  elif ver_ge "$gl" "$STRATA_MIN_GLIBC"; then
    ok "glibc $gl >= $STRATA_MIN_GLIBC（Ubuntu 24.04 / DGX OS 7 这一档）"
  else
    BLOCKERS+=("glibc $gl < $STRATA_MIN_GLIBC —— Strata 的 linux-aarch64 CUDA13 包跑不起来，换 Ubuntu 24.04+")
  fi

  # ---- 4. NVIDIA 驱动 / GPU ---------------------------------------------
  local smi drv
  if smi="$(nvidia_smi_path)"; then
    drv="$("$smi" --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
    if [[ -z "$drv" ]]; then
      BLOCKERS+=("$smi 能跑但读不到 driver_version（WSL 的 GPU 直通没配好？检查 /dev/dxg 与 NVIDIA 驱动）")
    elif ver_ge "$drv" "$STRATA_MIN_DRIVER"; then
      ok "NVIDIA 驱动 $drv >= $STRATA_MIN_DRIVER"
    else
      BLOCKERS+=("NVIDIA 驱动 $drv < $STRATA_MIN_DRIVER —— linux-aarch64 CUDA13 资产要求 580.65 以上，先升驱动")
    fi
    local gpu; gpu="$("$smi" --query-gpu=name,memory.total --format=csv,noheader 2>/dev/null | head -n1 || true)"
    if [[ -n "$gpu" ]]; then
      warn "GPU：$gpu  ←（WSL2 下 memory.total/free 都不可信，llama.cpp#31670，只当参考）"
    fi
  else
    BLOCKERS+=('找不到 nvidia-smi（PATH 和 /usr/lib/wsl/lib 都没有）—— 没有 GPU 就别装 CUDA 底座')
  fi

  # ---- 5. 内存 / 磁盘 ---------------------------------------------------
  local ram_kb ram_gb
  ram_kb="$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || true)"
  if [[ -z "$ram_kb" ]]; then
    BLOCKERS+=('读不到 /proc/meminfo 的 MemTotal，无法判断内存')
  else
    ram_gb=$(( ram_kb / 1048576 ))
    if (( ram_gb >= MIN_RAM_GB )); then ok "总内存 ${ram_gb}GB >= ${MIN_RAM_GB}GB"
    else BLOCKERS+=("总内存 ${ram_gb}GB < ${MIN_RAM_GB}GB —— 不是 64GB SKU，档位表要另算"); fi
  fi
  local free_gb
  free_gb="$(df -BG --output=avail "$INSTALL_ROOT" 2>/dev/null | tail -n1 | tr -dc '0-9' || true)"
  [[ -n "$free_gb" ]] || free_gb="$(df -P "$INSTALL_ROOT" | tail -n1 | awk '{printf "%d", $4/1048576}')"
  if (( free_gb >= MIN_DISK_GB )); then ok "可用磁盘 ${free_gb}GB >= ${MIN_DISK_GB}GB"
  else BLOCKERS+=("$INSTALL_ROOT 可用磁盘 ${free_gb}GB < ${MIN_DISK_GB}GB（推导值，见文件头注释：权重+engram+引擎+缓存）"); fi

  # ---- 6. ASCII 路径（Strata #8132）------------------------------------
  # Strata 的 PLE DirectFile 打不开含非 ASCII 字符的路径：error 3，引擎 exit 1（open issue #8132）。
  # 中文用户名 / 中文主目录会直接命中这一条，必须在下载之前就拦。
  local p
  for p in "HOME=$HOME" "INSTALL_ROOT=$INSTALL_ROOT" "STRATA_DATA_DIR=${STRATA_DATA_DIR:-$HOME/.strata}"; do
    if has_non_ascii "${p#*=}"; then
      BLOCKERS+=("${p%%=*} 含非 ASCII 字符（${p#*=}）—— Strata PLE DirectFile 会以 error 3 / exit 1 失败（Niko1221/Strata#8132）。请改用纯 ASCII 目录")
    fi
  done

  # ---- 7. apt 依赖（整个套件里唯一两处 sudo 之一）----------------------
  local missing=() pkg
  for pkg in "${REQUIRED_PKGS[@]}"; do
    dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
  done
  if (( ${#missing[@]} > 0 )); then
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
      run "安装 apt 依赖：${missing[*]}" apt-get install -y --no-install-recommends "${missing[@]}"
    elif command -v sudo >/dev/null 2>&1; then
      run "安装 apt 依赖：${missing[*]}" sudo apt-get install -y --no-install-recommends "${missing[@]}"
    else
      BLOCKERS+=("缺 apt 包 ${missing[*]} 且没有 sudo —— 先手工装：apt-get install -y ${missing[*]}")
    fi
  else
    ok 'apt 依赖齐备：'"${REQUIRED_PKGS[*]}"
  fi

  # ---- 8. Strata 路线的额外提示 ----------------------------------------
  if [[ "$ENGINE" == strata ]]; then
    warn 'Strata 安装器只写 $HOME（装到 ~/.strata，符号链接 ~/.local/bin/strata），**不需要也不该用 sudo**。'
    warn 'Strata 的 Qwen4 引擎包是 strata-q4-lite-0.1.77-linux-aarch64-cuda13.tar.gz（约 629MB）；'
    warn '  仓库里**没有** strata-engine-* 这种资产，别按别的名字猜 URL。'
  fi

  # ---- 9. 汇总 ----------------------------------------------------------
  if (( ${#BLOCKERS[@]} > 0 )); then
    warn "共 ${#BLOCKERS[@]} 条阻塞项："
    local b; for b in "${BLOCKERS[@]}"; do printf '     - %s\n' "$b" >&2; done
    if [[ "$ALLOW_NON_SPARK" == "1" ]]; then
      warn 'ALLOW_NON_SPARK=1 已设置：忽略以上阻塞项继续。出了问题别回来查脚本，先查这几条。'
    else
      die '环境体检未通过。' \
          '逐条解决后重跑（本脚本幂等，重复跑安全）。' \
          '确实要在非 Spark 设备上硬跑：ALLOW_NON_SPARK=1 bash scripts/00-prep-wsl.sh'
    fi
  else
    ok '环境体检通过。'
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
