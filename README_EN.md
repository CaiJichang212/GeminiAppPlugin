<div align="center">
  <img src="assets/logo.svg" alt="GeminiDock Logo" width="108" />
  <h1>GeminiAppPlugin (GeminiDock v2.2)</h1>
  <p>
    <strong>True-background macOS Gemini.app Task mode automation — 1-task-1-conversation isolation, auto confirmation approval, zero focus theft, and native kqueue millisecond wakeup for CLI &amp; 7-tool MCP</strong>
  </p>
  <p>
    <em>把 macOS 原生 Gemini.app 任务模式升级为单任务隔离、真后台零打扰、kqueue 毫秒级唤醒的 CLI 与 7 工具 MCP 子代理引擎。</em>
  </p>

  <p>
    <a href="./README.md">简体中文</a> | <strong>English</strong>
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
    <a href="#features">Features</a> •
    <a href="#architecture">Architecture</a> •
    <a href="#benchmarks">Evolution</a> •
    <a href="#quick-start">Quick Start</a> •
    <a href="#mcp-cli">MCP &amp; CLI</a> •
    <a href="#releases">Releases</a> •
    <a href="#license">License</a>
  </p>
</div>

---

> **TL;DR**: Pass a `project_dir` and on-disk `brief_path` → enforce a triple blank draft page guard, `<0.5s` in-lock atomic rename, 4-way FIFO queue, and active bottom-right stealth residence → auto-approve confirmation cards and collect `result.md` ending in `DONE` with `<10ms` native `kqueue` wakeup.

<a id="features"></a>
## ✨ Key Features (v2.2)

- **1-Task Isolation + Triple Blank Draft Guard + Anti-Redispatch**: Every `dispatch` creates a fresh dedicated Task conversation protected by a triple blank draft page guard. Duplicate active tasks for the same directory and brief are blocked with `exit 23`, and cross-project `followup` calls are rejected with `exit 22`. Dual locks (`state_file.lock` `<5ms` + `ui_ax.lock`) power a 4-way FIFO queue (queue timeout `exit 21`) with `<10ms` native `select.kqueue` (`EVFILT_VNODE`) wakeup.
- **Auto Confirmation Card Approval + Zero-Scroll First-Screen Inspection**: Batch-inspects active tasks without scrolling the sidebar and automatically approves confirmation cards in priority order: **`在此对话中允许` (Allow in this chat) > `允许一次` (Allow once) > `允许` (Allow)**.
- **`<0.5s` In-Lock Atomic Rename + Latest-40 Unpinned History Pruning**: Formats `[ProjectShortName] Summary` (≤30 chars) and renames atomically inside the dispatch lock in `<0.5s` to eliminate sidebar race conditions. History pruning keeps the **latest 40 unpinned automated conversations** by default (`prune-history --keep 40 --dry-run`), 100% preserving manual and pinned chats.
- **Active Bottom-Right Residence + 30s Idle Auto-Hide**: `BackgroundWindowGuard` persists `last_non_gemini_app.json` (never locking onto Gemini itself), anchors the window off-screen at `(maxX-6, maxY-6)` while tasks are active, and auto-hides (`Cmd+H`) after 30s of full idle. Run `geminidock show` anytime to restore the centered window.
- **Transparent Folder Mounting + Smart Model Routing & Quota Circuit Breaker**: Because running `Gemini.app` loads bookmarks at startup, **one-time manual connection of top-level workspace parent folders + `parent_fallback` subdirectory isolation** is the runtime norm, while `CFPreferences` auto-bookmarks (LRU 20) serve as pre-cold-start optimization. Routes `Carbon` / `Neon` by `task_type`, downgrades seamlessly to `Helium` on 5h tier limits, and trips `exit 20` (`OUT_OF_QUOTA`) when generation quota is exhausted.
- **Zero-Dependency 7-Tool MCP Server v2.2**: Exposes `dispatch`, `followup`, `wait_done`, **`wait_any`** (single-kqueue concurrent multi-task wait returning immediately on first completion with `max_result_chars=300` default), `status`, `cancel`, and `prune_history` with on-disk `brief_path` / `text_path` support, zero response body while `running`, `doctor.sh` diagnostics, and companion `colab-gpu` skill.

---

<a id="architecture"></a>
## 📐 Architecture & Workflow

```mermaid
flowchart LR
    A["MCP / CLI Dispatch\nbrief_path / text_path"] -->|"anti-redispatch exit 23\nstate lock <5ms"| B["4-Way FIFO Queue\ntask_registry.json"]
    B -->|"parent folder + parent_fallback\nCFPreferences pre-register"| C["Triple Blank Draft Guard\n<0.5s In-Lock Rename"]
    C -->|"Active Corner Residence\n30s Idle Cmd+H Hide"| D["Gemini.app Task Mode\nZero-Scroll + Auto Approve"]
    D -->|"kqueue EVFILT_VNODE"| E["<10ms Wakeup\nresult.md + DONE"]
```

See [docs/architecture-v2.md](./docs/architecture-v2.md) for the full v2.1 specification, folder-mounting runtime contract, and `/tmp/gemini-app-run-state/` layout.

---

<a id="benchmarks"></a>
## ⚡ Evolution Comparison (v1.x vs v2.0 vs v2.1)

| Dimension | Legacy v1.x | GeminiDock v2.0 | GeminiDock v2.1 |
| :--- | :--- | :--- | :--- |
| **Isolation & Guardrails** | Shared pool prone to cross-talk | 1 Task = 1 Conv + cross-project `exit 22` | **Triple blank draft guard** + duplicate live task `exit 23` + queue timeout `exit 21` |
| **Inspection & Confirmations** | Manual clicks & slow scrolling | Basic polling | **Zero-scroll first-screen batch inspection** + auto confirmation approval |
| **Session Renaming** | None or `+5.8s` sync block | Out-of-lock async `_bg-rename` | **`<0.5s` in-lock atomic rename**, zero sidebar race |
| **Stealth & Pruning** | Focus theft, unbounded history | Per-action hide + `keep=50` | **Active corner residence + 30s idle hide** + keep **latest 40 unpinned** auto chats |
| **Model & Quota Handling** | Unrouted defaults | `Carbon`/`Neon` + `Helium` downgrade | Dedicated **`exit 20` (`OUT_OF_QUOTA`)** circuit breaker |
| **MCP Context Budget** | 3 tools, inline full text | 6 tools + `kqueue` wakeup | On-disk **`brief_path`/`text_path`**, `max_result_chars=4000`, **zero body when `running`** |

---

<a id="quick-start"></a>
## 🚀 Quick Start

### 1. Prerequisites
- Apple Silicon Mac (`arm64`) running macOS 15 (Sequoia)+
- `/Applications/Gemini.app` installed and signed in, with your top-level workspace parent folder (e.g. `~/projects`) connected once under **Settings (`Cmd+,`) → Tasks → Connected Folders**
- System Python 3.9+ and Xcode Command Line Tools (to compile `ax_helper.swift`, zero external Python packages)

### 2. One-Command Build & Install
```bash
git clone https://github.com/CaiJichang212/GeminiAppPlugin.git
bash GeminiAppPlugin/install.sh --add-path
```
> Compiles `gemini-ax-helper` with an isolated Swift module cache, cleans legacy leftovers (`run_status.py`, `MAIN-USE.md`), deploys `~/.local/bin/{geminidock,gemini-app-run}` and `~/.agents/skills/gemini-app/SKILL.md`, and syncs Antigravity MCP tool schemas.

### 3. Environment Health Check
```bash
bash GeminiAppPlugin/scripts/doctor.sh
```
> Verifies macOS Accessibility (TCC) permissions, active-account model toggle, 7-tool MCP handshake, and anti-recursion guardrails.

### 4. Minimal Run Example
```bash
# Dispatch a coding task (auto-routes to Carbon; prints result.md path on exit 0)
geminidock \
  --dir /path/to/your-project \
  --brief /tmp/brief.md \
  --title "Add core unit tests" \
  --task-type code \
  --timeout 20
```

---

<a id="mcp-cli"></a>
## 🔧 MCP Tools, CLI & Repository Layout

### MCP Server v2.2 (7 Tools)

| Tool | Key Parameters | Purpose |
| :--- | :--- | :--- |
| `dispatch` | `dir`, `brief_path` (preferred) / `brief_text`, `title?`, `model?`, `task_type?`, `timeout_min?`, `max_result_chars=4000` | Create a dedicated conversation and return after takeoff handshake (zero body while `running`/`queued`) |
| `wait_done` | `task_id`, `wait_seconds=145`, `max_result_chars=4000` | Zero-polling `select.kqueue` wait for a single task, returning `result.md` within milliseconds of `DONE` |
| `wait_any` | `task_ids`, `wait_seconds=165`, `max_result_chars=300` | Single-`kqueue` concurrent wait across multiple task slots; returns immediately on first terminal task with remaining `pending_task_ids` |
| `followup` | `task_id` / `conv_id`, `dir`, `text_path` (preferred) / `text`, `model?` | Continue work inside the **same task & project directory** (`exit 22` on mismatch) |
| `status` | `task_id?`, `dir?`, `all?`, `max_result_chars=4000` | Live `pid_alive` verification with zero response body while `running` |
| `cancel` | `task_id` | Graceful `SIGTERM` + `stop-conv` with immediate concurrency slot release |
| `prune_history` | `keep=40`, `older_than_days?`, `dry_run=true` | Whitelist-only cleanup of unpinned automated conversations in `task_registry.json` |

<details>
<summary><strong>Click to expand: CLI Cheat Sheet, Full Exit Codes & Repository Tree</strong></summary>

#### Common CLI Commands
```bash
# Deep analysis task (auto-routes to Neon)
geminidock --dir /path/to/project --brief /tmp/analysis.md --task-type analysis --title "Architecture audit"

# Same-task follow-up (enforces project ownership)
geminidock --dir /path/to/project --followup-task-id <task_id> --brief /tmp/followup.md

# Status inspection, graceful cancel, restore window, dry-run unpinned history cleanup
geminidock status --dir /path/to/project
geminidock cancel --task-id <task_id>
geminidock show
geminidock prune-history --keep 40 --dry-run
```

#### Complete Exit Code Table (v2.1)
| Code | Meaning |
| :---: | :--- |
| `0` | Completed cleanly (`result.md` ends with `DONE`) |
| `2` | Invalid CLI arguments or missing path |
| `10` | Missing macOS Accessibility permission (enable host app & `gemini-ax-helper` in System Settings) |
| `11` | `/Applications/Gemini.app` unavailable or main window missing |
| `12` | Conversation creation, triple blank draft guard, or Task mode switch failed |
| `13` | Directory not mounted and no connected parent fallback, or screen locked |
| `14` | Failed to write prompt or press send |
| `15` | `gemini-ax-helper` build or execution failure |
| `16` | Conversation stopped without `DONE` (auto-continue exhausted) |
| `17` | Timed out waiting for manual confirmation on an unapproved card |
| `18` | Follow-up target unregistered or still running |
| `19` | Active conversation lost or closed unexpectedly |
| `20` | **`OUT_OF_QUOTA` circuit breaker** (switch backend; do not blindly retry) |
| `21` | **4-way FIFO queue wait timed out** |
| `22` | **Cross-project follow-up rejected** (use a new `dispatch` instead) |
| `23` | **Duplicate active task rejected** for same dir + brief |
| `124` | Overall task timeout |
| `130` | Interrupted via `SIGINT` / `SIGTERM` |

#### Repository Tree
```text
GeminiAppPlugin/
├── plugin.json                  # Antigravity plugin manifest (v2.2.0)
├── gemini-app-run               # Core scheduler, dual-lock FIFO queue, kqueue & CLI
├── ax_helper.swift              # macOS Accessibility, auto-approve & corner stealth engine
├── mcp_server.py                # 7-tool zero-dependency MCP Server v2.2 (incl. wait_any)
├── colab_mcp_bridge.py          # Google Colab MCP bridge
├── install.sh / uninstall.sh    # One-command build, deploy & uninstall scripts
├── setup-mcp.sh / setup-colab.sh
├── scripts/
│   ├── doctor.sh                # Environment, dynamic account toggle & MCP diagnostics
│   └── setup-agent.sh           # Host agent auto-registration & MCP schema export
├── skills/
│   ├── gemini-app/SKILL.md      # Lean anti-shadowing primary agent skill
│   └── colab-gpu/SKILL.md       # Companion Colab GPU offload skill (explicit invoke)
├── docs/                        # architecture-v2 / setup / reference / agents / colab-mcp / network-mcp
├── examples/                    # Antigravity / Cursor / Codex configs & brief templates
└── tests/                       # Zero-dependency unittest suite
```

</details>

More documentation: [Setup Guide](./docs/setup.md) · [Reference](./docs/reference.md) · [Architecture](./docs/architecture-v2.md) · [Agent Integrations](./docs/agents.md) · [Colab MCP](./docs/colab-mcp.md) · [Skill Spec](./skills/gemini-app/SKILL.md).

---

<a id="releases"></a>
## 📈 Releases

| Version | Highlights |
| :--- | :--- |
| **`v2.2`** | Upgraded MCP Server to **7 tools** with single-`kqueue` concurrent `wait_any(task_ids, wait_seconds=165, max_result_chars=300)`: monitors multiple parallel slots in one call, wakes immediately when any task reaches terminal state (returning compact output + `pending_task_ids`), eliminating serial `wait_done` host blocking; synced `SKILL.md`, `doctor.sh`, `install.sh`, and full unit tests |
| **[`v2.1`](https://github.com/CaiJichang212/GeminiAppPlugin/releases/tag/v2.1)** | Auto confirmation card approval (`Allow in this chat` > `Allow once` > `Allow`), triple blank draft page guard, `<0.5s` in-lock atomic rename, zero-scroll first-screen batch inspection, active corner residence + 30s idle auto-hide, latest-40 unpinned history pruning, MCP `brief_path`/`text_path` + `max_result_chars=4000` + zero body when `running`, exit codes `20/21/23`, lean anti-shadowing skills, and removal of `run_status.py`/`MAIN-USE.md` |
| **[`v2.0`](https://github.com/CaiJichang212/GeminiAppPlugin/releases/tag/v2.0)** | Complete GeminiDock v2.0 architecture: 1-task-1-conv isolation, 4-way FIFO + `kqueue` wakeup, `CFPreferences` bookmark pre-registration + LRU(20), Carbon/Neon/Helium routing & downgrade, corner stealth guard, and 6-tool MCP Server |
| `v1.4.0` | Initial session-reuse prototype, 3-tool MCP server, and CLI runner |

---

## 🤝 Contributing, Testing & Ecosystem

Run the zero-dependency unit test suite:
```bash
/usr/bin/python3 -m unittest discover -s tests -p "test_*.py" -v
```

### Related Open-Source Projects
- [github-readme-writer](https://github.com/CaiJichang212/github-readme-writer) — 4-turn high-converting bilingual GitHub README plugin with live HTML anchor verification
- [bilibili-auto-publisher](https://github.com/CaiJichang212/bilibili-auto-publisher) — Pure-stdlib Bilibili Creator Studio preflight, preview, and publishing plugin
- [ChipTemp](https://github.com/CaiJichang212/ChipTemp) — Offline native macOS menu bar thermal monitor for Apple Silicon MacBooks
- [flclash-us-isp-chain](https://github.com/CaiJichang212/flclash-us-isp-chain) — FlClash dialer-proxy + static residential US ISP chain configuration skill

If you find this project useful, please consider giving it a **Star ⭐**!

[![Star History Chart](https://api.star-history.com/svg?repos=CaiJichang212/GeminiAppPlugin&type=Date)](https://star-history.com/#CaiJichang212/GeminiAppPlugin&Date)

---

<a id="license"></a>
## 📄 License

Released under the [MIT License](./LICENSE).
