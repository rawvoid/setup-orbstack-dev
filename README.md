# setup-orbstack-dev

面向 **OrbStack Linux (Debian / Ubuntu)** 虚拟机的极简、共享式 AI Agent / 全栈开发环境一键配置脚本。

核心目标：**最大限度复用 macOS 宿主机缓存与纯跨平台工具（0 MB 占用），仅在 Linux 虚拟机内保留轻量原生核心运行时，并保证在交互式 Shell、非交互式 `sh -c`、Git Hooks 与 AI Agent 环境中开箱即用。**

---

## 快速开始

在全新的 OrbStack Debian / Ubuntu 虚拟机中直接执行：

```bash
curl -fsSL https://raw.githubusercontent.com/rawvoid/setup-orbstack-dev/main/setup-orbstack-dev.sh | bash
```

或从 macOS 宿主机共享目录本地运行：

```bash
chmod +x setup-orbstack-dev.sh
./setup-orbstack-dev.sh
```

完成后切换当前会话（新终端会自动进入配置好的 `zsh`）：

```bash
exec zsh
```

> 若使用 `--no-zsh` 保持 Bash，则执行 `source ~/.bashrc`。

---

## 架构设计

### 1. 0 MB 宿主机复用（多虚拟机与 macOS 共享）

| 类别 | 复用方式 | 说明 |
|---|---|---|
| **Maven 仓库** | `~/.m2` → `/Users/<user>/.m2` | 共享 JAR 依赖、`settings.xml` 与 wrapper |
| **Gradle 缓存** | `~/.gradle/caches/modules-2` & `~/.gradle/wrapper/dists` | 共享跨平台依赖与 Gradle 分发包；daemon/native 保留 Linux 本地防锁冲突 |
| **npm 缓存** | `~/.npmrc` (`cache=/Users/<user>/.npm`) | 前置配置，杜绝 Linux 本地生成 `~/.npm` |
| **pnpm Store** | `pnpm config set --global store-dir /Users/<user>/Library/pnpm/store` | `package-import-method=auto`；代码放 `/Users/...` 时同文件系统支持硬链接/克隆 |
| **uv 缓存** | `~/.config/uv/uv.toml` + `UV_CACHE_DIR` → `/Users/<user>/.cache/uv` | 共享纯 Python wheel、元数据与 sdist |
| **纯 Java CLI** | 自动探测宿主机 SDKMAN / Homebrew 的 `mvn` / `gradle` / `quarkus` | 通过 Linux 包装脚本跑在 **Linux 原生 GraalVM** 上，0 MB 占用且自动随宿主机升级（宿主机无 Maven 时兜底下载 ~9 MB 官方包） |
| **宿主机白名单 CLI** | `mac link` + `/usr/local/bin` 软链 | 默认 `gh`、`docker`、`actionlint`、`shellcheck`、`adb`、`fastboot`、`redis-cli`；**不追加** Homebrew 目录到 `PATH`，避免构建脚本误命中 macOS 工具。<br>注：`mac link` 位于全 VM 共享卷 `/opt/orbstack-guest/data/bin/cmdlinks`（跨所有 OrbStack Linux VM 生效且 `PATH` 优先级高于 `/usr/local/bin` 与 `/usr/bin`），脚本只增不自动 `unlink`，调整 `--mac-links` 仅清理本机 `/usr/local/bin` 入口，不影响其他虚拟机 |
| **Git 配置与鉴权** | Linux 原生 `git` + `[include]` 宿主机 `.gitconfig` | 保留 Linux 速度/路径/hooks；HTTPS 走 `!gh auth git-credential` 复用 macOS Keychain，SSH 走 OrbStack 自动转发 |
| **Antigravity 规则与 Skill** | `~/.gemini/{AGENTS,GEMINI}.md` 软链 + `~/.gemini/config/{rules,skills}.json` + VM 专属规则 | 仅聚焦 `~/.gemini` 公共模块：宿主机保留单一事实源（非空 `AGENTS.md`/`GEMINI.md` 按需软链，`config/rules` 与 `config/skills` 通过官方原生 manifest 合并注册，不覆盖已有条目）；同时在 VM 本地生成隔离的 `~/.gemini/config/rules/orbstack-dev-env.md`（`trigger: always_on`，声明宿主机共享目录与 `mac link` 边界，对 macOS 宿主机完全不可见） |

### 2. Linux 原生精简运行时

- **Java**：Linux 独立 **SDKMAN** 管理 **Oracle GraalVM 25**（默认自带 `gcc`、`libc6-dev`、`zlib1g-dev`、`make`、`pkg-config`，开箱支持 `native-image` 与 Quarkus native 编译）。全局 `/usr/local/bin/{java,javac,jar,jshell,native-image}` 指向 `~/.sdkman/candidates/java/current`，执行 `sdk default java <ver>` 后 AI Agent 与非交互 Shell 同步生效。
- **Node / pnpm**：独立单文件版 `pnpm`（**精确对齐宿主机版本**，先装成功再清理旧版）+ `pnpm env use --global lts` 管理官方精简 Node.js（零 Debian `npm` 依赖膨胀）。
- **Python**：轻量 `python3`（含 `python3-venv` 与 `python3-yaml`）+ 独立单文件版 `uv` / `uvx`（临时需要其他第三方校验模块时可直接 `uv run --no-project --with <pkg>` 复用宿主机缓存）。
- **AI Agent 与常用开发 CLI**：`rg` (`ripgrep`)、`fd` (`fd-find`)、`jq`、`xmllint` (`libxml2-utils`)、`msgfmt` / `envsubst` (`gettext`)、`gawk`、`column` / `hexdump` (`bsdextrautils`)、`wget`、`gnupg`、`bzip2`、`zstd`、`dig` (`bind9-dnsutils`)、`strace`、`file`、`less`、`lsof`、`patch`、`tree`、`nc`、`sqlite3`、`rsync`、`tmux`。
- **交互式 Shell**：默认通过系统官方源安装并自动切换为轻量 `zsh` + `zsh-autosuggestions` + `zsh-syntax-highlighting`（含历史持久化、补全、常用键位修复与缺失 `terminfo` 时自动回退 `xterm-256color`，无需 Oh My Zsh，启动约 ~20 ms）；同时保留 `~/.bashrc` 与 `/etc/profile.d`，对 AI Agent 与非交互脚本零影响，且支持 `--no-zsh` 跳过。

---

## 常用选项

```text
--mac-user <name>            指定 macOS 用户名（默认自动探测）
--node-version <ver>         指定通过 pnpm env 安装的 Node 版本（默认: lts）
--pnpm-version <ver|auto>    指定 pnpm 版本（默认: auto，精确对齐宿主机版本）
--mac-links "<cmd1 cmd2>"    指定通过 mac link 链接的宿主机白名单命令（全 VM 共享，只增不自动 unlink）
--no-zsh                     跳过安装与切换 zsh（保持当前默认登录 Shell）
--upgrade                    模板机升级：更新 APT / GraalVM / Node / pnpm(对齐宿主机) / uv 并清理旧版
--skip-install               跳过软件安装，仅刷新软链、缓存、Git 与环境变量
--dry-run                    预览所有操作，不做实际修改
```

### 升级 GraalVM 主版本

```bash
GRAALVM_VERSION=26 ./setup-orbstack-dev.sh
# 或直接使用 SDKMAN：
sdk list java
sdk install java <version-id>
sdk default java <version-id>
```

---

## 推荐工作流：黄金模板机 + `orb clone`

由于代码仓库与大型依赖缓存全部存放在 macOS 宿主机，推荐维护一台干净的模板虚拟机：

```bash
# 1. 在模板机内一键初始化（之后按需用 --upgrade 定期维护）
./setup-orbstack-dev.sh

# 2. 在 macOS 宿主机停机并按需克隆（APFS Copy-on-Write，几乎零额外磁盘占用）
orb stop debian-base
orb clone debian-base agent-1
orb clone debian-base agent-2
```

> 多 Agent 并行开发同一仓库时，建议使用 `git worktree` 为不同虚拟机分配独立工作目录，避免并发修改冲突。
