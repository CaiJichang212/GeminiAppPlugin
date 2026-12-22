## 使用 Gemini App 当子代理（geminidock v2.0）

需要把独立的编码、测试、深度调研或多模态批量生产任务交给本机 `/Applications/Gemini.app`（Task 模式）在后台执行时：

1. **直接独立派发（无需 `prepare-pool`）**：
   - 主会话优先调用 `gemini-app` MCP：`dispatch(dir, brief_text, title, task_type="code"|"analysis", background=true)`，起飞握手后调用 `wait_done(task_id)` 通过内核 `kqueue` 毫秒级回收 `result.md`。
   - 无 MCP 环境使用绝对路径 CLI：`/Users/lzc/.local/bin/gemini-app-run --dir <项目目录> --brief /tmp/brief.md --title "<任务摘要>" --task-type code --timeout 20`（单条命令需要 `BypassSandbox: true`）。
2. **模型路由与隔离规则**：
   - 代码/工程/多模态默认命中 `Carbon`，分析/调研（`--task-type analysis`）命中 `Neon`，遇 5 小时配额限制自动降级 `Helium（氦）` 并回传 `model_downgraded=true`。
   - 每次派发自动新建 1 个独立会话，仅允许同项目同任务使用 `followup(task_id=...)` 追问（跨项目追问将被退出码 `22` 拒绝）。
3. **优雅控制与维护**：
   - 中止任务用 `cancel(task_id)`（绝不粗暴 `kill -9`）；恢复隐藏窗口用 `geminidock show`；预览清理旧自动化会话用 `geminidock prune-history --keep 50 --dry-run`。
