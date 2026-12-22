#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="${GEMINIDOCK_DIR:-${GEMINI_APP_KIT_DIR:-$HOME/.local/share/geminidock}}"
PASS=0
WARN=0
FAIL=0

ok()   { PASS=$((PASS+1)); printf "  [OK]   %s\n" "$1"; }
warn() { WARN=$((WARN+1)); printf "  [WARN] %s\n" "$1"; }
fail() { FAIL=$((FAIL+1)); printf "  [FAIL] %s\n" "$1"; }
info() { printf "  [INFO] %s\n" "$1"; }

echo "================================================================"
echo "  GeminiDock v2.0 环境体检 (doctor)"
echo "================================================================"

echo ""
echo "1. 系统与工具链"
OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
MACOS_VER="$(sw_vers -productVersion 2>/dev/null || echo 'unknown')"
if [[ "$OS_NAME" == "Darwin" && "$ARCH_NAME" == "arm64" ]]; then
  ok "macOS ${MACOS_VER} (${ARCH_NAME})"
else
  fail "需要 macOS Apple Silicon (arm64)，当前: ${OS_NAME}/${ARCH_NAME}"
fi

if command -v python3 >/dev/null 2>&1; then
  ok "Python $(python3 -c 'import sys; print(".".join(map(str, sys.version_info[:3])))') ($(command -v python3))"
else
  fail "未找到 python3"
fi

if command -v swiftc >/dev/null 2>&1; then
  ok "swiftc 可用"
else
  warn "未检测到 swiftc"
fi

echo ""
echo "2. 安装目录、二进制与软链"
[[ -x "$INSTALL_DIR/gemini-app-run" ]] && ok "主调度器就绪: $INSTALL_DIR/gemini-app-run" || fail "缺少 $INSTALL_DIR/gemini-app-run"
[[ -x "$INSTALL_DIR/gemini-ax-helper" ]] && ok "原生 Swift 助手就绪: $INSTALL_DIR/gemini-ax-helper" || fail "缺少 $INSTALL_DIR/gemini-ax-helper"
[[ -L "$HOME/.local/bin/geminidock" && -L "$HOME/.local/bin/gemini-app-run" ]] && ok "CLI 软链就绪: geminidock & gemini-app-run" || warn "缺少 ~/.local/bin 软链"

echo ""
echo "3. Gemini.app、TCC 权限与推荐设置"
if [[ -d "/Applications/Gemini.app" ]]; then
  GVER="$(defaults read /Applications/Gemini.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo 'unknown')"
  ok "/Applications/Gemini.app 已安装 (v${GVER})"
else
  fail "未安装 /Applications/Gemini.app"
fi

if [[ -x "$INSTALL_DIR/gemini-app-run" ]]; then
  set +e
  CHECK_OUT="$("$INSTALL_DIR/gemini-app-run" check 2>&1)"
  CHECK_RC=$?
  set -e
  if [[ "$CHECK_RC" -eq 0 ]]; then
    ok "macOS 辅助功能权限与 Gemini.app 状态正常"
  else
    fail "gemini-app-run check 返回退出码 ${CHECK_RC}: $(echo "$CHECK_OUT" | head -n 1)"
  fi
fi

SMART_SEL="$(defaults read com.google.GeminiMacOS user1_enable_smart_model_selection 2>/dev/null || echo 'unset')"
if [[ "$SMART_SEL" == "1" ]]; then
  info "提示：检测到 Gemini App 开启了「自动选择模型」；建议在 Gemini App「设置 → 用量限额 → 高级设置」关闭，减少非限额期自动漂移。"
else
  ok "Gemini App「自动选择模型」未干扰固定模型档位"
fi

echo ""
echo "4. MCP Server v2.0 握手与防套娃护栏"
if [[ -f "$HOME/.agents/skills/gemini-app/SKILL.md" ]]; then
  ok "宿主 Skill 已同步 (~/.agents/skills/gemini-app/SKILL.md)"
else
  warn "缺少 ~/.agents/skills/gemini-app/SKILL.md"
fi

if [[ -e "$HOME/.gemini/config/skills/gemini-app" ]]; then
  fail "检测到 ~/.gemini/config/skills/gemini-app（触发 Gemini.app 套娃风险，请删除）"
else
  ok "防套娃护栏通过（~/.gemini/config/skills/gemini-app 不存在）"
fi

if [[ -f "$INSTALL_DIR/mcp_server.py" ]]; then
  set +e
  MCP_TEST="$(python3 - "$INSTALL_DIR/mcp_server.py" <<'PY' 2>&1
import json, subprocess, sys
reqs = [
    {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"doctor","version":"2.0"}}},
    {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}},
]
p = subprocess.run([sys.executable, sys.argv[1]], input="\n".join(json.dumps(r) for r in reqs)+"\n", text=True, capture_output=True, timeout=10)
if p.returncode != 0:
    print(p.stderr.strip()); sys.exit(1)
resps = [json.loads(l) for l in p.stdout.strip().splitlines()]
tools = [t["name"] for t in resps[1]["result"]["tools"]]
expected = {"dispatch", "followup", "wait_done", "status", "cancel", "prune_history"}
missing = sorted(expected - set(tools))
if missing:
    print("missing tools:", ",".join(missing)); sys.exit(1)
print(",".join(tools))
PY
)"
  MCP_RC=$?
  set -e
  if [[ "$MCP_RC" -eq 0 ]]; then
    ok "mcp_server.py v2.0 stdio 握手通过，6 工具就绪: ${MCP_TEST}"
  else
    fail "mcp_server.py 握手失败: ${MCP_TEST}"
  fi
fi

echo ""
echo "================================================================"
echo "  体检汇总: PASS=${PASS}  WARN=${WARN}  FAIL=${FAIL}"
echo "================================================================"
[[ "$FAIL" -gt 0 ]] && exit 1
exit 0
