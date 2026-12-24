# GeminiDock v2.1 架构与工程设计说明

[← 返回中文 README](../README.md) | [English README](../README_EN.md)

> 本文档对应 `GeminiAppPlugin`（`geminidock v2.1`）源码仓库，说明从 v1.x 到 v2.0/v2.1 的核心架构设计与运行期契约。

## 1. 核心架构演进（v1.x → v2.1）

| 维度 | v1.x 旧架构痛点 | v2.1 现行架构实现 |
| :--- | :--- | :--- |
| **会话生命周期与防重派** | 共享会话池易串话、全局单锁、缺少重复活任务拦截 | **1 Task = 1 Dedicated Conv**（`task_registry.json`）；同目录同任务书已有活任务以 `exit 23` 硬拦截，跨项目 `followup` 以 `exit 22` 硬拦截；`state_file.lock`（`<5ms`）与 `ui_ax.lock`（`~3s`）双锁拆分；4 路 FIFO 并发队列（超时 `exit 21`）+ 原生 `select.kqueue`（`EVFILT_VNODE`）毫秒级唤醒；30s 全局单例 `dismiss-backup` |
| **草稿门禁与原地改名** | 偶发误写旧会话；旧锁外异步改名存在侧栏竞态与延迟 | **三重空白草稿页门禁**确保每次 `dispatch` 仅在全新空白草稿上落词；**派发锁内 `<0.5s` 原地原子改名**（`[项目短名] 任务摘要`，≤30 字），零侧栏竞态 |
| **目录挂载与书签边界** | 仅挂单一共享父目录或误以为运行期书签必热生效 | **运行期常态**：运行中 `Gemini.app` 启动时读取书签，因此「顶层工作根父目录一次手动关联 + `parent_fallback` 子目录隔离」是运行期常态；`CFPreferences` 自动书签（`CFPreferencesSetAppValue` + `CFPreferencesAppSynchronize("com.google.GeminiMacOS")` + `auto_bookmarks.json` LRU(20)）用于冷启前预注册优化，100% 保护用户手动父目录 |
| **模型路由与配额熔断** | 长期裸奔默认模型，配额耗尽盲重试或静默掉档 | 精准映射 `代码和复杂工作 ↔ Carbon` / `更深入的分析 ↔ Neon` / `日常帮助 ↔ Helium（氦）`；按显式参数 > `task_type` > 任务书特征自动路由；5 小时档位限额无缝降级 `Helium` 并回传 `model_downgraded=true` + `quota_reset_hint`；生图/关键配额耗尽立即以 `exit 20`（`OUT_OF_QUOTA`）熔断 |
| **巡检与全自动放行** | 侧栏滚动耗时、确认卡片常卡死等待人工点击 | **首屏零滚动批量巡检**降低 AX 遍历开销；自动识别并放行确认卡片，优先级 **`在此对话中允许` > `允许一次` > `允许`**，最大限度消除人工介入阻塞 |
| **边角常驻、空闲隐藏与瘦身** | 频繁显隐闪烁或焦点自锁；自动化会话无限堆积 | `BackgroundWindowGuard` 持久化 `last_non_gemini_app.json`（严格排除 `com.google.GeminiMacOS`）；**活跃期右下角屏外常驻** `(maxX-6, maxY-6)` 不抢焦点，**全部任务空闲 30s 后自动 `⌘H` 隐藏**，支持 `geminidock show` 随时居中还原；自动化历史瘦身默认**保留最新 40 条非置顶自动化会话**（100% 保护用户手动及置顶对话） |
| **MCP Server v2.1 与精简交付** | 内联长文本浪费上下文、`running` 反复吐正文、存在冗余脚本 | 零第三方依赖 6 工具 MCP（`dispatch` / `followup` / `wait_done` / `status` / `cancel` / `prune_history`）；支持盘上 `brief_path` / `text_path` 传参、结果默认 `max_result_chars=4000`、`running` 状态零正文返回；移除冗余 `run_status.py` 与 `MAIN-USE.md` |

## 2. 目录挂载运行期现实（重要说明）

> **运行中 `Gemini.app` 启动时读取书签，因此「顶层工作根父目录一次手动关联 + `parent_fallback` 子目录隔离」是运行期常态，`CFPreferences` 自动书签用于冷启前预注册优化。**

- 首次配置时，在 `Gemini.app`「设置（`⌘,`）→ 任务 → 关联的文件夹」中关联 1~N 个顶层工作根父目录（例如 `~/projects`、`~/work`），其下任意子项目均可立即通过 `parent_fallback` 命中且在任务目录 `.gemini-task/<task_id>/` 下严格隔离。
- 插件仍会通过 `CFPreferences` 预写入子目录 UUID 书签并由 `auto_bookmarks.json` 按 LRU(20) 滚动清理；当 `Gemini.app` 下次冷启加载书签后，对应子项目可自动升级为精确挂载（`exact`），全程不触碰用户手动关联的父目录条目。

## 3. 状态文件布局（`/tmp/gemini-app-run-state/`）

- `task_registry.json`：任务注册表（1 Task = 1 Dedicated Conv、模型与降级状态、归属目录、并发槽位、活任务防重派指纹与退出码）。
- `auto_bookmarks.json`：插件预注册书签 UUID 的 LRU(20) 账本（不触碰用户手动父目录）。
- `last_non_gemini_app.json`：非 Gemini 宿主应用焦点守护记录。
- `user_window_frame.json`：Quartz 坐标系正常窗口位置尺寸（供 `geminidock show` 还原）。
- `state_file.lock` / `ui_ax.lock` / `ui_ax_queue/` / `slots/pulse`：双锁与 `kqueue` 槽位接棒通道。
- `last_backup_check.ts`：30s 全局单例 `dismiss-backup` 节流时间戳。

## 4. 完整退出码契约（v2.1）

| 退出码 | 语义 |
| :---: | :--- |
| `0` | 成功完成（`result.md` 末行已写 `DONE`） |
| `2` | CLI 参数错误或必填路径不存在 |
| `10` | 缺少 macOS 辅助功能（TCC）权限 |
| `11` | `/Applications/Gemini.app` 未安装或主窗口不可用 |
| `12` | 会话创建、空白草稿门禁或任务模式切换失败 |
| `13` | 目标目录未挂载且无已关联父目录可回退（或锁屏/未就绪） |
| `14` | 输入框写词或点击发送按钮失败 |
| `15` | `gemini-ax-helper` 编译或调用异常 |
| `16` | 会话提前停机且未输出 `DONE`（自动续跑耗尽） |
| `17` | 存在无法自动放行的确认卡片，等待人工确认超时 |
| `18` | 追问目标会话未登记或原任务仍在运行中 |
| `19` | 运行中会话丢失或意外关闭 |
| `20` | **`OUT_OF_QUOTA` 配额耗尽熔断**（切其他后端，禁止盲重试） |
| `21` | **4 路并发队列等待超时** |
| `22` | **跨项目追问被拒绝**（改用新 `dispatch`） |
| `23` | **同目录同任务书已有活任务**（防重派拒） |
| `124` | 任务总超时 |
| `130` | 收到 `SIGINT` / `SIGTERM` 优雅中止 |
