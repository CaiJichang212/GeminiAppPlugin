---
name: gemini-app
description: 把独立的代码编写、重构、调研、多模态生产或排查任务派给本机 Gemini 桌面版（Task 模式 v2.0）在后台独立会话中执行，通过 kqueue 毫秒级拿回结果或在同一任务内追问。
---

# 用本机 Gemini App 当子代理（geminidock v2.0）

当需要把一件独立的活（如实现功能、写测试、代码审查、深度调研、批量生图/配音等）分派给本机 `/Applications/Gemini.app` 的 Task 模式处理时，优先调用 `gemini-app` MCP 工具；在无 MCP 的子代理（如 Swarm Worker）中使用绝对路径 `/Users/lzc/.local/bin/gemini-app-run`（或 `geminidock`，单条命令需 `BypassSandbox: true`）。

## v2.0 核心架构铁律（与旧版 v1.x 彻底区分）

1. **单任务单新建会话（零串话）**：每次 `dispatch` 自动新建 **1** 个专属独立 Task 会话（跑完即封存，永不跨任务复用）。**严禁再调用已废弃的 `prepare-pool`**！
2. **精确项目目录无感挂载**：派发前自动通过 `CFPreferences` 为 `dir` 注入标准书签（优先精确挂载 `folder_mode="exact"`，未热加载时无缝回退最深父目录 `folder_mode="parent_fallback"`，零报错、零弹窗）；自动书签采用 LRU(20) 滚动清理，100% 不碰用户手动父目录。
3. **智能双档路由 + 限额无缝降级**：
   - 代码/工程/脚本/生图/配音默认选 **`Carbon`**（`代码和复杂工作`）；
   - 深度调研/分析/拉片（`task_type="analysis"`）自动选 **`Neon`**（`更深入的分析`）；
   - 遇 5 小时额度置灰时不报错中断，自动降级使用 **`Helium（氦）`** 并在返回 JSON 中标注 `model_downgraded: true`、`actual_model: "Helium"` 及 `quota_reset_hint`。
   - *建议用户在 Gemini App「设置 → 用量限额 → 高级设置」关闭「自动选择模型」，避免额度充足时 App 自行波动。*
4. **规范命名 & 真后台零打扰**：
   - 自动采用 **`[项目短名] 任务摘要`**（≤30 字，锁外异步改名，`0ms` 启动阻塞）；
   - 派发全程在屏幕右下角隐身锚点完成并强制 `⌘H` 隐藏，不抢桌面焦点；需手动查看窗口时执行 `geminidock show`。
5. **4 路并发队列 + `kqueue` 零轮询唤醒**：内置 `MAX_CONCURRENT_TASKS = 4` FIFO 排队，第 5 个及以上任务自动 `queued` 并在槽位释放 `<0.5s` 接棒；用 `wait_done(task_id)` 毫秒级等待 `result.md` 末行 `DONE`。

## MCP 工具速查（主会话首选）

| 工具 | 关键参数 | 用法 |
| :--- | :--- | :--- |
| `dispatch` | `dir`, `brief_text`, `title?`, `model?` (`Carbon`/`Neon`/`Helium`/`auto`), `task_type?` (`code`/`analysis`), `timeout_min?`, `background=true` | 派发新任务并执行起飞握手（拿到 `conv_id` 或确认 `queued` 即返回） |
| `wait_done` | `task_id`, `wait_seconds=145` | 基于 `select.kqueue` 零轮询阻塞等完工，毫秒级拿回完整 `result.md` |
| `followup` | `task_id` (或 `conv_id`), `dir`, `text`, `model?` | 仅限**同一任务同一目录**追问续做（跨项目追问会被 `exit 22` 拒绝） |
| `status` | `task_id?`, `dir?`, `all?` | 实时校验 `pid_alive`（消灭假 `running`），支持按 `dir` 过滤防串读 |
| `cancel` | `task_id` | 发 `SIGTERM` 优雅 `stop-conv` 并释放并发槽，零脏状态残留 |
| `prune_history` | `keep=50`, `older_than_days?`, `dry_run=true` | 仅清理 `task_registry.json` 登记的旧自动化会话，100% 保护用户手动对话 |

## CLI 调用规范（Swarm Worker / 终端）

```bash
# 1. 派发代码/工程任务（默认 Carbon，自动 [项目短名] 命名，退出码 0 时末行为 result.md 路径）
/Users/lzc/.local/bin/gemini-app-run \
  --dir /path/to/project \
  --brief /tmp/brief.md \
  --title "补齐单测" \
  --task-type code \
  --timeout 20

# 2. 派发深度分析任务（自动路由 Neon）
/Users/lzc/.local/bin/gemini-app-run \
  --dir /path/to/project \
  --brief /tmp/analysis-brief.md \
  --task-type analysis \
  --title "架构瓶颈分析"

# 3. 同任务追问（强校验项目归属）
/Users/lzc/.local/bin/gemini-app-run \
  --dir /path/to/project \
  --followup-task-id <task_id> \
  --brief /tmp/followup.md

# 4. 状态观测、取消、恢复窗口与历史清理
/Users/lzc/.local/bin/geminidock status --dir /path/to/project
/Users/lzc/.local/bin/geminidock cancel --task-id <task_id>
/Users/lzc/.local/bin/geminidock show
/Users/lzc/.local/bin/geminidock prune-history --keep 50 --dry-run
```

## 任务书与批处理防呆 SOP

- **单批粒度封顶**：生图 `<= 15 张/批`，TTS 配音 `<= 40 条/批`，大批量任务传 `timeout_min=30`。
- **任务书末尾铁律**：明确要求把结果写进任务目录 `result.md`，全部完成后**单独最后一行仅输出 `DONE`**。
- **不重派铁律**：只要 `status(task_id)` 显示 `running` 或 `queued` 且 `pid_alive=true`，严禁重派；如需中止请调用 `cancel(task_id)`。

## 常见退出码

- `0`：成功完成（已写末行 `DONE`）。
- `10`：缺少 macOS 辅助功能权限（在「系统设置 → 隐私与安全性 → 辅助功能」勾选宿主应用与 `~/.local/share/geminidock/gemini-ax-helper`）。
- `13`：目录未连接且无已连接父目录兜底，或在锁屏/未就绪下无法挂载。
- `16` / `17` / `124`：停机缺 `DONE`（含 `OUT_OF_QUOTA` 熔断） / 等人工确认超时 / 总超时；先盘点 `.gemini-task/<id>/result.md` 再决定增量补齐。
- `18`：追问目标会话未登记或仍在运行中。
- `22`：**跨项目追问被拒绝**（禁止向其他项目目录的 `conv_id` 发起 `followup`，请改用独立 `dispatch`）。
