#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# OrbStack Linux (Debian/Ubuntu) 极简共享开发环境一键配置脚本
#
# 设计原则：
#   1. 最大化复用 macOS 宿主机资源（0 MB 占用）：
#      - 跨平台依赖缓存：Maven (.m2)、Gradle (modules-2 + wrapper/dists)、
#        pnpm store (Library/pnpm/store)、npm cache (.npm)、uv cache (.cache/uv)
#      - 纯 Java 构建工具：优先直接复用宿主机 SDKMAN / Homebrew 的 Maven / Gradle / Quarkus（跑在 Linux JVM）
#      - 宿主机 CLI 与登录态：仅通过 `mac link` 精准白名单链接（默认 gh/docker/actionlint/shellcheck/adb/fastboot/redis-cli），
#        不把宿主机 Homebrew 目录塞进 PATH，避免构建脚本或工具误命中 macOS 侧二进制；
#        注意 `mac link` 位于全 VM 共享卷（/opt/orbstack-guest/data/bin/cmdlinks），脚本只增不自动 unlink 以免影响其他虚拟机
#      - Git 配置与鉴权：保留 Linux 原生 git，[include] 继承宿主机 .gitconfig，
#        HTTPS 自动复用宿主机 gh Keychain，SSH 自动复用 OrbStack SSH Agent 转发
#      - Antigravity 全局定制：软链共享宿主机非空 ~/.gemini/{AGENTS,GEMINI}.md，
#        通过原生 ~/.gemini/config/{rules,skills}.json 引用宿主机对应目录（宿主机为单一事实源），
#        并在 VM 本地写入隔离的 ~/.gemini/config/rules/orbstack-dev-env.md（always_on，不污染宿主机）
#   2. 极致精简 Linux 原生核心运行时（告别 APT 依赖膨胀）：
#      - Java：Linux 独立 SDKMAN 管理 Oracle GraalVM 25（默认含 gcc/make/zlib1g-dev，开箱支持 native-image，随时 sdk 切换多版本）
#      - Node/pnpm：独立单文件版 pnpm（精确对齐宿主机版本）+ `pnpm env` 管理官方精简 Node.js（零 Debian npm 垃圾包）
#      - Python：python3 + python3-venv + python3-yaml + 独立单文件版 uv（共享宿主机缓存）
#      - 交互式 Shell：默认安装并切换至轻量 zsh + zsh-autosuggestions + zsh-syntax-highlighting（支持 --no-zsh 跳过）
#   3. 任何环境下都能稳定使用：
#      - 同步配置 ~/.zshenv、~/.zshrc、~/.bashrc、~/.profile、/etc/profile.d/、
#        ~/.config/uv/uv.toml、~/.config/pnpm/rc、~/.npmrc 与 /usr/local/bin 入口
#      - 交互式 Shell（zsh/bash）、非交互式 sh -c、Git Hooks、AI Agent 全部开箱即用
#      - 幂等可重复运行，内置 --upgrade 模板机升级与 --dry-run 预览
#
# 用法：
#   chmod +x ~/setup-orbstack-dev.sh
#   ~/setup-orbstack-dev.sh                        # 全新 VM 一键全自动配置（默认含 native-image 与 zsh）
#   ~/setup-orbstack-dev.sh --upgrade              # 模板机升级：更新 APT / GraalVM / Node / pnpm(对齐宿主机) / uv 并清理旧版
#   GRAALVM_VERSION=26 ~/setup-orbstack-dev.sh     # 安装并切换至更高主版本 GraalVM
#   ~/setup-orbstack-dev.sh --mac-user alice       # 手动指定 macOS 用户名
#   ~/setup-orbstack-dev.sh --no-zsh               # 保持原默认 Shell，不安装与切换 zsh
#   ~/setup-orbstack-dev.sh --skip-install         # 跳过安装，仅刷新软链、缓存与配置
#   ~/setup-orbstack-dev.sh --dry-run              # 预览所有动作而不实际修改
# ==============================================================================

MAC_USER="${MAC_USER:-}"
GRAALVM_VERSION="${GRAALVM_VERSION:-25}"
NODE_VERSION="${NODE_VERSION:-lts}"
NODE_VERSION_EXPLICIT=0
PNPM_VERSION="${PNPM_VERSION:-auto}"
MAVEN_FALLBACK_VERSION="${MAVEN_FALLBACK_VERSION:-3.9.9}"
MAC_LINK_TOOLS_STR="${MAC_LINK_TOOLS_STR:-gh docker actionlint shellcheck adb fastboot redis-cli}"

INSTALL_ZSH=1
SKIP_INSTALL=0
UPGRADE=0
DRY_RUN=0

SDKMAN_DIR_PATH="${HOME}/.sdkman"
JDK_CURRENT_LINK="${SDKMAN_DIR_PATH}/candidates/java/current"
PNPM_HOME_DIR="${HOME}/.local/share/pnpm"
PROFILE_D_FILE="/etc/profile.d/orbstack-dev-env.sh"
ANTIGRAVITY_VM_RULE_FILE="${HOME}/.gemini/config/rules/orbstack-dev-env.md"

BLOCK_START="# >>> orbstack-dev-env >>>"
BLOCK_END="# <<< orbstack-dev-env <<<"
WRAPPER_MARK="# managed-by: orbstack-dev-env"
MD_MANAGED_MARK="<!-- managed-by: orbstack-dev-env -->"
ACTIVE_MAC_LINKS=()

usage() {
  cat <<'EOF'
用法: setup-orbstack-dev.sh [选项]

选项:
  --mac-user <name>            指定 macOS 用户名（默认自动探测）
  --node-version <ver>         指定通过 pnpm env 安装的 Node 版本（默认: lts）
  --pnpm-version <ver|auto>    指定 pnpm 版本（默认: auto，精确对齐宿主机版本以共享 store）
  --mac-links "<cmd1 cmd2>"    指定通过 mac link 链接的宿主机白名单命令（全 VM 共享，只增不自动 unlink；默认: "gh docker actionlint shellcheck adb fastboot redis-cli"）
  --no-zsh                     跳过安装与切换 zsh（保持当前默认登录 Shell）
  --upgrade                    升级 APT 与已安装的 GraalVM / Node / pnpm(对齐宿主机) / uv 并清理旧版（适合模板机维护）
  --skip-install               跳过软件安装，仅配置软链、共享缓存、Git 与环境变量
  --dry-run                    仅打印将要执行的操作，不做任何修改
  -h, --help                   显示帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mac-user)
      [[ $# -ge 2 ]] || { echo "错误: --mac-user 需要提供用户名" >&2; exit 1; }
      MAC_USER="$2"; shift 2 ;;
    --node-version)
      [[ $# -ge 2 ]] || { echo "错误: --node-version 需要提供版本号" >&2; exit 1; }
      NODE_VERSION="$2"; NODE_VERSION_EXPLICIT=1; shift 2 ;;
    --pnpm-version)
      [[ $# -ge 2 ]] || { echo "错误: --pnpm-version 需要提供版本号或 auto" >&2; exit 1; }
      PNPM_VERSION="$2"; shift 2 ;;
    --mac-links)
      [[ $# -ge 2 ]] || { echo "错误: --mac-links 需要提供空格分隔的命令列表" >&2; exit 1; }
      MAC_LINK_TOOLS_STR="$2"; shift 2 ;;
    --no-zsh)
      INSTALL_ZSH=0; shift ;;
    --upgrade)
      UPGRADE=1; shift ;;
    --skip-install)
      SKIP_INSTALL=1; shift ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "未知参数: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "$UPGRADE" -eq 1 && "$SKIP_INSTALL" -eq 1 ]]; then
  echo "错误: --upgrade 与 --skip-install 不能同时使用" >&2
  exit 1
fi

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; }

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m %s\n' "$*"
    return 0
  fi
  "$@"
}

run_sudo() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m sudo %s\n' "$*"
    return 0
  fi
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

# ------------------------------------------------------------------------------
# 1. 自动探测 macOS 宿主机 Home 目录
# ------------------------------------------------------------------------------
detect_mac_home() {
  local base candidate
  local candidates=()

  if [[ -n "$MAC_USER" ]]; then
    for base in "/Users" "/mnt/mac/Users"; do
      if [[ -d "${base}/${MAC_USER}" ]]; then
        printf '%s\n' "${base}/${MAC_USER}"
        return 0
      fi
    done
    err "未找到 macOS 用户目录: /Users/${MAC_USER} 或 /mnt/mac/Users/${MAC_USER}"
    return 1
  fi

  for base in "/Users" "/mnt/mac/Users"; do
    [[ -d "$base" ]] || continue
    for candidate in "$base"/*; do
      [[ -d "$candidate" ]] || continue
      local name
      name="$(basename "$candidate")"
      case "$name" in
        Shared|Guest|.localized) continue ;;
      esac
      candidates+=("$candidate")
    done
    [[ ${#candidates[@]} -gt 0 ]] && break
  done

  if [[ ${#candidates[@]} -eq 1 ]]; then
    printf '%s\n' "${candidates[0]}"
    return 0
  elif [[ ${#candidates[@]} -gt 1 ]]; then
    err "检测到多个 macOS 用户目录: ${candidates[*]}"
    err "请使用 --mac-user <用户名> 手动指定。"
    return 1
  else
    err "未检测到 macOS 挂载目录（/Users 或 /mnt/mac/Users）。请确认在 OrbStack Linux 虚拟机内运行。"
    return 1
  fi
}

# ------------------------------------------------------------------------------
# 2. 通用幂等文件 / 软链 / 配置块工具
# ------------------------------------------------------------------------------

# 安全创建软链（幂等；若原目标为普通目录/文件则自动时间戳备份）
# 参数: src dst [ensure_src_dir: 0|1]
safe_symlink() {
  local src="$1"
  local dst="$2"
  local ensure_src="${3:-0}"

  if [[ ! -e "$src" ]]; then
    if [[ "$ensure_src" -eq 1 ]]; then
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\033[1;36m[DRY ]\033[0m mkdir -p %s\n' "$src"
      else
        if ! mkdir -p "$src" 2>/dev/null; then
          warn "无法在宿主机创建 ${src}，跳过软链 ${dst}"
          return 0
        fi
      fi
    else
      warn "宿主机不存在 ${src}，跳过软链 ${dst}"
      return 0
    fi
  fi

  if [[ -L "$dst" ]]; then
    local current_target
    current_target="$(readlink "$dst")"
    if [[ "$current_target" == "$src" ]]; then
      ok "已软链（无需修改）: ${dst} -> ${src}"
      return 0
    fi
  fi

  run_cmd mkdir -p "$(dirname "$dst")"

  if [[ -e "$dst" || -L "$dst" ]]; then
    local backup
    backup="${dst}.bak.$(date +%Y%m%d%H%M%S)"
    warn "检测到已存在 ${dst}，先备份至 ${backup}"
    run_cmd mv "$dst" "$backup"
  fi

  run_cmd ln -s "$src" "$dst"
  ok "已建立软链: ${dst} -> ${src}"
}

# 幂等写入带标记的配置块（支持普通文件或 sudo 系统文件）
upsert_managed_block() {
  local target_file="$1"
  local block_content="$2"
  local use_sudo="${3:-0}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 更新配置块: %s\n' "$target_file"
    return 0
  fi

  local tmp_file
  tmp_file="$(mktemp)"

  if [[ -f "$target_file" ]]; then
    awk -v start="$BLOCK_START" -v end="$BLOCK_END" '
      $0 == start { skip = 1; next }
      $0 == end   { skip = 0; next }
      !skip { print }
    ' "$target_file" > "$tmp_file"
    # 去掉末尾多余空行，避免重复运行不断累积空行
    local trimmed
    trimmed="$(mktemp)"
    awk '
      { lines[NR] = $0 }
      END {
        last = NR
        while (last > 0 && lines[last] == "") last--
        for (i = 1; i <= last; i++) print lines[i]
      }
    ' "$tmp_file" > "$trimmed"
    mv "$trimmed" "$tmp_file"
  fi

  local has_content=0
  if [[ -s "$tmp_file" ]]; then
    has_content=1
  fi
  {
    if [[ "$has_content" -eq 1 ]]; then
      printf '\n'
    fi
    printf '%s\n' "$BLOCK_START"
    printf '%s\n' "$block_content"
    printf '%s\n' "$BLOCK_END"
  } >> "$tmp_file"

  if [[ "$use_sudo" -eq 1 ]]; then
    run_sudo mkdir -p "$(dirname "$target_file")"
    run_sudo cp "$tmp_file" "$target_file"
    run_sudo chmod 644 "$target_file"
  else
    mkdir -p "$(dirname "$target_file")"
    cp "$tmp_file" "$target_file"
  fi
  rm -f "$tmp_file"
  ok "已更新配置: ${target_file}"
}

# 清理 pnpm setup 自动追加的 `# pnpm` ... `# pnpm end` 块（统一由本脚本管理）
strip_pnpm_auto_block() {
  local rc_file="$1"
  [[ -f "$rc_file" ]] || return 0
  grep -qF "# pnpm" "$rc_file" || return 0
  [[ "$DRY_RUN" -eq 1 ]] && return 0

  local tmp_file
  tmp_file="$(mktemp)"
  awk '
    $0 == "# pnpm"     { skip = 1; next }
    $0 == "# pnpm end" { skip = 0; next }
    !skip { print }
  ' "$rc_file" > "$tmp_file"
  mv "$tmp_file" "$rc_file"
}

is_managed_bin() {
  local path="$1"
  if [[ -L "$path" ]]; then
    local target
    target="$(readlink "$path")"
    case "$target" in
      "${HOME}/.local/"*|"${HOME}/.sdkman/"*|/opt/orbstack-guest/*|/usr/bin/fdfind) return 0 ;;
    esac
  elif [[ -f "$path" ]] && grep -qF "$WRAPPER_MARK" "$path" 2>/dev/null; then
    return 0
  fi
  return 1
}

# 在 /usr/local/bin 安装受控软链（不覆盖非受控文件）
install_managed_symlink() {
  local src="$1"
  local dst="$2"

  if [[ -e "$dst" || -L "$dst" ]]; then
    if ! is_managed_bin "$dst"; then
      warn "跳过 ${dst}（已存在非本脚本管理的命令）"
      return 0
    fi
  fi

  run_sudo mkdir -p "$(dirname "$dst")"
  run_sudo ln -sfn "$src" "$dst"
}

# 在 /usr/local/bin 安装受控可执行包装脚本（确保非交互 sh -c 等无 env 场景也能生效）
install_managed_wrapper() {
  local dst="$1"
  local content="$2"

  if [[ -e "$dst" || -L "$dst" ]]; then
    if ! is_managed_bin "$dst"; then
      warn "跳过 ${dst}（已存在非本脚本管理的命令）"
      return 0
    fi
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 写入包装脚本: %s\n' "$dst"
    return 0
  fi

  local tmp_file
  tmp_file="$(mktemp)"
  printf '%s\n' "$content" > "$tmp_file"
  chmod 755 "$tmp_file"

  run_sudo mkdir -p "$(dirname "$dst")"
  run_sudo rm -f "$dst"
  run_sudo cp "$tmp_file" "$dst"
  run_sudo chmod 755 "$dst"
  rm -f "$tmp_file"
}

# 在 ~/.npmrc 中幂等更新单个键值（不破坏用户已有 registry / auth token）
upsert_npmrc_kv() {
  local key="$1"
  local val="$2"
  local npmrc="${HOME}/.npmrc"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 设置 %s 中 %s=%s\n' "$npmrc" "$key" "$val"
    return 0
  fi

  touch "$npmrc"
  local tmp_file
  tmp_file="$(mktemp)"
  awk -v k="$key" 'index($0, k "=") != 1 { print }' "$npmrc" > "$tmp_file"
  printf '%s=%s\n' "$key" "$val" >> "$tmp_file"
  mv "$tmp_file" "$npmrc"
}

# ------------------------------------------------------------------------------
# 3. 安装极致精简的基础 APT 包（绝不安装 maven / nodejs / npm）
# ------------------------------------------------------------------------------
install_base_apt_packages() {
  if ! command -v apt-get >/dev/null 2>&1; then
    warn "未检测到 apt-get，跳过系统基础包安装。"
    return 0
  fi

  local required_pkgs=(
    curl
    wget
    ca-certificates
    gnupg
    git
    unzip
    zip
    bzip2
    xz-utils
    zstd
    python3
    python3-venv
    python3-yaml
    ripgrep
    fd-find
    jq
    libxml2-utils
    gettext
    gawk
    bsdextrautils
    file
    less
    lsof
    patch
    tree
    netcat-openbsd
    bind9-dnsutils
    sqlite3
    rsync
    tmux
    strace
    gcc
    libc6-dev
    zlib1g-dev
    make
    pkg-config
  )
  if [[ "$INSTALL_ZSH" -eq 1 ]]; then
    required_pkgs+=(
      zsh
      zsh-autosuggestions
      zsh-syntax-highlighting
    )
  fi

  local missing=()
  local pkg pkg_status
  for pkg in "${required_pkgs[@]}"; do
    pkg_status="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"
    if [[ "$pkg_status" != *"install ok installed"* ]]; then
      missing+=("$pkg")
    fi
  done

  if [[ ${#missing[@]} -eq 0 && "$UPGRADE" -eq 0 ]]; then
    ok "精简基础 APT 包已齐全（无需更新 apt）"
    return 0
  fi

  run_sudo apt-get update </dev/null
  if [[ "$UPGRADE" -eq 1 ]]; then
    log "升级系统 APT 软件包..."
    run_sudo env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y </dev/null
  fi
  if [[ ${#missing[@]} -gt 0 ]]; then
    log "安装极简基础 APT 包: ${missing[*]}"
    run_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" </dev/null
  fi
  if [[ "$UPGRADE" -eq 1 ]]; then
    run_sudo env DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge -y </dev/null
  fi
  log "清理 APT 缓存以节省空间..."
  run_sudo apt-get clean
  run_sudo rm -rf /var/lib/apt/lists/*
  ok "基础 APT 包处理并清理完成"
}

setup_base_tool_links() {
  # Debian 的 fd-find 可执行文件名为 fdfind，补上标准 `fd` 入口供 AI Agent 与脚本调用
  if [[ -x "/usr/bin/fdfind" ]]; then
    install_managed_symlink "/usr/bin/fdfind" "/usr/local/bin/fd"
  fi
}

# ------------------------------------------------------------------------------
# 4. 安装 Linux 独立 SDKMAN 并管理 Oracle GraalVM 25（支持 native-image 与多版本切换）
# ------------------------------------------------------------------------------
detect_sdkman_platform() {
  case "$(uname -m)" in
    x86_64|amd64)  printf 'linuxx64\n' ;;
    aarch64|arm64) printf 'linuxarm64\n' ;;
    *) err "不支持的 CPU 架构: $(uname -m)"; return 1 ;;
  esac
}

resolve_latest_sdkman_graalvm() {
  local platform="$1"
  curl -fsSL "https://api.sdkman.io/2/candidates/java/${platform}/versions/all" 2>/dev/null \
    | tr ',' '\n' \
    | grep -E "^${GRAALVM_VERSION}\..*-graal$" \
    | sort -V \
    | tail -n 1 || true
}

run_sdk() {
  (
    set +euo pipefail
    export SDKMAN_DIR="$SDKMAN_DIR_PATH"
    # shellcheck disable=SC1091
    source "${SDKMAN_DIR}/bin/sdkman-init.sh"
    sdk "$@" </dev/null
  )
}

ensure_sdkman_auto_answer() {
  local cfg="${SDKMAN_DIR_PATH}/etc/config"
  [[ -f "$cfg" ]] || return 0
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  if grep -q '^sdkman_auto_answer=' "$cfg"; then
    sed -i 's/^sdkman_auto_answer=.*/sdkman_auto_answer=true/' "$cfg"
  else
    printf 'sdkman_auto_answer=true\n' >> "$cfg"
  fi
}

install_jdk() {
  # 4.1 安装 Linux 独立 SDKMAN（不自动改 rc，统一由本脚本托管配置）
  if [[ -s "${SDKMAN_DIR_PATH}/bin/sdkman-init.sh" ]]; then
    ok "SDKMAN 已安装: ${SDKMAN_DIR_PATH}"
  elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
    log "安装 Linux 独立 SDKMAN 到 ${SDKMAN_DIR_PATH} ..."
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '\033[1;36m[DRY ]\033[0m curl -fsSL "https://get.sdkman.io?rcupdate=false" | env SDKMAN_DIR=%s bash\n' "$SDKMAN_DIR_PATH"
    else
      curl -fsSL "https://get.sdkman.io?rcupdate=false" | env SDKMAN_DIR="$SDKMAN_DIR_PATH" bash
      ok "SDKMAN 安装完成"
    fi
  else
    warn "已跳过安装且未找到 ${SDKMAN_DIR_PATH}"
    return 0
  fi

  ensure_sdkman_auto_answer

  local platform current_id latest_id need_jdk_install
  platform="$(detect_sdkman_platform)"
  current_id=""
  if [[ -L "$JDK_CURRENT_LINK" ]]; then
    current_id="$(basename "$(readlink "$JDK_CURRENT_LINK")")"
  fi
  latest_id=""
  need_jdk_install=0

  # 4.2 检查已安装版本 / --upgrade / 切换 GRAALVM_VERSION
  if [[ -x "${JDK_CURRENT_LINK}/bin/java" ]]; then
    if [[ "$UPGRADE" -eq 1 ]]; then
      log "通过 SDKMAN 检查 Oracle GraalVM ${GRAALVM_VERSION} 是否有更新..."
      latest_id="$(resolve_latest_sdkman_graalvm "$platform")"
      if [[ -z "$latest_id" ]]; then
        warn "无法获取 SDKMAN 远端 GraalVM ${GRAALVM_VERSION} 版本列表，保留当前版本 (${current_id:-unknown})"
      elif [[ "$latest_id" == "$current_id" ]]; then
        ok "GraalVM ${GRAALVM_VERSION} 已是 SDKMAN 最新版 (${current_id})"
      else
        log "发现新版 GraalVM: ${current_id:-none} -> ${latest_id}"
        need_jdk_install=1
      fi
    elif [[ "$current_id" == "${GRAALVM_VERSION}."* ]]; then
      ok "SDKMAN GraalVM 已就绪: ${current_id} ($("${JDK_CURRENT_LINK}/bin/java" -version 2>&1 | head -n 1 || true))"
    elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
      log "当前默认 JDK (${current_id:-none}) 非 GraalVM ${GRAALVM_VERSION}，准备安装并切换..."
      need_jdk_install=1
    else
      ok "SDKMAN Java 已就绪: ${current_id:-custom}"
    fi
  elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
    need_jdk_install=1
  else
    warn "已跳过安装且未找到 SDKMAN 默认 JDK (${JDK_CURRENT_LINK})"
    return 0
  fi

  if [[ "$need_jdk_install" -eq 1 ]]; then
    [[ -n "$latest_id" ]] || latest_id="$(resolve_latest_sdkman_graalvm "$platform")"
    if [[ -z "$latest_id" ]]; then
      err "无法从 SDKMAN 解析 GraalVM ${GRAALVM_VERSION} 版本（${platform}），请检查网络。"
      return 1
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '\033[1;36m[DRY ]\033[0m sdk install java %s && sdk default java %s\n' "$latest_id" "$latest_id"
      if [[ "$UPGRADE" -eq 1 && -n "$current_id" && "$current_id" != "$latest_id" && "$current_id" == "${GRAALVM_VERSION}."*-graal ]]; then
        printf '\033[1;36m[DRY ]\033[0m sdk uninstall java %s\n' "$current_id"
      fi
    else
      log "通过 SDKMAN 安装 Oracle GraalVM: ${latest_id} ..."
      if [[ ! -d "${SDKMAN_DIR_PATH}/candidates/java/${latest_id}" ]]; then
        run_sdk install java "$latest_id"
      fi
      if [[ ! -x "${SDKMAN_DIR_PATH}/candidates/java/${latest_id}/bin/java" ]]; then
        err "SDKMAN 安装 GraalVM (${latest_id}) 后未找到可执行 java"
        return 1
      fi
      run_sdk default java "$latest_id"
      ok "SDKMAN 默认 JDK 已设为: ${latest_id} ($("${JDK_CURRENT_LINK}/bin/java" -version 2>&1 | head -n 1 || true))"

      # --upgrade 更新同主版本后，自动清理旧版同主版本 graal 释放 ~740 MB 空间
      if [[ "$UPGRADE" -eq 1 && -n "$current_id" && "$current_id" != "$latest_id" && "$current_id" == "${GRAALVM_VERSION}."*-graal ]]; then
        log "清理旧版 GraalVM: ${current_id} ..."
        run_sdk uninstall java "$current_id" || rm -rf "${SDKMAN_DIR_PATH:?}/candidates/java/${current_id:?}"
        ok "已清理旧版 GraalVM: ${current_id}"
      fi
    fi
  fi

  # 4.3 清理 SDKMAN 临时安装包归档（sdk install 默认保留 tmp/*.zip，单次 GraalVM 约占 ~350 MB）
  if [[ "$DRY_RUN" -eq 1 && "$need_jdk_install" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 清理 SDKMAN 临时归档缓存: %s/{tmp,archives}\n' "$SDKMAN_DIR_PATH"
  elif [[ "$DRY_RUN" -eq 0 ]]; then
    local sdk_cache_dir
    for sdk_cache_dir in "${SDKMAN_DIR_PATH}/tmp" "${SDKMAN_DIR_PATH}/archives"; do
      if [[ -d "$sdk_cache_dir" ]] && [[ -n "$(find "$sdk_cache_dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]]; then
        find "$sdk_cache_dir" -mindepth 1 -delete 2>/dev/null || true
        ok "已清理 SDKMAN 临时归档缓存: ${sdk_cache_dir}"
      fi
    done
  fi

  # 4.4 在 /usr/local/bin 暴露指向 SDKMAN current 的稳定入口（非交互式 Shell 与 AI Agent 同步跟随 sdk default 切换）
  local tool
  for tool in java javac jar jshell native-image; do
    if [[ -x "${JDK_CURRENT_LINK}/bin/${tool}" ]]; then
      install_managed_symlink "${JDK_CURRENT_LINK}/bin/${tool}" "/usr/local/bin/${tool}"
    fi
  done
}

# ------------------------------------------------------------------------------
# 5. Maven & Gradle：0 MB 复用宿主机纯 Java 发行版（跑在 Linux JVM 上）+ 共享缓存
# ------------------------------------------------------------------------------
install_java_cli_wrapper() {
  local name="$1"
  local target_bin="$2"
  local wrapper
  wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
if { [ -z "\${JAVA_HOME:-}" ] || [ ! -x "\${JAVA_HOME}/bin/java" ]; } && [ -d "${JDK_CURRENT_LINK}/bin" ]; then
  export JAVA_HOME="${JDK_CURRENT_LINK}"
  export GRAALVM_HOME="\$JAVA_HOME"
fi
exec "${target_bin}" "\$@"
EOF
)
  install_managed_wrapper "/usr/local/bin/${name}" "$wrapper"
}
setup_maven_and_gradle() {
  local mac_home="$1"

  # 5.1 优先查找宿主机纯 Java Maven（SDKMAN / Homebrew），0 MB 占用
  local mvn_bin=""
  local candidate
  for candidate in \
    "${mac_home}/.sdkman/candidates/maven/current/bin/mvn" \
    "/mnt/mac/opt/homebrew/opt/maven/libexec/bin/mvn" \
    "/mnt/mac/usr/local/opt/maven/libexec/bin/mvn"
  do
    if [[ -x "$candidate" ]]; then
      mvn_bin="$candidate"
      ok "发现宿主机纯 Java Maven（0 MB 复用，使用 Linux JVM 运行）: ${mvn_bin}"
      break
    fi
  done

  # 宿主机无 Maven 时，兜底下载官方精简二进制包（~9 MB），绝不 apt install maven
  if [[ -z "$mvn_bin" ]]; then
    local local_mvn_dir="${HOME}/.local/share/maven"
    if [[ -x "${local_mvn_dir}/bin/mvn" ]]; then
      mvn_bin="${local_mvn_dir}/bin/mvn"
      ok "已安装精简版 Apache Maven: ${mvn_bin}"
    elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
      local mvn_url="https://archive.apache.org/dist/maven/maven-3/${MAVEN_FALLBACK_VERSION}/binaries/apache-maven-${MAVEN_FALLBACK_VERSION}-bin.tar.gz"
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\033[1;36m[DRY ]\033[0m 下载精简版 Apache Maven %s -> %s\n' "$MAVEN_FALLBACK_VERSION" "$local_mvn_dir"
        mvn_bin="${local_mvn_dir}/bin/mvn"
      else
        local tmp_dir
        tmp_dir="$(mktemp -d)"
        mkdir -p "${tmp_dir}/extract"
        log "宿主机未安装 Maven，下载精简版 Apache Maven ${MAVEN_FALLBACK_VERSION} (~9 MB)..."
        if curl -fL "$mvn_url" -o "${tmp_dir}/mvn.tar.gz" \
          && tar -xzf "${tmp_dir}/mvn.tar.gz" -C "${tmp_dir}/extract" --strip-components=1 \
          && [[ -x "${tmp_dir}/extract/bin/mvn" ]]; then
          mkdir -p "$(dirname "$local_mvn_dir")"
          rm -rf "$local_mvn_dir"
          mv "${tmp_dir}/extract" "$local_mvn_dir"
          mvn_bin="${local_mvn_dir}/bin/mvn"
          ok "精简版 Apache Maven 安装完成: ${mvn_bin}"
        else
          warn "下载 Apache Maven 失败，可稍后在宿主机安装或重跑本脚本。"
        fi
        rm -rf "$tmp_dir"
      fi
    fi
  fi

  if [[ -n "$mvn_bin" ]]; then
    install_java_cli_wrapper "mvn" "$mvn_bin"
  fi

  # 5.2 若宿主机存在纯 Java Gradle（SDKMAN / Homebrew），同样 0 MB 复用（使用 Linux JVM）
  local gradle_bin=""
  for candidate in \
    "${mac_home}/.sdkman/candidates/gradle/current/bin/gradle" \
    "/mnt/mac/opt/homebrew/opt/gradle/libexec/bin/gradle" \
    "/mnt/mac/usr/local/opt/gradle/libexec/bin/gradle"
  do
    if [[ -x "$candidate" ]]; then
      gradle_bin="$candidate"
      ok "发现宿主机纯 Java Gradle（0 MB 复用，使用 Linux JVM 运行）: ${gradle_bin}"
      break
    fi
  done

  if [[ -n "$gradle_bin" ]]; then
    install_java_cli_wrapper "gradle" "$gradle_bin"
  fi

  # 5.3 若宿主机存在纯 Java Quarkus CLI（SDKMAN / Homebrew），同样 0 MB 复用（跑在 Linux GraalVM 上，支持 Linux native 构建）
  local quarkus_bin=""
  for candidate in \
    "${mac_home}/.sdkman/candidates/quarkus/current/bin/quarkus" \
    "/mnt/mac/opt/homebrew/opt/quarkus/libexec/bin/quarkus" \
    "/mnt/mac/usr/local/opt/quarkus/libexec/bin/quarkus"
  do
    if [[ -x "$candidate" ]]; then
      quarkus_bin="$candidate"
      ok "发现宿主机纯 Java Quarkus CLI（0 MB 复用，使用 Linux JVM 运行）: ${quarkus_bin}"
      break
    fi
  done

  if [[ -n "$quarkus_bin" ]]; then
    install_java_cli_wrapper "quarkus" "$quarkus_bin"
  fi

  # 5.4 跨平台依赖仓库共享（0 MB 占用）
  log "配置 Maven / Gradle 跨平台共享缓存..."
  safe_symlink "${mac_home}/.m2" "${HOME}/.m2" 1
  run_cmd mkdir -p "${HOME}/.gradle/caches" "${HOME}/.gradle/wrapper"
  safe_symlink "${mac_home}/.gradle/caches/modules-2" "${HOME}/.gradle/caches/modules-2" 1
  safe_symlink "${mac_home}/.gradle/wrapper/dists" "${HOME}/.gradle/wrapper/dists" 1
}

# ------------------------------------------------------------------------------
# 6. 独立单文件版 pnpm + Node.js（pnpm env）+ 共享宿主机 pnpm store & npm cache
# ------------------------------------------------------------------------------
find_pnpm_bin_dir() {
  if [[ -x "${PNPM_HOME_DIR}/bin/pnpm" ]]; then
    printf '%s\n' "${PNPM_HOME_DIR}/bin"
  elif [[ -x "${PNPM_HOME_DIR}/pnpm" ]]; then
    printf '%s\n' "${PNPM_HOME_DIR}"
  fi
}

resolve_target_pnpm_version() {
  if [[ "$PNPM_VERSION" != "auto" ]]; then
    printf '%s\n' "${PNPM_VERSION#v}"
    return 0
  fi
  # 精确对齐宿主机 pnpm 版本，保证两端 store 与 lockfile 行为 100% 一致
  if command -v mac >/dev/null 2>&1; then
    local host_ver
    host_ver="$(mac pnpm --version </dev/null 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    host_ver="${host_ver#v}"
    if [[ "$host_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
      printf '%s\n' "$host_ver"
      return 0
    fi
  fi
  printf '%s\n' "latest"
}

setup_node_and_pnpm() {
  local mac_home="$1"

  # 6.1 前置配置 npm cache 指向宿主机，杜绝在 Linux 本地生成 ~/.npm
  local mac_npm_cache="${mac_home}/.npm"
  if [[ ! -d "$mac_npm_cache" ]]; then
    run_cmd mkdir -p "$mac_npm_cache" 2>/dev/null || true
  fi
  if [[ -d "$mac_npm_cache" || "$DRY_RUN" -eq 1 ]]; then
    upsert_npmrc_kv "cache" "$mac_npm_cache"
    ok "npm cache 已前置指向宿主机: ${mac_npm_cache}"
  fi

  # 6.2 安装或精确对齐宿主机独立单文件版 pnpm（零 Debian npm 依赖，先装成功再清旧版）
  local pnpm_bin_dir target_pnpm_ver local_ver need_pnpm_install
  pnpm_bin_dir="$(find_pnpm_bin_dir || true)"
  target_pnpm_ver="$(resolve_target_pnpm_version)"
  need_pnpm_install=0

  if [[ -n "$pnpm_bin_dir" ]]; then
    local_ver="$("${pnpm_bin_dir}/pnpm" --version 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    if [[ "$target_pnpm_ver" == "latest" ]]; then
      if [[ "$UPGRADE" -eq 1 ]]; then
        log "升级独立版 pnpm（当前 ${local_ver} -> latest）..."
        need_pnpm_install=1
      else
        ok "独立版 pnpm 已安装: ${local_ver} (${pnpm_bin_dir}/pnpm)"
      fi
    elif [[ "$local_ver" == "$target_pnpm_ver" ]]; then
      ok "独立版 pnpm 已与宿主机版本一致: ${local_ver} (${pnpm_bin_dir}/pnpm)"
    elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
      log "检测到 pnpm 版本不一致（Linux: ${local_ver} -> 宿主机/目标: ${target_pnpm_ver}），自动精确同步..."
      need_pnpm_install=1
    else
      warn "检测到 pnpm 版本不一致（Linux: ${local_ver} / 目标: ${target_pnpm_ver}），因 --skip-install 跳过同步；去掉该参数重跑即可对齐。"
    fi
  elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
    need_pnpm_install=1
  fi

  if [[ "$need_pnpm_install" -eq 1 ]]; then
    log "安装独立单文件版 pnpm (目标版本: ${target_pnpm_ver}) 到 ${PNPM_HOME_DIR} ..."
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '\033[1;36m[DRY ]\033[0m curl -fsSL https://get.pnpm.io/install.sh | env PNPM_HOME=%s PNPM_VERSION=%s sh -（成功后再清理旧版 pnpm-exe）\n' "$PNPM_HOME_DIR" "$target_pnpm_ver"
    else
      mkdir -p "$PNPM_HOME_DIR"
      # 先安装成功再清理旧版，避免断网导致现有 pnpm 损坏
      curl -fsSL https://get.pnpm.io/install.sh | env PNPM_HOME="$PNPM_HOME_DIR" PNPM_VERSION="$target_pnpm_ver" SHELL="${SHELL:-/bin/bash}" sh -
      strip_pnpm_auto_block "${HOME}/.bashrc"
      strip_pnpm_auto_block "${HOME}/.profile"
      strip_pnpm_auto_block "${HOME}/.bash_profile"
      strip_pnpm_auto_block "${HOME}/.zshrc"

      # 根据新装版本布局清理跨代残留入口（v10/v11 在 PNPM_HOME，v12+ 在 PNPM_HOME/bin）
      local new_ver="" new_major=""
      if [[ -x "${PNPM_HOME_DIR}/bin/pnpm" && -x "${PNPM_HOME_DIR}/pnpm" ]]; then
        if [[ "${PNPM_HOME_DIR}/bin/pnpm" -nt "${PNPM_HOME_DIR}/pnpm" ]]; then
          rm -f "${PNPM_HOME_DIR}/pnpm" "${PNPM_HOME_DIR}/pnpx"
        else
          rm -f "${PNPM_HOME_DIR}/bin/pnpm" "${PNPM_HOME_DIR}/bin/pnpx"
        fi
      fi

      pnpm_bin_dir="$(find_pnpm_bin_dir || true)"
      [[ -n "$pnpm_bin_dir" ]] || { err "独立版 pnpm 安装后未找到可执行文件"; return 1; }
      local old_exe_dir
      new_ver="$("${pnpm_bin_dir}/pnpm" --version 2>/dev/null | tr -d '\r' | head -n 1 || true)"
      new_major="$(printf '%s' "$new_ver" | sed -nE 's/^([0-9]+).*/\1/p')"
      if [[ -n "$new_major" && "$new_major" -lt 12 && -x "${PNPM_HOME_DIR}/pnpm" ]]; then
        rm -f "${PNPM_HOME_DIR}/bin/pnpm" "${PNPM_HOME_DIR}/bin/pnpx"
      elif [[ -n "$new_major" && "$new_major" -ge 12 && -x "${PNPM_HOME_DIR}/bin/pnpm" ]]; then
        rm -f "${PNPM_HOME_DIR}/pnpm" "${PNPM_HOME_DIR}/pnpx"
      fi
      if [[ -n "$new_ver" && -d "${PNPM_HOME_DIR}/.tools/pnpm-exe" ]]; then
        for old_exe_dir in "${PNPM_HOME_DIR}/.tools/pnpm-exe/"*; do
          [[ -d "$old_exe_dir" ]] || continue
          if [[ "$(basename "$old_exe_dir")" != "$new_ver" ]]; then
            rm -rf "$old_exe_dir"
          fi
        done
      fi
      ok "独立版 pnpm 就绪: ${new_ver} (${pnpm_bin_dir}/pnpm)"
    fi
  fi

  [[ -n "$pnpm_bin_dir" ]] || pnpm_bin_dir="$PNPM_HOME_DIR"
  export PNPM_HOME="$PNPM_HOME_DIR"
  export PATH="${pnpm_bin_dir}:${PNPM_HOME_DIR}:$PATH"

  # 6.3 先配置 pnpm 共享宿主机 store，再通过 pnpm env 安装 Node.js（避免在 Linux 本地产生 ~170 MB store 缓存）
  local mac_pnpm_store="${mac_home}/Library/pnpm/store"
  if [[ ! -d "$mac_pnpm_store" ]]; then
    run_cmd mkdir -p "$mac_pnpm_store" 2>/dev/null || true
  fi
  if [[ -x "${pnpm_bin_dir}/pnpm" || "$DRY_RUN" -eq 1 ]]; then
    if [[ -d "$mac_pnpm_store" || "$DRY_RUN" -eq 1 ]]; then
      run_cmd "${pnpm_bin_dir}/pnpm" config set --global store-dir "$mac_pnpm_store"
      run_cmd "${pnpm_bin_dir}/pnpm" config set --global package-import-method auto
      ok "pnpm store-dir 已共享宿主机目录: ${mac_pnpm_store} (package-import-method=auto)"
      # 若旧运行曾留下 Linux 本地 store，清理掉释放空间
      if [[ -d "${PNPM_HOME_DIR}/store" && ! -L "${PNPM_HOME_DIR}/store" ]]; then
        run_cmd rm -rf "${PNPM_HOME_DIR}/store"
        ok "已清理 Linux 本地冗余 pnpm store: ${PNPM_HOME_DIR}/store"
      fi
    fi
  fi

  # 6.4 通过 pnpm env 安装/升级/切换官方精简版 Node.js（自带 npm / npx，且缓存复用宿主机 store）
  local existing_node="" existing_node_ver="" target_node_norm="" need_node_install=0
  if [[ -x "${pnpm_bin_dir}/node" ]]; then
    existing_node="${pnpm_bin_dir}/node"
  elif [[ -x "${PNPM_HOME_DIR}/node" ]]; then
    existing_node="${PNPM_HOME_DIR}/node"
  fi

  if [[ -n "$existing_node" ]]; then
    existing_node_ver="$("${existing_node}" -v 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    existing_node_ver="${existing_node_ver#v}"
    target_node_norm="${NODE_VERSION#v}"

    if [[ "$UPGRADE" -eq 1 ]]; then
      need_node_install=1
    elif [[ "$NODE_VERSION_EXPLICIT" -eq 1 || "$target_node_norm" != "lts" ]]; then
      if [[ "$target_node_norm" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] \
        && { [[ "$existing_node_ver" == "$target_node_norm" ]] || [[ "$existing_node_ver" == "${target_node_norm}."* ]]; }; then
        ok "Node.js 已匹配目标版本 (${NODE_VERSION}): v${existing_node_ver}"
      elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
        log "当前 Node.js (v${existing_node_ver}) 与目标版本 (${NODE_VERSION}) 不一致，准备切换..."
        need_node_install=1
      else
        warn "当前 Node.js (v${existing_node_ver}) 与目标版本 (${NODE_VERSION}) 不一致，因 --skip-install 跳过切换。"
      fi
    else
      ok "Node.js 已通过 pnpm env 安装: v${existing_node_ver}"
    fi
  elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
    need_node_install=1
  fi

  if [[ "$need_node_install" -eq 1 ]]; then
    local old_node_rel="" new_node_rel=""
    if [[ -L "${PNPM_HOME_DIR}/nodejs_current" ]]; then
      old_node_rel="$(readlink "${PNPM_HOME_DIR}/nodejs_current" 2>/dev/null || true)"
    fi
    log "通过 pnpm env 安装/切换官方精简版 Node.js (${NODE_VERSION})..."
    run_cmd "${pnpm_bin_dir}/pnpm" env use --global "$NODE_VERSION"
    if [[ "$DRY_RUN" -eq 0 ]]; then
      local installed_node="${pnpm_bin_dir}/node"
      [[ -x "$installed_node" ]] || installed_node="${PNPM_HOME_DIR}/node"
      if [[ -x "$installed_node" ]]; then
        ok "Node.js 就绪: $("${installed_node}" -v)"
      fi
      if [[ -L "${PNPM_HOME_DIR}/nodejs_current" ]]; then
        new_node_rel="$(readlink "${PNPM_HOME_DIR}/nodejs_current" 2>/dev/null || true)"
      fi
      # 升级/切换到新版本后自动清理旧版 Node.js 目录，避免模板机堆积多份 ~230 MB Node
      if [[ -n "$old_node_rel" && "$old_node_rel" == nodejs/* && "$old_node_rel" != "$new_node_rel" && -d "${PNPM_HOME_DIR}/${old_node_rel}" ]]; then
        rm -rf "${PNPM_HOME_DIR:?}/${old_node_rel:?}"
        ok "已清理旧版 Node.js 目录: ${PNPM_HOME_DIR}/${old_node_rel}"
      fi
    fi
  fi

  # 6.5 暴露全局入口到 /usr/local/bin，保证非交互式环境同样可用
  if [[ -x "${pnpm_bin_dir}/pnpm" || "$DRY_RUN" -eq 1 ]]; then
    local pnpm_wrapper
    pnpm_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
export PNPM_HOME="\${PNPM_HOME:-${PNPM_HOME_DIR}}"
exec "${pnpm_bin_dir}/pnpm" "\$@"
EOF
)
    install_managed_wrapper "/usr/local/bin/pnpm" "$pnpm_wrapper"

    local pnpx_wrapper
    pnpx_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
export PNPM_HOME="\${PNPM_HOME:-${PNPM_HOME_DIR}}"
exec "${pnpm_bin_dir}/pnpm" dlx "\$@"
EOF
)
    install_managed_wrapper "/usr/local/bin/pnpx" "$pnpx_wrapper"
  fi

  # node 为原生二进制，可直接软链；npm / npx 是依赖相对 dirname "$0" 的 shim，必须用包装脚本调用
  local node_target=""
  if [[ -x "${pnpm_bin_dir}/node" ]]; then
    node_target="${pnpm_bin_dir}/node"
  elif [[ -x "${PNPM_HOME_DIR}/node" ]]; then
    node_target="${PNPM_HOME_DIR}/node"
  fi
  if [[ -n "$node_target" ]]; then
    install_managed_symlink "$node_target" "/usr/local/bin/node"
  fi

  local shim_tool shim_target shim_wrapper
  for shim_tool in npm npx; do
    shim_target=""
    if [[ -x "${pnpm_bin_dir}/${shim_tool}" ]]; then
      shim_target="${pnpm_bin_dir}/${shim_tool}"
    elif [[ -x "${PNPM_HOME_DIR}/${shim_tool}" ]]; then
      shim_target="${PNPM_HOME_DIR}/${shim_tool}"
    fi
    if [[ -n "$shim_target" ]]; then
      shim_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
export PNPM_HOME="\${PNPM_HOME:-${PNPM_HOME_DIR}}"
exec "${shim_target}" "\$@"
EOF
)
      install_managed_wrapper "/usr/local/bin/${shim_tool}" "$shim_wrapper"
    fi
  done
}

# ------------------------------------------------------------------------------
# 7. Python (uv) + 宿主机共享 uv 缓存（TOML 配置 + 环境变量双保险）
# ------------------------------------------------------------------------------
detect_mac_uv_cache() {
  local mac_home="$1"
  if [[ -d "${mac_home}/.cache/uv" ]]; then
    printf '%s\n' "${mac_home}/.cache/uv"
  elif [[ -d "${mac_home}/Library/Caches/uv" ]]; then
    printf '%s\n' "${mac_home}/Library/Caches/uv"
  else
    printf '%s\n' "${mac_home}/.cache/uv"
  fi
}

setup_python_uv() {
  local mac_home="$1"

  if [[ -x "${HOME}/.local/bin/uv" ]]; then
    if [[ "$UPGRADE" -eq 1 ]]; then
      log "检查并升级 uv..."
      run_cmd "${HOME}/.local/bin/uv" self update || warn "uv self update 失败，继续执行后续步骤。"
    fi
    ok "uv 就绪: $("${HOME}/.local/bin/uv" --version)"
  elif [[ "$SKIP_INSTALL" -eq 0 ]]; then
    log "安装 uv (Python 版本与包管理器) 到 ~/.local/bin ..."
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '\033[1;36m[DRY ]\033[0m curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh\n'
    else
      mkdir -p "${HOME}/.local/bin"
      curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh
      ok "uv 安装完成: $("${HOME}/.local/bin/uv" --version 2>/dev/null || echo '已写入 ~/.local/bin')"
    fi
  fi

  local mac_uv_cache
  mac_uv_cache="$(detect_mac_uv_cache "$mac_home")"
  if [[ ! -d "$mac_uv_cache" ]]; then
    run_cmd mkdir -p "$mac_uv_cache" 2>/dev/null || true
  fi

  # 写入 ~/.config/uv/uv.toml，确保无环境变量的非交互式环境也使用宿主机共享缓存
  local uv_toml_block
  uv_toml_block=$(cat <<EOF
cache-dir = "${mac_uv_cache}"
EOF
)
  upsert_managed_block "${HOME}/.config/uv/uv.toml" "$uv_toml_block" 0

  # 暴露全局入口到 /usr/local/bin
  local tool
  for tool in uv uvx; do
    if [[ -x "${HOME}/.local/bin/${tool}" ]]; then
      install_managed_symlink "${HOME}/.local/bin/${tool}" "/usr/local/bin/${tool}"
    fi
  done
}

# ------------------------------------------------------------------------------
# 8. 宿主机 CLI 链接 (`mac link`) 与 Git 免配置复用
#    说明：`mac link` 写入 /opt/orbstack-guest/data/bin/cmdlinks，该目录在所有
#          OrbStack Linux VM 间全局共享且 PATH 优先级高于 /usr/local/bin 与 /usr/bin。
#          因此本脚本对全局 mac link 采用“只增不自动 unlink”策略，避免单机变更
#          连带破坏其他虚拟机（尤其是模板机 + orb clone 多 VM 场景）。
# ------------------------------------------------------------------------------
setup_mac_links() {
  if ! command -v macctl >/dev/null 2>&1; then
    warn "未检测到 macctl，跳过宿主机命令 mac link。"
    return 0
  fi

  local cmdlinks_dir="/opt/orbstack-guest/data/bin/cmdlinks"
  local mac_link_tools=()
  read -r -a mac_link_tools <<< "$MAC_LINK_TOOLS_STR" || true
  local normalized_tools=" ${mac_link_tools[*]:-} "

  # 清理本机已从当前白名单移除的 /usr/local/bin 软链（不自动执行全局 macctl unlink，避免影响其他 VM）
  local existing_bin existing_target existing_tool
  for existing_bin in /usr/local/bin/*; do
    [[ -L "$existing_bin" ]] || continue
    existing_target="$(readlink "$existing_bin")"
    [[ "$existing_target" == "${cmdlinks_dir}/"* ]] || continue
    existing_tool="$(basename "$existing_bin")"
    case "$normalized_tools" in
      *" ${existing_tool} "*) continue ;;
    esac
    log "移除本机已不在白名单中的入口: ${existing_bin}（保留全局 mac link）"
    run_sudo rm -f "$existing_bin"
    if [[ "$DRY_RUN" -eq 0 ]]; then
      ok "已移除本机入口: ${existing_bin}（全局 mac link 仍保留以免影响其他 VM，如需全局取消请手动执行: mac unlink ${existing_tool}）"
    fi
  done

  local tool
  for tool in "${mac_link_tools[@]}"; do
    [[ -n "$tool" ]] || continue
    case " ${ACTIVE_MAC_LINKS[*]:-} " in
      *" ${tool} "*) continue ;;
    esac
    # 检查宿主机是否存在该命令
    if ! mac which "$tool" </dev/null >/dev/null 2>&1; then
      warn "宿主机未找到命令 '${tool}'，跳过 mac link ${tool}"
      continue
    fi

    # 检查是否已存在非本脚本管理的同名本地命令（独立文件或外部软链）
    if [[ -e "/usr/local/bin/${tool}" || -L "/usr/local/bin/${tool}" ]] && ! is_managed_bin "/usr/local/bin/${tool}"; then
      warn "/usr/local/bin/${tool} 已存在非本脚本管理的命令，跳过 mac link ${tool}"
      continue
    fi

    if [[ -e "${cmdlinks_dir}/${tool}" || -L "${cmdlinks_dir}/${tool}" ]]; then
      ok "宿主机命令已全局链接: ${tool} -> ${cmdlinks_dir}/${tool}"
    else
      log "全局链接宿主机命令: macctl link ${tool}"
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\033[1;36m[DRY ]\033[0m macctl link %s\n' "$tool"
      else
        if macctl link "$tool" </dev/null 2>/dev/null || run_sudo macctl link "$tool" </dev/null; then
          ok "已全局链接宿主机命令: ${tool}"
        else
          warn "macctl link ${tool} 失败，请手动检查权限或宿主机命令。"
          continue
        fi
      fi
    fi

    ACTIVE_MAC_LINKS+=("$tool")

    # 同步暴露到 /usr/local/bin，确保非交互式最小 PATH (如 sh -c / cron / git hooks) 也能找到
    if [[ -e "${cmdlinks_dir}/${tool}" || -L "${cmdlinks_dir}/${tool}" || "$DRY_RUN" -eq 1 ]]; then
      install_managed_symlink "${cmdlinks_dir}/${tool}" "/usr/local/bin/${tool}"
    fi
  done
}

setup_git_config() {
  local mac_home="$1"
  local mac_gitconfig="${mac_home}/.gitconfig"

  local gh_cmd="gh"
  if [[ -x "/usr/local/bin/gh" ]]; then
    gh_cmd="/usr/local/bin/gh"
  elif command -v gh >/dev/null 2>&1; then
    gh_cmd="$(command -v gh)"
  fi

  local git_block=""
  if [[ -f "$mac_gitconfig" ]]; then
    git_block+="[include]"$'\n'
    git_block+=$'\t'"path = ${mac_gitconfig}"$'\n'
  else
    warn "未找到宿主机 ${mac_gitconfig}，跳过 [include] 继承。"
  fi

  # 覆盖 macOS 专属 credential helper（如 osxkeychain 或 /opt/homebrew/bin/gh），统一走宿主机 gh Keychain
  if [[ -x "/usr/local/bin/gh" ]] || command -v gh >/dev/null 2>&1 || [[ "$DRY_RUN" -eq 1 ]]; then
    git_block+="[credential]"$'\n'
    git_block+=$'\t'"helper ="$'\n'
    git_block+=$'\t'"helper = !${gh_cmd} auth git-credential"$'\n'
    git_block+="[credential \"https://github.com\"]"$'\n'
    git_block+=$'\t'"helper ="$'\n'
    git_block+=$'\t'"helper = !${gh_cmd} auth git-credential"$'\n'
  fi

  # 允许操作宿主机挂载目录 /Users/... 中的 git 仓库
  git_block+="[safe]"$'\n'
  git_block+=$'\t'"directory = *"

  upsert_managed_block "${HOME}/.gitconfig" "$git_block" 0

  # 若宿主机有全局 gitignore，一并软链共享
  if [[ -f "${mac_home}/.gitignore_global" ]]; then
    safe_symlink "${mac_home}/.gitignore_global" "${HOME}/.gitignore_global" 0
  fi
}

# ------------------------------------------------------------------------------
# 9. Antigravity 全局规则与 Skill 共享（宿主机保留单一事实源，仅聚焦 ~/.gemini）
# ------------------------------------------------------------------------------
antigravity_manifest_has_path() {
  local manifest_json="$1"
  local target_dir="$2"
  [[ -s "$manifest_json" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  jq -e --arg dir "$target_dir" 'type == "object" and (.entries | type == "array") and any(.entries[]; type == "object" and (.path | type == "string") and ((.path | sub("/+$"; "")) == ($dir | sub("/+$"; ""))))' "$manifest_json" >/dev/null 2>&1
}

upsert_antigravity_manifest_json() {
  local manifest_json="$1"
  local target_dir="$2"
  local label="$3"

  if ! command -v jq >/dev/null 2>&1; then
    if [[ "$DRY_RUN" -eq 1 && "$SKIP_INSTALL" -eq 0 ]]; then
      printf '\033[1;36m[DRY ]\033[0m 更新 %s，注册宿主机目录: %s\n' "$manifest_json" "$target_dir"
      return 0
    fi
    warn "未检测到 jq，跳过更新 ${manifest_json}"
    return 0
  fi

  local exists_nonempty=0
  if [[ -s "$manifest_json" ]]; then
    exists_nonempty=1
    if ! jq -e 'type == "object" and (.entries == null or (.entries | type == "array"))' "$manifest_json" >/dev/null 2>&1; then
      warn "检测到现有 ${manifest_json} 格式无效（需为含 entries 数组的 JSON 对象），跳过自动更新以避免覆盖"
      return 0
    fi
    if antigravity_manifest_has_path "$manifest_json" "$target_dir"; then
      ok "Antigravity ${label} 已包含宿主机目录（无需修改）: ${target_dir}"
      return 0
    fi
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 更新 %s，注册宿主机目录: %s\n' "$manifest_json" "$target_dir"
    return 0
  fi

  local cfg_dir tmp_file
  cfg_dir="$(dirname "$manifest_json")"
  mkdir -p "$cfg_dir"
  tmp_file="$(mktemp "${cfg_dir}/.$(basename "$manifest_json").XXXXXX")"

  if [[ "$exists_nonempty" -eq 1 ]]; then
    if ! jq --arg dir "$target_dir" '.entries = ((.entries // []) + [{"path": $dir}])' "$manifest_json" > "$tmp_file"; then
      rm -f "$tmp_file"
      err "更新 ${manifest_json} 失败"
      return 1
    fi
  else
    if ! jq -n --arg dir "$target_dir" '{entries: [{path: $dir}]}' > "$tmp_file"; then
      rm -f "$tmp_file"
      err "生成 ${manifest_json} 失败"
      return 1
    fi
  fi

  mv "$tmp_file" "$manifest_json"
  ok "已配置 Antigravity ${label}: ${manifest_json} -> ${target_dir}"
}

find_antigravity_symlink_ancestor() {
  local rules_dir check_dir
  rules_dir="$(dirname "$ANTIGRAVITY_VM_RULE_FILE")"
  for check_dir in "${HOME}/.gemini" "${HOME}/.gemini/config" "$rules_dir"; do
    if [[ -L "$check_dir" ]]; then
      printf '%s\n' "$check_dir"
      return 0
    fi
  done
  return 1
}

is_managed_antigravity_vm_rule() {
  local rule_path="$ANTIGRAVITY_VM_RULE_FILE"
  if find_antigravity_symlink_ancestor >/dev/null 2>&1; then
    return 1
  fi
  [[ ! -L "$rule_path" && -f "$rule_path" ]] && grep -qF "$MD_MANAGED_MARK" "$rule_path" 2>/dev/null
}

install_antigravity_vm_rule() {
  local rule_path="$ANTIGRAVITY_VM_RULE_FILE"
  local rules_dir symlink_ancestor
  rules_dir="$(dirname "$rule_path")"

  # 防御软链穿透：若用户手动将 ~/.gemini 或其子目录软链到了宿主机，绝不向其中写入 VM 专属规则
  symlink_ancestor="$(find_antigravity_symlink_ancestor || true)"
  if [[ -n "$symlink_ancestor" ]]; then
    warn "跳过写入 Antigravity VM 专属规则：${symlink_ancestor} 当前为软链（$(readlink "$symlink_ancestor")），避免误写入外部目录"
    return 0
  fi

  if [[ -L "$rule_path" || ( -e "$rule_path" && ! -f "$rule_path" ) ]]; then
    warn "跳过 ${rule_path}（已存在非本脚本管理的软链或非常规文件）"
    return 0
  elif [[ -e "$rule_path" ]] && ! grep -qF "$MD_MANAGED_MARK" "$rule_path" 2>/dev/null; then
    warn "跳过 ${rule_path}（已存在非本脚本管理的规则文件）"
    return 0
  fi

  local rule_body rule_content
  rule_body=$(cat <<'EOF'
---
trigger: always_on
description: "OrbStack Linux VM shared-host boundaries and mac-link pitfalls"
---

# OrbStack Linux VM 边界约束

当前运行于 **OrbStack Linux 虚拟机**（macOS 宿主机挂载于 `/Users` 与 `/mnt/mac`）：

- **宿主机共享目录**：`/Users` 与 `/mnt/mac` 为 macOS 宿主机实时共享挂载（修改直接作用于宿主机）；在其中操作含原生二进制的依赖（如 `.venv`、`node_modules`）时注意避免与 macOS 环境互踩，需隔离 Linux Python 虚拟环境时优先设置 `UV_PROJECT_ENVIRONMENT=.venv-linux`。
- **宿主机 `mac link` 边界**：`/opt/orbstack-guest/data/bin/cmdlinks` 下通过 `mac link` 链接的命令实际在 macOS 宿主机执行——**无法访问 Linux `/tmp`（tmpfs）及 `/proc`、`/dev/fd`、`/etc`**（临时文件改走 stdin 或 `/home`）；Linux 环境变量默认不透传（需 `ORBENV=VAR1:VAR2`）；**勿执行全局 `mac link` / `mac unlink`**（影响全部 VM）；Docker 引擎由宿主机 OrbStack 提供，VM 内无本地 `dockerd`。
EOF
)
  rule_content="${rule_body}"$'\n\n'"${MD_MANAGED_MARK}"

  if [[ -f "$rule_path" ]] && printf '%s\n' "$rule_content" | cmp -s - "$rule_path"; then
    ok "Antigravity VM 专属规则已是最新（无需修改）: ${rule_path}"
    return 0
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 写入 Antigravity VM 专属规则: %s\n' "$rule_path"
    return 0
  fi

  mkdir -p "$rules_dir"
  local tmp_file
  tmp_file="$(mktemp "${rules_dir}/.$(basename "$rule_path").XXXXXX")"
  if ! { printf '%s\n' "$rule_content" > "$tmp_file" && chmod 644 "$tmp_file" && mv -f "$tmp_file" "$rule_path"; }; then
    rm -f "$tmp_file"
    err "更新 Antigravity VM 专属规则失败: ${rule_path}"
    return 1
  fi
  ok "已更新 Antigravity VM 专属规则: ${rule_path}"
}

setup_antigravity_config() {
  local mac_home="$1"
  local mac_gemini_dir="${mac_home}/.gemini"

  if [[ ! -d "$mac_gemini_dir" && ! -d "${HOME}/.gemini" && ! -x "${HOME}/.local/bin/agy" ]] && ! command -v agy >/dev/null 2>&1; then
    return 0
  fi

  if [[ -d "$mac_gemini_dir" ]]; then
    # 9.1 全局单文件规则：仅软链宿主机实际存在的非空 AGENTS.md / GEMINI.md（忽略 0 字节占位文件）
    local rule_file
    for rule_file in AGENTS.md GEMINI.md; do
      if [[ -f "${mac_gemini_dir}/${rule_file}" && -s "${mac_gemini_dir}/${rule_file}" ]]; then
        safe_symlink "${mac_gemini_dir}/${rule_file}" "${HOME}/.gemini/${rule_file}" 0
      fi
    done

    # 9.2 全局模块化规则目录（按需：仅当宿主机存在 ~/.gemini/config/rules 时通过 rules.json 注册）
    if [[ -d "${mac_gemini_dir}/config/rules" ]]; then
      upsert_antigravity_manifest_json "${HOME}/.gemini/config/rules.json" "${mac_gemini_dir}/config/rules" "rules.json"
    fi

    # 9.3 全局 Skills 目录：通过原生 ~/.gemini/config/skills.json 引用宿主机目录（不软链目录）
    if [[ -d "${mac_gemini_dir}/config" ]]; then
      local mac_skills_dir="${mac_gemini_dir}/config/skills"
      if [[ ! -d "$mac_skills_dir" ]]; then
        run_cmd mkdir -p "$mac_skills_dir" 2>/dev/null || true
      fi
      if [[ -d "$mac_skills_dir" || "$DRY_RUN" -eq 1 ]]; then
        upsert_antigravity_manifest_json "${HOME}/.gemini/config/skills.json" "$mac_skills_dir" "skills.json"
      fi
    fi
  fi

  # 9.4 VM 专属环境约束规则：写入原生 ~/.gemini/config/rules/orbstack-dev-env.md（与宿主机彻底隔离）
  install_antigravity_vm_rule
}

# ------------------------------------------------------------------------------
# 10. 全场景 Shell / Profile 环境变量配置（zshenv / zshrc / bashrc / profile / profile.d）
# ------------------------------------------------------------------------------
setup_shell_profiles() {
  local mac_home="$1"
  local mac_uv_cache
  mac_uv_cache="$(detect_mac_uv_cache "$mac_home")"

  local term_fallback_body zshenv_block
  term_fallback_body=$(cat <<'EOF'
case "${TERM:-}" in
  ""|dumb|emacs|xterm|xterm-256color|screen|screen-256color|linux|vt100|vt220) ;;
  *)
    if command -v infocmp >/dev/null 2>&1 \
      && ! infocmp "$TERM" >/dev/null 2>&1 \
      && infocmp xterm-256color >/dev/null 2>&1; then
      export TERM=xterm-256color
    fi
    ;;
esac
EOF
)
  zshenv_block=$(cat <<EOF
# 终端能力兜底：SSH 透传 xterm-ghostty / xterm-kitty / wezterm / alacritty 等
# 且本机未安装对应 terminfo 时自动回退为 xterm-256color（早于 /etc/zsh/zshrc 生效，
# 避免 ZLE、方向键、插件与 TUI 显示错乱）；若已安装对应 terminfo 则原样保留 \$TERM
${term_fallback_body}
EOF
)

  local profile_block
  profile_block=$(cat <<EOF
# 1. SDKMAN & Java (由 Linux 独立 SDKMAN 托管，支持随时 sdk default 切换并全局生效)
export SDKMAN_DIR="\$HOME/.sdkman"
if [ -d "\$SDKMAN_DIR/candidates/java/current/bin" ]; then
  export JAVA_HOME="\$SDKMAN_DIR/candidates/java/current"
  if [ -x "\$JAVA_HOME/bin/native-image" ]; then
    export GRAALVM_HOME="\$JAVA_HOME"
  fi
  case ":\$PATH:" in
    *":\$JAVA_HOME/bin:"*) ;;
    *) export PATH="\$JAVA_HOME/bin:\$PATH" ;;
  esac
fi
if [ -n "\${BASH_VERSION:-}\${ZSH_VERSION:-}" ] && ! command -v sdk >/dev/null 2>&1 && [ -s "\$SDKMAN_DIR/bin/sdkman-init.sh" ]; then
  # shellcheck disable=SC1091
  . "\$SDKMAN_DIR/bin/sdkman-init.sh"
fi

# 2. pnpm & Node.js (pnpm env 托管)
if [ -d "\$HOME/.local/share/pnpm" ]; then
  export PNPM_HOME="\$HOME/.local/share/pnpm"
  if [ -d "\$PNPM_HOME/bin" ]; then
    case ":\$PATH:" in
      *":\$PNPM_HOME/bin:"*) ;;
      *) export PATH="\$PNPM_HOME/bin:\$PATH" ;;
    esac
  fi
  case ":\$PATH:" in
    *":\$PNPM_HOME:"*) ;;
    *) export PATH="\$PNPM_HOME:\$PATH" ;;
  esac
fi

# 3. Linux 本地用户工具目录 (~/.local/bin)
case ":\$PATH:" in
  *":\$HOME/.local/bin:"*) ;;
  *) export PATH="\$HOME/.local/bin:\$PATH" ;;
esac

# 4. uv 使用宿主机跨平台共享缓存（纯 Python wheel/元数据/sdist 共享，与 /Users 仓库同盘）
if [ -d "${mac_uv_cache}" ]; then
  export UV_CACHE_DIR="${mac_uv_cache}"
fi

# 5. 终端能力兜底（SSH 透传缺失 terminfo 的 TERM 时自动回退为 xterm-256color）
${term_fallback_body}
EOF
)

  local interactive_aliases_block
  interactive_aliases_block=$(cat <<'EOF'
# 6. 交互式常用别名与配色（bash / zsh 通用）
case $- in
  *i*)
    if command -v dircolors >/dev/null 2>&1 && [ -z "${LS_COLORS:-}" ]; then
      if [ -r "$HOME/.dircolors" ]; then
        eval "$(dircolors -b "$HOME/.dircolors")"
      else
        eval "$(dircolors -b)"
      fi
    fi
    alias ls='ls --color=auto'
    alias ll='ls -lah --color=auto --group-directories-first --time-style=long-iso'
    alias la='ls -A --color=auto'
    alias grep='grep --color=auto'
    ;;
esac
EOF
)

  local bashrc_block
  bashrc_block="${profile_block}"$'\n\n'"${interactive_aliases_block}"

  upsert_managed_block "${HOME}/.bashrc" "$bashrc_block" 0
  upsert_managed_block "${HOME}/.profile" "$profile_block" 0

  if [[ "$INSTALL_ZSH" -eq 1 ]] && { command -v zsh >/dev/null 2>&1 || [[ "$DRY_RUN" -eq 1 ]]; }; then
    local zsh_interactive_block zshrc_block
    zsh_interactive_block=$(cat <<'EOF'
# 7. Zsh 交互式体验（历史持久化 + 补全 + autosuggestions + syntax-highlighting）
if [[ -o interactive ]]; then
  HISTFILE="${HISTFILE:-$HOME/.zsh_history}"
  HISTSIZE=50000
  SAVEHIST=50000
  setopt HIST_IGNORE_DUPS HIST_IGNORE_SPACE SHARE_HISTORY

  autoload -Uz compinit
  if [[ -f "$HOME/.zcompdump" ]]; then
    compinit -C
  else
    compinit -i
  fi
  if [[ -n "${LS_COLORS:-}" ]]; then
    zstyle ':completion:*:default' list-colors "${(s.:.)LS_COLORS}"
  fi

  bindkey -e
  bindkey '^[[3~' delete-char
  bindkey '^[[H' beginning-of-line
  bindkey '^[[F' end-of-line
  bindkey '^[[1~' beginning-of-line
  bindkey '^[[4~' end-of-line
  bindkey '^[OH' beginning-of-line
  bindkey '^[OF' end-of-line
  bindkey '^[[1;5C' forward-word
  bindkey '^[[1;5D' backward-word
  bindkey '^[[A' history-beginning-search-backward
  bindkey '^[[B' history-beginning-search-forward
  bindkey '^[OA' history-beginning-search-backward
  bindkey '^[OB' history-beginning-search-forward

  if [[ "${TERM:-}" != "dumb" ]]; then
    if [[ -z "${PROMPT:-}" || "${PROMPT}" == "%m%# " ]]; then
      PROMPT='%F{green}%n@%m%f:%F{blue}%~%f%# '
    fi

    if [[ -r /usr/share/zsh-autosuggestions/zsh-autosuggestions.zsh ]]; then
      source /usr/share/zsh-autosuggestions/zsh-autosuggestions.zsh
    fi
    # zsh-syntax-highlighting 必须放在最后加载
    if [[ -r /usr/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ]]; then
      source /usr/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh
    fi
  fi
fi
EOF
)
    zshrc_block="${bashrc_block}"$'\n\n'"${zsh_interactive_block}"
    # ~/.zshenv 早于 /etc/zsh/zshrc 加载，确保系统级 terminfo 键位与 smkx/rmkx 在 SSH 登录后正常初始化
    upsert_managed_block "${HOME}/.zshenv" "$zshenv_block" 0
    upsert_managed_block "${HOME}/.zshrc" "$zshrc_block" 0
  else
    if [[ -f "${HOME}/.zshenv" ]]; then
      upsert_managed_block "${HOME}/.zshenv" "$zshenv_block" 0
    fi
    if [[ -f "${HOME}/.zshrc" ]]; then
      upsert_managed_block "${HOME}/.zshrc" "$bashrc_block" 0
    fi
  fi

  # 同步写入 /etc/profile.d，覆盖登录 Shell
  upsert_managed_block "$PROFILE_D_FILE" "$profile_block" 1
}

setup_default_zsh() {
  [[ "$INSTALL_ZSH" -eq 1 ]] || return 0

  local zsh_bin="" candidate
  for candidate in "/usr/bin/zsh" "/bin/zsh" "$(command -v zsh 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      if [[ -r /etc/shells ]] && grep -qxF "$candidate" /etc/shells 2>/dev/null; then
        zsh_bin="$candidate"
        break
      elif [[ -z "$zsh_bin" ]]; then
        zsh_bin="$candidate"
      fi
    fi
  done

  if [[ -z "$zsh_bin" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '\033[1;36m[DRY ]\033[0m sudo chsh -s /usr/bin/zsh %s\n' "$(id -un)"
    else
      warn "未找到可用的 zsh，跳过切换默认登录 Shell。"
    fi
    return 0
  fi

  local target_user current_shell
  target_user="$(id -un)"
  current_shell="$(getent passwd "$target_user" 2>/dev/null | cut -d: -f7 || true)"

  if [[ "$current_shell" == "$zsh_bin" || "$current_shell" == */zsh ]]; then
    ok "默认登录 Shell 已是 zsh: ${current_shell}"
    return 0
  fi

  log "切换用户 ${target_user} 的默认登录 Shell: ${current_shell:-unknown} -> ${zsh_bin}"
  if run_sudo chsh -s "$zsh_bin" "$target_user" </dev/null; then
    ok "默认登录 Shell 已切换为: ${zsh_bin}（新终端自动生效，当前终端可执行: exec zsh）"
  else
    warn "切换默认 Shell 失败，可手动执行: sudo chsh -s ${zsh_bin} ${target_user}"
  fi
}

# ------------------------------------------------------------------------------
# 11. 主流程
# ------------------------------------------------------------------------------
main() {
  log "开始配置 OrbStack Linux 极简共享开发环境..."

  local mac_home
  mac_home="$(detect_mac_home)"
  ok "检测到 macOS 用户目录: ${mac_home}"

  if [[ "$SKIP_INSTALL" -eq 0 ]]; then
    install_base_apt_packages
  else
    log "已指定 --skip-install，跳过软件下载与安装步骤。"
  fi

  setup_base_tool_links
  install_jdk
  setup_maven_and_gradle "$mac_home"
  setup_node_and_pnpm "$mac_home"
  setup_python_uv "$mac_home"
  setup_mac_links
  setup_git_config "$mac_home"
  setup_antigravity_config "$mac_home"
  setup_shell_profiles "$mac_home"
  setup_default_zsh

  # 刷新当前进程环境变量以便下方摘要准确输出
  export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}"
  if [[ -d "${JDK_CURRENT_LINK}/bin" ]]; then
    export JAVA_HOME="${JDK_CURRENT_LINK}"
    export PATH="${JAVA_HOME}/bin:${PATH}"
  fi
  local summary_uv_cache
  summary_uv_cache="$(detect_mac_uv_cache "$mac_home")"
  if [[ -d "$summary_uv_cache" ]]; then
    export UV_CACHE_DIR="$summary_uv_cache"
  fi

  echo
  echo "========================================================================"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    ok "Dry-Run 预览完成（未做任何实际修改）。"
  else
    ok "全部配置完成！请执行以下命令使当前终端立即生效（新终端自动生效）："
    if [[ "$INSTALL_ZSH" -eq 1 ]] && command -v zsh >/dev/null 2>&1; then
      echo "    exec zsh        # 立即进入配置好的 zsh（含历史建议与语法高亮）"
    else
      echo "    source ~/.bashrc"
    fi
    echo
    echo "当前环境验证摘要："
    if command -v zsh >/dev/null 2>&1; then
      local login_shell zsh_plugins=""
      login_shell="$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f7 || true)"
      if [[ -r /usr/share/zsh-autosuggestions/zsh-autosuggestions.zsh ]]; then
        zsh_plugins+="autosuggestions"
      fi
      if [[ -r /usr/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ]]; then
        if [[ -n "$zsh_plugins" ]]; then
          zsh_plugins+=" + "
        fi
        zsh_plugins+="syntax-highlighting"
      fi
      echo "  - Shell       : $(zsh --version) (${zsh_plugins:-plain}, login: ${login_shell:-unknown})"
    fi
    command -v java         >/dev/null 2>&1 && echo "  - Java        : $(java -version 2>&1 | head -n 1 || true)"
    command -v native-image >/dev/null 2>&1 && echo "  - GraalVM AOT : $(native-image --version 2>&1 | head -n 1 || true)"
    command -v mvn          >/dev/null 2>&1 && echo "  - Maven       : $(mvn -version 2>&1 | head -n 1 || true)"
    command -v quarkus      >/dev/null 2>&1 && echo "  - Quarkus CLI : $(cd /tmp && quarkus --version 2>&1 | head -n 1 || true) (Linux JVM)"
    command -v node         >/dev/null 2>&1 && echo "  - Node.js     : $(node -v)"
    command -v pnpm         >/dev/null 2>&1 && echo "  - pnpm        : $(pnpm --version) (store: $(pnpm store path 2>/dev/null || echo 'configured'))"
    command -v python3      >/dev/null 2>&1 && echo "  - Python      : $(python3 --version 2>&1 | head -n 1 || true)"
    command -v uv           >/dev/null 2>&1 && echo "  - uv          : $(uv --version) (cache: $(uv cache dir 2>/dev/null || echo 'configured'))"
    command -v git          >/dev/null 2>&1 && echo "  - Git         : $(git --version) ($(git config user.name 2>/dev/null || echo '?') <$(git config user.email 2>/dev/null || echo '?')>)"
    if [[ ${#ACTIVE_MAC_LINKS[@]} -gt 0 ]]; then
      echo "  - Mac links   : ${ACTIVE_MAC_LINKS[*]}"
    fi
    [[ -L "${HOME}/.m2" ]] && echo "  - Maven repo  : ~/.m2 -> $(readlink "${HOME}/.m2")"
    [[ -L "${HOME}/.gradle/caches/modules-2" ]] && echo "  - Gradle deps : ~/.gradle/caches/modules-2 -> $(readlink "${HOME}/.gradle/caches/modules-2")"
    [[ -L "${HOME}/.gradle/wrapper/dists" ]] && echo "  - Gradle dist : ~/.gradle/wrapper/dists -> $(readlink "${HOME}/.gradle/wrapper/dists")"
    local agy_rule_file
    for agy_rule_file in AGENTS.md GEMINI.md; do
      [[ -L "${HOME}/.gemini/${agy_rule_file}" ]] && echo "  - Agy rules   : ~/.gemini/${agy_rule_file} -> $(readlink "${HOME}/.gemini/${agy_rule_file}")"
    done
    if antigravity_manifest_has_path "${HOME}/.gemini/config/rules.json" "${mac_home}/.gemini/config/rules"; then
      echo "  - Agy rules.d : ~/.gemini/config/rules.json -> ${mac_home}/.gemini/config/rules"
    fi
    if antigravity_manifest_has_path "${HOME}/.gemini/config/skills.json" "${mac_home}/.gemini/config/skills"; then
      echo "  - Agy skills  : ~/.gemini/config/skills.json -> ${mac_home}/.gemini/config/skills"
    fi
    if is_managed_antigravity_vm_rule; then
      echo "  - Agy VM rule : ~/.gemini/config/rules/orbstack-dev-env.md (always_on, VM-only)"
    fi
    echo
    echo "提示：代码库位于宿主机 /Users/... 时，如在同一项目交替在 macOS 与 Linux 运行 Python/Node，"
    echo "      共享缓存完全安全；若需隔离 Linux 专属虚拟环境，可按需设置 UV_PROJECT_ENVIRONMENT=.venv-linux。"
  fi
  echo "========================================================================"
}

main "$@"
