# 技术参考手册（CLI / 退出码 / 6 工具 MCP / v2.1 真后台架构）

[← 返回中文 README](../README.md) | [English README](../README_EN.md)

---

## 1. CLI 子命令一览（`geminidock` / `gemini-app-run`）

```bash
# 派发独立新任务（单任务单新建会话，退出码 0 时 stdout 末行打印 result.md 路径）
geminidock \
  --dir <项目目录> \
  --brief <任务书.md> \
  [--title "<任务摘要>"] \
  [--task-type code|analysis] \
  [--model Carbon|Neon|Helium|auto] \
  [--timeout 20] \
  [--allow-open-panel]

# 同任务同目录追问续做（跨项目追问以退出码 22 硬拦截）
geminidock \
  --dir <项目目录> \
  --followup-task-id <task_id> \
  --brief <追问.md> \
  [--model Carbon|Neon|Helium] \
  [--timeout 20]

# 任务观测、优雅取消、窗口恢复与白名单历史瘦身
geminidock status [--dir <项目目录>] [--task-id <task_id>] [--all] [--json]
geminidock cancel --task-id <task_id>
geminidock show
geminidock prune-history [--keep 40] [--older-than-days <天数>] [--dry-run]

# 目录挂载检查与基础自检
geminidock resolve-mount --dir <项目目录> [--json]
geminidock setup-roots [父目录 ...]
geminidock connect-folder --dir <父目录>
geminidock check
geminidock dump
geminidock dismiss-backup-prompt
```

### 配套脚本一览

```bash
bash install.sh [--dry-run] [--add-path] [--skip-check] [--no-compile] [--prefix <目录>]
bash scripts/setup-agent.sh --agent <antigravity|codex|claude|cursor|all> [--dry-run] [--prefix <目录>]
bash scripts/doctor.sh
bash setup-mcp.sh [--port 18765] [--dry-run] [--uninstall]
bash setup-colab.sh [--agent <antigravity|codex|claude|cursor|all|none>] [--headless-only] [--upgrade] [--install-uv] [--dry-run] [--uninstall]
bash uninstall.sh [--dry-run] [--all]
```

---

## 2. 退出码对照表（v2.1 完整版）

| 退出码 | 含义 | 常见原因与处理 |
| :---: | :--- | :--- |
| `0` | 成功完成 | `result.md` 最后一条非空行为 `DONE`；stdout 末行打印 `result.md` 绝对路径 |
| `2` | 参数错误 | 缺少 `--dir` / `--brief`、参数组合非法或路径不存在 |
| `10` | 缺少辅助功能权限 | 在「系统设置 → 隐私与安全性 → 辅助功能」勾选宿主应用与 `gemini-ax-helper`（升级过的应用先 `-` 删再 `+` 加） |
| `11` | Gemini.app 不可用 | 未安装 `/Applications/Gemini.app` 或无法获取主窗口 |
| `12` | 会话或空白草稿门禁异常 | 无法新建对话、未通过三重空白草稿页门禁或无法切换任务模式 |
| `13` | 目录未挂载 / 环境未就绪 | 在 `Gemini.app` 设置→任务关联顶层工作根父目录，或确认屏幕未锁定 |
| `14` | 发送提示词失败 | 后台写入 `AXValue` 或点击发送按钮失败 |
| `15` | 助手编译或运行失败 | 执行 `xcode-select --install` 后重跑 `bash install.sh` |
| `16` | 会话提前停机缺 `DONE` | 自动续跑次数耗尽仍无 `DONE`；先盘点 `.gemini-task/<id>/result.md` 再决定增量 `followup` |
| `17` | 等待人工确认超时 | 存在非白名单确认卡片未能自动放行，调用 `geminidock show` 查看并处理 |
| `18` | 追问目标会话异常 | 目标 `task_id`/`conv_id` 未在 `task_registry.json` 登记，或原任务仍在运行中 |
| `19` | 会话丢失 | 运行中目标会话在侧栏消失或被手动删除/中断 |
| `20` | **`OUT_OF_QUOTA` 配额耗尽** | 检测到生图或核心配额耗尽触发熔断；立即切换其他后端执行，**严禁盲目重试** |
| `21` | **并发队列等待超时** | 4 路 FIFO 并发槽长时间被占满导致排队超时；先 `status` 检查或 `cancel` 积压任务 |
| `22` | **跨项目追问被拒绝** | 禁止向其他项目目录的会话发起 `followup`，请改用新的 `dispatch` |
| `23` | **重复活任务被拒绝** | 同目录同任务书已有处于 `queued`/`dispatching`/`running` 的活任务，请等待原 `task_id` 或先 `cancel` |
| `124` | 总超时 | 调大 `--timeout`，或读 `result.md` 后用 `followup` 续跑 |
| `130` | 中断退出 | 收到 `SIGINT` / `SIGTERM`（含 `cancel` 触发的优雅 `stop-conv`） |

---

## 3. MCP Server v2.1 说明（`mcp_server.py`）

极简 JSON-RPC 2.0 stdio MCP 服务（`protocolVersion: "2024-11-05"`，兼容 Python 3.9+，零第三方依赖）。对 `tools/call` 采用并发工作线程分发，长时 `wait_done` 阻塞期间同一连接上的 `status` / `cancel` 立即响应不阻塞。

### 六大暴露工具

1. **`dispatch`**
   - 必填：`dir`（目标项目绝对路径）；任务书支持 `brief_path`（推荐：盘上 `.md` 绝对路径，零内联长文本序列化开销）或 `brief_text`（内联文本，二者至少填一）。
   - 可选：`title`（自动格式化为 `[项目短名] 任务摘要` 并在派发锁内 `<0.5s` 原地原子改名）、`task_type`（`code`→`Carbon`，`analysis`→`Neon`）、`model`（`Carbon` / `Neon` / `Helium` / `auto`）、`timeout_min` / `timeout`（默认 `15` 分钟）、`background`（默认 `true`，执行起飞握手拿到 `conv_id` 或确认 `queued` 即返回）、`takeoff_wait_sec`（默认 `20` 秒）、`wait_seconds`（同步模式上限 `165` 秒）、`max_result_chars`（默认 `4000`）。
   - 返回：`running` / `queued` 状态下**零正文返回**（仅返回 `task_id`、`conv_id`、`pid`、`result_path`、`log_path`、模型路由元数据），杜绝上下文膨胀。
2. **`wait_done`**
   - 必填：`task_id`
   - 可选：`wait_seconds`（默认 `145` 秒，上限 `165` 秒）、`max_result_chars`（默认 `4000`，超出时截断并保留 `result_path` 供按需读取全文）。
   - 说明：基于 macOS 原生 `select.kqueue`（`EVFILT_VNODE` + `EVFILT_PROC`）零轮询等待 `result.md` 末行 `DONE` 或进程退出；超时不杀任务，平滑返回最新状态（`running` 零正文）。
3. **`followup`**
   - 必填：`dir`（必须与原任务一致）、`task_id` 或 `conv_id`；追问内容支持 `text_path`（推荐：盘上路径）或 `text`（内联文本）。
   - 可选：`model`、`timeout_min` / `timeout`、`background`、`takeoff_wait_sec`、`wait_seconds`、`max_result_chars`。
   - 隔离：强校验项目归属，跨项目追问立即以 `exit 22` 拒绝。
4. **`status`**
   - 可选：`task_id`（指定单个任务或 PID）、`dir`（按项目目录过滤防串读）、`all`（默认 `false`）、`max_result_chars`（默认 `4000`）。
   - 说明：实时核验 `pid_alive` 消灭假 `running`；`running` / `queued` 状态零正文，完工状态返回截断摘要与 `result_path`。
5. **`cancel`**
   - 必填：`task_id`
   - 说明：发送 `SIGTERM` 触发优雅 `stop-conv` 并立即释放并发槽位，零脏状态残留。
6. **`prune_history`**
   - 可选：`keep`（保留最新 N 条非置顶已完成自动化会话，默认 `40`）、`older_than_days`、`dry_run`（默认 `true` 仅预览）。
   - 说明：仅清理 `task_registry.json` 登记的非置顶自动化历史，100% 保护用户手动对话与置顶会话。

---

## 4. 环境变量

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `GEMINIDOCK_DIR` | `~/.local/share/geminidock` | 安装根目录 |
| `GEMINI_APP_RUN_BIN` | `<脚本目录>/gemini-app-run` | 覆盖 `mcp_server.py` 调用的 CLI 路径 |
| `GEMINI_APP_RUN_STATE_DIR` | `/tmp/gemini-app-run-state` | 任务注册表（`task_registry.json`）、双锁（`state_file.lock` / `ui_ax.lock`）与书签账本目录 |
| `GEMINI_APP_RUN_HELPER_BIN` | `<脚本目录>/gemini-ax-helper` | 覆盖原生 Swift 助手路径（测试用） |
| `GEMINI_APP_RUN_PLIST` | `~/Library/Preferences/com.google.GeminiMacOS.plist` | 覆盖 Gemini App 配置 plist 路径（测试用） |
| `GEMINI_APP_RUN_ACCOUNT_CONFIG` | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | 覆盖 Gemini App 当前账号配置文件路径（多账号解析与测试用） |
| `GEMINI_APP_RUN_USER_ALIAS` | 自动从 `account_config` 读取 | 强制指定 Gemini App 账号别名（如 `user2`、`user3`），覆盖自动检测 |
| `GEMINI_APP_DEFAULT_MODEL` | 空（按 `task_type` 自动路由） | 覆写默认模型档位（如 `Carbon` / `Neon` / `Helium`） |
| `GEMINI_APP_RUN_ALLOW_OPEN_PANEL` | `0` | 设为 `1` 允许未连目录时回退系统文件选择框 |
| `GEMINI_APP_DC_PORT` | `18765` | 可选 `desktop-commander` HTTP 网关监听端口 |
| `GEMINIDOCK_COLAB_CLI_BIN` | `~/.local/share/geminidock/colab-mcp/.cli-venv/bin/colab` | 覆盖 `colab_mcp_bridge.py` 调用的无头 `google-colab-cli` 路径 |
| `GEMINIDOCK_COLAB_AUTH` | `oauth2` | 无头 `google-colab-cli` 鉴权方式（`oauth2` 钥匙串默认，或 `adc`） |
| `GEMINIDOCK_COLAB_MCP_BIN` | `~/.local/share/geminidock/colab-mcp/.venv/bin/colab-mcp` | 覆盖 `colab_mcp_bridge.py` 启动的浏览器版 `colab-mcp` 路径 |
| `GEMINIDOCK_COLAB_STARTUP_TIMEOUT_SEC` | `20` | `colab_mcp_bridge.py` 等待上游 `colab-mcp` 初始化握手的最大秒数 |

---

## 5. v2.1 真后台零打扰架构要点

- **三重空白草稿页门禁**：新建任务前连续核验空白草稿态、无残留消息与目标目录就绪，杜绝误写入旧会话。
- **派发锁内 `<0.5s` 原地原子改名**：在释放 `ui_ax.lock` 前原地完成 `[项目短名] 任务摘要` 改名，消除侧栏定位竞态。
- **首屏零滚动批量巡检 + 全自动确认卡放行**：监控回路优先扫描首屏可见状态，遇到确认卡按 **`在此对话中允许` > `允许一次` > `允许`** 自动放行，避免假卡死。
- **活跃期右下角常驻 + 空闲 30s 自动隐藏**：有活跃任务时将窗口静默锚定在屏幕右下角 `(maxX-6, maxY-6)` 并守护宿主焦点（`last_non_gemini_app.json` 严格排除 Gemini 自身），全部任务空闲 30s 后自动 `⌘H` 隐藏；需人工接管随时执行 `geminidock show`。
- **单任务隔离与防重派**：每次 `dispatch` 独立建会话并生成 `<项目>/.gemini-task/<task_id>/`；同目录同任务书活任务以 `exit 23` 拒绝，跨项目追问以 `exit 22` 拒绝。
