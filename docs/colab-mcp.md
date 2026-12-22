# Google Colab 无头 GPU 算力扩展指南（`google-colab-cli` + `colab-mcp`）

[← 返回中文 README](../README.md) | [English README](../README.en.md)

本扩展在同一套 MCP 服务（[colab_mcp_bridge.py](../colab_mcp_bridge.py)）中整合了 Google 官方的两个 Colab 工具，支持**无头 GPU 模式（默认推荐）**与**浏览器 Notebook 模式（可选保留）**：

- **无头 GPU 模式（推荐）**：基于 Google 官方 **[googlecolab/google-colab-cli](https://github.com/googlecolab/google-colab-cli)**，首次在终端完成一次 OAuth 授权并存入系统钥匙串（Keyring）后，**全程纯后台运行、无需开浏览器标签页**，直接按需申请 CPU / GPU（`T4`、`L4`、`G4`、`A100`、`H100`）或 TPU（`V5E1`、`V6E1`）执行脚本并自动释放算力。
- **浏览器 Notebook 模式**：基于 Google 官方 **[googlecolab/colab-mcp](https://github.com/googlecolab/colab-mcp)**，适合需要在网页端可视化编辑 `.ipynb` 并实时看图表输出的场景。

---

## 1. 定位与合规红线

> [!IMPORTANT]
> **本扩展仅用于交互式或批处理算力计算，不提供也不支持把 Colab 当作常驻公网 LLM API 反代。**

| 推荐场景（合规且高效） | 不建议 / 禁止场景（违反 Colab 条款） |
| :--- | :--- |
| 需要 NVIDIA GPU / TPU 的 PyTorch / JAX 训练、微调、推理评测 | 用 ngrok / cloudflared 把 Ollama / vLLM 暴露成对外常驻 API |
| 大体量 Python 数据分析、图表绘制、特征工程 | 编写绕过空闲断开的保活脚本（keep-alive / 模拟点击） |
| 批量 ASR 语音转写、OCR、音视频处理与模型 Benchmark | 挖矿或与计算任务无关的常驻后台代理服务 |

此外，`setup-colab.sh` 不依赖 `/Applications/Gemini.app` 或 macOS 辅助功能权限，除 Apple Silicon Mac 外，在 **Intel Mac** 与 **Linux** 上同样可以单独运行。

---

## 2. 一键安装与首次一次性授权

### 前置依赖

只需安装 [`uv`](https://docs.astral.sh/uv/)（用于管理隔离的 Python 3.13 运行时，不影响系统 Python）：

```bash
brew install uv
# 或官方脚本：curl -LsSf https://astral.sh/uv/install.sh | sh
```

### 第 1 步：一键安装运行时并接入宿主 Agent

```bash
bash setup-colab.sh
```

`setup-colab.sh` 会在 `~/.local/share/geminidock/colab-mcp/` 下创建两套彼此隔离的 Python 3.13 虚拟环境（避免上游依赖版本冲突）：
- `.cli-venv`：官方 `google-colab-cli`，并自动软链 `~/.local/bin/colab`；
- `.venv`：官方 `googlecolab/colab-mcp`（加 `--headless-only` 可跳过安装浏览器版）。

常用参数：

```bash
bash setup-colab.sh --dry-run                # 仅演练，不写入磁盘
bash setup-colab.sh --headless-only          # 仅装无头 GPU 模式
bash setup-colab.sh --agent antigravity      # 仅接入 Antigravity（可选 codex / claude / cursor / all / none）
bash setup-colab.sh --upgrade                # 升级上游 google-colab-cli 与 colab-mcp
bash setup-colab.sh --install-uv             # 若缺少 uv 则自动安装
bash setup-colab.sh --uninstall              # 彻底卸载本地环境、colab 软链与宿主配置
```

### 第 2 步：无头模式首次一次性登录（仅需一次，无需建 GCP 项目）

官方 `google-colab-cli` 已内置 Google 公开 OAuth Client，**无需在 GCP Console 建项目或绑计费卡**。在终端执行一次：

```bash
colab whoami
```

终端会打印一个 Google 授权链接：在浏览器打开登录你的 Google 账号，复制页面显示的授权码粘贴回终端回车即可。Refresh Token 会自动保存到 **macOS 钥匙串（Keyring）**，此后所有 Agent 后台调用全部永久无头、不再弹浏览器。

> 如果本机已有 `gcloud` 环境且希望改用 ADC 凭据，执行：
> ```bash
> gcloud auth application-default login \
>   --scopes=openid,https://www.googleapis.com/auth/cloud-platform,https://www.googleapis.com/auth/userinfo.email,https://www.googleapis.com/auth/colaboratory
> ```
> 并在环境变量设置 `GEMINIDOCK_COLAB_AUTH=adc`。

### 第 3 步：重启宿主应用并自检

重启 Antigravity / Codex（ChatGPT 桌面端）/ Cursor，然后跑一次体检确认第 8 项绿灯：

```bash
bash scripts/doctor.sh
```

---

## 3. 日常使用示例

### 口头指挥 Agent（MCP，已内置 `colab-gpu` Skill）

- *「用无头 Colab T4 GPU 跑一下 `nvidia-smi` 和 PyTorch CUDA 检查。」*
- *「在 Colab 上用 L4 GPU 跑 `experiments/eval.py`，把最终指标返回给我并自动释放机器。」*
- *「帮我开一个叫 `gpu1` 的 Colab T4 持久会话，装好 `transformers`，上传 `data/sample.jsonl` 跑两轮测试，跑完记得停掉 `gpu1`。」*
- *「查一下我 Colab 当前还有多少算力单元、有没有忘记关的活跃会话。」*

### 终端直用 `colab` CLI

```bash
# 一次性无头 GPU 任务（起 VM -> 跑脚本 -> 自动销毁）
colab run --gpu T4 train.py --epochs 5

# 持久会话（跨次执行保留 GPU 显存与已导入模块）
colab new -s gpu1 --gpu T4
colab install -s gpu1 torch transformers
colab exec -s gpu1 -f eval.py
colab download -s gpu1 /content/metrics.json ./metrics.json
colab stop -s gpu1

# 查状态与算力余额
colab sessions
colab usage
```

---

## 4. 桥接层暴露的工具一览

`colab_mcp_bridge.py` 对 `tools/call` 采用并发工作线程分发：长时 `colab_gpu_run` / `colab_session_exec` 执行期间，同一连接发来的 `colab_headless_status` / `colab_session_stop` 立即响应不阻塞。

### 无头 GPU 工具（默认推荐）

| 工具名 | 关键参数 | 说明 |
| :--- | :--- | :--- |
| `colab_headless_status` | `auth`（可选） | 检查无头 CLI 安装态、当前账号（`whoami`）、活跃会话（`sessions`）与算力余额（`usage`） |
| `colab_gpu_run` | `code` 或 `script_path`、`gpu`（`T4/L4/G4/A100/H100`）、`tpu`（`V5E1/V6E1`）、`high_mem`、`keep`、`env`、`timeout_sec` | 一次性无头任务（`colab run`），默认执行完自动销毁 VM 防算力泄漏 |
| `colab_session_new` | `session`（必填）、`gpu`、`tpu`、`high_mem` | 创建命名持久云端运行时（严格校验 GPU/TPU 名称，避免未知卡名静默回退 A100） |
| `colab_session_exec` | `session`（必填）、`code` 或 `file_path`、`output_image`、`env`、`timeout_sec` | 在持久会话内核中执行代码或本地 `.py`/`.ipynb`，跨调用保留显存状态 |
| `colab_session_stop` | `session` 或 `all=true` | 停止并释放指定会话或全部活跃会话 |
| `colab_file_op` | `session`、`action`（`ls/upload/download/rm/install`）、`local_path`、`remote_path`、`packages` | 远端文件传输与 `uv/pip` 装包 |

### 浏览器 Notebook 工具（可视化 `.ipynb` 场景）

| 工具名 | 说明 |
| :--- | :--- |
| `colab_connect` / `colab_status` / `colab_list_tools` / `colab_call_tool` | 封装官方 `googlecolab/colab-mcp`，透传原生工具与 `notifications/tools/list_changed`，同时静态兜底兼容不支持动态工具刷新的宿主 |

---

## 5. 常见问题排查

- **提示尚未登录授权**：在终端运行一次 `colab whoami`，按提示打开链接复制授权码粘回终端即可（不要误跑 `colab auth`，后者用于给云端 VM 注入 GCP 凭据）。
- **申请 GPU 返回 `400`**：当前 Google 账号未开通对应档位（如免费账号申请 A100/H100），改用 `gpu="T4"` 或省略 `gpu` 使用 CPU；Colab Pro / Pro+ / 按量付费账号会自动解锁更高规格 GPU 与 `--high-mem`。
- **防止算力单元泄漏**：一次性脚本优先用 `colab_gpu_run`（`keep=false` 自动销毁）；用 `colab_session_new` 开的持久会话在任务结束后务必调 `colab_session_stop(all=true)` 或终端跑 `colab stop --all`。
- **切换账号**：终端运行 `colab logout` 清理系统钥匙串中的旧 Token，再跑 `colab whoami` 重新登录即可。
