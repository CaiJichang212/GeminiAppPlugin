#!/usr/bin/env python3
"""Unit tests for gemini-app-run v2.1 scheduler:
- Dual locks (state_file.lock non-blocking during ui_ax.lock)
- Single-task dedicated conv lifecycle, --exclude-convs-file, inline rename, maybe_sent->14, exit 22 cross-project denial
- 4-way FIFO concurrency governor + kqueue slot handoff (<0.5s) + queue timeout exit 21
- kqueue result.md DONE wakeup (<0.2s) & edge-triggered TOCTOU fix
- sysctl sandbox zombie detection (SZOMB=5), initializing orphan dual-ledger reap, FIFO non-deadlock
- tool_allowed branch reachability, needs_attention timeout stop_verified, OUT_OF_QUOTA exit 20, duplicate exit 23, prepare-pool exit 2
- Generic short-name title builder, auto_bookmarks LRU eviction, prune-history pinned protection, exact cancel & _idle-housekeep
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parent.parent
CLI_PATH = REPO_DIR / "gemini-app-run"


def load_scheduler_module(state_dir: Path, helper_bin: Path | None = None):
    os.environ["GEMINI_APP_RUN_STATE_DIR"] = str(state_dir)
    os.environ["GEMINI_APP_DISABLE_IDLE_HOUSEKEEP"] = "1"
    if helper_bin is not None:
        os.environ["GEMINI_APP_RUN_HELPER_BIN"] = str(helper_bin)
    loader = importlib.machinery.SourceFileLoader("gemini_app_run_v21", str(CLI_PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def _close_popen(p: subprocess.Popen) -> None:
    if p.poll() is None:
        p.kill()
        try:
            p.wait(timeout=3)
        except Exception:
            pass
    for stream in (p.stdin, p.stdout, p.stderr):
        if stream is not None:
            try:
                stream.close()
            except Exception:
                pass


def make_mock_helper(path: Path, state_dir: Path) -> Path:
    code = f'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
cmd = args[0] if args else ""
state_dir = Path(os.environ.get("GEMINI_APP_RUN_STATE_DIR", "{state_dir}"))
counter_file = state_dir / "mock_counter.txt"
removed_file = state_dir / "mock_removed_bookmarks.jsonl"
deleted_convs_file = state_dir / "mock_deleted_convs.jsonl"
stopped_convs_file = state_dir / "mock_stopped_convs.jsonl"
dispatch_log_file = state_dir / "mock_dispatch_args.jsonl"
hide_log_file = state_dir / "mock_hide_idle.jsonl"

def get_arg(flag, default=""):
    if flag in args:
        i = args.index(flag)
        if i + 1 < len(args):
            return args[i + 1]
    return default

def next_num():
    n = 0
    if counter_file.exists():
        try: n = int(counter_file.read_text().strip())
        except Exception: n = 0
    n += 1
    counter_file.write_text(str(n))
    return n

if cmd in ("create-and-dispatch", "dispatch"):
    excl_path = get_arg("--exclude-convs-file")
    excl_convs = []
    if excl_path and Path(excl_path).is_file():
        try:
            excl_convs = json.loads(Path(excl_path).read_text(encoding="utf-8"))
        except Exception:
            excl_convs = []
    inline_title = get_arg("--inline-title")
    with dispatch_log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({{
            "inline_title": inline_title,
            "keep_corner_active": "--keep-corner-active" in args,
            "excluded": excl_convs,
        }}, ensure_ascii=False) + "\\n")

    if os.environ.get("MOCK_MAYBE_SENT") == "1":
        print(json.dumps({{
            "ok": False,
            "code": 14,
            "maybe_sent": True,
            "error": "模拟 maybe_sent 未捕获 newCid",
        }}, ensure_ascii=False))
        sys.exit(14)

    idx = next_num()
    cid = f"sidebar.conversation.c_mock_{{idx:04d}}"
    proj = get_arg("--dir")
    req_model = get_arg("--model", "Carbon")
    downgraded = os.environ.get("MOCK_QUOTA_LOCKED") == "1"
    actual = "Helium" if downgraded else req_model
    bm_key = f"MOCK-UUID-{{idx:04d}}"
    print(json.dumps({{
        "ok": True,
        "code": 0,
        "conv_id": cid,
        "folder_mode": "exact",
        "mount_dir": proj,
        "target_dir": proj,
        "requested_model": req_model,
        "actual_model": actual,
        "model_tier": actual,
        "model_readable": True,
        "model_downgraded": downgraded,
        "downgrade_reason": "quota_locked" if downgraded else "",
        "quota_reset_hint": "16:07" if downgraded else "",
        "bookmark_injected": True,
        "bookmark_key": bm_key,
        "active_user_alias": "user1",
        "foreground_sec": 0.0,
        "prev_app": "Antigravity",
        "desktop_restored": True,
        "dispatch_mode": "new_dedicated",
        "renamed": bool(inline_title),
        "conv_title": inline_title,
        "inline_rename_ms": 120.5,
    }}, ensure_ascii=False))
    sys.exit(0)

if cmd == "continue-conv":
    cid = get_arg("--conv-id")
    print(json.dumps({{
        "ok": True, "code": 0, "conv_id": cid, "conv_found": True,
        "continued": True, "in_progress": False, "actual_model": get_arg("--model", "Carbon"),
        "foreground_sec": 0.0, "prev_app": "Antigravity", "desktop_restored": True,
    }}, ensure_ascii=False))
    sys.exit(0)

if cmd == "rename-conv":
    cid = get_arg("--conv-id")
    title = get_arg("--title")
    print(json.dumps({{"ok": True, "code": 0, "conv_id": cid, "renamed": True, "conv_title": title}}, ensure_ascii=False))
    sys.exit(0)

if cmd == "conv-status":
    cid = get_arg("--conv-id")
    mode = os.environ.get("MOCK_CONV_STATUS_MODE", "running")
    if mode == "tool_allowed":
        print(json.dumps({{
            "ok": True, "code": 0, "conv_id": cid, "conv_found": True,
            "in_progress": True, "needs_attention": True,
            "tool_allowed": "在此对话中允许",
            "batch_allowed": {{cid: "在此对话中允许"}},
            "sidebar_scrolled": False,
        }}, ensure_ascii=False))
        sys.exit(0)
    if mode == "stuck_needs_attention":
        print(json.dumps({{
            "ok": True, "code": 0, "conv_id": cid, "conv_found": True,
            "in_progress": False, "needs_attention": True,
            "sidebar_scrolled": False,
        }}, ensure_ascii=False))
        sys.exit(0)
    if mode == "stopped":
        print(json.dumps({{
            "ok": True, "code": 0, "conv_id": cid, "conv_found": True,
            "in_progress": False, "needs_attention": False,
            "sidebar_scrolled": False,
        }}, ensure_ascii=False))
        sys.exit(0)
    print(json.dumps({{
        "ok": True, "code": 0, "conv_id": cid, "conv_found": True,
        "in_progress": True, "needs_attention": False, "sidebar_scrolled": False,
    }}, ensure_ascii=False))
    sys.exit(0)

if cmd in ("stop-conv", "click-stop"):
    cid = get_arg("--conv-id")
    with stopped_convs_file.open("a", encoding="utf-8") as f:
        f.write(cid + "\\n")
    print(json.dumps({{"ok": True, "code": 0, "conv_id": cid, "stopped": True}}, ensure_ascii=False))
    sys.exit(0)

if cmd == "delete-conv":
    cid = get_arg("--conv-id")
    pinned_set = set(x for x in os.environ.get("MOCK_PINNED_CONVS", "").split(",") if x)
    missing_set = set(x for x in os.environ.get("MOCK_MISSING_CONVS", "").split(",") if x)
    if cid in pinned_set:
        print(json.dumps({{
            "ok": False, "code": 18, "conv_id": cid, "deleted": False,
            "protected_pinned": True, "error": "置顶保护拒绝删除",
        }}, ensure_ascii=False))
        sys.exit(18)
    if cid in missing_set:
        print(json.dumps({{
            "ok": True, "code": 0, "conv_id": cid, "conv_found": False, "deleted": False,
        }}, ensure_ascii=False))
        sys.exit(0)
    with deleted_convs_file.open("a", encoding="utf-8") as f:
        f.write(cid + "\\n")
    print(json.dumps({{"ok": True, "code": 0, "conv_id": cid, "conv_found": True, "deleted": True}}, ensure_ascii=False))
    sys.exit(0)

if cmd == "hide-if-idle":
    with hide_log_file.open("a", encoding="utf-8") as f:
        f.write("hidden\\n")
    print(json.dumps({{"ok": True, "code": 0, "gemini_running": True, "window_restored": True, "restore_steps": ["restore_frame", "hide_gemini"]}}, ensure_ascii=False))
    sys.exit(0)

if cmd == "remove-bookmark":
    k = get_arg("--key")
    with removed_file.open("a", encoding="utf-8") as f:
        f.write(k + "\\n")
    print(json.dumps({{"ok": True, "code": 0, "bookmark_key": k, "deleted": True}}, ensure_ascii=False))
    sys.exit(0)

if cmd == "dismiss-backup-prompt":
    print(json.dumps({{"ok": True, "code": 0, "backup_skipped": False}}, ensure_ascii=False))
    sys.exit(0)

if cmd == "check":
    print(json.dumps({{"ok": True, "code": 0, "trusted": True, "gemini_running": True, "gemini_installed": True, "active_user_alias": "user1"}}, ensure_ascii=False))
    sys.exit(0)

print(json.dumps({{"ok": False, "code": 2, "error": f"unknown {{cmd}}"}}, ensure_ascii=False))
sys.exit(2)
'''
    path.write_text(code, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


class TestSchedulerV2(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gapp_sched_v21_")
        self.root = Path(self.tmp.name)
        self.state_dir = self.root / "state"
        self.state_dir.mkdir()
        self.mock_helper = make_mock_helper(self.root / "mock_helper.py", self.state_dir)
        self.mod = load_scheduler_module(self.state_dir, self.mock_helper)

    def tearDown(self):
        self.tmp.cleanup()

    def _base_env(self) -> dict[str, str]:
        env = os.environ.copy()
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["GEMINI_APP_RUN_HELPER_BIN"] = str(self.mock_helper)
        env["GEMINI_APP_DISABLE_IDLE_HOUSEKEEP"] = "1"
        return env

    def test_title_builder_and_generic_short_name(self):
        self.assertEqual(
            self.mod.build_clean_conv_title(
                "/tmp/gemini-app-plugin-v21",
                "# 标题",
                explicit_title="核心单测补齐",
            ),
            "[gemini-app] 核心单测补齐",
        )
        self.assertEqual(
            self.mod.build_clean_conv_title(
                "/tmp/my-service？",
                "# 标题",
                explicit_title="[自定义前缀] 性能回归",
            ),
            "[自定义前缀] 性能回归",
        )
        auto_title = self.mod.build_clean_conv_title(
            "/tmp/my-engine",
            "状态: pending\n# 补齐 parser.py 单元测试\n详情",
            explicit_title="",
        )
        self.assertEqual(auto_title, "[my-engine] 补齐 parser.py 单元测试")
        self.assertLessEqual(len(auto_title), 30)

        # Prompt first line includes 【[项目短名] 任务摘要】 and anti-overcompliance contract
        prompt = self.mod.build_prompt(self.root / "my-engine", str(self.root / "my-engine"), "t1", conv_title=auto_title)
        self.assertTrue(prompt.splitlines()[0] == f"【{auto_title}】")
        self.assertIn("不擅自加码", prompt)

    def test_model_router_priority(self):
        self.assertEqual(self.mod.resolve_target_model(explicit_model="neon", task_type="code", brief_text="写代码"), "Neon")
        self.assertEqual(self.mod.resolve_target_model(explicit_model="auto", task_type="analysis", brief_text="写代码"), "Neon")
        self.assertEqual(self.mod.resolve_target_model(explicit_model="", task_type="code", brief_text="竞品调研分析"), "Carbon")
        self.assertEqual(self.mod.resolve_target_model(explicit_model="", task_type="", brief_text="# 竞品与财报深度分析综述"), "Neon")
        self.assertEqual(self.mod.resolve_target_model(explicit_model="", task_type="", brief_text="# 深度分析并用 python 写测试脚本"), "Carbon")
        self.assertEqual(self.mod.resolve_target_model(explicit_model="", task_type="", brief_text="随便做点工程"), "Carbon")

    def test_dual_locks_state_lock_not_blocked_by_ui_ax_lock(self):
        with self.mod.ui_ax_lock("hold-test", self.mod.PRIORITY_NORMAL):
            t0 = time.monotonic()
            with self.mod.state_lock():
                pass
            elapsed = time.monotonic() - t0
            self.assertLess(elapsed, 0.05)

    def test_kqueue_result_done_wakeup_fast_and_no_toctou(self):
        task_dir = self.root / "kq_task"
        task_dir.mkdir()
        result_path = task_dir / "result.md"

        def writer():
            time.sleep(0.05)
            # Trigger O_CREAT empty first, then write DONE rapidly to exercise TOCTOU recheck
            with result_path.open("w", encoding="utf-8") as fh:
                fh.flush()
                time.sleep(0.02)
                fh.write("进度...\nDONE\n")

        th = threading.Thread(target=writer)
        th.start()
        t0 = time.monotonic()
        done, detail = self.mod.wait_for_result_done_kqueue(task_dir, result_path, timeout_sec=5.0)
        elapsed = time.monotonic() - t0
        th.join()
        self.assertTrue(done)
        self.assertEqual(detail, "DONE")
        self.assertLess(elapsed, 0.5)

    def test_sysctl_zombie_detection_dual_ledger_reap_and_fifo_non_deadlock(self):
        # Create a real kernel zombie child process (SZOMB=5) without reaping it yet
        zombie_proc = subprocess.Popen([sys.executable, "-c", "pass"])
        try:
            time.sleep(0.15)
            self.assertFalse(self.mod.pid_alive(zombie_proc.pid))
            self.assertFalse(self.mod.pid_alive_non_zombie(zombie_proc.pid))

            # Seed zombie as FIFO queue head + an "initializing" orphan, with per-task state files
            self.mod.ensure_state_dirs()
            z_tid = "20261223-100000"
            z_sf = self.mod.TASKS_DIR / f"{z_tid}-{zombie_proc.pid}.json"
            init_tid = "20261223-100001"
            init_sf = self.mod.TASKS_DIR / f"{init_tid}-999998.json"
            sibling_sf = self.mod.TASKS_DIR / f"{z_tid}-01-999997.json"

            self.mod.atomic_write_json(z_sf, {"task_id": z_tid, "state": "queued", "pid": zombie_proc.pid})
            self.mod.atomic_write_json(init_sf, {"task_id": init_tid, "state": "initializing", "pid": 999998})
            self.mod.atomic_write_json(sibling_sf, {"task_id": f"{z_tid}-01", "state": "running", "pid": os.getpid()})

            with self.mod.state_lock():
                reg = self.mod.load_task_registry_unlocked()
                reg["tasks"][z_tid] = {
                    "task_id": z_tid,
                    "state": "queued",
                    "queued_in_governor": True,
                    "queued_at": 1.0,
                    "pid": zombie_proc.pid,
                }
                reg["tasks"][init_tid] = {
                    "task_id": init_tid,
                    "state": "initializing",
                    "pid": 999998,
                }
                self.mod.save_task_registry_unlocked(reg)

            # Live task acquiring slot must reap zombie head immediately without deadlocking
            live_tid = "20261223-100002"
            live_sf = self.mod.TASKS_DIR / f"{live_tid}-{os.getpid()}.json"
            t0 = time.monotonic()
            acquired = self.mod.acquire_concurrency_slot(live_tid, os.getpid(), time.time(), live_sf, timeout_sec=2.0)
            elapsed = time.monotonic() - t0
            self.assertTrue(acquired)
            self.assertLess(elapsed, 0.3)

            # Verify dual-ledger writeback and sibling preservation
            reg_after = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
            self.assertEqual(reg_after["tasks"][z_tid]["state"], "exited")
            self.assertEqual(reg_after["tasks"][init_tid]["state"], "exited")
            self.assertEqual(json.loads(z_sf.read_text(encoding="utf-8"))["state"], "exited")
            self.assertEqual(json.loads(init_sf.read_text(encoding="utf-8"))["state"], "exited")
            self.assertEqual(json.loads(sibling_sf.read_text(encoding="utf-8"))["state"], "running")
        finally:
            zombie_proc.wait(timeout=3)

    def test_single_task_isolation_inline_rename_exclude_convs_and_exit_22(self):
        proj_a = self.root / "proj_a"
        proj_b = self.root / "proj_b"
        proj_a.mkdir()
        proj_b.mkdir()
        brief = self.root / "brief.md"
        brief.write_text("# 简单代码任务\n写入 OK 和 DONE\n", encoding="utf-8")
        env = self._base_env()

        def run_and_finish(proj: Path):
            p = subprocess.Popen(
                [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief), "--timeout", "1"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
            )
            try:
                deadline = time.monotonic() + 5.0
                while time.monotonic() < deadline:
                    tdirs = list((proj / ".gemini-task").glob("*")) if (proj / ".gemini-task").is_dir() else []
                    if tdirs:
                        (tdirs[0] / "result.md").write_text("OK\nDONE\n", encoding="utf-8")
                        break
                    time.sleep(0.03)
                out, err = p.communicate(timeout=10)
                return p.returncode, out.strip(), err.strip()
            finally:
                _close_popen(p)

        rc_a, _, err_a = run_and_finish(proj_a)
        rc_b, _, err_b = run_and_finish(proj_b)
        self.assertEqual(rc_a, 0, msg=err_a)
        self.assertEqual(rc_b, 0, msg=err_b)

        # Verify second dispatch received first conv_id in --exclude-convs-file and passed --inline-title & --keep-corner-active
        dlogs = [json.loads(ln) for ln in (self.state_dir / "mock_dispatch_args.jsonl").read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertEqual(len(dlogs), 2)
        self.assertTrue(dlogs[0]["keep_corner_active"])
        self.assertTrue(dlogs[0]["inline_title"].startswith("[proj_a]"))
        self.assertIn("sidebar.conversation.c_mock_0001", dlogs[1]["excluded"])

        reg = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
        tasks = list(reg["tasks"].values())
        self.assertEqual(len(tasks), 2)
        self.assertEqual(tasks[0]["rename_status"], "done")

        task_a = next(t for t in tasks if os.path.realpath(t["project_dir"]) == os.path.realpath(str(proj_a)))
        cross = subprocess.run(
            [sys.executable, str(CLI_PATH), "--dir", str(proj_b), "--conv-id", task_a["conv_id"], "--brief", str(brief)],
            capture_output=True, text=True, env=env, timeout=10,
        )
        self.assertEqual(cross.returncode, 22)
        self.assertIn("跨项目追问被拒绝", cross.stderr)

    def test_exit_codes_2_14_17_20_21_23_and_tool_allowed_branch(self):
        proj = self.root / "ec_proj"
        proj.mkdir()
        brief = self.root / "brief_ec.md"
        brief.write_text("# 退出码测试\n", encoding="utf-8")
        env = self._base_env()

        # 1. Deprecated prepare-pool returns exit 2
        dep = subprocess.run([sys.executable, str(CLI_PATH), "prepare-pool", "--json"], capture_output=True, text=True, env=env, timeout=10)
        self.assertEqual(dep.returncode, 2)
        self.assertFalse(json.loads(dep.stdout)["ok"])

        # 2. maybe_sent -> exit 14
        env_ms = dict(env, MOCK_MAYBE_SENT="1")
        ms = subprocess.run(
            [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief), "--timeout", "1"],
            capture_output=True, text=True, env=env_ms, timeout=10,
        )
        self.assertEqual(ms.returncode, 14)

        # 3. tool_allowed branch reachable (NOT dead code!) -> completes DONE instead of exit 17
        env_allow = dict(
            env,
            MOCK_CONV_STATUS_MODE="tool_allowed",
            GEMINI_APP_RUN_CONTINUE_CHECK_SEC="0.2",
            GEMINI_APP_RUN_NEEDS_ATTENTION_SEC="0.3",
        )
        brief_allow = self.root / "brief_allow.md"
        brief_allow.write_text("# 自动放行测试\n", encoding="utf-8")
        p_allow = subprocess.Popen(
            [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief_allow), "--timeout", "1"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env_allow,
        )
        try:
            # Wait >0.45s (> needs_attention_fail_sec=0.3s) to prove tool_allowed cleared needs_attention_since!
            time.sleep(0.55)
            self.assertIsNone(p_allow.poll(), "Task should NOT have failed with exit 17 when tool_allowed is set")
            reg_mid = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
            t_allow = next(t for t in reg_mid["tasks"].values() if t.get("pid") == p_allow.pid)
            self.assertGreaterEqual(int(t_allow.get("tool_allowed_count") or 0), 1)
            self.assertEqual(t_allow.get("last_tool_allowed"), "在此对话中允许")

            # Duplicate active guard -> exit 23 without --force
            dup = subprocess.run(
                [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief_allow), "--timeout", "1"],
                capture_output=True, text=True, env=env, timeout=10,
            )
            self.assertEqual(dup.returncode, 23)

            # Queue timeout -> exit 21 when max_concurrent=1 and slot busy
            brief_q = self.root / "brief_queue.md"
            brief_q.write_text("# 排队超时测试\n", encoding="utf-8")
            env_qt = dict(env, GEMINI_APP_MAX_CONCURRENT="1", GEMINI_APP_RUN_QUEUE_TIMEOUT_SEC="0.35")
            qt = subprocess.run(
                [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief_q), "--timeout", "1"],
                capture_output=True, text=True, env=env_qt, timeout=10,
            )
            self.assertEqual(qt.returncode, 21)

            # Finish allowed task cleanly
            Path(t_allow["result_path"]).write_text("ALLOWED_OK\nDONE\n", encoding="utf-8")
            p_allow.communicate(timeout=10)
            self.assertEqual(p_allow.returncode, 0)
        finally:
            _close_popen(p_allow)

        # 4. Stuck needs_attention -> exit 17 AND persists stop_verified=True
        env_stuck = dict(
            env,
            MOCK_CONV_STATUS_MODE="stuck_needs_attention",
            GEMINI_APP_RUN_CONTINUE_CHECK_SEC="0.2",
            GEMINI_APP_RUN_NEEDS_ATTENTION_SEC="0.25",
        )
        brief_stuck = self.root / "brief_stuck.md"
        brief_stuck.write_text("# 确认超时测试\n", encoding="utf-8")
        st_proc = subprocess.run(
            [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief_stuck), "--timeout", "1"],
            capture_output=True, text=True, env=env_stuck, timeout=10,
        )
        self.assertEqual(st_proc.returncode, 17)
        reg_st = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
        t_st = next(t for t in reg_st["tasks"].values() if t.get("exit_code") == 17)
        self.assertTrue(t_st.get("stop_verified"))

        # 5. OUT_OF_QUOTA early stop -> exit 20
        env_q20 = dict(env, MOCK_CONV_STATUS_MODE="stopped", GEMINI_APP_RUN_CONTINUE_CHECK_SEC="0.2")
        brief_q20 = self.root / "brief_q20.md"
        brief_q20.write_text("# 配额耗尽测试\n", encoding="utf-8")
        p_q20 = subprocess.Popen(
            [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief_q20), "--timeout", "1"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env_q20,
        )
        try:
            dl = time.monotonic() + 3.0
            while time.monotonic() < dl:
                reg_q = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
                t_q = next((t for t in reg_q["tasks"].values() if t.get("pid") == p_q20.pid and t.get("result_path")), None)
                if t_q:
                    Path(t_q["result_path"]).write_text("PIVOT_REASON_AUREUS_IMAGE_GENERATION_OUT_OF_QUOTA\n", encoding="utf-8")
                    break
                time.sleep(0.02)
            p_q20.communicate(timeout=10)
            self.assertEqual(p_q20.returncode, 20)
        finally:
            _close_popen(p_q20)

    def test_concurrency_governor_4_slots_and_5th_queued_handoff(self):
        env = self._base_env()
        env["GEMINI_APP_MAX_CONCURRENT"] = "4"

        projs = []
        procs = []
        for i in range(5):
            pdir = self.root / f"slot_proj_{i}"
            pdir.mkdir()
            brief_i = self.root / f"brief_slot_{i}.md"
            brief_i.write_text(f"# 并发槽测试 {i}\n写 DONE\n", encoding="utf-8")
            projs.append(pdir)
            procs.append(subprocess.Popen(
                [sys.executable, str(CLI_PATH), "--dir", str(pdir), "--brief", str(brief_i), "--timeout", "1"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
            ))
            time.sleep(0.06)

        try:
            deadline = time.monotonic() + 8.0
            saw_4_and_1 = False
            while time.monotonic() < deadline:
                if (self.state_dir / "task_registry.json").is_file():
                    reg = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
                    vals = list(reg["tasks"].values())
                    running_n = sum(1 for t in vals if t.get("state") == "running")
                    queued_n = sum(1 for t in vals if t.get("state") == "queued" and t.get("queued_in_governor"))
                    if running_n == 4 and queued_n == 1:
                        saw_4_and_1 = True
                        break
                time.sleep(0.05)
            self.assertTrue(saw_4_and_1, "Expected 4 running and 1 queued task")

            reg = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
            running_task = next(t for t in reg["tasks"].values() if t.get("state") == "running")
            queued_task = next(t for t in reg["tasks"].values() if t.get("state") == "queued")
            t_release = time.monotonic()
            Path(running_task["result_path"]).write_text("DONE\n", encoding="utf-8")

            handoff_sec = None
            dl2 = time.monotonic() + 3.0
            while time.monotonic() < dl2:
                reg2 = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
                q_now = reg2["tasks"][queued_task["task_id"]]
                if q_now.get("state") in ("dispatching", "running"):
                    handoff_sec = time.monotonic() - t_release
                    break
                time.sleep(0.02)

            self.assertIsNotNone(handoff_sec)
            self.assertLess(handoff_sec, 0.5)

            reg3 = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
            for t in reg3["tasks"].values():
                rp = Path(t["result_path"])
                if not rp.exists():
                    rp.write_text("DONE\n", encoding="utf-8")
            for p in procs:
                p.communicate(timeout=10)
                self.assertEqual(p.returncode, 0)
        finally:
            for p in procs:
                _close_popen(p)

    def test_auto_bookmarks_prune_pinned_exact_cancel_and_idle_housekeep(self):
        os.environ["GEMINI_APP_MAX_AUTO_BOOKMARKS"] = "2"
        d1, d2, d3 = self.root / "bm1", self.root / "bm2", self.root / "bm3"
        for d in (d1, d2, d3):
            d.mkdir()
        self.mod.register_and_prune_auto_bookmarks(project_dir=str(d1), bookmark_injected=True, bookmark_key="KEY-1", user_alias="user1")
        time.sleep(0.02)
        self.mod.register_and_prune_auto_bookmarks(project_dir=str(d2), bookmark_injected=True, bookmark_key="KEY-2", user_alias="user1")
        time.sleep(0.02)
        evicted = self.mod.register_and_prune_auto_bookmarks(project_dir=str(d3), bookmark_injected=True, bookmark_key="KEY-3", user_alias="user1")
        self.assertEqual(evicted, ["KEY-1"])
        bm_data = json.loads((self.state_dir / "auto_bookmarks.json").read_text(encoding="utf-8"))
        self.assertEqual(set(bm_data["entries"].keys()), {"KEY-2", "KEY-3"})

        # Populate task_registry with 3 completed automated convs (c_auto_1 is pinned!)
        with self.mod.state_lock():
            reg = self.mod.load_task_registry_unlocked()
            for i in range(1, 4):
                reg["tasks"][f"t{i}"] = {
                    "task_id": f"t{i}",
                    "conv_id": f"sidebar.conversation.c_auto_{i}",
                    "conv_title": f"[p] task {i}",
                    "project_dir": str(d1),
                    "state": "done",
                    "pid": 999999,
                    "started_ts": 1000.0 + i * 10,
                }
            self.mod.save_task_registry_unlocked(reg)

        env = self._base_env()
        env["MOCK_PINNED_CONVS"] = "sidebar.conversation.c_auto_1"
        dry = subprocess.run(
            [sys.executable, str(CLI_PATH), "prune-history", "--keep", "1", "--dry-run", "--json"],
            capture_output=True, text=True, env=env, timeout=10,
        )
        self.assertEqual(dry.returncode, 0)
        dry_j = json.loads(dry.stdout)
        self.assertTrue(dry_j["dry_run"])
        self.assertEqual(dry_j["candidate_count"], 2)

        # Synchronous _idle-housekeep skips pinned c_auto_1, deletes c_auto_2, and runs hide-if-idle
        hk = subprocess.run(
            [sys.executable, str(CLI_PATH), "_idle-housekeep", "--delay-sec", "0.05", "--keep", "1"],
            capture_output=True, text=True, env=env, timeout=10,
        )
        self.assertEqual(hk.returncode, 0, msg=hk.stderr)
        deleted_lines = (self.state_dir / "mock_deleted_convs.jsonl").read_text(encoding="utf-8").splitlines()
        self.assertEqual(deleted_lines, ["sidebar.conversation.c_auto_2"])
        self.assertTrue((self.state_dir / "mock_hide_idle.jsonl").is_file())
        reg_hk = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
        self.assertTrue(reg_hk["tasks"]["t1"].get("pinned_protected"))
        self.assertTrue(reg_hk["tasks"]["t2"].get("pruned"))

        # Test graceful cancel on live running task (without waiting on zombie & without touching -01 sibling!)
        brief = self.root / "long_brief.md"
        brief.write_text("# 长任务\n", encoding="utf-8")
        p = subprocess.Popen(
            [sys.executable, str(CLI_PATH), "--dir", str(d1), "--brief", str(brief), "--timeout", "5"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
        )
        try:
            tid = ""
            dl = time.monotonic() + 5.0
            while time.monotonic() < dl:
                reg = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
                for t in reg["tasks"].values():
                    if t.get("pid") == p.pid and t.get("state") == "running":
                        tid = t["task_id"]
                        break
                if tid:
                    break
                time.sleep(0.05)
            self.assertTrue(tid)

            # Create same-prefix sibling -01 task file; cancel MUST NOT touch it!
            sib_path = self.state_dir / "tasks" / f"{tid}-01-88888.json"
            sib_path.write_text(json.dumps({"task_id": f"{tid}-01", "state": "running"}), encoding="utf-8")

            t_c0 = time.monotonic()
            canc = subprocess.run(
                [sys.executable, str(CLI_PATH), "cancel", "--task-id", tid, "--json"],
                capture_output=True, text=True, env=env, timeout=15,
            )
            canc_elapsed = time.monotonic() - t_c0
            self.assertEqual(canc.returncode, 0)
            canc_j = json.loads(canc.stdout)
            self.assertEqual(canc_j["status"], "cancelled")
            self.assertFalse(canc_j["pid_alive_after"])
            self.assertLess(canc_elapsed, 3.0)
            self.assertEqual(json.loads(sib_path.read_text(encoding="utf-8"))["state"], "running")
            p.communicate(timeout=5)
        finally:
            _close_popen(p)

    def test_idle_housekeep_hide_first_and_stale_not_found_convergence(self) -> None:
        d1 = self.root / "proj_hk_stale"
        d1.mkdir()
        with self.mod.state_lock():
            reg = self.mod.load_task_registry_unlocked()
            reg["tasks"]["t_gone"] = {
                "task_id": "t_gone",
                "project_dir": str(d1),
                "conv_id": "sidebar.conversation.c_already_gone",
                "state": "done",
                "pid": 999999,
                "started_ts": 500.0,
            }
            reg["tasks"]["t_keep"] = {
                "task_id": "t_keep",
                "project_dir": str(d1),
                "conv_id": "sidebar.conversation.c_keep_latest",
                "state": "done",
                "pid": 999999,
                "started_ts": 900.0,
            }
            self.mod.save_task_registry_unlocked(reg)

        env = self._base_env()
        env["MOCK_MISSING_CONVS"] = "sidebar.conversation.c_already_gone"
        hk = subprocess.run(
            [sys.executable, str(CLI_PATH), "_idle-housekeep", "--delay-sec", "0.05", "--keep", "1"],
            capture_output=True, text=True, env=env, timeout=10,
        )
        self.assertEqual(hk.returncode, 0, msg=hk.stderr)
        st = json.loads((self.state_dir / "idle_housekeep_status.json").read_text(encoding="utf-8"))
        self.assertTrue(st["hide_ok"])
        self.assertEqual(st["deleted_count"], 0)
        self.assertEqual(st["stale_pruned_count"], 1)
        reg_after = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
        self.assertTrue(reg_after["tasks"]["t_gone"].get("pruned"))
        self.assertEqual(reg_after["tasks"]["t_gone"].get("pruned_reason"), "already_gone")
        # Verify hide-if-idle was called BEFORE idle-prune in lock_hold.jsonl
        actions = [
            json.loads(ln)["action"]
            for ln in (self.state_dir / "lock_hold.jsonl").read_text(encoding="utf-8").splitlines()
            if ln.strip()
        ]
        self.assertIn("hide-if-idle", actions)
        self.assertIn("idle-prune", actions)
        self.assertLess(actions.index("hide-if-idle"), actions.index("idle-prune"))


if __name__ == "__main__":
    unittest.main()
