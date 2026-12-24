## 使用 Gemini App 当子代理（geminidock v2.1）

需要把独立的长时编码、测试、深度调研或多模态任务交给本机 `/Applications/Gemini.app`（Task 模式）在后台执行时（不适用于 `<2min` 简单本地读写/测试、确定性本地 FFmpeg/Swift/Python 渲染脚本或需宿主机鉴权的 `git push`/`gh`/`ssh`）：

1. **派发与回收（优先盘上路径传参）**：
   - 主会话优先调用 `gemini-app` MCP：`dispatch(dir, brief_path, title?, task_type="code"|"analysis", background=true)`，起飞握手后调用 `wait_done(task_id)` 通过内核 `kqueue` 毫秒级回收结果（默认 `max_result_chars=4000`，`running` 状态零正文不浪费上下文）。
   - 无 MCP 环境使用 CLI：`~/.local/bin/geminidock --dir <项目目录> --brief <任务书.md> --title "<任务摘要>" --task-type code|analysis --timeout 20`（单条命令需 `BypassSandbox: true`）。
2. **模型路由、防重派与隔离**：
   - 代码/工程/多模态默认命中 `Carbon`，分析/调研（`--task-type analysis`）命中 `Neon`，遇 5 小时配额限制自动降级 `Helium（氦）` 并回传 `model_downgraded=true`；若遇生图配额耗尽则以退出码 `20`（`OUT_OF_QUOTA`）熔断，切其他后端勿盲重试。
   - `status(task_id)` 为 `queued`/`dispatching`/`running` 且 `pid_alive=true` 时严禁重派（同目录同任务书已有活任务会被退出码 `23` 拒绝）；`followup(task_id, dir, text_path)` 仅限同任务同目录（跨项目追问会被退出码 `22` 拒绝）。
3. **优雅控制与维护**：
   - 中止任务用 `cancel(task_id)`（绝不粗暴 `kill -9`）；恢复隐藏窗口用 `geminidock show`；预览清理旧自动化会话用 `geminidock prune-history --keep 40 --dry-run`（仅清理非置顶自动化历史，100% 保护用户手动与置顶对话）。
