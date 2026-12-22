# GeminiDock v2.0 架构与工程设计说明

> 本文档对应源码仓库 `/Users/lzc/TNTprojectZ/AprojectZ/plugins/GeminiAppPlugin`，实现自定稿方案《Gemini App 插件（geminidock v2.0）全新架构与实施设计方案》。

## 1. 六大核心架构升级

| 维度 | v1.4.0 旧架构痛点 | v2.0 新架构实现 |
| :--- | :--- | :--- |
| **R1 会话生命周期与并发** | 跨任务 `conv_pool` + `prepare-pool` + 侧栏 15 条盲扫 + 全局单锁 | 单任务单新建独立会话（`task_registry.json`），跨项目 `followup` 以 `exit 22` 拒绝；`state_file.lock`（`<5ms`）与 `ui_ax.lock`（`~3s`）双锁拆分；4 路 FIFO 并发队列 + 原生 `select.kqueue` (`EVFILT_VNODE`) 毫秒级唤醒；30s 全局单例 `dismiss-backup` |
| **R2 精确项目文件夹挂载** | 仅挂载共享父目录，无物理项目隔离 | 利用 `/Applications/Gemini.app` 非沙箱特性，通过 `CFPreferencesSetAppValue` + `CFPreferencesAppSynchronize("com.google.GeminiMacOS")` 注入标准 UUID 书签与 `last_used`；菜单优先精确挂载（`exact`），未热加载平滑回退最深父目录（`parent_fallback`）；`auto_bookmarks.json` LRU(20) 仅清理插件自动书签，100% 保护用户父目录 |
| **R3 模型路由与限额降级** | 94/94 裸奔 `default`，限额静默掉氦或报错 | 精确映射 `代码和复杂工作↔Carbon` / `更深入的分析↔Neon` / `日常帮助↔Helium(氦)`；显式参数 > `task_type` > 任务书特征智能路由；切模无变化早停防死转；遇 5h 配额置灰无缝降级 `Helium` 并标记 `model_downgraded=true` + `quota_reset_hint` |
| **R4 异步命名与历史维护** | MCP 0 改名 / CLI 同步改名阻塞 +5.8s；Overlay 滚动条秒弃 | `[项目短名] 任务摘要`（≤30 字）；发词释放主锁后独立后台进程 `_bg-rename` 异步改名（0ms 启动阻塞）；Overlay 滚动条通过 `AXScrollArea` 翻页 + `AXScrollToVisible` 兜底；`prune-history` 仅基于 `task_registry.json` 白名单清理，超 150 条温和提醒 |
| **R5 边角隐身与焦点守护** | `prev_app="Gemini"` 焦点自锁占屏；18 处谎报 `foreground_sec=0.0` | `BackgroundWindowGuard`：持久化 `last_non_gemini_app.json`（严格排除 `com.google.GeminiMacOS`）；操作菜单瞬间将窗口静默移至 Quartz 右下角屏外 `(maxX-6, maxY-6)`（不 `activate`）；`defer` 强制 `⌘H` 隐藏并复位正常坐标；25ms 真实采样 `foreground_sec`；提供 `geminidock show` |
| **R6 工程化与 MCP v2.0** | 仅 3 工具、2.5s 假活返回、缺 `pid_alive` | 完整标准插件包；MCP 升级为 6 工具（`dispatch` 起飞握手、`followup`、`wait_done`、`status`、`cancel`、`prune_history`）；`install.sh` 防套娃同步部署 |

## 2. 状态文件布局（`/tmp/gemini-app-run-state/`）

- `task_registry.json`：Schema v2 任务注册表（1 Task = 1 Dedicated Conv、模型状态、归属目录与并发槽位）。
- `auto_bookmarks.json`：插件自动注入书签 UUID 的 LRU(20) 账本。
- `last_non_gemini_app.json`：非 Gemini 宿主应用焦点守护记录。
- `user_window_frame.json`：Quartz 坐标系正常窗口位置尺寸（供 `geminidock show` 还原）。
- `state_file.lock` / `ui_ax.lock` / `ui_ax_queue/` / `slots/pulse`：双锁与 `kqueue` 槽位接棒通道。
- `last_backup_check.ts`：30s 全局单例 `dismiss-backup` 节流时间戳。
