#!/usr/bin/env bash
set -euo pipefail

AGENT=""
DRY_RUN=0
INSTALL_DIR="${GEMINIDOCK_DIR:-${GEMINI_APP_KIT_DIR:-$HOME/.local/share/geminidock}}"

usage() {
  cat <<'EOF'
用法 / Usage: bash scripts/setup-agent.sh --agent <target> [OPTIONS]

一键把 GeminiDock v2.1 的 6 工具 MCP 服务与 Skill 幂等接入宿主 AI Agent（修改前自动备份 .bak）。
严格防套娃：绝不将 gemini-app Skill 写入 ~/.gemini/config/skills/。

目标 / Targets (--agent):
  antigravity   接入 Antigravity（~/.gemini/config/mcp_config.json + MCP Schema + ~/.agents/skills/gemini-app）
  codex         接入 Codex CLI / ChatGPT 桌面端（~/.codex/config.toml + ~/.codex/skills/gemini-app）
  claude        接入 Claude Code（~/.claude/skills/gemini-app + claude mcp add）
  cursor        接入 Cursor（~/.cursor/mcp.json）
  all           自动检测本机已安装的宿主并一次性全部接入

选项 / Options:
  --dry-run        仅演练并打印将执行的操作
  --prefix <dir>   自定义安装目录（默认 ~/.local/share/geminidock）
  -h, --help       显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent)
      if [[ $# -lt 2 ]]; then echo "错误：--agent 需要指定目标" >&2; exit 2; fi
      AGENT="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --prefix)
      if [[ $# -lt 2 ]]; then echo "错误：--prefix 需要指定目录" >&2; exit 2; fi
      INSTALL_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$AGENT" ]]; then usage >&2; exit 2; fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ -f "$INSTALL_DIR/mcp_server.py" ]]; then
  MCP_SERVER_PATH="$INSTALL_DIR/mcp_server.py"
  SKILL_SRC="$INSTALL_DIR/skills/gemini-app"
else
  MCP_SERVER_PATH="$REPO_DIR/mcp_server.py"
  SKILL_SRC="$REPO_DIR/skills/gemini-app"
fi

resolve_python3() {
  for p in "/opt/homebrew/bin/python3" "/usr/local/bin/python3" "$(command -v python3 2>/dev/null || true)" "/usr/bin/python3"; do
    if [[ -n "$p" && -x "$p" ]] && "${p}" --version >/dev/null 2>&1; then
      echo "$p"
      return 0
    fi
  done
  echo "错误：未找到可用的 python3" >&2; exit 1
}

PYTHON_BIN="$(resolve_python3)"
MCP_PATH_ENV="$(dirname "${PYTHON_BIN}"):/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

install_shared_skill() {
  local dest="$HOME/.agents/skills/gemini-app"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将安装 Skill 到 ${dest}（刻意不放入 ~/.gemini/config/skills/ 防套娃）"
    return
  fi
  mkdir -p "$dest"
  cp -R "$SKILL_SRC/." "$dest/"
  echo "✓ 已安装通用 Skill: $dest/SKILL.md"
}

sync_antigravity_mcp_schemas() {
  local mcp_root="$HOME/.gemini/antigravity/mcp"
  local schema_dir="$mcp_root/gemini-app"
  if [[ ! -d "$schema_dir" && ! -d "$mcp_root" ]]; then
    return
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将从 $MCP_SERVER_PATH 导出 6 个 MCP Schema JSON 到 $schema_dir"
    return
  fi
  mkdir -p "$schema_dir"
  "$PYTHON_BIN" - "$MCP_SERVER_PATH" "$schema_dir" <<'PY'
import importlib.util, json, sys
from pathlib import Path

srv_path = Path(sys.argv[1])
out_dir = Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("geminidock_mcp_server", srv_path)
if spec is None or spec.loader is None:
    raise RuntimeError(f"无法加载 {srv_path}")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
tools = getattr(mod, "TOOLS", [])
for t in tools:
    payload = {
        "name": t["name"],
        "description": t["description"],
        "parameters": t["inputSchema"],
    }
    (out_dir / f"{t['name']}.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
PY
  echo "✓ 已同步 Antigravity MCP 工具 Schema: ${schema_dir}"
}

setup_antigravity() {
  install_shared_skill
  local cfg="$HOME/.gemini/config/mcp_config.json"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将更新 $cfg -> mcpServers.gemini-app"
    sync_antigravity_mcp_schemas
    return
  fi
  mkdir -p "$(dirname "$cfg")"
  "$PYTHON_BIN" - "$cfg" "$PYTHON_BIN" "$MCP_SERVER_PATH" "$MCP_PATH_ENV" <<'PY'
import json, shutil, sys
from pathlib import Path
cfg_path, py_bin, srv_path, env_path = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
data = {}
if cfg_path.is_file():
    shutil.copy2(cfg_path, cfg_path.with_suffix(".json.bak"))
    data = json.loads(cfg_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        data = {}
servers = data.setdefault("mcpServers", {})
servers["gemini-app"] = {
    "command": py_bin,
    "args": [srv_path],
    "env": {"PATH": env_path},
}
cfg_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY
  echo "✓ 已写入 Antigravity MCP: ${cfg}"
  sync_antigravity_mcp_schemas
}

setup_codex() {
  install_shared_skill
  local cfg="$HOME/.codex/config.toml"
  local skill_link="$HOME/.codex/skills/gemini-app"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将配置 Codex MCP 与 Skill 软链"
    return
  fi
  mkdir -p "$HOME/.codex/skills"
  ln -sfn "$HOME/.agents/skills/gemini-app" "$skill_link"
  "$PYTHON_BIN" - "$cfg" "$PYTHON_BIN" "$MCP_SERVER_PATH" "$MCP_PATH_ENV" <<'PY'
import re, shutil, sys
from pathlib import Path
cfg_path, py_bin, srv_path, env_path = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
block = (
    "[mcp_servers.gemini-app]\n"
    f'command = "{py_bin}"\n'
    f'args = ["{srv_path}"]\n'
    f'env = {{ PATH = "{env_path}" }}\n'
    "tool_timeout_sec = 3600\n"
)
text = cfg_path.read_text(encoding="utf-8") if cfg_path.is_file() else ""
if cfg_path.is_file():
    shutil.copy2(cfg_path, cfg_path.with_suffix(".toml.bak"))
pattern = re.compile(r"(?ms)^\[mcp_servers\.gemini-app\]\s*\n.*?(?=^\[|\Z)")
if pattern.search(text):
    new_text = pattern.sub(block + "\n", text, count=1)
else:
    sep = "\n\n" if text and not text.endswith("\n\n") else ("\n" if text and not text.endswith("\n") else "")
    new_text = text + sep + block
cfg_path.write_text(new_text, encoding="utf-8")
PY
  echo "✓ 已写入 Codex MCP: ${cfg}"
}

setup_claude() {
  local dest="$HOME/.claude/skills/gemini-app"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将安装 Claude Code Skill 到 $dest"
    return
  fi
  mkdir -p "$dest"
  cp -R "$SKILL_SRC/." "$dest/"
  if command -v claude >/dev/null 2>&1; then
    claude mcp remove gemini-app >/dev/null 2>&1 || true
    claude mcp add -s user gemini-app -- "$PYTHON_BIN" "$MCP_SERVER_PATH"
  fi
  echo "✓ 已配置 Claude Code"
}

setup_cursor() {
  local cfg="$HOME/.cursor/mcp.json"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将更新 $cfg -> mcpServers.gemini-app"
    return
  fi
  mkdir -p "$(dirname "$cfg")"
  "$PYTHON_BIN" - "$cfg" "$PYTHON_BIN" "$MCP_SERVER_PATH" "$MCP_PATH_ENV" <<'PY'
import json, shutil, sys
from pathlib import Path
cfg_path, py_bin, srv_path, env_path = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
data = {}
if cfg_path.is_file():
    shutil.copy2(cfg_path, cfg_path.with_suffix(".json.bak"))
    data = json.loads(cfg_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        data = {}
data.setdefault("mcpServers", {})["gemini-app"] = {
    "command": py_bin,
    "args": [srv_path],
    "env": {"PATH": env_path},
}
cfg_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY
  echo "✓ 已写入 Cursor MCP: ${cfg}"
}

case "$AGENT" in
  antigravity) setup_antigravity ;;
  codex) setup_codex ;;
  claude) setup_claude ;;
  cursor) setup_cursor ;;
  all)
    [[ -d "/Applications/Antigravity.app" || -d "$HOME/.gemini/config" ]] && setup_antigravity
    ([[ -d "$HOME/.codex" ]] || command -v codex >/dev/null 2>&1) && setup_codex
    ([[ -d "$HOME/.claude" ]] || command -v claude >/dev/null 2>&1) && setup_claude
    [[ -d "/Applications/Cursor.app" || -d "$HOME/.cursor" ]] && setup_cursor
    ;;
  *) echo "错误：不支持的 --agent 值 '$AGENT'" >&2; exit 2 ;;
esac
echo "=== GeminiDock v2.1 宿主接入完成 ==="
