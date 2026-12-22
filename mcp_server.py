#!/usr/bin/env python3
"""Stdio MCP server for geminidock v2.0:
- dispatch (with Takeoff Handshake, title, task_type, Carbon/Neon smart routing)
- followup (same-task isolation, cross-project exit 22 denial)
- wait_done (macOS native select.kqueue EVFILT_VNODE + EVFILT_PROC <10ms wakeup)
- status (live pid_alive check, dir filter, >150 automated history notice)
- cancel (graceful SIGTERM stop-conv + slot release)
- prune_history (whitelist-only automated history pruning, 100% manual chat protection)
"""

from __future__ import annotations

import concurrent.futures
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
BRIEF_TTL_SECONDS = 86400.0

_SEQ_LOCK = threading.Lock()
_SEQ_COUNTER = 0
_STDOUT_LOCK = threading.Lock()

SERVER_INFO = {"name": "gemini-app", "version": "2.0.0"}
PROTOCOL_VERSION = "2024-11-05"

TOOLS = [
    {
        "name": "dispatch",
        "description": (
            "向本机 Gemini App 任务模式派发独立新任务（geminidock v2.0：单任务单新建会话，永不跨任务复用）。"
            "默认 background=true 并执行起飞握手（takeoff_wait_sec=20s），待拿到 conv_id（running）、进入并发排队（queued）或早停报错后立即返回，"
            "随后可调用 wait_done(task_id) 通过内核 kqueue 零轮询毫秒级等待完工。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "dir": {"type": "string", "description": "目标项目文件夹绝对路径"},
                "brief_text": {"type": "string", "description": "任务书正文内容"},
                "title": {
                    "type": "string",
                    "description": "可选：会话标题（自动格式化为 [项目短名] 任务摘要，≤30字，锁外异步改名 0ms 启动阻塞）",
                },
                "model": {
                    "type": "string",
                    "description": "可选：显式指定模型 Carbon / Neon / Helium / auto；未传按 task_type 或任务书特征智能路由",
                },
                "task_type": {
                    "type": "string",
                    "description": "可选：任务类型 code / engineering / multimodal (->Carbon) 或 analysis / research / review (->Neon)",
                },
                "timeout": {"type": "number", "description": "后台任务自身总超时（分钟），默认 15", "default": 15},
                "timeout_min": {
                    "type": "number",
                    "description": "可选：显式分钟单位后台总超时（优先于 timeout）",
                },
                "background": {
                    "type": "boolean",
                    "description": "是否起飞握手后异步后台返回（默认 true）",
                    "default": True,
                },
                "takeoff_wait_sec": {
                    "type": "number",
                    "description": "background=true 时等待起飞握手拿到 conv_id/queued 的最大秒数（默认 20）",
                    "default": 20,
                },
                "wait_seconds": {
                    "type": "number",
                    "description": "background=false 同步模式最多等待秒数（默认 145，上限 165）",
                    "default": 145,
                },
            },
            "required": ["dir", "brief_text"],
        },
    },
    {
        "name": "followup",
        "description": (
            "在同一任务所属的已有 Gemini App 会话内继续追问（强校验 task_id/conv_id 与 dir 归属，跨项目追问立即以 exit 22 拒绝）。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_id": {"type": "string", "description": "推荐：原任务 ID（与 conv_id 二选一）"},
                "conv_id": {"type": "string", "description": "原会话 ID（与 task_id 二选一）"},
                "dir": {"type": "string", "description": "目标项目文件夹绝对路径（必须与原任务一致）"},
                "text": {"type": "string", "description": "追问内容"},
                "model": {"type": "string", "description": "可选：模型档位 Carbon / Neon / Helium"},
                "timeout": {"type": "number", "description": "后台任务总超时（分钟），默认 15", "default": 15},
                "timeout_min": {"type": "number", "description": "可选：显式分钟单位总超时"},
                "background": {"type": "boolean", "description": "是否起飞握手后后台返回（默认 true）", "default": True},
                "takeoff_wait_sec": {"type": "number", "description": "起飞握手最大等待秒数（默认 20）", "default": 20},
                "wait_seconds": {"type": "number", "description": "同步等待上限秒数（默认 145，上限 165）", "default": 145},
            },
            "required": ["dir", "text"],
        },
    },
    {
        "name": "wait_done",
        "description": (
            "基于 macOS 原生 select.kqueue (EVFILT_VNODE + EVFILT_PROC) 零轮询阻塞等待指定 task_id 落盘 DONE 或进程结束，"
            "完工后毫秒级返回完整 result.md；超时不杀任务，平滑返回当前最新状态。"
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
            },
            "required": ["task_id"],
        },
    },
    {
        "name": "status",
        "description": (
            "查看任务状态（实时校验 pid_alive 杜绝假 running，支持按 dir 过滤防串读，自动化历史超 150 条附温和清理提醒）。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "task_id": {"type": "string", "description": "可选：查询指定 task_id（或 PID）的结构化状态与最新 result.md"},
                "dir": {"type": "string", "description": "可选：按项目目录过滤任务列表，防跨项目串读"},
                "all": {"type": "boolean", "description": "是否返回全部历史记录（未传 task_id 时生效）", "default": False},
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
            "按保留条数/天数清理 task_registry.json 登记的已完成自动化历史会话（默认 dry_run=true 仅预览），100% 保护用户手动对话。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "keep": {"type": "integer", "description": "保留最新 N 条已完成自动化会话（默认 50）", "default": 50},
                "older_than_days": {"type": "number", "description": "可选：仅清理早于 N 天的自动化会话"},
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


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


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
        data = json.loads(path.read_text(encoding="utf-8"))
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


def _check_result_done(result_path: Path) -> bool:
    if not result_path.is_file():
        return False
    try:
        lines = [ln.strip() for ln in result_path.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()]
    except OSError:
        return False
    return bool(lines and lines[-1].strip("`*_ \t\r") == "DONE")


def _load_registry_tasks() -> dict[str, dict]:
    reg = _read_json_safe(TASK_REGISTRY_FILE)
    tasks = reg.get("tasks")
    return tasks if isinstance(tasks, dict) else {}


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
        for path in sorted(tasks_dir.glob(f"{tid}*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
            data = _read_json_safe(path)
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


def _format_task_payload(meta: dict, *, include_result: bool = False, extra: dict | None = None) -> dict:
    pid = int(meta.get("pid") or 0)
    alive = _pid_alive(pid)
    raw_status = str(meta.get("state") or meta.get("status") or "unknown")
    if raw_status in ("queued", "dispatching", "running") and pid > 0 and not alive:
        raw_status = "exited"
    result_path = str(meta.get("result_path") or "")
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
        "pid": pid,
        "pid_alive": alive,
        "queue_position": int(meta.get("queue_position") or 0),
        "foreground_sec": meta.get("foreground_sec"),
        "elapsed_sec": meta.get("elapsed_sec"),
        "error": str(meta.get("error") or ""),
        "exit_code": meta.get("exit_code"),
        "result_path": result_path,
    }
    if include_result:
        payload["result"] = _read_text_safe(result_path)
    if extra:
        payload.update(extra)
    return payload


def _run_dispatch(
    project_dir: str,
    brief_text: str,
    timeout: float,
    *,
    title: str = "",
    model: str = "",
    task_type: str = "",
    conv_id: str = "",
    followup_task_id: str = "",
    background: bool = True,
    takeoff_wait_sec: float = DEFAULT_TAKEOFF_WAIT_SECONDS,
    wait_seconds: float = DEFAULT_WAIT_SECONDS,
) -> dict:
    briefs_dir = STATE_DIR / "mcp-briefs"
    logs_dir = STATE_DIR / "mcp-logs"
    briefs_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)
    _cleanup_old_files(briefs_dir)
    _cleanup_old_files(logs_dir)

    stamp = _next_stamp()
    brief_path = briefs_dir / f"brief-{stamp}.md"
    brief_path.write_text(brief_text, encoding="utf-8")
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
                # 起飞握手成功：已拿到独立 conv_id
                break
            if st == "queued" and bool(task_meta.get("queued_in_governor")):
                # 并发满 4 槽确认入队
                break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(0.05, remaining))

    if rc is None:
        threading.Thread(target=_reap_detached_proc, args=(proc, out_path), daemon=True).start()
        if not task_meta:
            task_meta = {"pid": proc.pid, "dir": project_dir, "state": "dispatching"}
        st = str(task_meta.get("state") or task_meta.get("status") or "running")
        if st == "queued":
            msg = f"并发槽位已满，任务已进入 FIFO 队列（位置 #{task_meta.get('queue_position', 1)}），请勿重派；可调用 wait_done(task_id) 零轮询等待。"
        else:
            msg = "任务已成功起飞并在后台执行，请勿重派；请调用 wait_done(task_id) 零轮询毫秒级等待完工。"
        payload = _format_task_payload(task_meta, include_result=False, extra={"log_path": str(log_path), "message": msg})
        return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}

    stdout_text = _read_text_safe(str(out_path)).strip()
    stderr_text = _read_text_safe(str(log_path)).strip()
    try:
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
    if result_path:
        task_meta["result_path"] = result_path
    payload = _format_task_payload(task_meta, include_result=True, extra={"log_path": str(log_path)})
    return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}


def _run_wait_done(task_id: str, wait_seconds: float = DEFAULT_WAIT_SECONDS) -> dict:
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

        while True:
            meta = _find_task_by_id(tid) or meta
            st = str(meta.get("state") or meta.get("status") or "")
            if st in ("done", "failed", "cancelled", "timeout", "exited"):
                break
            if result_path is not None and _check_result_done(result_path):
                # 等待调度进程极短收尾写入 task_registry.json（最多 0.5s）
                fin_dl = time.monotonic() + 0.5
                while time.monotonic() < fin_dl:
                    meta = _find_task_by_id(tid) or meta
                    if str(meta.get("state") or "") == "done":
                        break
                    time.sleep(0.02)
                if str(meta.get("state") or "") != "done":
                    meta["state"] = "done"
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
                    except OSError:
                        file_fd = None
                        file_ino = None

            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            # 若已挂载 kqueue 事件，阻塞等待事件；最多 0.5s 复核一次进程存活兜底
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
    payload = _format_task_payload(meta, include_result=True)
    return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}]}


def _run_status(show_all: bool = False, task_id: str = "", filter_dir: str = "") -> dict:
    tid = (task_id or "").strip()
    if tid:
        meta = _find_task_by_id(tid)
        if not meta:
            return {"isError": True, "content": [{"type": "text", "text": f"未找到任务记录：{tid}"}]}
        payload = _format_task_payload(meta, include_result=True)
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


def _run_prune_history(keep: int = 50, older_than_days: float | None = None, dry_run: bool = True) -> dict:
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
        args = params.get("arguments") or {}
        if name == "dispatch":
            res = _run_dispatch(
                args["dir"],
                args["brief_text"],
                _resolve_timeout_minutes(args),
                title=str(args.get("title") or ""),
                model=str(args.get("model") or ""),
                task_type=str(args.get("task_type") or ""),
                background=bool(args.get("background", True)),
                takeoff_wait_sec=float(args.get("takeoff_wait_sec", DEFAULT_TAKEOFF_WAIT_SECONDS)),
                wait_seconds=float(args.get("wait_seconds", DEFAULT_WAIT_SECONDS)),
            )
        elif name == "followup":
            ftid = str(args.get("task_id") or "").strip()
            cid = str(args.get("conv_id") or "").strip()
            if not ftid and not cid:
                res = {"isError": True, "content": [{"type": "text", "text": "followup 必须提供 task_id 或 conv_id"}]}
            else:
                res = _run_dispatch(
                    args["dir"],
                    args["text"],
                    _resolve_timeout_minutes(args),
                    model=str(args.get("model") or ""),
                    conv_id=cid,
                    followup_task_id=ftid,
                    background=bool(args.get("background", True)),
                    takeoff_wait_sec=float(args.get("takeoff_wait_sec", DEFAULT_TAKEOFF_WAIT_SECONDS)),
                    wait_seconds=float(args.get("wait_seconds", DEFAULT_WAIT_SECONDS)),
                )
        elif name == "wait_done":
            res = _run_wait_done(
                str(args.get("task_id") or ""),
                wait_seconds=float(args.get("wait_seconds", DEFAULT_WAIT_SECONDS)),
            )
        elif name == "status":
            res = _run_status(
                show_all=bool(args.get("all", False)),
                task_id=str(args.get("task_id") or ""),
                filter_dir=str(args.get("dir") or ""),
            )
        elif name == "cancel":
            res = _run_cancel(str(args.get("task_id") or ""))
        elif name == "prune_history":
            res = _run_prune_history(
                keep=int(args.get("keep", 50)),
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
    with concurrent.futures.ThreadPoolExecutor(max_workers=12, thread_name_prefix="mcp-worker") as pool:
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
                pool.submit(_dispatch_worker, req)
            else:
                _dispatch_worker(req)
    return 0


if __name__ == "__main__":
    sys.exit(main())
