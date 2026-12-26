---
name: gemini-app
description: Offload long-running, independent coding, refactoring, deep research, or multimodal tasks to local macOS Gemini.app Task mode via geminidock v2.2. Use ONLY when the task is self-contained, benefits from an isolated background session, and runs within connected local directories. Do NOT use for quick (<2min) local file reads/edits/tests, deterministic local FFmpeg/Swift/Python rendering scripts, or host-authenticated commands (git push, gh, ssh, npm publish).
---

# gemini-app (geminidock v2.2)

## 路由与传参
- 主会话首选 `gemini-app` MCP：`dispatch(dir, brief_path, title?, task_type="code"|"analysis")` -> 单任务用 `wait_done(task_id, max_result_chars=300)`；多槽位并发一律用 `wait_any(task_ids=[...], wait_seconds=165, max_result_chars=300)`（单次 kqueue 同时监听全部槽位，任意任务终态即返，避免客户端工具串行阻塞，再按 `pending_task_ids` 续等其余任务）。
- 无 MCP 终端调用 `~/.local/bin/geminidock --dir <dir> --brief <brief.md> --title "<摘要>" --task-type code|analysis`（单命令 `BypassSandbox: true`）。
- 优先传盘上 `brief_path`/`--brief` 与 `text_path`，避免长文本内联序列化；任务书须写清验收边界并指定写入 `result.md`，等待工具默认传 `max_result_chars=300` 防正文膨胀上下文。
- 模型默认按 `task_type` 自动路由（`code`->`Carbon`，`analysis`->`Neon`，限额自动降级 `Helium`）；需查窗口用 `geminidock show`。

## 防重派与隔离
- `status(task_id)` 为 `queued`/`dispatching`/`running` 且 `pid_alive=true` 时严禁重派；中止一律用 `cancel(task_id)`。
- 每次 `dispatch` 独占新会话；`followup(task_id, dir, text_path)` 仅限同任务同目录。

## 退出码处置
- `0`：完工，直接读取返回的 `result_path`。
- `10`：在系统设置→辅助功能授权宿主应用与 `gemini-ax-helper`。
- `13`：在 Gemini.app 设置→任务中关联顶层工作父目录后重试。
- `20`：`OUT_OF_QUOTA` 配额耗尽，切其他后端执行，禁止盲重试。
- `21`：并发队列等待超时，先检查 `status` 或取消积压任务。
- `22`：跨项目追问被拒，改用新 `dispatch`。
- `23`：同目录同任务书已有活任务，等待现有 `task_id` 或先 `cancel`。
