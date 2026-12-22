# Gemini App Plugin (`geminidock` v2.0)

**把 macOS 原生 `/Applications/Gemini.app`（任务模式）升级为单任务严格隔离、真后台零打扰、原生 `kqueue` 毫秒级唤醒的 CLI 与 6 工具 MCP 子代理引擎。**

- **系统要求**：Apple Silicon Mac (`arm64`) + macOS 15 (Sequoia)+ + `/Applications/Gemini.app` + Python 3.9+（零第三方依赖）
- **版本**：`v2.0.0`
- **源码仓库**：`/Users/lzc/TNTprojectZ/AprojectZ/plugins/GeminiAppPlugin`

---

## v2.0 核心特性

1. **单任务单新建会话 + 4 路 FIFO 并发队列（R1）**
   - 彻底废除旧版 `prepare-pool` 与跨任务 `conv_pool` 复用池，每次 `dispatch` 自动新建 1 个专属 Task 会话，完结即封存。
   - 仅允许**同一任务同一项目目录**追问，跨项目 `followup` 立即以退出码 `22` 拦截。
   - 拆分为 `state_file.lock`（`<5ms`）与 `ui_ax.lock`（`~2.5–3.5s`），默认 `MAX_CONCURRENT_TASKS = 4` FIFO 自动排队，使用 macOS 原生 `select.kqueue` (`EVFILT_VNODE`) 实现 `<10ms` 完工唤醒与槽位接棒。
2. **精确目录无感挂载 + LRU(20) 书签管理（R2）**
   - 经 `CFPreferencesSetAppValue` + `CFPreferencesAppSynchronize("com.google.GeminiMacOS")` 自动注入当前 `project_dir` 标准 UUID 书签；优先精确挂载（`folder_mode="exact"`），未热加载平滑回退最深父目录（`folder_mode="parent_fallback"`）。
   - `auto_bookmarks.json` 仅对插件自动注入的已完结子目录做 LRU(20) 清理，**100% 保护用户手动配置的父目录书签**。
3. **智能双档模型路由 + 限额无缝降级 `Helium`（R3）**
   - 精准映射：`代码和复杂工作 ↔ Carbon`、`更深入的分析 ↔ Neon`、`日常帮助 ↔ Helium（氦）`。
   - 工程/代码/多模态默认命中 `Carbon`，分析/调研（`task_type="analysis"`）自动命中 `Neon`；遇 5 小时配额限制置灰时不中断任务，无缝降级 `Helium` 并在返回中透明标记 `model_downgraded=true`。
4. **`[项目短名] 任务摘要` 锁外异步改名 + 历史清理（R4）**
   - 自动提炼 `[项目短名] 任务摘要`（≤30 字），发词放锁后由独立后台进程异步重命名（`0ms` 启动阻塞）。
   - 修复 macOS Overlay 自动隐藏滚动条定位；提供 `prune-history`（默认 `--dry-run`，仅命中自动化会话，100% 保护手动聊天），超 150 条自动健康提醒。
5. **右下角隐身锚点 + 强制 `⌘H` 隐藏 + 真实前台计时（R5）**
   - `BackgroundWindowGuard` 持久化 `last_non_gemini_app.json`（杜绝 `prev_app="Gemini"` 自锁），触碰菜单瞬间将窗口静默移至右下角屏外，结束后立即 `⌘H` 隐藏并归还焦点，25ms 真实采样 `foreground_sec`；随时可用 `geminidock show` 恢复居中窗口。
6. **MCP Server v2.0 六大工具（R6）**
   - `dispatch`（起飞握手 + `title`/`task_type`）、`followup`、`wait_done`（`kqueue` 零轮询阻塞）、`status`（实时 `pid_alive` + `dir` 过滤）、`cancel`（优雅 `SIGTERM`）、`prune_history`。

---

## 安装、体检与测试

```bash
# 1. 一键编译并同步部署到 ~/.local/share/geminidock、~/.local/bin 与 ~/.agents/skills/gemini-app
bash /Users/lzc/TNTprojectZ/AprojectZ/plugins/GeminiAppPlugin/install.sh

# 2. 环境体检（校验 TCC 权限、6 工具 MCP 握手、防套娃护栏）
bash /Users/lzc/TNTprojectZ/AprojectZ/plugins/GeminiAppPlugin/scripts/doctor.sh

# 3. 运行零依赖单元测试
/usr/bin/python3 -m unittest discover -s /Users/lzc/TNTprojectZ/AprojectZ/plugins/GeminiAppPlugin/tests -p "test_*.py" -v
```

详见 [docs/architecture-v2.md](./docs/architecture-v2.md) 与 [skills/gemini-app/SKILL.md](./skills/gemini-app/SKILL.md)。
