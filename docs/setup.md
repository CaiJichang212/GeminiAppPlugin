# macOS 安装与兼容性说明（GeminiDock v2.1）

[← 返回中文 README](../README.md) | [English README](../README_EN.md)

本文覆盖 macOS 上的常见环境差异与排坑点：Apple Silicon（`arm64`）与 macOS 15+ 系统要求、系统自带 Python 3.9 与 Homebrew Python、Gatekeeper 下载隔离、各宿主应用的辅助功能（TCC）授权、已连接文件夹挂载现实、环境体检与干净卸载。

---

## 1. 环境兼容矩阵

| 维度 | 支持范围 | 说明 |
| :--- | :--- | :--- |
| **硬件架构** | **仅 Apple Silicon（M1–M4+ `arm64`）** | 官方 `/Applications/Gemini.app` 仅为 `arm64` 原生应用，不支持 Intel x86 Mac |
| **macOS 版本** | **macOS 15 (Sequoia) 及以上** | 对齐官方 `Gemini.app` 的 `LSMinimumSystemVersion = 15.0` |
| **Python 运行时** | 系统自带 `/usr/bin/python3`（3.9.6+）与 Homebrew Python 3.10–3.15 | 零第三方依赖，无需 `pip install` |
| **Shell** | `zsh`（默认）、`bash`（含 macOS Bash 3.2）、`fish` | `install.sh --add-path` 根据 `$SHELL` 自动写入 `~/.zshrc` / `~/.bash_profile` / `~/.bashrc` / `~/.config/fish/config.fish` |
| **Gemini.app 界面语言** | 简体中文与英文 | `ax_helper.swift` 同时匹配中英文 AX 标签与标识符 |
| **多账号登录** | 支持 | 自动解析 `account_config` 当前激活账号并严格隔离目录；可用 `GEMINI_APP_RUN_USER_ALIAS` 覆盖 |

---

## 2. 安装核心程序

```bash
git clone https://github.com/CaiJichang212/GeminiAppPlugin.git
cd GeminiAppPlugin
bash install.sh --add-path
```

### 安装脚本参数

| 参数 | 作用 |
| :--- | :--- |
| `--dry-run` | 仅演练并打印将执行的操作，不写文件、不触碰 Gemini.app |
| `--add-path` | 按 `$SHELL` 自动将 `~/.local/bin` 写入 `~/.zshrc`、`~/.bash_profile`/`~/.bashrc` 或 `~/.config/fish/config.fish` |
| `--skip-check` | 安装结束后跳过 `gemini-app-run check` |
| `--no-compile` | 跳过 `swiftc` 重编直接复用已有二进制（若包内带隔离属性不建议跳过） |
| `--prefix <dir>` | 自定义安装目录（默认 `~/.local/share/geminidock`） |

> 安装时会自动使用独立模块缓存（`${TMPDIR:-/tmp}/geminidock_swift_cache`）原地原子编译 `gemini-ax-helper`，清理历史残留文件（`run_status.py`、`MAIN-USE.md`），并在检测到 `~/.gemini/antigravity/mcp` 时自动导出 6 工具 MCP Schema JSON。

### 彻底规避 Gatekeeper 拦截（「Apple 无法验证 gemini-ax-helper」）

通过浏览器、飞书、微信或 AirDrop 下载的 `.zip` 压缩包，macOS 会给包内文件打上 `com.apple.quarantine` 隔离属性。

- **推荐解法（自动根治）**：安装 Xcode Command Line Tools（`xcode-select --install`）后运行 `bash install.sh`。脚本会从 [ax_helper.swift](../ax_helper.swift) 在全新临时文件中编译 `gemini-ax-helper` 并原子替换，新文件天然**不含任何隔离属性**，永不弹 Gatekeeper 拦截框。
- **如果不小心看到旧弹窗**：点 **「完成」** 即可（即使误点「移到废纸篓」也无妨，重跑一次 `bash install.sh` 就会在本机全新编译一份）。

---

## 3. macOS 辅助功能（TCC）权限对照表

macOS 的 TCC 机制不仅校验 `gemini-ax-helper`，更关键的是校验**发起调用的宿主应用进程（Responsible Process）**。

终端一键打开授权页与 Finder：
```bash
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
open -R ~/.local/share/geminidock/gemini-ax-helper
```

先将 Finder 中选中的 `gemini-ax-helper` 拖进「辅助功能」列表并开启开关，再按你的使用场景勾选对应宿主应用：

| 使用方式 | 必须在「辅助功能」里勾选的宿主应用 |
| :--- | :--- |
| **Antigravity**（桌面端 / IDE） | `/Applications/Antigravity.app` |
| **Codex 桌面端**（内置在 ChatGPT App 中） | `/Applications/ChatGPT.app` |
| **Codex CLI / Claude Code**（Warp 终端） | `/Applications/Warp.app` |
| **Codex CLI / Claude Code**（iTerm2） | `/Applications/iTerm.app` |
| **Codex CLI / Claude Code**（系统终端） | `/System/Applications/Utilities/Terminal.app` |
| **VS Code** 集成终端 | `/Applications/Visual Studio Code.app` |
| **Cursor**（MCP 或集成终端） | `/Applications/Cursor.app` |

### 高发踩坑：宿主应用升级后「开关亮着但仍报退出码 10」

如果 `Antigravity.app` 或 `ChatGPT.app` 之前已在「辅助功能」里勾选过，但应用自动升级后代码签名变了，macOS `tccd` 仍会返回 `authValue=0`（退出码 `10`），哪怕界面上开关看起来是蓝色的。

**10 秒修复**：
1. 在 **系统设置 → 隐私与安全性 → 辅助功能** 中选中该应用；
2. 点击左下角 **`-`** 将旧条目彻底删除；
3. 点击 **`+`**（或从 `/Applications/` 直接拖入）重新添加并打开开关；
4. 若添加权限时宿主应用已经在运行，建议 **`⌘Q` 完全退出重开一次**。

随时可运行体检脚本确认权限、当前激活账号模型设置、防套娃护栏与 6 工具 MCP 握手：
```bash
bash ~/.local/share/geminidock/scripts/doctor.sh
```

---

## 4. 在 Gemini App 中连接顶层工作父目录（目录挂载现实）

> [!IMPORTANT]
> **运行中 `Gemini.app` 启动时读取书签，因此「顶层工作根父目录一次手动关联 + `parent_fallback` 子目录隔离」是运行期常态，`CFPreferences` 自动书签用于冷启前预注册优化。**

请按以下 4 步一次性配置你的顶层工作根父目录：

1. 打开 `/Applications/Gemini.app`；
2. 打开 **设置（`⌘,`）→ 任务 → 关联的文件夹**；
3. 添加你的顶层工作根父目录（如 `~/projects`、`~/work`）；
4. 终端验证是否命中：
   ```bash
   geminidock resolve-mount --dir ~/projects
   ```
   顶层父目录命中后，其下所有子项目都会在运行期自动通过 `parent_fallback` 命中并在独立 `<项目>/.gemini-task/<task_id>/` 目录中隔离执行；同时 `CFPreferences` 会预注册子目录书签（按 `auto_bookmarks.json` LRU(20) 滚动维护，100% 不碰用户手动父目录），待下次冷启 `Gemini.app` 后即可自动生效精确挂载。

---

## 5. 环境体检与日常维护（v2.1 无需预建会话池）

GeminiDock v2.1 采用**单任务单新建独立会话 + 三重空白草稿页门禁 + 4 路 FIFO 并发队列**，无需预先创建任何复用槽位：

```bash
# 1. 一键环境、权限、账号开关与 6 工具 MCP 握手体检
bash ~/.local/share/geminidock/scripts/doctor.sh

# 2. 查看当前任务状态 / 恢复隐藏窗口 / 预览清理旧的非置顶自动化会话（默认保留最新 40 条）
geminidock status
geminidock show
geminidock prune-history --keep 40 --dry-run
```

> 建议在 Gemini App「设置 → 用量限额 → 高级设置」关闭当前账号的「自动选择模型」，避免额度充足时 App 自行切档（`doctor.sh` 会按当前激活账号动态检测并提示）。

---

## 6. 升级与卸载

### 升级

拉取最新代码并重跑 `install.sh`（不会覆盖你已配置的宿主 MCP 与 Gemini 已连目录，且自动清理旧版 `run_status.py` 与 `MAIN-USE.md`）：
```bash
git pull
bash install.sh
```

### 卸载

```bash
# 仅演练预览将删除的内容：
bash uninstall.sh --dry-run --all

# 卸载主程序、软链与可选 LaunchAgent：
bash uninstall.sh

# 同时清理 Antigravity / Codex / Claude Code / Cursor 中的 gemini-app MCP 与 Skill：
bash uninstall.sh --all
```
