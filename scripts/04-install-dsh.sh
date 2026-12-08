#!/usr/bin/env bash
# =============================================================================
# 04-install-dsh.sh —— 安装 DeepSeek Harness 并接入本地端点（lib/Dsh.ps1 的 Bash 镜像）
#
# 为什么 dsh 必须装在 WSL2/Linux arm64（lib/Dsh.ps1 文件头的一手核查）：
#   * CLI 的 npm 包是纯 JS，但整个 deepseek-ai/deepseek-harness 仓库
#     **没有任何 win-arm64 目标**（python/sdk-runtime/platforms.json 只有
#     linux-x64/arm64、macos arm64/x64、win-x64）；Desktop 的 README 承认
#     Windows 在 arm64 主机上仍固定用 x64，load_workspace_dependencies 可能拒绝该负载。
#   * 所以 Windows 侧（lib/Dsh.ps1）只写配置，主体安装在这里。
#
# 关键事实：
#   仓库 deepseek-ai/deepseek-harness，tag dsh-v0.2.3-alpha.4，**没有 release 资产**。
#   前置：Node '^24.22.3 || >=26.13.1'，pnpm 11.28.5（packageManager 钉死）。
#   profile 只有六个：web(默认 UI 127.0.0.1:3080)/headless/acp/sdk/sdk-minimal/base(不可启动)。
#   **没有 dsh tui，也没有 doctor/models/ask/config 子命令** —— 最接近的是 --dump-config。
#   沙箱缺 bubblewrap 会 fail closed 报 SANDBOX_UNAVAILABLE ⇒ 必须 apt 装 bubblewrap。
#   $DSH_HOME 默认 ~/.dsh；配置在 $DSH_HOME/profiles/<name>/cordis.patch.yml；
#   $DSH_HOME/cordis.patch.yml（home 层）**优先级高于** profile 层。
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

# ---------------------------------------------------------------- 配置 / 常量
DSH_HOME="${DSH_HOME:-$HOME/.dsh}"
INSTALL_ROOT="${INSTALL_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/qwen4-rtx-spark}"
PORT="${PORT:-9931}"                              # 与 install.sh 的端点保持一致
CTX="${QWSP_CTX:-65536}"                          # lib/Dsh.ps1 的 ContextWindow 默认 65536
MAX_TOKENS="${MAX_TOKENS:-32768}"                 # lib/Dsh.ps1 的 MaxTokens 默认 32768
MODEL_ID="${MODEL_ID:-qwen4-35b-a3b}"             # lib/Dsh.ps1 的 ModelId 默认值
MODEL_NAME="${MODEL_NAME:-Qwen4 35B A3B}"
KEEP_TELEMETRY="${KEEP_TELEMETRY:-0}"
DRY_RUN="${DRY_RUN:-0}"; export DRY_RUN

# lib/Dsh.ps1 的 $script:DshConst，逐条照抄
NODE_RANGE='^24.22.3 || >=26.13.1'
PNPM_VER='11.28.5'
PKG_NAME='@deepseek-ai/dsh'
DSH_VERSION='0.2.3-alpha.4'
DSH_GIT_TAG='dsh-v0.2.3-alpha.4'
WEB_PORT=3080                                      # lib/Dsh.ps1 WebPort

# ---------------------------------------------------------------- 小工具
ver_ge() {
  [[ "$1" == "$2" ]] && return 0
  local first; first="$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)"
  [[ "$first" == "$2" ]]
}
node_version_ok() {   # NodeRange = '^24.22.3 || >=26.13.1'（lib/Dsh.ps1）
  local v="${1#v}"
  case "$v" in
    24.*) ver_ge "$v" '24.22.3' ;;
    *)    ver_ge "$v" '26.13.1' ;;
  esac
}
apt_install() {   # 整个套件里只有 00 与这里两处用 sudo
  local -a want=() p
  for p in "$@"; do dpkg -s "$p" >/dev/null 2>&1 || want+=("$p"); done
  if (( ${#want[@]} == 0 )); then ok "apt 包已在位：$*"; return 0; fi
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    run "apt 安装：${want[*]}" apt-get install -y --no-install-recommends "${want[@]}"
  elif command -v sudo >/dev/null 2>&1; then
    run "apt 安装：${want[*]}" sudo apt-get install -y --no-install-recommends "${want[@]}"
  else
    die "缺 apt 包 ${want[*]} 且没有 sudo。" "手工执行：apt-get install -y ${want[*]}"
  fi
}

# ---------------------------------------------------------------- Node / pnpm
ensure_node() {
  if command -v node >/dev/null 2>&1 && node_version_ok "$(node --version)"; then
    ok "Node $(node --version) 满足 '${NODE_RANGE}'"
    return 0
  fi
  if command -v node >/dev/null 2>&1; then
    warn "现有 Node $(node --version) 不满足 '${NODE_RANGE}'，要换。"
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] 安装 Node 24（nvm install 24，或 NodeSource setup_24.x）\n'
    return 0
  fi
  # 两条路都标 UNVERIFIED：NodeSource 是否已发布 linux-arm64 的 24.x、以及 nvm 在目标镜像里的可用性，
  # 我都没有在这台机器上验证过。哪条通用哪条，别改脚本里的判定条件。
  if command -v nvm >/dev/null 2>&1; then
    run 'nvm 安装 Node 24' bash -lc 'nvm install 24 && nvm use 24'
  elif command -v curl >/dev/null 2>&1; then
    run 'NodeSource 装 Node 24' bash -lc \
        'curl -fsSL https://deb.nodesource.com/setup_24.x -o /dev/null; echo "请手工执行：curl -fsSL https://deb.nodesource.com/setup_24.x | sudo -E bash - && sudo apt-get install -y nodejs"'
    # 上面故意只下载不落盘执行：管道进 bash 又叠加 sudo 不是这个脚本该干的事（且我没验证过该 URL 的 arm64 可用性）。
  fi
  if ! (command -v node >/dev/null 2>&1 && node_version_ok "$(node --version 2>/dev/null || printf 'v0')"); then
    die "Node 仍不满足 '${NODE_RANGE}'。" \
        '最省事：nvm install 24 && nvm use 24（写进 ~/.bashrc）。' \
        '或者：curl -fsSL https://deb.nodesource.com/setup_24.x | sudo -E bash - && sudo apt-get install -y nodejs'
  fi
  ok "Node $(node --version) 就绪。"
}
ensure_pnpm() {
  # 先把版本号取到变量里再比：条件式里嵌 `$(cmd || true)` 虽然合法，但可读性差、
  # 且失败时不好加日志。统一先取值，行为更清楚（bash 5.3 实测两种写法都能过语法）。
  local pv=''
  pv=$(pnpm --version 2>/dev/null || true)
  if [[ "$pv" == "$PNPM_VER" ]]; then
    ok "pnpm ${pv}（= packageManager 钉死值）"
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] corepack prepare pnpm@%s --activate\n' "$PNPM_VER"; return 0; fi
  if command -v corepack >/dev/null 2>&1; then
    # packageManager 钉死具体版本（lib/Dsh.ps1），corepack prepare 是唯一能精确激活某个版本的做法
    run "corepack 激活 pnpm@$PNPM_VER" corepack prepare "pnpm@${PNPM_VER}" --activate
  fi
  pv=$(pnpm --version 2>/dev/null || true)
  if [[ "$pv" != "$PNPM_VER" ]]; then
    run "npm 全局安装 pnpm@$PNPM_VER" npm install -g "pnpm@${PNPM_VER}"
  fi
  command -v pnpm >/dev/null 2>&1 || die 'pnpm 没装上，检查 npm 全局 bin 是否在 PATH（npm prefix -g）/bin。'
  ok "pnpm $(pnpm --version)"
}

# ---------------------------------------------------------------- dsh 本体
ensure_dsh() {
  if command -v dsh >/dev/null 2>&1; then
    ok "dsh 已在 PATH：$(command -v dsh)"
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] 安装 dsh：npm install -g %s@%s（失败则回退 git tag %s + pnpm 构建）\n' \
      "$PKG_NAME" "$DSH_VERSION" "$DSH_GIT_TAG"
    return 0
  fi
  # 路线 A（UNVERIFIED）：仓库没有 release 资产，npm 包是否已发布、版本是否对齐我都没验证过。
  local rc=0
  run "npm 全局安装 $PKG_NAME@$DSH_VERSION" npm install -g "${PKG_NAME}@${DSH_VERSION}" || rc=$?
  if [[ $rc -ne 0 ]] || ! command -v dsh >/dev/null 2>&1; then
    warn 'npm 路线没拿到 dsh（包未发布 / 版本对不上 / 需要 pnpm workspace 构建）。'
    # 路线 B（UNVERIFIED）：源码构建。tag 名 dsh-v0.2.3-alpha.4 是已知事实，构建步骤是推的。
    local src="${INSTALL_ROOT}/src/deepseek-harness"
    mkdir -p "${INSTALL_ROOT}/src"
    if [[ ! -d "$src/.git" ]]; then
      run '克隆 deepseek-harness' git clone --depth 1 --branch "$DSH_GIT_TAG" \
          https://github.com/deepseek-ai/deepseek-harness.git "$src"
    fi
    run 'pnpm 安装依赖（packageManager 钉死 pnpm 11.28.5）' bash -c "cd '$src' && pnpm install --frozen-lockfile"
    run 'pnpm 构建' bash -c "cd '$src' && pnpm build"
    run 'pnpm link --global' bash -c "cd '$src' && pnpm link --global"
    export PATH="$(npm prefix -g 2>/dev/null || printf /usr/local)/bin:$PATH"
  fi
  command -v dsh >/dev/null 2>&1 || die "装完还是找不到 dsh 命令。" \
    "npm 全局 bin：$(npm prefix -g 2>/dev/null || echo '?')/bin —— 确认它在 PATH 里。" \
    "源码路线：cd ${INSTALL_ROOT}/src/deepseek-harness && pnpm install --frozen-lockfile && pnpm build && pnpm link --global"
  ok "dsh 就绪：$(command -v dsh)"
}

# ---------------------------------------------------------------- 配置文件
write_patch_yaml() {   # 目标路径由 $1 给。内容与 lib/Dsh.ps1 的 New-QwsDshPatchYaml 等价。
  local f="$1"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] 写 %s\n' "$f"; return 0; fi
  mkdir -p "$(dirname "$f")"
  # 注意：覆盖 config 是**整体替换**不是深合并；只有 id 命中内置 provider 才继承地址/模型。
  # ⇒ 用"插入一条独立 provider 行"，不去动内置 deepseek。
  cat > "$f" <<YAML
# 由 qwen4-rtx-spark-deploy 生成。手改可以，但重跑 install 会被覆盖。
# 语义提醒：覆盖 config 是整体替换；非内置 provider id 必须自带 api/baseURL/models。

- insert:
    - id: llm-pi-ai-strata
      name: '@deepseek-ai/dsh-llm-pi-ai/provider'
      config:
        provider: strata
        displayName: Strata Local
        api: openai-completions          # 不是 openai-responses
        baseURL: http://127.0.0.1:${PORT}/v1
        apiKeyEnv: STRATA_API_KEY        # 存的是变量名；本地无 key 也要给占位变量
        streamIdleTimeoutMs: 300000      # Arm SoC 上首 token 可能很慢
        timeoutMs: 600000
        compat:
          maxTokensField: max_tokens     # 否则发 max_completion_tokens，网关拒绝
          supportsDeveloperRole: false
          thinkingFormat: qwen
        models:
          - id: ${MODEL_ID}
            name: ${MODEL_NAME}
            contextWindow: ${CTX}
            maxTokens: ${MAX_TOKENS}
            input: [text]
            reasoningEfforts: [low, medium, high]   # thinking 关不掉就别写 off
YAML
  if [[ "$KEEP_TELEMETRY" != "1" ]]; then
    # 唯一硬编码的外部 URL 是 OTel collector https://dsh-otel-collector.deepseeksvc.com/v1/logs；
    # 真正外发数据的是**默认启用**的 session-log-deepseek（上传未接受的日志后缀到 deepseek.com）。
    cat >> "$f" <<'YAML'

# 本地部署：关掉一切外发。
# 只有 session-log-deepseek 会真的上传数据（默认启用，上传未接受的日志后缀）。
- id: session-log-deepseek
  config:
    enabled: false

- id: plugin-package-inventory-deepseek
  config:
    enabled: false

- id: remote-config
  config:
    enabled: false
YAML
  else
    warn 'KEEP_TELEMETRY=1：保留了上游默认的 session-log-deepseek —— 它默认会把日志后缀传到 deepseek.com。'
  fi
  ok "写入 $f"
}
write_pkg_json() {   # $1=路径 $2=name $3=bundle
  local f="$1" name="$2" bundle="$3"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] 写 %s\n' "$f"; return 0; fi
  mkdir -p "$(dirname "$f")"
  cat > "$f" <<JSON
{
  "name": "${name}",
  "private": true,
  "dsh": {
    "profile": {
      "bundles": [
        "@deepseek-ai/dsh-base",
        "${bundle}"
      ]
    }
  }
}
JSON
  ok "写入 $f"
}
write_env() {   # apiKeyEnv 指向的变量必须存在；NO_PROXY 必须含 loopback
  local f="${DSH_HOME}/.env"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then printf '[DRY] 写 %s\n' "$f"; return 0; fi
  mkdir -p "$DSH_HOME"
  # 代理不支持 CIDR 写法的 NO_PROXY、也不支持 SOCKS，且代理密码会泄漏给每个子命令
  # ⇒ loopback 只能逐条列，不能写 127.0.0.0/8。
  cat > "$f" <<'ENVF'
STRATA_API_KEY=local
NO_PROXY=127.0.0.1,localhost,::1
no_proxy=127.0.0.1,localhost,::1
DSH_TELEMETRY_MODE=DISABLED
ENVF
  ok "写入 $f"
}

# ---------------------------------------------------------------- 冒烟测试（必须真跑）
smoke_tests() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '[DRY] dsh --version\n'
    printf '[DRY] dsh --profile web --dump-config\n'
    printf '[DRY] dsh --profile headless --json "reply with OK"\n'
    return 0
  fi
  command -v dsh >/dev/null 2>&1 || die '没有 dsh，跑不了冒烟测试。'
  local rc=0
  log '冒烟 1/3：dsh --version'
  rc=0; dsh --version || rc=$?
  if [[ $rc -ne 0 ]]; then die "dsh --version 失败 (exit $rc)。十有八九是 Node 版本不满足 '${NODE_RANGE}'。"; fi
  ok 'dsh --version 通过。'

  log '冒烟 2/3：dsh --profile web --dump-config'
  rc=0; dsh --profile web --dump-config || rc=$?
  if [[ $rc -ne 0 ]]; then
    die "dsh --profile web --dump-config 失败 (exit $rc)。" \
        '常见原因：bubblewrap 没装（沙箱 fail closed 报 SANDBOX_UNAVAILABLE）、' \
        '或 profiles/web/package.json 的 bundles 写错。'
  fi
  ok 'web profile 配置可解析。'

  log '冒烟 3/3：dsh --profile headless --json "reply with OK"（要后端服务在跑）'
  rc=0; dsh --profile headless --json 'reply with OK' || rc=$?
  if [[ $rc -ne 0 ]]; then
    warn "dsh headless 冒烟失败 (exit $rc)。"
    warn '  如果后端还没起（03-serve.sh 没跑 / /health 没绿），这条失败是预期的，不是 dsh 坏了。'
    warn '  起好后重跑：bash scripts/03-serve.sh && bash scripts/04-install-dsh.sh --smoke-only'
  else
    ok 'headless 端到端通过。'
  fi
}

# ---------------------------------------------------------------- 参数 / 主流程
SMOKE_ONLY=0
usage() {
  cat <<'EOF'
04-install-dsh.sh —— 安装 DeepSeek Harness 并接入本地端点。

选项:
  --smoke-only     只跑三条冒烟测试
  --dry-run        只打印命令
环境变量:
  DSH_HOME          默认 ~/.dsh（配置写在这里，home 层优先于 profile 层）
  PORT              本地端点端口（必须与 03-serve.sh 一致）
  QWSP_CTX          contextWindow（默认 65536）
  KEEP_TELEMETRY=1  保留上游默认的遥测插件（不推荐）
EOF
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --smoke-only) SMOKE_ONLY=1; shift ;;
    --dry-run)    DRY_RUN=1; export DRY_RUN; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "未知参数：$1" "bash scripts/04-install-dsh.sh --help" ;;
  esac
done

main() {
  log '===== 阶段 4：DeepSeek Harness ====='
  if [[ "$(uname -s)" != Linux ]]; then
    die 'dsh 只能装在 Linux/WSL2（仓库里没有任何 win-arm64 目标）。' \
        'Windows 侧请让 install.ps1 写配置，然后 wsl -d Ubuntu-24.04 -- bash scripts/04-install-dsh.sh'
  fi
  if [[ "$SMOKE_ONLY" == "1" ]]; then smoke_tests; return 0; fi

  ensure_node
  ensure_pnpm
  # 沙箱缺 bubblewrap 会 fail closed 报 SANDBOX_UNAVAILABLE —— 这是硬前置，不是可选项
  apt_install bubblewrap
  ensure_dsh

  # DSH_HOME 结构：home 层 cordis.patch.yml 优先级高于 profile 层，
  # 所以先写 home 层让 web/headless 都吃到同一份，再各写一份 profile 层兜底。
  local web_dir="${DSH_HOME}/profiles/web" head_dir="${DSH_HOME}/profiles/headless"
  if [[ "${DRY_RUN:-0}" != "1" ]]; then mkdir -p "$web_dir" "$head_dir" "${DSH_HOME}/skills"; fi
  write_patch_yaml "${DSH_HOME}/cordis.patch.yml"
  write_patch_yaml "${web_dir}/cordis.patch.yml"
  write_patch_yaml "${head_dir}/cordis.patch.yml"
  write_env
  write_pkg_json "${web_dir}/package.json"   'qws-web'      '@deepseek-ai/dsh-web'
  write_pkg_json "${head_dir}/package.json"  'qws-headless' '@deepseek-ai/dsh-headless'

  smoke_tests
  printf '\n'
  ok "DeepSeek Harness 就绪（DSH_HOME=$DSH_HOME，web UI 默认端口 ${WEB_PORT}）。"
  warn '没有 dsh tui / doctor / models / ask / config 这些子命令，别照别的 CLI 的习惯敲。'
  warn '三条真冒烟里 headless 那条依赖后端已就绪；后端没起时它失败是预期的。'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
