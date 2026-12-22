<div align="center">
  <img src="assets/logo.svg" alt="GeminiDock Logo" width="108" />
  <h1>GeminiAppPlugin (GeminiDock v2.0)</h1>
  <p>
    <strong>把 macOS 原生 Gemini.app 任务模式升级为单任务隔离、真后台零打扰、kqueue 毫秒级唤醒的 CLI 与 6 工具 MCP 子代理引擎</strong>
  </p>
  <p>
    <em>Turn macOS native Gemini.app Task mode into a true-background, 1-task-1-conversation isolated CLI &amp; 6-tool MCP subagent engine with native kqueue millisecond wakeup.</em>
  </p>

  <p>
    <strong>简体中文</strong> | <a href="./README_EN.md">English</a>
  </p>

  <p>
    <a href="https://github.com/CaiJichang212/GeminiAppPlugin/releases/tag/v2.0"><img src="https://img.shields.io/badge/Version-v2.0.0-blue?style=flat-square" alt="Version" /></a>
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="License" /></a>
    <a href="https://github.com/CaiJichang212/GeminiAppPlugin/stargazers"><img src="https://img.shields.io/github/stars/CaiJichang212/GeminiAppPlugin?style=flat-square&logo=github" alt="GitHub Stars" /></a>
    <a href="https://github.com/CaiJichang212/GeminiAppPlugin/network/members"><img src="https://img.shields.io/github/forks/CaiJichang212/GeminiAppPlugin?style=flat-square&logo=git" alt="GitHub Forks" /></a>
    <img src="https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 15+ Apple Silicon" />
    <img src="https://img.shields.io/badge/Python-3.9%2B%20Zero%20Deps-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 3.9+ Zero Deps" />
    <img src="https://img.shields.io/badge/MCP-6%20Tools-6B46C1?style=flat-square" alt="MCP 6 Tools" />
  </p>

  <p>
    <a href="#features">核心特性</a> •
    <a href="#architecture">架构流程</a> •
    <a href="#benchmarks">效能对比</a> •
    <a href="#quick-start">快速开始</a> •
    <a href="#mcp-cli">MCP 与 CLI</a> •
    <a href="#releases">版本演进</a> •
    <a href="#license">开源协议</a>
  </p>
</div>

---

> **一句话定位**：输入 `project_dir` 与任务书 → 通过 `CFPreferences` 无感挂载目录、双锁 4 路 FIFO 并发调度与屏幕边角隐身派发 → 借助原生 `kqueue` 毫秒级回收带 `DONE` 标记的 `result.md`。

<a id="features"></a>
## ✨ 核心特性

- **单任务单新建会话 + 4 路 FIFO 并发队列（R1）**：彻底废除跨任务复用池，每次 `dispatch` 自动新建 1 个专属 Task 会话，完结即封存；跨项目追问立即以退出码 `22` 拦截。拆分 `state_file.lock`（`<5ms`）与 `ui_ax.lock`（`~3s`），默认 `MAX_CONCURRENT_TASKS = 4` 自动排队，原生 `select.kqueue`（`EVFILT_VNODE`）实现 `<10ms` 完工唤醒与槽位接棒。
- **精确项目目录无感挂载 + LRU(20) 书签管理（R2）**：经 `CFPreferencesSetAppValue` + `CFPreferencesAppSynchronize("com.google.GeminiMacOS")` 自动注入当前 `project_dir` 标准 UUID 书签；优先精确挂载（`exact`），未热加载平滑回退最深已连接父目录（`parent_fallback`）。`auto_bookmarks.json` 仅对插件注入的已完结子目录做 LRU(20) 清理，**100% 保护用户手动父目录书签**。
- **智能双档模型路由 + 限额无缝降级 `Helium`（R3）**：精准映射 `代码和复杂工作 ↔ Carbon`、`更深入的分析 ↔ Neon`、`日常帮助 ↔ Helium（氦）`。工程/代码默认命中 `Carbon`，分析/调研（`task_type="analysis"`）命中 `Neon`；遇 5 小时配额置灰时不中断任务，无缝降级 `Helium` 并透明标记 `model_downgraded=true` 与 `quota_reset_hint`。
- **锁外异步改名 + 白名单历史清理（R4）**：自动提炼 `[项目短名] 任务摘要`（≤30 字），发词释放主锁后由独立后台进程 `_bg-rename` 异步重命名（`0ms` 启动阻塞）；提供 `prune-history`（默认 `--dry-run`），仅清理 `task_registry.json` 登记的自动化会话，100% 保护用户手动聊天。
- **右下角隐身锚点 + 强制 `⌘H` 隐藏 + 真实前台计时（R5）**：`BackgroundWindowGuard` 持久化 `last_non_gemini_app.json`（杜绝 `prev_app="Gemini"` 自锁），触碰菜单瞬间将窗口静默移至 Quartz 右下角屏外 `(maxX-6, maxY-6)`，结束后立即 `⌘H` 隐藏并归还焦点，25ms 真实采样 `foreground_sec`；随时可用 `geminidock show` 还原居中窗口。
- **标准插件包 + MCP Server v2.0 六大工具（R6）**：零第三方 Python 依赖，提供 `dispatch`、`followup`、`wait_done`、`status`、`cancel`、`prune_history` 六工具闭环，内置 `doctor.sh` 一键环境体检与 `colab-gpu` 扩展技能。

---

<a id="architecture"></a>
## 📐 架构与工作流

```mermaid
flowchart LR
    A["MCP / CLI 派发\ndispatch / followup"] -->|"状态锁 <5ms"| B["4路 FIFO 队列\ntask_registry.json"]
    B -->|"CFPreferences 注入"| C["精确目录挂载\nexact / parent_fallback"]
    C -->|"UI 锁 ~3s + 边角隐身"| D["Gemini.app Task 模式\nCarbon / Neon / Helium"]
    D -.->|"锁外 0ms 异步"| E["_bg-rename\n[项目短名] 摘要"]
    D -->|"kqueue EVFILT_VNODE"| F["<10ms 完工唤醒\nresult.md + DONE"]
```

完整架构与状态文件布局（`/tmp/gemini-app-run-state/`）详见 [docs/architecture-v2.md](./docs/architecture-v2.md)。

---

<a id="benchmarks"></a>
## ⚡ 实战效能对比（v1.x vs v2.0）

| 维度 | v1.4.0 旧架构痛点 | v2.0 新架构实测方案 |
| :--- | :--- | :--- |
| **会话隔离** | 跨任务 `conv_pool` 复用池 + 侧栏 15 条盲扫，易串话 | **1 Task = 1 Dedicated Conv**，跨项目追问 `exit 22` 硬拦截 |
| **目录挂载** | 仅挂共享父目录，无物理项目边界 | `CFPreferences` 自动注入 UUID 书签，支持 `exact` + `parent_fallback` + LRU(20) |
| **模型调度** | 94/94 任务裸奔 `default`，限额静默掉氦或报错 | `Carbon` / `Neon` 自动路由，配额置灰无缝降级 `Helium` 并透传标记 |
| **命名阻塞** | MCP 0 改名 / CLI 同步改名阻塞 `+5.8s` | 放锁后 `_bg-rename` 异步改名，**`0ms` 启动阻塞** |
| **桌面打扰** | `prev_app="Gemini"` 焦点自锁占屏，谎报 `0.0s` | 右下角屏外隐身锚点 + 强制 `⌘H` 隐藏 + 25ms 真实采样 `foreground_sec` |
| **完工等待** | 固定轮询延迟高、缺少实时 `pid_alive` 校验 | 原生 `select.kqueue` **零轮询 `<10ms` 唤醒** + 实时进程存活核验 |

---

<a id="quick-start"></a>
## 🚀 快速开始

### 1. 环境准备
- Apple Silicon Mac (`arm64`) + macOS 15 (Sequoia)+
- 已安装并登录 `/Applications/Gemini.app`
- 系统自带 Python 3.9+ 与 Xcode Command Line Tools（用于编译 `ax_helper.swift`，零第三方依赖）

### 2. 一键安装与编译部署
```bash
git clone https://github.com/CaiJichang212/GeminiAppPlugin.git
bash GeminiAppPlugin/install.sh
```
> 自动编译 `gemini-ax-helper`，并同步部署到 `~/.local/share/geminidock`、`~/.local/bin`（`gemini-app-run` / `geminidock`）与 `~/.agents/skills/gemini-app`。

### 3. 一键环境体检
```bash
bash GeminiAppPlugin/scripts/doctor.sh
```
> 自动校验 macOS 辅助功能（TCC）权限、6 工具 MCP 握手与防套娃护栏。

### 4. 最小运行示例
```bash
# 派发代码/工程任务（默认路由 Carbon，退出码 0 时末行为 result.md 路径）
geminidock \
  --dir /path/to/your-project \
  --brief /tmp/brief.md \
  --title "补齐核心单测" \
  --task-type code \
  --timeout 20
```

---

<a id="mcp-cli"></a>
## 🔧 MCP 工具链、CLI 与目录结构

### MCP Server v2.0 六大工具

| 工具 | 关键参数 | 核心作用 |
| :--- | :--- | :--- |
| `dispatch` | `dir`, `brief_text`, `title?`, `model?`, `task_type?`, `timeout_min?` | 新建独立会话并执行起飞握手（拿到 `conv_id` 或确认 `queued` 即返回） |
| `wait_done` | `task_id`, `wait_seconds=145` | 基于 `select.kqueue` 零轮询阻塞等待，毫秒级拿回完整 `result.md` |
| `followup` | `task_id` / `conv_id`, `dir`, `text`, `model?` | 仅限**同一任务同一目录**追问续做（跨项目以 `exit 22` 拒绝） |
| `status` | `task_id?`, `dir?`, `all?` | 实时校验 `pid_alive` 消灭假 `running`，支持按 `dir` 过滤防串读 |
| `cancel` | `task_id` | 发送 `SIGTERM` 优雅 `stop-conv` 并释放并发槽，零脏状态残留 |
| `prune_history` | `keep=50`, `older_than_days?`, `dry_run=true` | 仅清理 `task_registry.json` 白名单自动化会话，100% 保护手动对话 |

<details>
<summary><strong>点击展开：CLI 常用命令、退出码速查与仓库目录树</strong></summary>

#### CLI 常用命令
```bash
# 深度分析任务（自动路由 Neon）
geminidock --dir /path/to/project --brief /tmp/analysis.md --task-type analysis --title "架构瓶颈分析"

# 同任务追问（强校验项目归属）
geminidock --dir /path/to/project --followup-task-id <task_id> --brief /tmp/followup.md

# 状态查看、优雅取消、恢复居中窗口、白名单清理预览
geminidock status --dir /path/to/project
geminidock cancel --task-id <task_id>
geminidock show
geminidock prune-history --keep 50 --dry-run
```

#### 常见退出码
| 退出码 | 含义与排查建议 |
| :--- | :--- |
| `0` | 成功完成（`result.md` 末行已落盘 `DONE`） |
| `10` | 缺少 macOS 辅助功能权限（在「隐私与安全性 → 辅助功能」勾选宿主应用与 `gemini-ax-helper`） |
| `13` | 目录未连接且无已连接父目录兜底，或锁屏/未就绪下无法挂载 |
| `16` / `17` / `124` | 停机缺 `DONE`（含配额熔断）/ 等人工确认超时 / 总超时 |
| `18` | 追问目标会话未登记或仍在运行中 |
| `22` | **跨项目追问被拒绝**（禁止跨目录 `followup`，请改用独立 `dispatch`） |

#### 仓库目录树
```text
GeminiAppPlugin/
├── plugin.json                  # Antigravity 插件元数据（v2.0.0）
├── gemini-app-run               # 核心调度器、双锁 FIFO 队列、kqueue 与 CLI
├── ax_helper.swift              # macOS Accessibility & BackgroundWindowGuard 引擎
├── mcp_server.py                # 6 工具 MCP Server（零第三方依赖）
├── run_status.py                # 状态观测与 pid_alive 实时核验
├── colab_mcp_bridge.py          # Google Colab MCP 桥接扩展
├── install.sh / uninstall.sh    # 一键编译部署与卸载脚本
├── setup-mcp.sh / setup-colab.sh
├── scripts/
│   ├── doctor.sh                # 一键环境与 MCP 握手诊断
│   └── setup-agent.sh           # 代理宿主自动接入配置
├── skills/
│   ├── gemini-app/SKILL.md      # 主技能操作规范
│   └── colab-gpu/SKILL.md       # Colab GPU 卸载技能
├── docs/                        # architecture-v2 / setup / reference / agents / colab-mcp / network-mcp
├── examples/                    # Antigravity / Cursor / Codex 配置与任务书模板
└── tests/                       # 零依赖单元测试套件
```

</details>

更多文档请参阅：[安装配置指南](./docs/setup.md) · [参考手册](./docs/reference.md) · [多代理接入](./docs/agents.md) · [Colab MCP 桥接](./docs/colab-mcp.md) · [技能规范](./skills/gemini-app/SKILL.md)。

---

<a id="releases"></a>
## 📈 版本演进

| 版本 | 核心里程碑 |
| :--- | :--- |
| **[`v2.0`](https://github.com/CaiJichang212/GeminiAppPlugin/releases/tag/v2.0)** | 全新 GeminiDock v2.0 架构：单任务单会话隔离、4 路 FIFO + `kqueue` 唤醒、`CFPreferences` 精确目录挂载 + LRU(20)、Carbon/Neon/Helium 智能路由与降级、锁外异步改名、边角隐身守卫与 6 工具 MCP Server |
| `v1.4.0` | 初代 `conv_pool` 复用池、基础 3 工具 MCP 与 CLI 调度原型 |

---

## 🤝 参与贡献、测试与生态

运行零依赖单元测试：
```bash
/usr/bin/python3 -m unittest discover -s tests -p "test_*.py" -v
```

### 同系列开源项目
- [github-readme-writer](https://github.com/CaiJichang212/github-readme-writer) — 4 回合高转化双语 GitHub README 工程化生成与线上验锚点插件
- [bilibili-auto-publisher](https://github.com/CaiJichang212/bilibili-auto-publisher) — 纯标准库 B 站创作中心自动化预检、预览与发布插件
- [ChipTemp](https://github.com/CaiJichang212/ChipTemp) — Apple Silicon MacBook 零联网原生菜单栏温度监控工具
- [flclash-us-isp-chain](https://github.com/CaiJichang212/flclash-us-isp-chain) — FlClash 链式代理与纯净住宅 IP 路由配置技能

如果这个项目对你有帮助，欢迎点一颗 **Star ⭐** 支持持续迭代！

[![Star History Chart](https://api.star-history.com/svg?repos=CaiJichang212/GeminiAppPlugin&type=Date)](https://star-history.com/#CaiJichang212/GeminiAppPlugin&Date)

---

<a id="license"></a>
## 📄 开源协议

本项目基于 [MIT License](./LICENSE) 协议开源。
