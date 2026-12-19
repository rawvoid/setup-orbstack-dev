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
#      - 宿主机 CLI 与登录态：仅通过 `mac link` 精准白名单全局链接（默认 gh/docker/actionlint/shellcheck/adb/fastboot/redis-cli），
#        不把宿主机 Homebrew 目录塞进 PATH，避免构建脚本或工具误命中 macOS 侧二进制
#      - Git 配置与鉴权：保留 Linux 原生 git，[include] 继承宿主机 .gitconfig，
#        HTTPS 自动复用宿主机 gh Keychain，SSH 自动复用 OrbStack SSH Agent 转发
#   2. 极致精简 Linux 原生核心运行时（告别 APT 依赖膨胀）：
#      - Java：Linux 独立 SDKMAN 管理 Oracle GraalVM 25（默认含 gcc/make/zlib1g-dev，开箱支持 native-image，随时 sdk 切换多版本）
#      - Node/pnpm：独立单文件版 pnpm（精确对齐宿主机版本）+ `pnpm env` 管理官方精简 Node.js（零 Debian npm 垃圾包）
#      - Python：极简 python3 + 独立单文件版 uv（共享宿主机缓存）
#      - 交互式 Shell：默认安装并切换至轻量 zsh + zsh-autosuggestions + zsh-syntax-highlighting（支持 --no-zsh 跳过）
#   3. 任何环境下都能稳定使用：
#      - 同步配置 ~/.zshrc、~/.bashrc、~/.profile、/etc/profile.d/、
#        ~/.config/uv/uv.toml、~/.config/pnpm/rc、~/.npmrc 与 /usr/local/bin 入口
#      - 交互式 Shell（zsh/bash）、非交互式 sh -c、Git Hooks、AI Agent 全部开箱即用
#      - 幂等可重复运行，内置 --upgrade 模板机升级、--dry-run 预览与 --revert 无损还原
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
#   ~/setup-orbstack-dev.sh --revert               # 无损还原脚本创建的配置与链接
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
REVERT=0

STATE_DIR="${HOME}/.local/share/orbstack-dev-env"
MANAGED_BINS_FILE="${STATE_DIR}/managed-bins.txt"
MAC_LINKS_FILE="${STATE_DIR}/mac-links.txt"
ORIG_SHELL_FILE="${STATE_DIR}/orig-shell.txt"
SDKMAN_DIR_PATH="${HOME}/.sdkman"
JDK_CURRENT_LINK="${SDKMAN_DIR_PATH}/candidates/java/current"
PNPM_HOME_DIR="${HOME}/.local/share/pnpm"
PROFILE_D_FILE="/etc/profile.d/orbstack-dev-env.sh"

BLOCK_START="# >>> orbstack-dev-env >>>"
BLOCK_END="# <<< orbstack-dev-env <<<"
WRAPPER_MARK="# managed-by: orbstack-dev-env"

usage() {
  cat <<'EOF'
用法: setup-orbstack-dev.sh [选项]

选项:
  --mac-user <name>            指定 macOS 用户名（默认自动探测）
  --node-version <ver>         指定通过 pnpm env 安装的 Node 版本（默认: lts）
  --pnpm-version <ver|auto>    指定 pnpm 版本（默认: auto，精确对齐宿主机版本以共享 store）
  --mac-links "<cmd1 cmd2>"    指定通过 mac link 链接的宿主机白名单命令（默认: "gh docker actionlint shellcheck adb fastboot redis-cli"）
  --no-zsh                     跳过安装与切换 zsh（保持当前默认登录 Shell）
  --upgrade                    升级 APT 与已安装的 GraalVM / Node / pnpm(对齐宿主机) / uv 并清理旧版（适合模板机维护）
  --skip-install               跳过软件安装，仅配置软链、共享缓存、Git 与环境变量
  --dry-run                    仅打印将要执行的操作，不做任何修改
  --revert                     无损还原脚本创建的所有软链、配置、mac link 与用户级工具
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
    --revert)
      REVERT=1; shift ;;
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

ensure_state_dir() {
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  mkdir -p "$STATE_DIR"
  touch "$MANAGED_BINS_FILE" "$MAC_LINKS_FILE"
}

record_unique_line() {
  local file="$1"
  local value="$2"
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  ensure_state_dir
  if ! grep -qxF "$value" "$file" 2>/dev/null; then
    printf '%s\n' "$value" >> "$file"
  fi
}

remove_recorded_line() {
  local file="$1"
  local value="$2"
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  [[ -f "$file" ]] || return 0
  local tmp_file
  tmp_file="$(mktemp)"
  grep -vxF "$value" "$file" > "$tmp_file" || true
  mv "$tmp_file" "$file"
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

# 安全移除由本脚本管理的软链（绝不误删宿主机内容），若有 .bak 备份则尝试恢复
safe_unlink_mac_symlink() {
  local dst="$1"
  local mac_home="$2"

  if [[ -L "$dst" ]]; then
    local target
    target="$(readlink "$dst")"
    if [[ -z "$mac_home" || "$target" == "${mac_home}"* || "$target" == "/Users/"* || "$target" == "/mnt/mac/Users/"* ]]; then
      run_cmd unlink "$dst"
      ok "已移除软链: ${dst} (原指向 ${target})"
      # 查找最近一次备份并恢复（纯 bash 比较，避免 ls 解析文件名隐患）
      local latest_bak="" bak
      for bak in "${dst}.bak."*; do
        [[ -e "$bak" || -L "$bak" ]] || continue
        if [[ -z "$latest_bak" || "$bak" -nt "$latest_bak" ]]; then
          latest_bak="$bak"
        fi
      done
      if [[ -n "$latest_bak" ]]; then
        run_cmd mv "$latest_bak" "$dst"
        ok "已恢复原备份: ${latest_bak} -> ${dst}"
      fi
    else
      warn "跳过非宿主机软链: ${dst} -> ${target}"
    fi
  fi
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

remove_managed_block() {
  local target_file="$1"
  local use_sudo="${2:-0}"

  [[ -f "$target_file" ]] || return 0
  grep -qF "$BLOCK_START" "$target_file" || return 0

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 移除配置块: %s\n' "$target_file"
    return 0
  fi

  local tmp_file trimmed
  tmp_file="$(mktemp)"
  trimmed="$(mktemp)"
  awk -v start="$BLOCK_START" -v end="$BLOCK_END" '
    $0 == start { skip = 1; next }
    $0 == end   { skip = 0; next }
    !skip { print }
  ' "$target_file" > "$tmp_file"
  awk '
    { lines[NR] = $0 }
    END {
      last = NR
      while (last > 0 && lines[last] == "") last--
      for (i = 1; i <= last; i++) print lines[i]
    }
  ' "$tmp_file" > "$trimmed"

  if [[ "$use_sudo" -eq 1 ]]; then
    run_sudo cp "$trimmed" "$target_file"
  else
    cp "$trimmed" "$target_file"
  fi
  rm -f "$tmp_file" "$trimmed"
  ok "已清理配置块: ${target_file}"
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

# 在 ~/.local/bin 或 /usr/local/bin 安装受控软链（不覆盖非受控文件）
install_managed_symlink() {
  local src="$1"
  local dst="$2"
  local use_sudo="${3:-0}"

  if [[ -e "$dst" || -L "$dst" ]]; then
    if ! is_managed_bin "$dst"; then
      warn "跳过 ${dst}（已存在非本脚本管理的命令）"
      return 0
    fi
  fi

  if [[ "$use_sudo" -eq 1 ]]; then
    run_sudo mkdir -p "$(dirname "$dst")"
    run_sudo ln -sfn "$src" "$dst"
  else
    run_cmd mkdir -p "$(dirname "$dst")"
    run_cmd ln -sfn "$src" "$dst"
  fi
  record_unique_line "$MANAGED_BINS_FILE" "$dst"
}

# 安装受控可执行包装脚本（确保非交互 sh -c 等无 env 场景也能生效）
install_managed_wrapper() {
  local dst="$1"
  local content="$2"
  local use_sudo="${3:-0}"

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

  if [[ "$use_sudo" -eq 1 ]]; then
    run_sudo mkdir -p "$(dirname "$dst")"
    run_sudo rm -f "$dst"
    run_sudo cp "$tmp_file" "$dst"
    run_sudo chmod 755 "$dst"
  else
    mkdir -p "$(dirname "$dst")"
    rm -f "$dst"
    cp "$tmp_file" "$dst"
    chmod 755 "$dst"
  fi
  rm -f "$tmp_file"
  record_unique_line "$MANAGED_BINS_FILE" "$dst"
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

remove_kv_key() {
  local target_file="$1"
  local key="$2"
  [[ -f "$target_file" ]] || return 0
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\033[1;36m[DRY ]\033[0m 从 %s 删除 %s\n' "$target_file" "$key"
    return 0
  fi

  local tmp_file
  tmp_file="$(mktemp)"
  awk -v k="$key" '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (index(line, k "=") == 1 || index(line, k " =") == 1) next
      print $0
    }
  ' "$target_file" > "$tmp_file"
  mv "$tmp_file" "$target_file"
  if [[ ! -s "$target_file" ]]; then
    rm -f "$target_file"
  fi
}

# ------------------------------------------------------------------------------
# 3. 安装极致精简的基础 APT 包（绝不安装 maven / nodejs / npm / python3-venv）
# ------------------------------------------------------------------------------
install_base_apt_packages() {
  if ! command -v apt-get >/dev/null 2>&1; then
    warn "未检测到 apt-get，跳过系统基础包安装。"
    return 0
  fi

  local required_pkgs=(
    curl
    ca-certificates
    git
    unzip
    zip
    xz-utils
    python3
    ripgrep
    fd-find
    jq
    file
    less
    lsof
    patch
    tree
    netcat-openbsd
    sqlite3
    rsync
    tmux
    gcc
    libc6-dev
    zlib1g-dev
    make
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
    install_managed_symlink "/usr/bin/fdfind" "${HOME}/.local/bin/fd" 0
    install_managed_symlink "/usr/bin/fdfind" "/usr/local/bin/fd" 1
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

  # 4.4 在 ~/.local/bin 和 /usr/local/bin 暴露指向 SDKMAN current 的稳定入口（非交互式 Shell 与 AI Agent 同步跟随 sdk default 切换）
  local tool
  for tool in java javac jar jshell native-image; do
    if [[ -x "${JDK_CURRENT_LINK}/bin/${tool}" ]]; then
      install_managed_symlink "${JDK_CURRENT_LINK}/bin/${tool}" "${HOME}/.local/bin/${tool}" 0
      install_managed_symlink "${JDK_CURRENT_LINK}/bin/${tool}" "/usr/local/bin/${tool}" 1
    fi
  done
}

# ------------------------------------------------------------------------------
# 5. Maven & Gradle：0 MB 复用宿主机纯 Java 发行版（跑在 Linux JVM 上）+ 共享缓存
# ------------------------------------------------------------------------------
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
    local mvn_wrapper
    mvn_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
if { [ -z "\${JAVA_HOME:-}" ] || [ ! -x "\${JAVA_HOME}/bin/java" ]; } && [ -d "${JDK_CURRENT_LINK}/bin" ]; then
  export JAVA_HOME="${JDK_CURRENT_LINK}"
  export GRAALVM_HOME="\$JAVA_HOME"
fi
exec "${mvn_bin}" "\$@"
EOF
)
    install_managed_wrapper "${HOME}/.local/bin/mvn" "$mvn_wrapper" 0
    install_managed_wrapper "/usr/local/bin/mvn" "$mvn_wrapper" 1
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
    local gradle_wrapper
    gradle_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
if { [ -z "\${JAVA_HOME:-}" ] || [ ! -x "\${JAVA_HOME}/bin/java" ]; } && [ -d "${JDK_CURRENT_LINK}/bin" ]; then
  export JAVA_HOME="${JDK_CURRENT_LINK}"
  export GRAALVM_HOME="\$JAVA_HOME"
fi
exec "${gradle_bin}" "\$@"
EOF
)
    install_managed_wrapper "${HOME}/.local/bin/gradle" "$gradle_wrapper" 0
    install_managed_wrapper "/usr/local/bin/gradle" "$gradle_wrapper" 1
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
    local quarkus_wrapper
    quarkus_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
if { [ -z "\${JAVA_HOME:-}" ] || [ ! -x "\${JAVA_HOME}/bin/java" ]; } && [ -d "${JDK_CURRENT_LINK}/bin" ]; then
  export JAVA_HOME="${JDK_CURRENT_LINK}"
  export GRAALVM_HOME="\$JAVA_HOME"
fi
exec "${quarkus_bin}" "\$@"
EOF
)
    install_managed_wrapper "${HOME}/.local/bin/quarkus" "$quarkus_wrapper" 0
    install_managed_wrapper "/usr/local/bin/quarkus" "$quarkus_wrapper" 1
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

  # 6.5 暴露全局入口（~/.local/bin 与 /usr/local/bin），保证非交互式环境同样可用
  if [[ -x "${pnpm_bin_dir}/pnpm" || "$DRY_RUN" -eq 1 ]]; then
    local pnpm_wrapper
    pnpm_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
export PNPM_HOME="\${PNPM_HOME:-${PNPM_HOME_DIR}}"
exec "${pnpm_bin_dir}/pnpm" "\$@"
EOF
)
    install_managed_wrapper "${HOME}/.local/bin/pnpm" "$pnpm_wrapper" 0
    install_managed_wrapper "/usr/local/bin/pnpm" "$pnpm_wrapper" 1

    local pnpx_wrapper
    pnpx_wrapper=$(cat <<EOF
#!/usr/bin/env sh
${WRAPPER_MARK}
export PNPM_HOME="\${PNPM_HOME:-${PNPM_HOME_DIR}}"
exec "${pnpm_bin_dir}/pnpm" dlx "\$@"
EOF
)
    install_managed_wrapper "${HOME}/.local/bin/pnpx" "$pnpx_wrapper" 0
    install_managed_wrapper "/usr/local/bin/pnpx" "$pnpx_wrapper" 1
  fi

  # node 为原生二进制，可直接软链；npm / npx 是依赖相对 dirname "$0" 的 shim，必须用包装脚本调用
  local node_target=""
  if [[ -x "${pnpm_bin_dir}/node" ]]; then
    node_target="${pnpm_bin_dir}/node"
  elif [[ -x "${PNPM_HOME_DIR}/node" ]]; then
    node_target="${PNPM_HOME_DIR}/node"
  fi
  if [[ -n "$node_target" ]]; then
    install_managed_symlink "$node_target" "${HOME}/.local/bin/node" 0
    install_managed_symlink "$node_target" "/usr/local/bin/node" 1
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
      install_managed_wrapper "${HOME}/.local/bin/${shim_tool}" "$shim_wrapper" 0
      install_managed_wrapper "/usr/local/bin/${shim_tool}" "$shim_wrapper" 1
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
      install_managed_symlink "${HOME}/.local/bin/${tool}" "/usr/local/bin/${tool}" 1
    fi
  done
}

# ------------------------------------------------------------------------------
# 8. 宿主机 CLI 链接 (`mac link`) 与 Git 免配置复用
# ------------------------------------------------------------------------------
setup_mac_links() {
  if ! command -v macctl >/dev/null 2>&1; then
    warn "未检测到 macctl，跳过宿主机命令 mac link。"
    return 0
  fi

  local cmdlinks_dir="/opt/orbstack-guest/data/bin/cmdlinks"

  # 清理之前由本脚本链接、但已从当前白名单移除的命令（声明式同步）
  if [[ -f "$MAC_LINKS_FILE" ]]; then
    local old_links=()
    mapfile -t old_links < "$MAC_LINKS_FILE"
    local old_tool
    for old_tool in "${old_links[@]}"; do
      [[ -n "$old_tool" ]] || continue
      case " ${MAC_LINK_TOOLS_STR} " in
        *" ${old_tool} "*) continue ;;
      esac
      log "移除已不在白名单中的宿主机链接: ${old_tool}"
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\033[1;36m[DRY ]\033[0m macctl unlink %s\n' "$old_tool"
      else
        macctl unlink "$old_tool" </dev/null 2>/dev/null || run_sudo macctl unlink "$old_tool" </dev/null 2>/dev/null || true
        if [[ -e "/usr/local/bin/${old_tool}" || -L "/usr/local/bin/${old_tool}" ]] && is_managed_bin "/usr/local/bin/${old_tool}"; then
          run_sudo rm -f "/usr/local/bin/${old_tool}"
        fi
        remove_recorded_line "$MAC_LINKS_FILE" "$old_tool"
        remove_recorded_line "$MANAGED_BINS_FILE" "/usr/local/bin/${old_tool}"
        ok "已取消链接: ${old_tool}"
      fi
    done
  fi

  local tool
  for tool in $MAC_LINK_TOOLS_STR; do
    [[ -n "$tool" ]] || continue
    # 检查宿主机是否存在该命令
    if ! mac which "$tool" </dev/null >/dev/null 2>&1; then
      warn "宿主机未找到命令 '${tool}'，跳过 mac link ${tool}"
      continue
    fi

    # 检查是否已存在非 orbstack 管理的同名本地文件
    if [[ -e "/usr/local/bin/${tool}" && ! -L "/usr/local/bin/${tool}" ]]; then
      warn "/usr/local/bin/${tool} 已存在独立文件，跳过 mac link ${tool}"
      continue
    fi

    if [[ -e "${cmdlinks_dir}/${tool}" || -L "${cmdlinks_dir}/${tool}" ]]; then
      ok "宿主机命令已链接: ${tool} -> ${cmdlinks_dir}/${tool}"
      record_unique_line "$MAC_LINKS_FILE" "$tool"
    elif [[ -L "/usr/local/bin/${tool}" ]]; then
      local cur
      cur="$(readlink -f "/usr/local/bin/${tool}" 2>/dev/null || readlink "/usr/local/bin/${tool}")"
      if [[ "$cur" == *orbstack* ]]; then
        ok "宿主机命令已链接: ${tool} -> ${cur}"
        record_unique_line "$MAC_LINKS_FILE" "$tool"
      fi
    else
      log "链接宿主机命令: macctl link ${tool}"
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\033[1;36m[DRY ]\033[0m macctl link %s\n' "$tool"
      else
        if macctl link "$tool" </dev/null 2>/dev/null || run_sudo macctl link "$tool" </dev/null; then
          record_unique_line "$MAC_LINKS_FILE" "$tool"
          ok "已链接宿主机命令: ${tool}"
        else
          warn "macctl link ${tool} 失败，请手动检查权限或宿主机命令。"
          continue
        fi
      fi
    fi

    # 同步暴露到 /usr/local/bin，确保非交互式最小 PATH (如 sh -c / cron / git hooks) 也能找到
    if [[ -e "${cmdlinks_dir}/${tool}" || -L "${cmdlinks_dir}/${tool}" || "$DRY_RUN" -eq 1 ]]; then
      install_managed_symlink "${cmdlinks_dir}/${tool}" "/usr/local/bin/${tool}" 1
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
# 9. 全场景 Shell / Profile 环境变量配置（bash / zsh / profile / profile.d）
# ------------------------------------------------------------------------------
setup_shell_profiles() {
  local mac_home="$1"
  local mac_uv_cache
  mac_uv_cache="$(detect_mac_uv_cache "$mac_home")"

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

# 5. 常用宿主机命令别名（仅交互式 bash/zsh 生效；其他宿主机工具通过 mac link 白名单或手动 mac <cmd> 调用）
if [ -n "\${BASH_VERSION:-}\${ZSH_VERSION:-}" ]; then
  alias mgit='mac git'
  alias mbrew='mac brew'
fi
EOF
)

  upsert_managed_block "${HOME}/.bashrc" "$profile_block" 0
  upsert_managed_block "${HOME}/.profile" "$profile_block" 0

  if [[ "$INSTALL_ZSH" -eq 1 ]] && { command -v zsh >/dev/null 2>&1 || [[ "$DRY_RUN" -eq 1 ]]; }; then
    local zsh_interactive_block zshrc_block
    zsh_interactive_block=$(cat <<'EOF'
# 6. Zsh 交互式体验（历史持久化 + 补全 + autosuggestions + syntax-highlighting）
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
EOF
)
    zshrc_block="${profile_block}"$'\n\n'"${zsh_interactive_block}"
    upsert_managed_block "${HOME}/.zshrc" "$zshrc_block" 0
  elif [[ -f "${HOME}/.zshrc" ]]; then
    upsert_managed_block "${HOME}/.zshrc" "$profile_block" 0
  fi

  # 同步写入 /etc/profile.d，覆盖登录 Shell（且 --revert 会完整删除）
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

  # 首次切换前记录原默认 Shell，供 --revert 无损还原
  if [[ -n "$current_shell" && ! -f "$ORIG_SHELL_FILE" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '\033[1;36m[DRY ]\033[0m 记录原默认 Shell (%s) -> %s\n' "$current_shell" "$ORIG_SHELL_FILE"
    else
      ensure_state_dir
      printf '%s\n' "$current_shell" > "$ORIG_SHELL_FILE"
    fi
  fi

  log "切换用户 ${target_user} 的默认登录 Shell: ${current_shell:-unknown} -> ${zsh_bin}"
  if run_sudo chsh -s "$zsh_bin" "$target_user" </dev/null; then
    ok "默认登录 Shell 已切换为: ${zsh_bin}（新终端自动生效，当前终端可执行: exec zsh）"
  else
    warn "切换默认 Shell 失败，可手动执行: sudo chsh -s ${zsh_bin} ${target_user}"
  fi
}

# ------------------------------------------------------------------------------
# 10. 一键无损还原模式 (--revert)
# ------------------------------------------------------------------------------
do_revert() {
  log "开始无损还原 OrbStack 开发环境配置（绝不删除 macOS 宿主机数据或非受控文件）..."

  local mac_home=""
  mac_home="$(detect_mac_home 2>/dev/null || true)"

  # 1. 安全移除跨系统缓存与配置软链
  safe_unlink_mac_symlink "${HOME}/.m2" "$mac_home"
  safe_unlink_mac_symlink "${HOME}/.gradle/caches/modules-2" "$mac_home"
  safe_unlink_mac_symlink "${HOME}/.gradle/wrapper/dists" "$mac_home"
  safe_unlink_mac_symlink "${HOME}/.gitignore_global" "$mac_home"
  run_cmd rmdir "${HOME}/.gradle/caches" "${HOME}/.gradle/wrapper" "${HOME}/.gradle" 2>/dev/null || true

  # 2. 撤销本脚本创建的 mac link
  if [[ -f "$MAC_LINKS_FILE" ]] && command -v macctl >/dev/null 2>&1; then
    local mac_links=() tool
    mapfile -t mac_links < "$MAC_LINKS_FILE"
    for tool in "${mac_links[@]}"; do
      [[ -n "$tool" ]] || continue
      if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\033[1;36m[DRY ]\033[0m macctl unlink %s\n' "$tool"
      else
        if macctl unlink "$tool" </dev/null 2>/dev/null || run_sudo macctl unlink "$tool" </dev/null 2>/dev/null; then
          ok "已取消宿主机命令链接: ${tool}"
        fi
      fi
    done
  fi

  # 3. 移除受控的 ~/.local/bin 与 /usr/local/bin 入口（不触碰 agy 等非受控命令）
  if [[ -f "$MANAGED_BINS_FILE" ]]; then
    local managed_bins=() bin_path
    mapfile -t managed_bins < "$MANAGED_BINS_FILE"
    for bin_path in "${managed_bins[@]}"; do
      [[ -n "$bin_path" ]] || continue
      if [[ -e "$bin_path" || -L "$bin_path" ]]; then
        if is_managed_bin "$bin_path"; then
          if [[ "$bin_path" == /usr/local/bin/* ]]; then
            run_sudo rm -f "$bin_path"
          else
            run_cmd rm -f "$bin_path"
          fi
          ok "已移除受控命令入口: ${bin_path}"
        fi
      fi
    done
  fi

  # 4. 清理 Shell、Git、uv、npm、pnpm 配置（仅清理本脚本写入的项，保留用户自定义配置）
  remove_managed_block "${HOME}/.bashrc" 0
  remove_managed_block "${HOME}/.profile" 0
  remove_managed_block "${HOME}/.zshrc" 0
  if [[ -f "${HOME}/.zshrc" && ! -s "${HOME}/.zshrc" ]]; then
    run_cmd rm -f "${HOME}/.zshrc"
  fi
  if [[ -f "$ORIG_SHELL_FILE" ]]; then
    local orig_shell target_user current_shell
    orig_shell="$(head -n 1 "$ORIG_SHELL_FILE" 2>/dev/null || true)"
    target_user="$(id -un)"
    current_shell="$(getent passwd "$target_user" 2>/dev/null | cut -d: -f7 || true)"
    if [[ -n "$orig_shell" && -x "$orig_shell" && "$current_shell" != "$orig_shell" ]]; then
      if run_sudo chsh -s "$orig_shell" "$target_user" </dev/null; then
        ok "已还原默认登录 Shell: ${current_shell:-unknown} -> ${orig_shell}"
      else
        warn "还原默认登录 Shell 失败，可手动执行: sudo chsh -s ${orig_shell} ${target_user}"
      fi
    fi
  fi
  remove_managed_block "${HOME}/.gitconfig" 0
  if [[ -f "${HOME}/.gitconfig" && ! -s "${HOME}/.gitconfig" ]]; then
    run_cmd rm -f "${HOME}/.gitconfig"
  fi
  remove_managed_block "${HOME}/.config/uv/uv.toml" 0
  if [[ -f "${HOME}/.config/uv/uv.toml" && ! -s "${HOME}/.config/uv/uv.toml" ]]; then
    run_cmd rm -f "${HOME}/.config/uv/uv.toml"
  fi
  if [[ -f "$PROFILE_D_FILE" ]]; then
    run_sudo rm -f "$PROFILE_D_FILE"
    ok "已删除 ${PROFILE_D_FILE}"
  fi

  remove_kv_key "${HOME}/.npmrc" "cache"
  if [[ -f "${HOME}/.config/pnpm/rc" ]]; then
    remove_kv_key "${HOME}/.config/pnpm/rc" "store-dir"
    remove_kv_key "${HOME}/.config/pnpm/rc" "package-import-method"
    run_cmd rmdir "${HOME}/.config/pnpm" 2>/dev/null || true
    ok "已清理 pnpm 共享配置项"
  fi

  # 5. 移除用户级运行时安装目录
  local path
  for path in \
    "${SDKMAN_DIR_PATH}" \
    "${HOME}/.local/share/jdk-current" \
    "${HOME}/.local/share/graalvm-"* \
    "${HOME}/.local/share/maven" \
    "${PNPM_HOME_DIR}" \
    "${HOME}/.local/bin/uv" \
    "${HOME}/.local/bin/uvx" \
    "${STATE_DIR}"
  do
    if [[ -e "$path" || -L "$path" ]]; then
      run_cmd rm -rf "$path"
      ok "已删除: ${path}"
    fi
  done

  echo
  echo "========================================================================"
  ok "无损还原完成！请重新打开终端或执行: exec bash"
  echo "提示：系统基础包 (git/zsh/unzip/zip/xz-utils/python3/ripgrep/fd-find/jq/file/less/lsof/patch/tree/netcat-openbsd/sqlite3/rsync/tmux/gcc/make 等) 未自动卸载以免影响其他工具；"
  echo "      如确认不需要，可手动执行 sudo apt-get purge ... && sudo apt-get autoremove --purge"
  echo "========================================================================"
}

# ------------------------------------------------------------------------------
# 11. 主流程
# ------------------------------------------------------------------------------
main() {
  if [[ "$REVERT" -eq 1 ]]; then
    do_revert
    return 0
  fi

  log "开始配置 OrbStack Linux 极简共享开发环境..."
  ensure_state_dir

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
    command -v uv           >/dev/null 2>&1 && echo "  - uv          : $(uv --version) (cache: $(uv cache dir 2>/dev/null || echo 'configured'))"
    command -v git          >/dev/null 2>&1 && echo "  - Git         : $(git --version) ($(git config user.name 2>/dev/null || echo '?') <$(git config user.email 2>/dev/null || echo '?')>)"
    if [[ -f "$MAC_LINKS_FILE" && -s "$MAC_LINKS_FILE" ]]; then
      echo "  - Mac links   : $(tr '\n' ' ' < "$MAC_LINKS_FILE" | sed 's/ *$//')"
    fi
    [[ -L "${HOME}/.m2" ]] && echo "  - Maven repo  : ~/.m2 -> $(readlink "${HOME}/.m2")"
    [[ -L "${HOME}/.gradle/caches/modules-2" ]] && echo "  - Gradle deps : ~/.gradle/caches/modules-2 -> $(readlink "${HOME}/.gradle/caches/modules-2")"
    [[ -L "${HOME}/.gradle/wrapper/dists" ]] && echo "  - Gradle dist : ~/.gradle/wrapper/dists -> $(readlink "${HOME}/.gradle/wrapper/dists")"
    echo
    echo "提示：代码库位于宿主机 /Users/... 时，如在同一项目交替在 macOS 与 Linux 运行 Python/Node，"
    echo "      共享缓存完全安全；若需隔离 Linux 专属虚拟环境，可按需设置 UV_PROJECT_ENVIRONMENT=.venv-linux。"
  fi
  echo "========================================================================"
}

main "$@"
