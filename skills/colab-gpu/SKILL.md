---
name: colab-gpu
disable-model-invocation: true
description: Offload heavy Python compute, PyTorch/JAX training, fine-tuning, evaluation, or batch ASR/OCR to Google Colab via google-colab-cli (headless GPU/TPU) and colab-mcp (browser Notebook). Use ONLY when the user explicitly requests remote cloud NVIDIA GPU/TPU or Google Colab execution. Do NOT use when running routine local macOS tasks, Gemini.app Task dispatch, local CPU unit tests, or local FFmpeg/Swift rendering scripts.
---

# 用 Google Colab 当无头 GPU 算力工作节点（`colab-mcp` + `colab` CLI）

当用户需要把重算力 Python 脚本、PyTorch/JAX 实验、数据分析、批量媒体处理或需要 NVIDIA GPU / TPU 的任务卸载到 Google Colab 运行时，优先使用**无头 GPU 模式**（纯后台、不弹浏览器），仅当用户明确要求在网页中可视化编辑 `.ipynb` 时才改用浏览器模式。

## 适用范围与合规红线

- **适用**：
  - 需要云端 GPU（`T4` / `L4` / `G4` / `A100` / `H100`）或 TPU（`V5E1` / `V6E1`）的训练、微调、推理评测与 Benchmark；
  - 大体量数据处理、批量 OCR / 语音转写 / 音视频转码；
  - 持久会话交互调试或一次性脚本离线批处理。
- **禁止（违反 Google Colab 服务条款，会导致封号）**：
  - 不要在 Colab 上搭建常驻对外暴露的 LLM API 反代（如用 ngrok / cloudflared 把 Ollama / vLLM 暴露给外部调用）；
  - 不要编写绕过空闲断开的保活脚本（keep-alive / 模拟点击）。

## 模式一：无头 GPU 模式（默认首选，纯后台零弹窗）

### 1. 检查登录与算力余额
先调用 `colab_headless_status`（或终端跑 `colab whoami` / `colab sessions` / `colab usage`）：
- 若 `authenticated` 为 `false`，提示用户在终端执行一次 `colab whoami`，打开打印的 Google 授权链接登录并粘贴授权码回终端（存入系统钥匙串后永久无头免登）。

### 2. 一次性任务（推荐，跑完自动销毁防算力泄漏）
调用 `colab_gpu_run`（底层 `colab run`）：
- 传 `code`（行内 Python）或 `script_path`（本地 `.py` 绝对路径），按需指定 `gpu`（如 `"T4"` / `"L4"` / `"A100"`；免费账号优先 `"T4"` 或省略走 CPU）。
- 默认 `keep=false`，执行完毕自动释放云端 VM。

### 3. 多步交互 / 保留显存状态（持久会话）
当需要多次迭代、装包或保留加载好的模型权重时：
1. `colab_session_new(session="gpu1", gpu="T4")`（务必指定明确的 `session` 名）。
2. 如需装依赖或传数据：`colab_file_op(session="gpu1", action="install", packages=["transformers"])` 或 `action="upload"` / `"download"` / `"ls"`。
3. `colab_session_exec(session="gpu1", code=...)` 或 `file_path=...`（同一内核的 import 与变量跨调用持久保留，工作目录为 `/content`）。
4. **任务完成后务必调用 `colab_session_stop(session="gpu1")`**（或 `all=true`）释放云端 VM，避免持续消耗算力单元。

> **常见排障**：
> - `colab_session_new` 报 `400`：当前 Google 账号未开通该 GPU 档位（如免费账号申请 A100/H100），改用 `gpu="T4"` 或省略 `gpu` 使用 CPU。
> - `401` / `403`：运行 `colab whoami` 检查登录态与 Scope（不要混淆 `colab auth`，那是给云端 VM 注入 GCP 凭据的）。

## 模式二：浏览器 Notebook 模式（仅需可视化编辑网页 `.ipynb` 时使用）

1. 调用 `colab_status` 检查浏览器连接；未连接时调用 `colab_connect`（打开浏览器授权页，等待最多 60 秒）。
2. 通过 `colab_list_tools` 获取已解锁工具，用 `colab_call_tool(name=..., arguments=...)` 操作 Cell（如 `add_code_cell`、`run_code_cell`、`get_cells`）。
