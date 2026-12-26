<div align="center">
  <img src="assets/logo.svg" alt="GeminiDock Logo" width="108" />
  <h1>GeminiAppPlugin (GeminiDock v2.2)</h1>
  <p>
    <strong>把 macOS 原生 Gemini.app 任务模式升级为单任务隔离、真后台零打扰、kqueue 毫秒级唤醒的 CLI 与 7 工具 MCP 子代理引擎</strong>
  </p>
  <p>
    <em>Turn macOS native Gemini.app Task mode into a true-background, 1-task-1-conversation isolated CLI &amp; 7-tool MCP subagent engine with native kqueue millisecond wakeup.</em>
  </p>

  <p>
    <strong>简体中文</strong> | <a href="./README_EN.md">English</a>
  </p>

  <p>
    <a href="https://github.com/CaiJichang212/GeminiAppPlugin/releases"><img src="https://img.shields.io/badge/Version-v2.2.0-blue?style=flat-square" alt="Version" /></a>
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="License" /></a>
    <a href="https://github.com/CaiJichang212/GeminiAppPlugin/stargazers"><img src="https://img.shields.io/github/stars/CaiJichang212/GeminiAppPlugin?style=flat-square&logo=github" alt="GitHub Stars" /></a>
    <a href="https://github.com/CaiJichang212/GeminiAppPlugin/network/members"><img src="https://img.shields.io/github/forks/CaiJichang212/GeminiAppPlugin?style=flat-square&logo=git" alt="GitHub Forks" /></a>
    <img src="https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 15+ Apple Silicon" />
    <img src="https://img.shields.io/badge/Python-3.9%2B%20Zero%20Deps-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 3.9+ Zero Deps" />
    <img src="https://img.shields.io/badge/MCP-7%20Tools-6B46C1?style=flat-square" alt="MCP 7 Tools" />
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

> **一句话定位**：输入 `project_dir` 与盘上任务书 `brief_path` → 经三重空白草稿页门禁、派发锁内 `<0.5s` 原地原子改名、4 路 FIFO 并发调度与活跃期右下角隐身常驻执行 → 全自动放行确认卡并借助原生 `kqueue` 毫秒级回收带 `DONE` 标记的 `result.md`。

<a id="features"></a>
## ✨ 核心特性（v2.2）

- **单任务隔离 + 三重空白草稿门禁 + 防重派**：每次 `dispatch` 独占新建 1 个 Task 会话，三重空白草稿页门禁杜绝误写旧会话；同目录同任务书已有活任务以退出码 `23` 拦截，跨项目追问以退出码 `22` 拦截。双锁（`state_file.lock` `<5ms` + `ui_ax.lock`）+ 4 路 FIFO 并发队列（排队超时 `exit 21`）+ 原生 `select.kqueue`（`EVFILT_VNODE`）`<10ms` 唤醒。
- **全自动确认卡放行 + 首屏零滚动批量巡检**：首屏零滚动批量巡检活跃会话状态，遇确认卡片按优先级 **`在此对话中允许` > `允许一次` > `允许`** 自动放行，最大限度消除人工介入卡死。
- **派发锁内 `<0.5s` 原地原子改名 + 保留最新 40 条非置顶瘦身**：自动提炼 `[项目短名] 任务摘要`（≤30 字）并在释放派发锁前 `<0.5s` 原地原子改名，消除侧栏定位竞态；历史瘦身默认**保留最新 40 条非置顶自动化会话**（`prune-history --keep 40 --dry-run`），100% 保护用户手动与置顶对话。
- **活跃期右下角常驻 + 空闲 30s 自动隐藏**：`BackgroundWindowGuard` 持久化 `last_non_gemini_app.json`（严格排除 Gemini 自身），活跃期将窗口静默锚定于右下角屏外 `(maxX-6, maxY-6)` 不抢焦点，全部任务空闲 30s 后自动 `⌘H` 隐藏；随时可用 `geminidock show` 还原居中窗口。
- **目录挂载边界透明 + 智能双档路由与配额熔断**：运行中 `Gemini.app` 启动时读取书签，因此「顶层工作根父目录一次手动关联 + `parent_fallback` 子目录隔离」是运行期常态，`CFPreferences` 自动书签（LRU(20)）用于冷启前预注册优化。默认按 `task_type` 路由 `Carbon` / `Neon`，5 小时限额无缝降级 `Helium`，生图或关键配额耗尽以退出码 `20`（`OUT_OF_QUOTA`）快速熔断。
- **零依赖 7 工具 MCP Server v2.2**：提供 `dispatch`、`followup`、`wait_done`、**`wait_any`**（单 `kqueue` 并发等待多槽任务率先完成，默认 `max_result_chars=300`）、`status`、`cancel`、`prune_history`；支持盘上 `brief_path` / `text_path` 传参、`running` 状态零正文返回，并内置 `doctor.sh` 体检与 `colab-gpu` 扩展技能。

---

<a id="architecture"></a>
## 📐 架构与工作流

```mermaid
flowchart LR
    A["MCP / CLI 派发\nbrief_path / text_path"] -->|"防重派 exit 23\n状态锁 <5ms"| B["4路 FIFO 队列\ntask_registry.json"]
    B -->|"顶层父目录 + parent_fallback\nCFPreferences 预注册"| C["三重空白草稿门禁\n锁内 <0.5s 原地改名"]
    C -->|"活跃期右下角常驻\n空闲 30s ⌘H 隐藏"| D["Gemini.app Task 模式\n首屏巡检 + 自动放行确认卡"]
    D -->|"kqueue EVFILT_VNODE"| E["<10ms 完工唤醒\nresult.md + DONE"]
```

完整架构、目录挂载现实与状态文件布局（`/tmp/gemini-app-run-state/`）详见 [docs/architecture-v2.md](./docs/architecture-v2.md)。

---

<a id="benchmarks"></a>
## ⚡ 演进对比（v1.x vs v2.0 vs v2.1）

| 维度 | v1.x 旧架构 | v2.0 架构 | v2.1 现行方案 |
| :--- | :--- | :--- | :--- |
| **会话隔离与防重派** | 共享复用池易串话 | 1 Task = 1 Conv + 跨项目 `exit 22` | 新增**三重空白草稿页门禁** + 重复活任务 `exit 23` + 队列超时 `exit 21` |
| **确认卡与巡检** | 人工手动点确认、翻页慢 | 基础自动轮询 | **首屏零滚动批量巡检** + 全自动确认卡放行（`在此对话中允许` > `允许一次` > `允许`） |
| **会话改名** | 无改名或阻塞 `+5.8s` | 锁外异步 `_bg-rename` | **派发锁内 `<0.5s` 原地原子改名**，零侧栏竞态 |
| **窗口隐身与历史维护** | 抢焦点、会话无限堆积 | 每次显隐 + `keep=50` | **活跃期右下角常驻 + 空闲 30s 自动隐藏** + 保留最新 **40 条非置顶**自动化会话 |
| **模型与配额熔断** | 裸奔默认模型 | `Carbon`/`Neon` 路由 + `Helium` 降级 | 新增独立 `exit 20`（`OUT_OF_QUOTA`）熔断，避免盲重试 |
| **MCP 上下文效率** | 3 工具内联全文 | 6 工具 + `kqueue` 唤醒 | 支持盘上 **`brief_path`/`text_path`**、`max_result_chars=4000`、**`running` 零正文** |

---

<a id="quick-start"></a>
## 🚀 快速开始

### 1. 环境准备
- Apple Silicon Mac (`arm64`) + macOS 15 (Sequoia)+
- 已安装并登录 `/Applications/Gemini.app`，并在 **设置（`⌘,`）→ 任务 → 关联的文件夹** 中关联顶层工作父目录（如 `~/projects`）
- 系统自带 Python 3.9+ 与 Xcode Command Line Tools（用于编译 `ax_helper.swift`，零第三方依赖）

### 2. 一键安装与编译部署
```bash
git clone https://github.com/CaiJichang212/GeminiAppPlugin.git
bash GeminiAppPlugin/install.sh --add-path
```
> 自动编译 `gemini-ax-helper`（独立 Swift 模块缓存），清理旧版残留（`run_status.py`、`MAIN-USE.md`），部署 `~/.local/bin/{geminidock,gemini-app-run}` 与 `~/.agents/skills/gemini-app/SKILL.md`，并同步导出 Antigravity MCP 工具 Schema。

### 3. 一键环境体检
```bash
bash GeminiAppPlugin/scripts/doctor.sh
```
> 自动校验 macOS 辅助功能（TCC）权限、当前激活账号模型开关、7 工具 MCP 握手与防套娃护栏。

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

### MCP Server v2.2 七大工具

| 工具 | 关键参数 | 核心作用 |
| :--- | :--- | :--- |
| `dispatch` | `dir`, `brief_path` (推荐) / `brief_text`, `title?`, `model?`, `task_type?`, `timeout_min?`, `max_result_chars=4000` | 新建独立会话并执行起飞握手（`running`/`queued` 零正文返回） |
| `wait_done` | `task_id`, `wait_seconds=145`, `max_result_chars=4000` | 基于 `select.kqueue` 零轮询阻塞等待单个任务，毫秒级回收 `result.md` |
| `wait_any` | `task_ids`, `wait_seconds=165`, `max_result_chars=300` | 单 `kqueue` 并发监听多槽任务，任意任务率先终态即刻返回并返回剩余 `pending_task_ids` |
| `followup` | `task_id` / `conv_id`, `dir`, `text_path` (推荐) / `text`, `model?` | 仅限**同一任务同一目录**追问续做（跨项目以 `exit 22` 拒绝） |
| `status` | `task_id?`, `dir?`, `all?`, `max_result_chars=4000` | 实时校验 `pid_alive` 消灭假 `running`，`running` 状态零正文 |
| `cancel` | `task_id` | 发送 `SIGTERM` 优雅 `stop-conv` 并释放并发槽，零脏状态残留 |
| `prune_history` | `keep=40`, `older_than_days?`, `dry_run=true` | 仅清理 `task_registry.json` 登记的非置顶自动化会话，100% 保护手动与置顶对话 |

<details>
<summary><strong>点击展开：CLI 常用命令、完整退出码对照表与仓库目录树</strong></summary>

#### CLI 常用命令
```bash
# 深度分析任务（自动路由 Neon）
geminidock --dir /path/to/project --brief /tmp/analysis.md --task-type analysis --title "架构瓶颈分析"

# 同任务追问（强校验项目归属）
geminidock --dir /path/to/project --followup-task-id <task_id> --brief /tmp/followup.md

# 状态查看、优雅取消、恢复居中窗口、非置顶历史瘦身预览
geminidock status --dir /path/to/project
geminidock cancel --task-id <task_id>
geminidock show
geminidock prune-history --keep 40 --dry-run
```

#### 完整退出码对照表（v2.1）
| 退出码 | 含义与排查建议 |
| :---: | :--- |
| `0` | 成功完成（`result.md` 末行已落盘 `DONE`） |
| `2` | CLI 参数错误或路径不存在 |
| `10` | 缺少 macOS 辅助功能权限（在「隐私与安全性 → 辅助功能」勾选宿主应用与 `gemini-ax-helper`） |
| `11` | `/Applications/Gemini.app` 未安装或主窗口不可用 |
| `12` | 会话创建、三重空白草稿页门禁或任务模式切换失败 |
| `13` | 目录未连接且无已连接父目录兜底，或在锁屏/未就绪下无法挂载 |
| `14` | 输入框写入或点击发送失败 |
| `15` | `gemini-ax-helper` 编译或执行异常 |
| `16` | 会话提前停机缺 `DONE`（自动续跑耗尽） |
| `17` | 存在未自动放行的确认卡片，等待人工确认超时 |
| `18` | 追问目标会话未登记或原任务仍在运行中 |
| `19` | 运行中会话丢失或意外关闭 |
| `20` | **`OUT_OF_QUOTA` 配额耗尽熔断**（切其他后端，禁止盲重试） |
| `21` | **并发队列等待超时**（先 `status` 检查或 `cancel` 积压任务） |
| `22` | **跨项目追问被拒绝**（改用新 `dispatch`） |
| `23` | **同目录同任务书已有活任务**（防重派拒，等待原 `task_id` 或先 `cancel`） |
| `124` | 任务总超时 |
| `130` | 收到 `SIGINT` / `SIGTERM` 优雅中止 |

#### 仓库目录树
```text
GeminiAppPlugin/
├── plugin.json                  # Antigravity 插件元数据（v2.2.0）
├── gemini-app-run               # 核心调度器、双锁 FIFO 队列、kqueue 与 CLI
├── ax_helper.swift              # macOS Accessibility、自动确认放行与边角隐身引擎
├── mcp_server.py                # 7 工具 MCP Server v2.2（零第三方依赖，含 wait_any）
├── colab_mcp_bridge.py          # Google Colab MCP 桥接扩展
├── install.sh / uninstall.sh    # 一键编译部署与卸载脚本
├── setup-mcp.sh / setup-colab.sh
├── scripts/
│   ├── doctor.sh                # 一键环境、动态账号开关与 MCP 握手诊断
│   └── setup-agent.sh           # 代理宿主自动接入与 MCP Schema 同步
├── skills/
│   ├── gemini-app/SKILL.md      # 极简防误触主技能规范
│   └── colab-gpu/SKILL.md       # Colab GPU 卸载技能（显式触发）
├── docs/                        # architecture-v2 / setup / reference / agents / colab-mcp / network-mcp
├── examples/                    # Antigravity / Cursor / Codex 配置与任务书模板
└── tests/                       # 零依赖单元测试套件
```

</details>

更多文档请参阅：[安装配置指南](./docs/setup.md) · [技术参考手册](./docs/reference.md) · [架构说明](./docs/architecture-v2.md) · [多代理接入](./docs/agents.md) · [Colab MCP 桥接](./docs/colab-mcp.md) · [技能规范](./skills/gemini-app/SKILL.md)。

---

<a id="releases"></a>
## 📈 版本演进

| 版本 | 核心里程碑 |
| :--- | :--- |
| **`v2.2`** | MCP Server 升级至 **7 工具**，新增单 `kqueue` 并发等待工具 `wait_any(task_ids, wait_seconds=165, max_result_chars=300)`：同时监听多槽并行任务并在首个终态到达时毫秒级返回（附带剩余 `pending_task_ids` 与紧凑摘要），彻底消除宿主客户端串行 `wait_done` 阻塞；同步更新 `SKILL.md`、`doctor.sh`、`install.sh` 与全量单元测试 |
| **[`v2.1`](https://github.com/CaiJichang212/GeminiAppPlugin/releases/tag/v2.1)** | 全自动确认卡放行（`在此对话中允许` > `允许一次` > `允许`）、三重空白草稿页门禁、派发锁内 `<0.5s` 原地原子改名、首屏零滚动批量巡检、活跃期右下角常驻 + 空闲 30s 自动隐藏、保留最新 40 条非置顶会话瘦身、MCP `brief_path`/`text_path` + `max_result_chars=4000` + `running` 零正文、独立退出码 `20/21/23`、Skill 极简防遮蔽与清理 `run_status.py`/`MAIN-USE.md` |
| **[`v2.0`](https://github.com/CaiJichang212/GeminiAppPlugin/releases/tag/v2.0)** | 全新 GeminiDock v2.0 架构：单任务单会话隔离、4 路 FIFO + `kqueue` 唤醒、`CFPreferences` 书签预注册 + LRU(20)、Carbon/Neon/Helium 智能路由与降级、边角隐身守卫与 6 工具 MCP Server |
| `v1.4.0` | 初代复用池、基础 3 工具 MCP 与 CLI 调度原型 |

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
