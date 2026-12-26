#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
SKIP_CHECK=0
NO_COMPILE=0
ADD_PATH=0
INSTALL_DIR="${GEMINIDOCK_DIR:-${GEMINI_APP_KIT_DIR:-$HOME/.local/share/geminidock}}"

usage() {
  cat <<'EOF'
用法 / Usage: bash install.sh [OPTIONS]

将 GeminiDock v2.2 安装到 ~/.local/share/geminidock，原地原子编译 gemini-ax-helper，
更新 ~/.local/bin/{geminidock,gemini-app-run} 软链，同步宿主 Skill 到 ~/.agents/skills/gemini-app/SKILL.md，
并在检测到 Antigravity MCP 目录时导出 7 工具 Schema（严格防套娃：绝不写入 ~/.gemini/config/skills/）。

选项 / Options:
  --dry-run        仅演练并打印将执行的操作
  --skip-check     安装结束后跳过 gemini-app-run check 自检
  --no-compile     跳过 swiftc 编译（仅限 arm64）
  --add-path       若 ~/.local/bin 不在 PATH 中，按当前 $SHELL 自动追加到对应配置文件（zsh/bash/fish）
  --prefix <dir>   自定义安装目录（默认 ~/.local/share/geminidock）
  -h, --help       显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --skip-check) SKIP_CHECK=1; shift ;;
    --no-compile) NO_COMPILE=1; shift ;;
    --add-path) ADD_PATH=1; shift ;;
    --prefix)
      if [[ $# -lt 2 ]]; then echo "错误：--prefix 需要指定目录路径" >&2; exit 2; fi
      INSTALL_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1（使用 --help 查看用法）" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HOME/.local/bin"
BIN_LINK="$BIN_DIR/gemini-app-run"
DOCK_LINK="$BIN_DIR/geminidock"
HOST_SKILL_DIR="$HOME/.agents/skills/gemini-app"
FORBIDDEN_GEMINI_SKILL_DIR="$HOME/.gemini/config/skills/gemini-app"
AGY_MCP_ROOT="$HOME/.gemini/antigravity/mcp"
AGY_MCP_DIR="$AGY_MCP_ROOT/gemini-app"

echo "=== GeminiDock v2.2 编译与同步部署 ==="

OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
MACOS_VER="$(sw_vers -productVersion 2>/dev/null || echo 'unknown')"
MACOS_MAJOR="${MACOS_VER%%.*}"

if [[ "$OS_NAME" != "Darwin" ]]; then
  echo "错误：仅支持 macOS（当前: ${OS_NAME}）" >&2; exit 1
fi
if [[ "$ARCH_NAME" != "arm64" && "$DRY_RUN" -eq 0 ]]; then
  echo "错误：官方 /Applications/Gemini.app 仅支持 Apple Silicon (arm64)，当前为 ${ARCH_NAME}" >&2; exit 1
fi
if [[ "$MACOS_MAJOR" =~ ^[0-9]+$ && "$MACOS_MAJOR" -lt 15 && "$DRY_RUN" -eq 0 ]]; then
  echo "错误：当前 macOS ${MACOS_VER} 低于 15.0 (Sequoia)" >&2; exit 1
fi
echo "✓ 系统校验通过: macOS ${MACOS_VER} (${ARCH_NAME})"

if ! command -v python3 >/dev/null 2>&1; then
  echo "错误：未检测到 python3" >&2; exit 1
fi
PY_VER="$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}")' 2>/dev/null || echo 'unknown')"
echo "✓ Python ${PY_VER} ($(command -v python3))"

if [[ -d "/Applications/Gemini.app" ]]; then
  GEMINI_VER="$(defaults read /Applications/Gemini.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo 'unknown')"
  echo "✓ /Applications/Gemini.app (v${GEMINI_VER})"
elif [[ "$DRY_RUN" -eq 0 ]]; then
  echo "错误：未找到 /Applications/Gemini.app" >&2; exit 1
fi

FILES_TO_COPY=(
  "plugin.json"
  "gemini-app-run"
  "ax_helper.swift"
  "mcp_server.py"
  "colab_mcp_bridge.py"
  "setup-mcp.sh"
  "setup-colab.sh"
  "install.sh"
  "uninstall.sh"
  "README.md"
  "README_EN.md"
  "AGENTS-snippet.md"
  "LICENSE"
)

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] 将同步核心文件与目录到: $INSTALL_DIR（清理残留 run_status.py / MAIN-USE.md，保留已有 colab-mcp/ 与 mcp-gateway/ 运行时）"
  echo "[dry-run] 将编译 ax_helper.swift -> $INSTALL_DIR/gemini-ax-helper"
  echo "[dry-run] 将更新软链: $DOCK_LINK & $BIN_LINK -> $INSTALL_DIR/gemini-app-run"
  echo "[dry-run] 将同步宿主 Skill -> $HOST_SKILL_DIR/SKILL.md（防套娃：绝不写入 $FORBIDDEN_GEMINI_SKILL_DIR）"
  if [[ -d "$AGY_MCP_DIR" || -d "$AGY_MCP_ROOT" ]]; then
    echo "[dry-run] 将同步 7 工具 MCP Schema JSON -> $AGY_MCP_DIR"
  fi
  "$SCRIPT_DIR/gemini-app-run" --help >/dev/null
  echo "✓ [dry-run] gemini-app-run --help 正常"
  exit 0
fi

mkdir -p "$INSTALL_DIR" "$BIN_DIR"
rm -f "$INSTALL_DIR/run_status.py" "$INSTALL_DIR/MAIN-USE.md"
for f in "${FILES_TO_COPY[@]}"; do
  if [[ -e "$SCRIPT_DIR/$f" ]]; then
    cp -f "$SCRIPT_DIR/$f" "$INSTALL_DIR/$f"
  fi
done
for d in assets skills scripts examples docs tests; do
  if [[ -d "$SCRIPT_DIR/$d" ]]; then
    rm -rf "$INSTALL_DIR/$d"
    cp -R "$SCRIPT_DIR/$d" "$INSTALL_DIR/$d"
  fi
done

chmod +x "$INSTALL_DIR/gemini-app-run" "$INSTALL_DIR/mcp_server.py" "$INSTALL_DIR/install.sh"
[[ -f "$INSTALL_DIR/setup-mcp.sh" ]] && chmod +x "$INSTALL_DIR/setup-mcp.sh"
[[ -f "$INSTALL_DIR/setup-colab.sh" ]] && chmod +x "$INSTALL_DIR/setup-colab.sh"
[[ -f "$INSTALL_DIR/uninstall.sh" ]] && chmod +x "$INSTALL_DIR/uninstall.sh"
[[ -f "$INSTALL_DIR/colab_mcp_bridge.py" ]] && chmod +x "$INSTALL_DIR/colab_mcp_bridge.py"
if [[ -d "$INSTALL_DIR/scripts" ]]; then
  chmod +x "$INSTALL_DIR/scripts/"*.sh 2>/dev/null || true
fi

# 2. 原地原子编译 gemini-ax-helper（独立模块缓存、零警告、无 Quarantine）
if command -v swiftc >/dev/null 2>&1 && [[ "$NO_COMPILE" -eq 0 ]]; then
  echo "正在从源码编译 gemini-ax-helper (${ARCH_NAME})..."
  TMP_HELPER="$INSTALL_DIR/.gemini-ax-helper.tmp.$$"
  SWIFT_CACHE_DIR="${TMPDIR:-/tmp}/geminidock_swift_cache"
  mkdir -p "$SWIFT_CACHE_DIR"
  rm -f "$TMP_HELPER"
  swiftc -O -module-cache-path "$SWIFT_CACHE_DIR" \
    -framework Cocoa -framework ApplicationServices \
    "$INSTALL_DIR/ax_helper.swift" -o "$TMP_HELPER"
  chmod +x "$TMP_HELPER"
  mv -f "$TMP_HELPER" "$INSTALL_DIR/gemini-ax-helper"
  echo "✓ gemini-ax-helper 编译并原子替换完成: $INSTALL_DIR/gemini-ax-helper"
else
  if [[ ! -x "$INSTALL_DIR/gemini-ax-helper" ]]; then
    echo "错误：未检测到 swiftc 且缺少 $INSTALL_DIR/gemini-ax-helper" >&2; exit 1
  fi
  echo "✓ 保留现有 gemini-ax-helper"
fi

# 3. 更新 CLI 软链
ln -sf "$INSTALL_DIR/gemini-app-run" "$BIN_LINK"
ln -sf "$INSTALL_DIR/gemini-app-run" "$DOCK_LINK"
echo "✓ 已更新 CLI 软链: $DOCK_LINK & $BIN_LINK -> $INSTALL_DIR/gemini-app-run"

# 4. 同步宿主 Skill 到 ~/.agents/skills/gemini-app（防套娃护栏）
if [[ -f "$SCRIPT_DIR/skills/gemini-app/SKILL.md" ]]; then
  mkdir -p "$HOST_SKILL_DIR"
  cp -f "$SCRIPT_DIR/skills/gemini-app/SKILL.md" "$HOST_SKILL_DIR/SKILL.md"
  echo "✓ 已同步宿主 Skill: $HOST_SKILL_DIR/SKILL.md"
  if [[ -d "$HOME/.claude/skills/gemini-app" ]]; then
    cp -f "$SCRIPT_DIR/skills/gemini-app/SKILL.md" "$HOME/.claude/skills/gemini-app/SKILL.md"
  fi
fi

# 5. 若 Antigravity MCP 目录存在，同步导出 7 工具 Schema JSON
if [[ -d "$AGY_MCP_DIR" || -d "$AGY_MCP_ROOT" ]]; then
  mkdir -p "$AGY_MCP_DIR"
  python3 - "$INSTALL_DIR/mcp_server.py" "$AGY_MCP_DIR" <<'PY'
import importlib.util, json, sys
from pathlib import Path

srv_path = Path(sys.argv[1])
out_dir = Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("geminidock_mcp_server", srv_path)
if spec is None or spec.loader is None:
    raise RuntimeError(f"无法加载 {srv_path}")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for t in getattr(mod, "TOOLS", []):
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
  echo "✓ 已同步 Antigravity MCP 工具 Schema: $AGY_MCP_DIR"
fi

if [[ -e "$FORBIDDEN_GEMINI_SKILL_DIR" ]]; then
  echo "警告：检测到 $FORBIDDEN_GEMINI_SKILL_DIR（可能导致 Gemini.app 自身扫描套娃，建议移除）" >&2
fi

if [[ ":$PATH:" != *":$BIN_DIR:"* && "$ADD_PATH" -eq 1 ]]; then
  USER_SHELL="$(basename "${SHELL:-zsh}")"
  case "$USER_SHELL" in
    zsh)
      SHELL_RC="$HOME/.zshrc"
      if ! grep -Fq '.local/bin' "$SHELL_RC" 2>/dev/null; then
        printf '\n# GeminiDock\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$SHELL_RC"
        echo "✓ 已将 ~/.local/bin 写入 $SHELL_RC"
      fi
      ;;
    bash)
      if [[ -f "$HOME/.bash_profile" || ! -f "$HOME/.bashrc" ]]; then
        SHELL_RC="$HOME/.bash_profile"
      else
        SHELL_RC="$HOME/.bashrc"
      fi
      if ! grep -Fq '.local/bin' "$SHELL_RC" 2>/dev/null; then
        printf '\n# GeminiDock\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$SHELL_RC"
        echo "✓ 已将 ~/.local/bin 写入 $SHELL_RC"
      fi
      ;;
    fish)
      SHELL_RC="$HOME/.config/fish/config.fish"
      mkdir -p "$(dirname "$SHELL_RC")"
      if ! grep -Fq '.local/bin' "$SHELL_RC" 2>/dev/null; then
        printf '\n# GeminiDock\nfish_add_path -g $HOME/.local/bin\n' >> "$SHELL_RC"
        echo "✓ 已将 ~/.local/bin 写入 $SHELL_RC"
      fi
      ;;
    *)
      SHELL_RC="$HOME/.zshrc"
      if ! grep -Fq '.local/bin' "$SHELL_RC" 2>/dev/null; then
        printf '\n# GeminiDock\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$SHELL_RC"
        echo "✓ 已将 ~/.local/bin 写入 $SHELL_RC"
      fi
      ;;
  esac
fi

if [[ "$SKIP_CHECK" -eq 0 ]]; then
  echo ""
  echo "正在运行自检 (gemini-app-run check)..."
  set +e
  "$BIN_LINK" check
  CHECK_RC=$?
  set -e
  if [[ "${CHECK_RC}" -ne 0 ]]; then
    echo "提示：check 返回退出码 ${CHECK_RC}（若为 10，请在「系统设置 → 隐私与安全性 → 辅助功能」重新勾选宿主应用与 $INSTALL_DIR/gemini-ax-helper）。" >&2
    exit "${CHECK_RC}"
  fi
fi

echo ""
echo "✓ GeminiDock v2.2 部署完成！"
