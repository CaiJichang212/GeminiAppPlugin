<div align="center">
  <img src="assets/logo.svg" alt="GeminiDock Logo" width="108" />
  <h1>GeminiAppPlugin (GeminiDock v2.0)</h1>
  <p>
    <strong>True-background macOS Gemini.app Task mode automation — 1-task-1-conversation isolation, zero focus theft, and native kqueue millisecond wakeup for CLI &amp; 6-tool MCP</strong>
  </p>
  <p>
    <em>把 macOS 原生 Gemini.app 任务模式升级为单任务隔离、真后台零打扰、kqueue 毫秒级唤醒的 CLI 与 6 工具 MCP 子代理引擎。</em>
  </p>

  <p>
    <a href="./README.md">简体中文</a> | <strong>English</strong>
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
    <a href="#features">Features</a> •
    <a href="#architecture">Architecture</a> •
    <a href="#benchmarks">Benchmarks</a> •
    <a href="#quick-start">Quick Start</a> •
    <a href="#mcp-cli">MCP &amp; CLI</a> •
    <a href="#releases">Releases</a> •
    <a href="#license">License</a>
  </p>
</div>

---

> **TL;DR**: Pass a `project_dir` and task brief → automatically mount the exact folder via `CFPreferences`, schedule through a dual-lock 4-way FIFO queue with off-screen stealth dispatch → collect `result.md` ending in `DONE` with `<10ms` native `kqueue` wakeup.

<a id="features"></a>
## ✨ Key Features

- **1-Task-1-Dedicated-Conversation + 4-Way FIFO Concurrency (R1)**: Completely retires legacy `prepare-pool` and shared `conv_pool`. Every `dispatch` creates a fresh isolated Task conversation and seals it on completion; cross-project `followup` is hard-blocked with exit code `22`. Splits `state_file.lock` (`<5ms`) and `ui_ax.lock` (`~3s`), runs up to `MAX_CONCURRENT_TASKS = 4` with FIFO queueing, and wakes up in `<10ms` via native macOS `select.kqueue` (`EVFILT_VNODE`).
- **Exact Folder Mounting via `CFPreferences` + LRU(20) Bookmarks (R2)**: Injects standard UUID folder bookmarks into `com.google.GeminiMacOS` via `CFPreferencesSetAppValue` + `CFPreferencesAppSynchronize`. Prefers exact project mounting (`exact`) with seamless fallback to the deepest connected parent (`parent_fallback`). `auto_bookmarks.json` evicts only plugin-injected completed bookmarks using LRU(20), **100% preserving user-configured parent folders**.
- **Smart Carbon / Neon Routing + Seamless `Helium` Downgrade (R3)**: Routes coding/engineering/multimodal workloads to `Carbon` and deep research/analysis (`task_type="analysis"`) to `Neon`. When 5-hour quota limits grey out a tier, automatically falls back to `Helium` without aborting, transparently reporting `model_downgraded=true` and `quota_reset_hint`.
- **Out-of-Lock Async Renaming + Whitelisted History Pruning (R4)**: Extracts concise `[ProjectShortName] Task Summary` titles (≤30 chars) and renames asynchronously via `_bg-rename` after releasing the UI lock (`0ms` launch blocking). `prune-history` (default `--dry-run`) targets only automated conversations registered in `task_registry.json`, leaving manual chats untouched.
- **Corner Stealth Anchor + Mandatory `Cmd+H` Hiding + Real Foreground Metering (R5)**: `BackgroundWindowGuard` persists `last_non_gemini_app.json` (never locking onto `com.google.GeminiMacOS`), moves the window off-screen to `(maxX-6, maxY-6)` during menu interaction, immediately hides with `Cmd+H` and restores focus, and measures real `foreground_sec` at 25ms intervals. Run `geminidock show` anytime to restore the centered window.
- **Standard Plugin Bundle + 6-Tool MCP Server v2.0 (R6)**: Zero third-party Python dependencies. Ships a complete 6-tool MCP loop (`dispatch`, `followup`, `wait_done`, `status`, `cancel`, `prune_history`), `doctor.sh` environment diagnostics, and a companion `colab-gpu` skill.

---

<a id="architecture"></a>
## 📐 Architecture & Workflow

```mermaid
flowchart LR
    A["MCP / CLI Dispatch\ndispatch / followup"] -->|"state lock <5ms"| B["4-Way FIFO Queue\ntask_registry.json"]
    B -->|"CFPreferences inject"| C["Exact Folder Mount\nexact / parent_fallback"]
    C -->|"UI lock ~3s + stealth"| D["Gemini.app Task Mode\nCarbon / Neon / Helium"]
    D -.->|"0ms out-of-lock"| E["_bg-rename\n[Project] Summary"]
    D -->|"kqueue EVFILT_VNODE"| F["<10ms Wakeup\nresult.md + DONE"]
```

See [docs/architecture-v2.md](./docs/architecture-v2.md) for the full architecture specification and `/tmp/gemini-app-run-state/` layout.

---

<a id="benchmarks"></a>
## ⚡ Benchmark Comparison (v1.x vs v2.0)

| Dimension | Legacy v1.4.0 | GeminiDock v2.0 |
| :--- | :--- | :--- |
| **Session Isolation** | Shared `conv_pool` + 15-item sidebar scan, prone to cross-talk | **1 Task = 1 Dedicated Conv**, cross-project `followup` rejected (`exit 22`) |
| **Folder Mounting** | Shared parent folder only, no project boundary | `CFPreferences` UUID injection with `exact` + `parent_fallback` + LRU(20) |
| **Model Routing** | 94/94 runs stuck on `default`, silent drops on quota | Smart `Carbon` / `Neon` routing + seamless `Helium` fallback with metadata |
| **Rename Latency** | 0 renames in MCP / `+5.8s` sync blocking in CLI | Out-of-lock `_bg-rename`, **`0ms` dispatch overhead** |
| **Focus Stealth** | `prev_app="Gemini"` focus self-lock, fake `0.0s` metric | Off-screen corner anchor + mandatory `Cmd+H` + 25ms real `foreground_sec` |
| **Completion Wait** | Polling delay & stale `running` states | Native `select.kqueue` **zero-polling `<10ms` wakeup** + live `pid_alive` check |

---

<a id="quick-start"></a>
## 🚀 Quick Start

### 1. Prerequisites
- Apple Silicon Mac (`arm64`) running macOS 15 (Sequoia)+
- `/Applications/Gemini.app` installed and signed in
- System Python 3.9+ and Xcode Command Line Tools (to compile `ax_helper.swift`, zero external Python packages)

### 2. One-Command Build & Install
```bash
git clone https://github.com/CaiJichang212/GeminiAppPlugin.git
bash GeminiAppPlugin/install.sh
```
> Compiles `gemini-ax-helper` and deploys binaries and skills to `~/.local/share/geminidock`, `~/.local/bin` (`gemini-app-run` / `geminidock`), and `~/.agents/skills/gemini-app`.

### 3. Environment Health Check
```bash
bash GeminiAppPlugin/scripts/doctor.sh
```
> Verifies macOS Accessibility (TCC) permissions, 6-tool MCP handshake, and recursion guardrails.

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

### MCP Server v2.0 (6 Tools)

| Tool | Key Parameters | Purpose |
| :--- | :--- | :--- |
| `dispatch` | `dir`, `brief_text`, `title?`, `model?`, `task_type?`, `timeout_min?` | Create a dedicated conversation and return after takeoff handshake (`conv_id` or `queued`) |
| `wait_done` | `task_id`, `wait_seconds=145` | Zero-polling `select.kqueue` wait returning full `result.md` within milliseconds of `DONE` |
| `followup` | `task_id` / `conv_id`, `dir`, `text`, `model?` | Continue work inside the **same task & project directory** (`exit 22` on mismatch) |
| `status` | `task_id?`, `dir?`, `all?` | Live `pid_alive` verification with optional `dir` scoping |
| `cancel` | `task_id` | Graceful `SIGTERM` + `stop-conv` with immediate concurrency slot release |
| `prune_history` | `keep=50`, `older_than_days?`, `dry_run=true` | Whitelist-only cleanup of automated conversations in `task_registry.json` |

<details>
<summary><strong>Click to expand: CLI Cheat Sheet, Exit Codes & Repository Tree</strong></summary>

#### Common CLI Commands
```bash
# Deep analysis task (auto-routes to Neon)
geminidock --dir /path/to/project --brief /tmp/analysis.md --task-type analysis --title "Architecture audit"

# Same-task follow-up (enforces project ownership)
geminidock --dir /path/to/project --followup-task-id <task_id> --brief /tmp/followup.md

# Status inspection, graceful cancel, restore window, dry-run cleanup
geminidock status --dir /path/to/project
geminidock cancel --task-id <task_id>
geminidock show
geminidock prune-history --keep 50 --dry-run
```

#### Exit Codes
| Code | Meaning |
| :--- | :--- |
| `0` | Completed cleanly (`result.md` ends with `DONE`) |
| `10` | Missing macOS Accessibility permission (enable host app & `gemini-ax-helper` in System Settings) |
| `13` | Directory not mounted and no connected parent fallback, or screen locked |
| `16` / `17` / `124` | Stopped without `DONE` (including quota cutoff) / confirmation timeout / overall timeout |
| `18` | Follow-up target unregistered or still running |
| `22` | **Cross-project follow-up rejected** (use a new `dispatch` instead) |

#### Repository Tree
```text
GeminiAppPlugin/
├── plugin.json                  # Antigravity plugin manifest (v2.0.0)
├── gemini-app-run               # Core scheduler, dual-lock FIFO queue, kqueue & CLI
├── ax_helper.swift              # macOS Accessibility & BackgroundWindowGuard engine
├── mcp_server.py                # 6-tool zero-dependency MCP Server
├── run_status.py                # Status reporter & live pid_alive validator
├── colab_mcp_bridge.py          # Google Colab MCP bridge
├── install.sh / uninstall.sh    # One-command build, deploy & uninstall scripts
├── setup-mcp.sh / setup-colab.sh
├── scripts/
│   ├── doctor.sh                # Environment & MCP handshake diagnostics
│   └── setup-agent.sh           # Host agent auto-registration
├── skills/
│   ├── gemini-app/SKILL.md      # Primary agent skill instructions
│   └── colab-gpu/SKILL.md       # Companion Colab GPU offload skill
├── docs/                        # architecture-v2 / setup / reference / agents / colab-mcp / network-mcp
├── examples/                    # Antigravity / Cursor / Codex configs & brief templates
└── tests/                       # Zero-dependency unittest suite
```

</details>

More documentation: [Setup Guide](./docs/setup.md) · [Reference](./docs/reference.md) · [Agent Integrations](./docs/agents.md) · [Colab MCP](./docs/colab-mcp.md) · [Skill Spec](./skills/gemini-app/SKILL.md).

---

<a id="releases"></a>
## 📈 Releases

| Version | Highlights |
| :--- | :--- |
| **[`v2.0`](https://github.com/CaiJichang212/GeminiAppPlugin/releases/tag/v2.0)** | Complete GeminiDock v2.0 architecture: 1-task-1-conv isolation, 4-way FIFO + `kqueue` wakeup, `CFPreferences` exact folder mounting + LRU(20), Carbon/Neon/Helium routing & downgrade, out-of-lock async rename, corner stealth guard, and 6-tool MCP Server |
| `v1.4.0` | Initial `conv_pool` reuse prototype, 3-tool MCP server, and CLI runner |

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
