#!/usr/bin/env python3
"""Stdio MCP server for geminidock v2.2:
- dispatch (with Takeoff Handshake, brief_path passthrough, title, task_type, Carbon/Neon smart routing)
- followup (same-task isolation, text_path passthrough, cross-project exit 22 denial)
- wait_done / wait_any (macOS native select.kqueue EVFILT_VNODE + EVFILT_PROC <10ms wakeup, TOCTOU-free, truncated terminal output)
- status (live sysctl pid_alive check, dir filter, global_slots, >150 automated history notice)
- cancel (graceful SIGTERM stop-conv + slot release)
- prune_history (whitelist-only automated history pruning, 100% manual & pinned chat protection)
"""

from __future__ import annotations

import concurrent.futures
import ctypes
import errno
import json
import os
import select
import shutil
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
_DEFAULT_BIN = SCRIPT_DIR / "gemini-app-run"
CLI_BIN = Path(
    os.environ.get("GEMINI_APP_RUN_BIN")
    or (str(_DEFAULT_BIN) if _DEFAULT_BIN.exists() else (shutil.which("gemini-app-run") or str(_DEFAULT_BIN)))
)
STATE_DIR = Path(os.environ.get("GEMINI_APP_RUN_STATE_DIR", "/tmp/gemini-app-run-state"))
TASK_REGISTRY_FILE = STATE_DIR / "task_registry.json"

_STANDARD_PATHS = [
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    str(Path.home() / ".local" / "bin"),
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
]

DEFAULT_WAIT_SECONDS = 145.0
DEFAULT_TAKEOFF_WAIT_SECONDS = 20.0
MAX_SYNC_WAIT_SECONDS = 165.0
DEFAULT_MAX_RESULT_CHARS = 4000
DEFAULT_MAX_CONCURRENT_TASKS = 4
BRIEF_TTL_SECONDS = 86400.0

_NON_TERMINAL_STATES = frozenset({"initializing", "queued", "dispatching", "running"})
_TERMINAL_STATES = frozenset({"done", "failed", "cancelled", "timeout", "exited"})
_WAIT_POOL_TOOLS = frozenset({"dispatch", "followup", "wait_done", "wait_any"})

_SEQ_LOCK = threading.Lock()
_SEQ_COUNTER = 0
_STDOUT_LOCK = threading.Lock()

_LIBC = None
try:
    _LIBC = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    _LIBC.sysctl.argtypes = [
        ctypes.POINTER(ctypes.c_int),
        ctypes.c_uint,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
        ctypes.c_void_p,
        ctypes.c_size_t,
    ]
    _LIBC.sysctl.restype = ctypes.c_int
except Exception:
    _LIBC = None

SERVER_INFO = {"name": "gemini-app", "version": "2.2.0"}
PROTOCOL_VERSION = "2024-11-05"

TOOLS = [
    {
        "name": "dispatch",
        "description": (
            "向本机 Gemini App 任务模式派发独立新任务（geminidock v2.1：单任务单新建会话，永不跨任务复用）。"
            "支持 brief_path 直传或 brief_text 内联，默认后台起飞握手后立即返回 task_id/conv_id，"
            "随后调用 wait_done(task_id) 通过内核 kqueue 零轮询毫秒级等待完工。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "dir": {"type": "string", "description": "目标项目文件夹绝对路径"},
                "brief_path": {"type": "string", "description": "可选：已有任务书文件绝对路径（直传且绝不删除原文件，与 brief_text 二选一）"},
                "brief_text": {"type": "string", "description": "可选：任务书正文内容（与 brief_path 二选一）"},
                "title": {
                    "type": "string",
                    "description": "可选：会话标题（自动格式化为 [项目短名] 任务摘要，≤30字）",
                },
                "model": {
                    "type": "string",
                    "enum": ["auto", "Carbon", "Neon", "Helium"],
                    "description": "可选：模型档位；未传或 auto 按 task_type/任务书智能路由",
                },
                "task_type": {
                    "type": "string",
                    "enum": ["code", "analysis"],
                    "description": "可选：任务类型 code (->Carbon) 或 analysis (->Neon)",
                },
                "timeout_min": {
                    "type": "number",
                    "description": "后台任务总超时（分钟），默认 15",
                    "default": 15,
                },
            },
            "required": ["dir"],
        },
    },
    {
        "name": "followup",
        "description": (
            "在同一任务所属的已有 Gemini App 会话内继续追问（强校验 task_id 与 dir 归属，跨项目追问立即以 exit 22 拒绝）。"
            "支持 text_path 直传或 text 内联。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "dir": {"type": "string", "description": "目标项目文件夹绝对路径（必须与原任务一致）"},
                "task_id": {"type": "string", "description": "原任务 ID"},
                "text_path": {"type": "string", "description": "可选：已有追问文件绝对路径（直传且绝不删除原文件，与 text 二选一）"},
                "text": {"type": "string", "description": "可选：追问内容（与 text_path 二选一）"},
            },
            "required": ["dir"],
        },
    },
    {
        "name": "wait_done",
        "description": (
            "基于 macOS 原生 select.kqueue (EVFILT_VNODE + EVFILT_PROC) 零轮询阻塞等待指定 task_id 落盘 DONE 或进程结束，"
            "终态返回按 max_result_chars 截断的 result.md；未完工时仅返回元信息不返回正文。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_id": {"type": "string", "description": "要等待的任务 ID"},
                "wait_seconds": {
                    "type": "number",
                    "description": "本次调用最多等待秒数（默认 145，上限 165）",
                    "default": 145,
                },
                "max_result_chars": {
                    "type": "integer",
                    "description": "终态 result 最大返回字符数（默认 4000，超长保留前65%+后35%）",
                    "default": 4000,
                },
            },
            "required": ["task_id"],
        },
    },
    {
        "name": "wait_any",
        "description": (
            "基于单次 macOS 原生 select.kqueue (EVFILT_VNODE + EVFILT_PROC) 同时零轮询监听多个 task_ids，"
            "任一任务进入终态（done/failed/cancelled/timeout/exited）即刻返回该任务的截断摘要及剩余任务快照；"
            "全部超时返回 status='timeout' 及全部任务当前状态。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_ids": {
                    "type": "array",
                    "items": {"type": "string"},
                    "minItems": 1,
                    "description": "要并发等待的非空 task_id 列表",
                },
                "wait_seconds": {
                    "type": "number",
                    "description": "本次调用最多等待秒数（默认 165，上限 165）",
                    "default": 165,
                },
                "max_result_chars": {
                    "type": "integer",
                    "description": "完成任务 result 最大返回字符数（默认 300，超长保留前65%+后35%）",
                    "default": 300,
                },
            },
            "required": ["task_ids"],
        },
    },
    {
        "name": "status",
        "description": (
            "查看任务状态（实时 sysctl 防僵尸判活，支持按 dir 过滤防串读，透出 global_slots 与自动化历史清理提醒）。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_id": {"type": "string", "description": "可选：查询指定 task_id（或 PID）的结构化状态"},
                "dir": {"type": "string", "description": "可选：按项目目录过滤任务列表，防跨项目串读"},
                "max_result_chars": {
                    "type": "integer",
                    "description": "终态 result 最大返回字符数（默认 4000）",
                    "default": 4000,
                },
            },
        },
    },
    {
        "name": "cancel",
        "description": "向指定 task_id 发送 SIGTERM 触发优雅 stop-conv 并释放并发槽位，零脏状态残留。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_id": {"type": "string", "description": "要取消的任务 ID"},
            },
            "required": ["task_id"],
        },
    },
    {
        "name": "prune_history",
        "description": (
            "按保留条数清理 task_registry.json 登记的已完成自动化历史会话（默认 dry_run=true 仅预览），100% 保护用户手动与置顶对话。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "keep": {"type": "integer", "description": "保留最新 N 条已完成自动化会话（默认 40）", "default": 40},
                "dry_run": {"type": "boolean", "description": "是否仅预览不执行删除（默认 true）", "default": True},
            },
        },
    },
]


def _next_stamp() -> str:
    global _SEQ_COUNTER
    with _SEQ_LOCK:
        _SEQ_COUNTER += 1
        seq = _SEQ_COUNTER
    return f"{int(time.time())}-{os.getpid()}-{seq}-{uuid.uuid4().hex[:8]}"


def _reap_detached_proc(proc: subprocess.Popen, out_path: Path | None = None) -> None:
    try:
        proc.wait()
    except Exception:
        pass
    finally:
        if out_path is not None:
            try:
                out_path.unlink(missing_ok=True)
            except OSError:
                pass


def _subprocess_env() -> dict[str, str]:
    env = os.environ.copy()
    cur = [p for p in env.get("PATH", "").split(":") if p]
    for p in _STANDARD_PATHS:
        if p not in cur:
            cur.append(p)
    env["PATH"] = ":".join(cur)
    return env


def _pid_alive_os_kill(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    if _LIBC is not None:
        try:
            mib = (ctypes.c_int * 4)(1, 14, 1, int(pid))
            buf = ctypes.create_string_buffer(648)
            sz = ctypes.c_size_t(648)
            ctypes.set_errno(0)
            rc = _LIBC.sysctl(mib, 4, buf, ctypes.byref(sz), None, 0)
            if rc == 0:
                if sz.value == 0:
                    return False
                if sz.value > 36 and buf.raw[36] == 5:  # SZOMB
                    return False
                return True
            err = ctypes.get_errno()
            if err == errno.ESRCH:
                return False
            if err == errno.EPERM:
                return True
            return _pid_alive_os_kill(pid)
        except Exception:
            return _pid_alive_os_kill(pid)
    return _pid_alive_os_kill(pid)


def _cleanup_old_files(folder: Path, max_age_sec: float = BRIEF_TTL_SECONDS) -> None:
    if not folder.is_dir():
        return
    cutoff = time.time() - max_age_sec
    for item in folder.iterdir():
        try:
            if item.is_file() and item.stat().st_mtime < cutoff:
                item.unlink()
        except OSError:
            continue


def _read_json_safe(path: Path) -> dict:
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _read_text_safe(path_str: str) -> str:
    if not path_str:
        return ""
    p = Path(path_str)
    if p.is_file():
        return p.read_text(encoding="utf-8", errors="replace")
    return ""


def _file_size_safe(path_str: str) -> int:
    if not path_str:
        return 0
    try:
        p = Path(path_str)
        return p.stat().st_size if p.is_file() else 0
    except OSError:
        return 0


def _check_result_done(result_path: Path) -> bool:
    if not result_path.is_file():
        return False
    try:
        lines = [ln.strip() for ln in result_path.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()]
    except OSError:
        return False
    return bool(lines and lines[-1].strip("`*_ \t\r") == "DONE")


def _load_registry() -> dict:
    reg = _read_json_safe(TASK_REGISTRY_FILE)
    if not isinstance(reg.get("tasks"), dict):
        reg["tasks"] = {}
    return reg


def _load_registry_tasks() -> dict[str, dict]:
    tasks = _load_registry().get("tasks")
    return tasks if isinstance(tasks, dict) else {}


def _get_max_concurrent_tasks(reg: dict | None = None) -> int:
    raw = os.environ.get("GEMINI_APP_MAX_CONCURRENT", "").strip()
    if raw:
        try:
            return max(1, int(raw))
        except ValueError:
            pass
    if isinstance(reg, dict) and reg.get("max_concurrent_tasks"):
        try:
            return max(1, int(reg["max_concurrent_tasks"]))
        except (TypeError, ValueError):
            pass
    return DEFAULT_MAX_CONCURRENT_TASKS


def _compute_global_slots() -> dict[str, int]:
    reg = _load_registry()
    tasks = reg.get("tasks") or {}
    running = 0
    queued = 0
    for entry in tasks.values():
        if not isinstance(entry, dict):
            continue
        st = str(entry.get("state") or entry.get("status") or "")
        pid = int(entry.get("pid") or 0)
        if not _pid_alive(pid):
            continue
        if st in ("dispatching", "running"):
            running += 1
        elif st == "queued":
            queued += 1
    return {
        "running": running,
        "queued": queued,
        "max": _get_max_concurrent_tasks(reg),
    }


def _find_task_by_pid(pid: int) -> dict:
    for entry in _load_registry_tasks().values():
        if isinstance(entry, dict) and int(entry.get("pid") or 0) == pid:
            return dict(entry)
    tasks_dir = STATE_DIR / "tasks"
    if tasks_dir.is_dir():
        for path in sorted(tasks_dir.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
            data = _read_json_safe(path)
            if int(data.get("pid") or 0) == pid:
                return data
    return {}


def _find_task_by_id(tid: str) -> dict:
    tid = (tid or "").strip()
    if not tid:
        return {}
    tasks = _load_registry_tasks()
    if tid in tasks and isinstance(tasks[tid], dict):
        return dict(tasks[tid])
    for entry in tasks.values():
        if isinstance(entry, dict) and str(entry.get("pid") or "") == tid:
            return dict(entry)
    tasks_dir = STATE_DIR / "tasks"
    if tasks_dir.is_dir():
        for path in sorted(tasks_dir.glob(f"{tid}-*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
            data = _read_json_safe(path)
            if str(data.get("task_id") or "") == tid:
                return data
        exact = tasks_dir / f"{tid}.json"
        if exact.is_file():
            data = _read_json_safe(exact)
            if str(data.get("task_id") or "") == tid:
                return data
        for path in sorted(tasks_dir.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
            data = _read_json_safe(path)
            if str(data.get("task_id") or "") == tid or str(data.get("pid") or "") == tid:
                return data
    return {}


def _resolve_timeout_minutes(args: dict) -> float:
    raw = args.get("timeout_min")
    if raw is None:
        raw = args.get("timeout", 15)
    return float(raw)


def _resolve_max_result_chars(args: dict) -> int:
    raw = args.get("max_result_chars")
    if raw is None:
        return DEFAULT_MAX_RESULT_CHARS
    try:
        return max(0, int(raw))
    except (TypeError, ValueError):
        return DEFAULT_MAX_RESULT_CHARS


def _truncate_result(text: str, max_chars: int, result_path: str) -> tuple[str, bool, int]:
    total = len(text)
    if max_chars <= 0 or total <= max_chars:
        return text, False, total
    head_len = int(max_chars * 0.65)
    tail_len = max(0, max_chars - head_len)
    omitted = max(0, total - head_len - tail_len)
    marker = f"\n\n... [已截断 {omitted} 字符，完整正文见 {result_path}] ...\n\n"
    head = text[:head_len]
    tail = text[-tail_len:] if tail_len > 0 else ""
    return head + marker + tail, True, total


def _format_task_payload(
    meta: dict,
    *,
    include_result: bool = False,
    max_result_chars: int = DEFAULT_MAX_RESULT_CHARS,
    extra: dict | None = None,
) -> dict:
    pid = int(meta.get("pid") or 0)
    alive = _pid_alive(pid)
    raw_status = str(meta.get("state") or meta.get("status") or "unknown")
    if raw_status in _NON_TERMINAL_STATES and pid > 0 and not alive:
        raw_status = "exited"
    result_path = str(meta.get("result_path") or "")
    result_bytes = _file_size_safe(result_path)
    is_non_terminal = raw_status in _NON_TERMINAL_STATES

    payload = {
        "status": raw_status,
        "task_id": str(meta.get("task_id") or ""),
        "root_task_id": str(meta.get("root_task_id") or meta.get("task_id") or ""),
        "conv_id": str(meta.get("conv_id") or ""),
        "conv_title": str(meta.get("conv_title") or ""),
        "rename_status": str(meta.get("rename_status") or ""),
        "dir": str(meta.get("project_dir") or meta.get("dir") or ""),
        "mount_dir": str(meta.get("mount_dir") or ""),
        "folder_mode": str(meta.get("folder_mode") or ""),
        "requested_model": str(meta.get("requested_model") or ""),
        "actual_model": str(meta.get("actual_model") or meta.get("model_tier") or ""),
        "model_downgraded": bool(meta.get("model_downgraded", False)),
        "downgrade_reason": str(meta.get("downgrade_reason") or ""),
        "quota_reset_hint": str(meta.get("quota_reset_hint") or ""),
        "quota_alert": str(meta.get("quota_alert") or ""),
        "tool_allowed_count": int(meta.get("tool_allowed_count") or 0),
        "last_tool_allowed": str(meta.get("last_tool_allowed") or ""),
        "stop_verified": bool(meta.get("stop_verified", False)),
        "global_slots": _compute_global_slots(),
        "pid": pid,
        "pid_alive": alive,
        "queue_position": int(meta.get("queue_position") or 0),
        "foreground_sec": meta.get("foreground_sec"),
        "sidebar_scrolled": bool(meta.get("sidebar_scrolled", False)),
        "elapsed_sec": meta.get("elapsed_sec"),
        "error": str(meta.get("error") or ""),
        "exit_code": meta.get("exit_code"),
        "result_path": result_path,
        "result_bytes": result_bytes,
    }
    if include_result and not is_non_terminal:
        full_text = _read_text_safe(result_path)
        shown, truncated, total_chars = _truncate_result(full_text, max_result_chars, result_path)
        payload["result"] = shown
        payload["result_truncated"] = truncated
        payload["result_total_chars"] = total_chars
    if extra:
        payload.update(extra)
    return payload


def _run_dispatch(
    project_dir: str,
    brief_text: str,
    timeout: float,
    *,
    brief_file_path: str = "",
    title: str = "",
    model: str = "",
    task_type: str = "",
    conv_id: str = "",
    followup_task_id: str = "",
    force: bool = False,
    background: bool = True,
    takeoff_wait_sec: float = DEFAULT_TAKEOFF_WAIT_SECONDS,
    wait_seconds: float = DEFAULT_WAIT_SECONDS,
    max_result_chars: int = DEFAULT_MAX_RESULT_CHARS,
) -> dict:
    briefs_dir = STATE_DIR / "mcp-briefs"
    logs_dir = STATE_DIR / "mcp-logs"
    briefs_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)
    _cleanup_old_files(briefs_dir)
    _cleanup_old_files(logs_dir)

    stamp = _next_stamp()
    created_temp_brief = False
    if brief_file_path:
        src_path = Path(brief_file_path).expanduser().resolve()
        if not src_path.is_file():
            return {"isError": True, "content": [{"type": "text", "text": f"任务书文件不存在：{src_path}"}]}
        brief_path = src_path
    else:
        brief_path = briefs_dir / f"brief-{stamp}.md"
        brief_path.write_text(brief_text, encoding="utf-8")
        created_temp_brief = True

    out_path = logs_dir / f"out-{stamp}.log"
    log_path = logs_dir / f"run-{stamp}.log"

    cmd = [str(CLI_BIN), "--dir", project_dir, "--brief", str(brief_path), "--timeout", str(timeout)]
    if followup_task_id:
        cmd.extend(["--followup-task-id", followup_task_id])
    elif conv_id:
        cmd.extend(["--conv-id", conv_id])
    if (title or "").strip():
        cmd.extend(["--title", title.strip()])
    if (model or "").strip():
        cmd.extend(["--model", model.strip()])
    if (task_type or "").strip():
        cmd.extend(["--task-type", task_type.strip()])
    if force:
        cmd.append("--force")

    out_file = out_path.open("w", encoding="utf-8")
    log_file = log_path.open("w", encoding="utf-8")
    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=out_file,
            stderr=log_file,
            text=True,
            env=_subprocess_env(),
            start_new_session=True,
        )
    finally:
        out_file.close()
        log_file.close()

    max_wait = max(0.5, float(takeoff_wait_sec)) if background else min(max(0.5, float(wait_seconds)), MAX_SYNC_WAIT_SECONDS)
    deadline = time.monotonic() + max_wait
    rc: int | None = None
    task_meta: dict = {}

    while True:
        rc = proc.poll()
        task_meta = _find_task_by_pid(proc.pid)
        if rc is not None:
            break
        if background and task_meta:
            st = str(task_meta.get("state") or task_meta.get("status") or "")
            if st == "running" and str(task_meta.get("conv_id") or ""):
                break
            if st == "queued" and bool(task_meta.get("queued_in_governor")):
                break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(0.05, remaining))

    # 起飞握手超时退出前补查最多 1.0s，确保 task_id 非空
    if rc is None and not str(task_meta.get("task_id") or ""):
        grace_dl = time.monotonic() + 1.0
        while time.monotonic() < grace_dl:
            rc = proc.poll()
            task_meta = _find_task_by_pid(proc.pid)
            if rc is not None or str(task_meta.get("task_id") or ""):
                break
            time.sleep(0.05)

    if rc is None:
        threading.Thread(target=_reap_detached_proc, args=(proc, out_path), daemon=True).start()
        if not task_meta:
            task_meta = {"pid": proc.pid, "dir": project_dir, "state": "dispatching"}
        st = str(task_meta.get("state") or task_meta.get("status") or "running")
        if st == "queued":
            msg = f"并发槽位已满，任务已进入 FIFO 队列（位置 #{task_meta.get('queue_position', 1)}），请勿重派；可调用 wait_done(task_id) 零轮询等待。"
        else:
            msg = "任务已成功起飞并在后台执行，请勿重派；请调用 wait_done(task_id) 零轮询毫秒级等待完工。"
        payload = _format_task_payload(
            task_meta,
            include_result=False,
            max_result_chars=max_result_chars,
            extra={"log_path": str(log_path), "message": msg},
        )
        return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}

    stdout_text = _read_text_safe(str(out_path)).strip()
    stderr_text = _read_text_safe(str(log_path)).strip()
    try:
        if created_temp_brief:
            brief_path.unlink(missing_ok=True)
        out_path.unlink(missing_ok=True)
    except OSError:
        pass

    if rc != 0:
        err = stderr_text or stdout_text or f"exit {rc}"
        return {"isError": True, "content": [{"type": "text", "text": f"执行失败 (exit {rc}): {err}"}]}

    result_path = ""
    if stdout_text:
        cand = stdout_text.splitlines()[-1].strip()
        if cand and (Path(cand).is_file() or not task_meta.get("result_path")):
            result_path = cand
    if not result_path:
        result_path = str(task_meta.get("result_path") or "")

    task_meta = _find_task_by_pid(proc.pid) or task_meta
    task_meta["state"] = "done"
    task_meta["status"] = "done"
    if result_path:
        task_meta["result_path"] = result_path
    payload = _format_task_payload(
        task_meta,
        include_result=True,
        max_result_chars=max_result_chars,
        extra={"log_path": str(log_path)},
    )
    return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}


def _run_wait_done(
    task_id: str,
    wait_seconds: float = DEFAULT_WAIT_SECONDS,
    max_result_chars: int = DEFAULT_MAX_RESULT_CHARS,
) -> dict:
    tid = (task_id or "").strip()
    if not tid:
        return {"isError": True, "content": [{"type": "text", "text": "wait_done 必须提供 task_id"}]}
    meta = _find_task_by_id(tid)
    if not meta:
        return {"isError": True, "content": [{"type": "text", "text": f"未找到任务记录：{tid}"}]}

    eff_wait = min(max(0.5, float(wait_seconds)), MAX_SYNC_WAIT_SECONDS)
    deadline = time.monotonic() + eff_wait
    result_path_str = str(meta.get("result_path") or "")
    result_path = Path(result_path_str) if result_path_str else None
    task_dir = result_path.parent if result_path is not None else None
    pid = int(meta.get("pid") or 0)
    confirmed_done = False

    kq = select.kqueue()
    dir_fd: int | None = None
    file_fd: int | None = None
    file_ino: int | None = None
    proc_registered = False
    try:
        if task_dir is not None and task_dir.is_dir():
            try:
                dir_fd = os.open(str(task_dir), os.O_RDONLY)
                ev_dir = select.kevent(
                    dir_fd,
                    filter=select.KQ_FILTER_VNODE,
                    flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                    fflags=select.KQ_NOTE_WRITE | select.KQ_NOTE_EXTEND | select.KQ_NOTE_RENAME | select.KQ_NOTE_ATTRIB,
                )
                kq.control([ev_dir], 0, 0)
            except OSError:
                dir_fd = None

        if pid > 0 and _pid_alive(pid) and hasattr(select, "KQ_FILTER_PROC"):
            try:
                ev_proc = select.kevent(
                    pid,
                    filter=select.KQ_FILTER_PROC,
                    flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                    fflags=select.KQ_NOTE_EXIT,
                )
                kq.control([ev_proc], 0, 0)
                proc_registered = True
            except OSError:
                proc_registered = False

        def _await_done_sync() -> None:
            nonlocal meta
            fin_dl = time.monotonic() + 0.5
            while time.monotonic() < fin_dl:
                meta = _find_task_by_id(tid) or meta
                if str(meta.get("state") or meta.get("status") or "") == "done":
                    break
                time.sleep(0.02)

        while True:
            meta = _find_task_by_id(tid) or meta
            st = str(meta.get("state") or meta.get("status") or "")
            if st in _TERMINAL_STATES:
                if st == "done":
                    confirmed_done = True
                break
            if result_path is not None and _check_result_done(result_path):
                confirmed_done = True
                _await_done_sync()
                break
            if pid > 0 and not _pid_alive(pid):
                meta = _find_task_by_id(tid) or meta
                break

            if result_path is not None and result_path.is_file():
                try:
                    cur_ino = result_path.stat().st_ino
                except OSError:
                    cur_ino = None
                if cur_ino is not None and cur_ino != file_ino:
                    if file_fd is not None:
                        try:
                            os.close(file_fd)
                        except OSError:
                            pass
                        file_fd = None
                    try:
                        file_fd = os.open(str(result_path), os.O_RDONLY)
                        file_ino = cur_ino
                        ev_f = select.kevent(
                            file_fd,
                            filter=select.KQ_FILTER_VNODE,
                            flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                            fflags=select.KQ_NOTE_WRITE | select.KQ_NOTE_EXTEND | select.KQ_NOTE_RENAME | select.KQ_NOTE_ATTRIB,
                        )
                        kq.control([ev_f], 0, 0)
                        # 修复 kqueue TOCTOU：绑定 file_fd 后立即复检 DONE
                        if _check_result_done(result_path):
                            confirmed_done = True
                            _await_done_sync()
                            break
                    except OSError:
                        file_fd = None
                        file_ino = None

            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            step = min(rem, 0.5 if not proc_registered else 1.0)
            if dir_fd is not None or file_fd is not None or proc_registered:
                kq.control(None, 4, step)
            else:
                time.sleep(min(rem, 0.1))
    finally:
        if file_fd is not None:
            try:
                os.close(file_fd)
            except OSError:
                pass
        if dir_fd is not None:
            try:
                os.close(dir_fd)
            except OSError:
                pass
        kq.close()

    meta = _find_task_by_id(tid) or meta
    cur_state = str(meta.get("state") or meta.get("status") or "")
    if confirmed_done and cur_state not in _TERMINAL_STATES:
        meta["state"] = "done"
        meta["status"] = "done"
        cur_state = "done"

    is_terminal = cur_state in _TERMINAL_STATES or (pid > 0 and not _pid_alive(pid))
    payload = _format_task_payload(meta, include_result=is_terminal, max_result_chars=max_result_chars)
    return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}


def _run_wait_any(
    task_ids: list[str],
    wait_seconds: float = MAX_SYNC_WAIT_SECONDS,
    max_result_chars: int = 300,
) -> dict:
    if not isinstance(task_ids, list) or not task_ids:
        return _tool_error("wait_any 必须提供非空 task_ids 列表")
    tids: list[str] = []
    seen: set[str] = set()
    for item in task_ids:
        if not isinstance(item, str) or not item.strip():
            return _tool_error("wait_any 的 task_ids 元素必须为非空字符串")
        tid = item.strip()
        if tid not in seen:
            seen.add(tid)
            tids.append(tid)

    metas: dict[str, dict] = {}
    missing: list[str] = []
    for tid in tids:
        m = _find_task_by_id(tid)
        if not m:
            missing.append(tid)
        else:
            metas[tid] = m
    if missing:
        return _tool_error(f"未找到任务记录：{', '.join(missing)}")

    def _inspect_terminal(tid: str, fallback: dict) -> tuple[bool, bool, dict]:
        m = _find_task_by_id(tid) or fallback
        st = str(m.get("state") or m.get("status") or "")
        pid = int(m.get("pid") or 0)
        rp_str = str(m.get("result_path") or "")
        rp = Path(rp_str) if rp_str else None
        if st in _TERMINAL_STATES:
            return True, st == "done", m
        if rp is not None and _check_result_done(rp):
            return True, True, m
        if pid > 0 and not _pid_alive(pid):
            m = _find_task_by_id(tid) or m
            st2 = str(m.get("state") or m.get("status") or "")
            return True, st2 == "done", m
        return False, False, m

    def _sync_done_meta(tid: str, fallback: dict) -> dict:
        m = fallback
        fin_dl = time.monotonic() + 0.5
        while time.monotonic() < fin_dl:
            m = _find_task_by_id(tid) or m
            if str(m.get("state") or m.get("status") or "") == "done":
                break
            time.sleep(0.02)
        return m

    def _snapshot(p: dict) -> dict:
        return {
            "status": p["status"],
            "pid": p["pid"],
            "pid_alive": p["pid_alive"],
            "conv_id": p["conv_id"],
            "result_path": p["result_path"],
            "result_bytes": p["result_bytes"],
            "error": p["error"],
        }

    def _build_resp(completed_tid: str | None, confirmed_done: bool) -> dict:
        tasks_snap: dict[str, dict] = {}
        pending_ids: list[str] = []
        completed_payload: dict | None = None
        for t in tids:
            is_term, c_done, m = _inspect_terminal(t, metas[t])
            metas[t] = m
            cur_st = str(m.get("state") or m.get("status") or "")
            if ((t == completed_tid and confirmed_done) or c_done) and cur_st not in _TERMINAL_STATES:
                m["state"] = "done"
                m["status"] = "done"
            if t == completed_tid:
                completed_payload = _format_task_payload(m, include_result=True, max_result_chars=max_result_chars)
                tasks_snap[t] = _snapshot(completed_payload)
            else:
                p = _format_task_payload(m, include_result=False)
                tasks_snap[t] = _snapshot(p)
                if not is_term and p["status"] in _NON_TERMINAL_STATES:
                    pending_ids.append(t)
        if completed_tid is not None and completed_payload is not None:
            body = {
                "status": completed_payload["status"],
                "completed_task_id": completed_tid,
                "completed_task": completed_payload,
                "result": completed_payload.get("result", ""),
                "result_truncated": completed_payload.get("result_truncated", False),
                "result_total_chars": completed_payload.get("result_total_chars", 0),
                "result_path": completed_payload.get("result_path", ""),
                "pending_task_ids": pending_ids,
                "tasks": tasks_snap,
                "global_slots": _compute_global_slots(),
            }
        else:
            body = {
                "status": "timeout",
                "completed_task_id": None,
                "pending_task_ids": pending_ids,
                "tasks": tasks_snap,
                "global_slots": _compute_global_slots(),
            }
        return {"content": [{"type": "text", "text": json.dumps(body, ensure_ascii=False, indent=2)}]}

    for tid in tids:
        is_term, conf_done, m = _inspect_terminal(tid, metas[tid])
        metas[tid] = m
        if is_term:
            if conf_done and str(m.get("state") or m.get("status") or "") != "done":
                metas[tid] = _sync_done_meta(tid, m)
            return _build_resp(tid, conf_done)

    eff_wait = min(max(0.1, float(wait_seconds)), MAX_SYNC_WAIT_SECONDS)
    deadline = time.monotonic() + eff_wait
    completed_tid: str | None = None
    completed_confirmed_done = False

    kq = select.kqueue()
    dir_fds: dict[Path, int] = {}
    file_fds: dict[str, tuple[int, int]] = {}
    proc_registered: set[int] = set()
    try:
        while True:
            for tid in tids:
                is_term, conf_done, m = _inspect_terminal(tid, metas[tid])
                metas[tid] = m
                if is_term:
                    if conf_done and str(m.get("state") or m.get("status") or "") != "done":
                        metas[tid] = _sync_done_meta(tid, m)
                    completed_tid = tid
                    completed_confirmed_done = conf_done
                    break

                rp_str = str(m.get("result_path") or "")
                rp = Path(rp_str) if rp_str else None
                tdir = rp.parent if rp is not None else None
                if tdir is not None and tdir not in dir_fds and tdir.is_dir():
                    try:
                        dfd = os.open(str(tdir), os.O_RDONLY)
                        ev_dir = select.kevent(
                            dfd,
                            filter=select.KQ_FILTER_VNODE,
                            flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                            fflags=select.KQ_NOTE_WRITE | select.KQ_NOTE_EXTEND | select.KQ_NOTE_RENAME | select.KQ_NOTE_ATTRIB,
                        )
                        kq.control([ev_dir], 0, 0)
                        dir_fds[tdir] = dfd
                    except OSError:
                        pass

                pid = int(m.get("pid") or 0)
                if pid > 0 and pid not in proc_registered and _pid_alive(pid) and hasattr(select, "KQ_FILTER_PROC"):
                    try:
                        ev_proc = select.kevent(
                            pid,
                            filter=select.KQ_FILTER_PROC,
                            flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                            fflags=select.KQ_NOTE_EXIT,
                        )
                        kq.control([ev_proc], 0, 0)
                        proc_registered.add(pid)
                    except OSError:
                        pass

                if rp is not None and rp.is_file():
                    try:
                        cur_ino = rp.stat().st_ino
                    except OSError:
                        cur_ino = None
                    prev_fd, prev_ino = file_fds.get(tid, (None, None))
                    if cur_ino is not None and cur_ino != prev_ino:
                        if prev_fd is not None:
                            try:
                                os.close(prev_fd)
                            except OSError:
                                pass
                            file_fds.pop(tid, None)
                        try:
                            ffd = os.open(str(rp), os.O_RDONLY)
                            ev_f = select.kevent(
                                ffd,
                                filter=select.KQ_FILTER_VNODE,
                                flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                fflags=select.KQ_NOTE_WRITE | select.KQ_NOTE_EXTEND | select.KQ_NOTE_RENAME | select.KQ_NOTE_ATTRIB,
                            )
                            kq.control([ev_f], 0, 0)
                            file_fds[tid] = (ffd, cur_ino)
                            if _check_result_done(rp):
                                metas[tid] = _sync_done_meta(tid, m)
                                completed_tid = tid
                                completed_confirmed_done = True
                                break
                        except OSError:
                            pass

            if completed_tid is not None:
                break
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            step = min(rem, 0.5 if len(proc_registered) < len(tids) else 1.0)
            if dir_fds or file_fds or proc_registered:
                kq.control(None, max(4, len(tids) * 2), step)
            else:
                time.sleep(min(rem, 0.1))
    finally:
        for ffd, _ in file_fds.values():
            try:
                os.close(ffd)
            except OSError:
                pass
        for dfd in dir_fds.values():
            try:
                os.close(dfd)
            except OSError:
                pass
        kq.close()

    return _build_resp(completed_tid, completed_confirmed_done)


def _run_status(
    show_all: bool = False,
    task_id: str = "",
    filter_dir: str = "",
    max_result_chars: int = DEFAULT_MAX_RESULT_CHARS,
) -> dict:
    tid = (task_id or "").strip()
    if tid:
        meta = _find_task_by_id(tid)
        if not meta:
            return {"isError": True, "content": [{"type": "text", "text": f"未找到任务记录：{tid}"}]}
        st = str(meta.get("state") or meta.get("status") or "")
        pid = int(meta.get("pid") or 0)
        is_terminal = st in _TERMINAL_STATES or (pid > 0 and not _pid_alive(pid))
        payload = _format_task_payload(meta, include_result=is_terminal, max_result_chars=max_result_chars)
        return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}

    cmd = [str(CLI_BIN), "status", "--json"]
    if show_all:
        cmd.append("--all")
    if (filter_dir or "").strip():
        cmd.extend(["--dir", filter_dir.strip()])
    proc = subprocess.run(cmd, capture_output=True, text=True, env=_subprocess_env())
    text = (proc.stdout or proc.stderr or "").strip()
    return {
        "isError": proc.returncode != 0,
        "content": [{"type": "text", "text": text or f"exit {proc.returncode}"}],
    }


def _run_cancel(task_id: str) -> dict:
    tid = (task_id or "").strip()
    if not tid:
        return {"isError": True, "content": [{"type": "text", "text": "cancel 必须提供 task_id"}]}
    proc = subprocess.run([str(CLI_BIN), "cancel", "--task-id", tid, "--json"], capture_output=True, text=True, env=_subprocess_env())
    text = (proc.stdout or proc.stderr or "").strip()
    return {
        "isError": proc.returncode != 0,
        "content": [{"type": "text", "text": text or f"exit {proc.returncode}"}],
    }


def _run_prune_history(keep: int = 40, older_than_days: float | None = None, dry_run: bool = True) -> dict:
    cmd = [str(CLI_BIN), "prune-history", "--keep", str(max(0, int(keep))), "--json"]
    if older_than_days is not None:
        cmd.extend(["--older-than-days", str(older_than_days)])
    cmd.append("--dry-run" if dry_run else "--execute")
    proc = subprocess.run(cmd, capture_output=True, text=True, env=_subprocess_env())
    text = (proc.stdout or proc.stderr or "").strip()
    return {
        "isError": proc.returncode != 0,
        "content": [{"type": "text", "text": text or f"exit {proc.returncode}"}],
    }


def _tool_error(msg: str) -> dict:
    return {"isError": True, "content": [{"type": "text", "text": msg}]}


def handle_request(req: dict) -> dict | None:
    method = req.get("method")
    req_id = req.get("id")
    params = req.get("params") or {}

    if method == "notifications/initialized" or req_id is None:
        return None

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": SERVER_INFO,
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}
    if method == "tools/call":
        name = params.get("name")
        raw_args = params.get("arguments")
        args = raw_args if isinstance(raw_args, dict) else {}
        if name == "dispatch":
            project_dir = str(args.get("dir") or "").strip()
            brief_path = str(args.get("brief_path") or "").strip()
            brief_text = args.get("brief_text")
            if not project_dir:
                res = _tool_error("dispatch 必须提供 dir（目标项目文件夹绝对路径）")
            elif not brief_path and not (isinstance(brief_text, str) and brief_text.strip()):
                res = _tool_error("dispatch 必须提供 brief_path 或 brief_text")
            else:
                try:
                    timeout_min = _resolve_timeout_minutes(args)
                    takeoff_wait = float(args.get("takeoff_wait_sec", DEFAULT_TAKEOFF_WAIT_SECONDS))
                    wait_sec = float(args.get("wait_seconds", DEFAULT_WAIT_SECONDS))
                except (TypeError, ValueError) as exc:
                    res = _tool_error(f"dispatch 数值参数非法：{exc}")
                else:
                    res = _run_dispatch(
                        project_dir,
                        str(brief_text or ""),
                        timeout_min,
                        brief_file_path=brief_path,
                        title=str(args.get("title") or ""),
                        model=str(args.get("model") or ""),
                        task_type=str(args.get("task_type") or ""),
                        force=bool(args.get("force", False)),
                        background=bool(args.get("background", True)),
                        takeoff_wait_sec=takeoff_wait,
                        wait_seconds=wait_sec,
                        max_result_chars=_resolve_max_result_chars(args),
                    )
        elif name == "followup":
            project_dir = str(args.get("dir") or "").strip()
            ftid = str(args.get("task_id") or "").strip()
            cid = str(args.get("conv_id") or "").strip()
            text_path = str(args.get("text_path") or "").strip()
            text_body = args.get("text")
            if not project_dir:
                res = _tool_error("followup 必须提供 dir（目标项目文件夹绝对路径）")
            elif not ftid and not cid:
                res = _tool_error("followup 必须提供 task_id 或 conv_id")
            elif not text_path and not (isinstance(text_body, str) and text_body.strip()):
                res = _tool_error("followup 必须提供 text_path 或 text")
            else:
                try:
                    timeout_min = _resolve_timeout_minutes(args)
                    takeoff_wait = float(args.get("takeoff_wait_sec", DEFAULT_TAKEOFF_WAIT_SECONDS))
                    wait_sec = float(args.get("wait_seconds", DEFAULT_WAIT_SECONDS))
                except (TypeError, ValueError) as exc:
                    res = _tool_error(f"followup 数值参数非法：{exc}")
                else:
                    res = _run_dispatch(
                        project_dir,
                        str(text_body or ""),
                        timeout_min,
                        brief_file_path=text_path,
                        model=str(args.get("model") or ""),
                        conv_id=cid,
                        followup_task_id=ftid,
                        background=bool(args.get("background", True)),
                        takeoff_wait_sec=takeoff_wait,
                        wait_seconds=wait_sec,
                        max_result_chars=_resolve_max_result_chars(args),
                    )
        elif name == "wait_done":
            tid = str(args.get("task_id") or "").strip()
            if not tid:
                res = _tool_error("wait_done 必须提供 task_id")
            else:
                try:
                    wait_sec = float(args.get("wait_seconds", DEFAULT_WAIT_SECONDS))
                except (TypeError, ValueError) as exc:
                    res = _tool_error(f"wait_done wait_seconds 参数非法：{exc}")
                else:
                    res = _run_wait_done(
                        tid,
                        wait_seconds=wait_sec,
                        max_result_chars=_resolve_max_result_chars(args),
                    )
        elif name == "wait_any":
            raw_ids = args.get("task_ids")
            if not isinstance(raw_ids, list) or not raw_ids:
                res = _tool_error("wait_any 必须提供非空 task_ids 列表")
            else:
                try:
                    wait_sec = float(args.get("wait_seconds", MAX_SYNC_WAIT_SECONDS))
                    raw_max = args.get("max_result_chars")
                    max_chars = 300 if raw_max is None else max(0, int(raw_max))
                except (TypeError, ValueError) as exc:
                    res = _tool_error(f"wait_any 数值参数非法：{exc}")
                else:
                    res = _run_wait_any(
                        raw_ids,
                        wait_seconds=wait_sec,
                        max_result_chars=max_chars,
                    )
        elif name == "status":
            res = _run_status(
                show_all=bool(args.get("all", False)),
                task_id=str(args.get("task_id") or ""),
                filter_dir=str(args.get("dir") or ""),
                max_result_chars=_resolve_max_result_chars(args),
            )
        elif name == "cancel":
            tid = str(args.get("task_id") or "").strip()
            if not tid:
                res = _tool_error("cancel 必须提供 task_id")
            else:
                res = _run_cancel(tid)
        elif name == "prune_history":
            try:
                keep_val = int(args.get("keep", 40))
            except (TypeError, ValueError) as exc:
                res = _tool_error(f"prune_history keep 参数非法：{exc}")
            else:
                res = _run_prune_history(
                    keep=keep_val,
                    older_than_days=args.get("older_than_days"),
                    dry_run=bool(args.get("dry_run", True)),
                )
        else:
            return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Unknown tool: {name}"}}
        return {"jsonrpc": "2.0", "id": req_id, "result": res}

    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}}


def _emit_json(payload: dict) -> None:
    line = json.dumps(payload, ensure_ascii=False) + "\n"
    with _STDOUT_LOCK:
        sys.stdout.write(line)
        sys.stdout.flush()


def _dispatch_worker(req: dict) -> None:
    try:
        resp = handle_request(req)
    except Exception as exc:
        req_id = req.get("id")
        if req_id is None:
            return
        resp = {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32603, "message": f"Internal error: {exc}"}}
    if resp is not None:
        _emit_json(resp)


def main() -> int:
    with (
        concurrent.futures.ThreadPoolExecutor(max_workers=12, thread_name_prefix="mcp-wait") as wait_pool,
        concurrent.futures.ThreadPoolExecutor(max_workers=6, thread_name_prefix="mcp-ctrl") as ctrl_pool,
    ):
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except json.JSONDecodeError as exc:
                _emit_json({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": f"Parse error: {exc}"}})
                continue
            if req.get("method") == "tools/call":
                tool_name = (req.get("params") or {}).get("name")
                if tool_name in _WAIT_POOL_TOOLS:
                    wait_pool.submit(_dispatch_worker, req)
                else:
                    ctrl_pool.submit(_dispatch_worker, req)
            else:
                _dispatch_worker(req)
    return 0


if __name__ == "__main__":
    sys.exit(main())
