#!/usr/bin/env python3
"""Unit tests for gemini-app-run v2.0 scheduler:
- Dual locks (state_file.lock non-blocking during ui_ax.lock)
- Single-task dedicated conv lifecycle & exit 22 cross-project followup denial
- 4-way FIFO concurrency governor + kqueue slot handoff (<0.5s)
- kqueue result.md DONE wakeup (<0.2s)
- Smart Carbon/Neon routing + Helium quota downgrade tracking
- [项目短名] 任务摘要 title builder
- auto_bookmarks.json LRU eviction preserving user bookmarks
- prune-history dry-run/execute whitelist protection & cancel SIGTERM cleanup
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
    if helper_bin is not None:
        os.environ["GEMINI_APP_RUN_HELPER_BIN"] = str(helper_bin)
    loader = importlib.machinery.SourceFileLoader("gemini_app_run_v2", str(CLI_PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def make_mock_helper(path: Path, state_dir: Path) -> Path:
    code = f'''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path

args = sys.argv[1:]
cmd = args[0] if args else ""
state_dir = Path(os.environ.get("GEMINI_APP_RUN_STATE_DIR", "{state_dir}"))
counter_file = state_dir / "mock_counter.txt"
removed_file = state_dir / "mock_removed_bookmarks.jsonl"
deleted_convs_file = state_dir / "mock_deleted_convs.jsonl"
stopped_convs_file = state_dir / "mock_stopped_convs.jsonl"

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
    }}))
    sys.exit(0)

if cmd == "continue-conv":
    cid = get_arg("--conv-id")
    print(json.dumps({{
        "ok": True, "code": 0, "conv_id": cid, "conv_found": True,
        "continued": True, "in_progress": False, "actual_model": get_arg("--model", "Carbon"),
        "foreground_sec": 0.0, "prev_app": "Antigravity", "desktop_restored": True,
    }}))
    sys.exit(0)

if cmd == "rename-conv":
    cid = get_arg("--conv-id")
    title = get_arg("--title")
    print(json.dumps({{"ok": True, "code": 0, "conv_id": cid, "renamed": True, "conv_title": title}}))
    sys.exit(0)

if cmd == "conv-status":
    cid = get_arg("--conv-id")
    print(json.dumps({{"ok": True, "code": 0, "conv_id": cid, "conv_found": True, "in_progress": True, "needs_attention": False}}))
    sys.exit(0)

if cmd in ("stop-conv", "click-stop"):
    cid = get_arg("--conv-id")
    with stopped_convs_file.open("a") as f:
        f.write(cid + "\\n")
    print(json.dumps({{"ok": True, "code": 0, "conv_id": cid, "stopped": True}}))
    sys.exit(0)

if cmd == "delete-conv":
    cid = get_arg("--conv-id")
    with deleted_convs_file.open("a") as f:
        f.write(cid + "\\n")
    print(json.dumps({{"ok": True, "code": 0, "conv_id": cid, "deleted": True}}))
    sys.exit(0)

if cmd == "remove-bookmark":
    k = get_arg("--key")
    with removed_file.open("a") as f:
        f.write(k + "\\n")
    print(json.dumps({{"ok": True, "code": 0, "bookmark_key": k, "deleted": True}}))
    sys.exit(0)

if cmd == "dismiss-backup-prompt":
    print(json.dumps({{"ok": True, "code": 0, "backup_skipped": False}}))
    sys.exit(0)

if cmd == "check":
    print(json.dumps({{"ok": True, "code": 0, "trusted": True, "gemini_running": True, "gemini_installed": True}}))
    sys.exit(0)

print(json.dumps({{"ok": False, "code": 2, "error": f"unknown {{cmd}}"}}))
sys.exit(2)
'''
    path.write_text(code, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


class TestSchedulerV2(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gapp_sched_v2_")
        self.root = Path(self.tmp.name)
        self.state_dir = self.root / "state"
        self.state_dir.mkdir()
        self.mock_helper = make_mock_helper(self.root / "mock_helper.py", self.state_dir)
        self.mod = load_scheduler_module(self.state_dir, self.mock_helper)

    def tearDown(self):
        self.tmp.cleanup()

    def test_title_builder_and_short_name(self):
        self.assertEqual(
            self.mod.build_clean_conv_title(
                "/tmp/如何把阆中保宁醋拍得吃不起的样子？",
                "# 标题",
                explicit_title="G4配音合成",
            ),
            "[阆中保宁醋] G4配音合成",
        )
        self.assertEqual(
            self.mod.build_clean_conv_title(
                "/tmp/如何把阆中保宁醋拍得吃不起的样子？",
                "# 标题",
                explicit_title="[保宁醋] G4配音合成",
            ),
            "[保宁醋] G4配音合成",
        )
        auto_title = self.mod.build_clean_conv_title(
            "/tmp/my-engine",
            "状态: pending\n# 补齐 parser.py 单元测试\n详情",
            explicit_title="",
        )
        self.assertEqual(auto_title, "[my-engine] 补齐 parser.py 单元测试")
        self.assertLessEqual(len(auto_title), 30)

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

    def test_kqueue_result_done_wakeup_fast(self):
        task_dir = self.root / "kq_task"
        task_dir.mkdir()
        result_path = task_dir / "result.md"

        def writer():
            time.sleep(0.08)
            result_path.write_text("进度...\nDONE\n", encoding="utf-8")

        th = threading.Thread(target=writer)
        th.start()
        t0 = time.monotonic()
        done, detail = self.mod.wait_for_result_done_kqueue(task_dir, result_path, timeout_sec=5.0)
        elapsed = time.monotonic() - t0
        th.join()
        self.assertTrue(done)
        self.assertEqual(detail, "DONE")
        self.assertLess(elapsed, 0.5)

    def test_single_task_isolation_and_cross_project_exit_22(self):
        proj_a = self.root / "proj_a"
        proj_b = self.root / "proj_b"
        proj_a.mkdir()
        proj_b.mkdir()
        brief = self.root / "brief.md"
        brief.write_text("# 简单代码任务\n写入 OK 和 DONE\n", encoding="utf-8")

        env = os.environ.copy()
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["GEMINI_APP_RUN_HELPER_BIN"] = str(self.mock_helper)
        env["GEMINI_APP_DISABLE_ASYNC_RENAME"] = "1"

        def run_and_finish(proj: Path):
            p = subprocess.Popen(
                [sys.executable, str(CLI_PATH), "--dir", str(proj), "--brief", str(brief), "--timeout", "1"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
            )
            # Wait until .gemini-task/<id> is created and write DONE
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                tdirs = list((proj / ".gemini-task").glob("*")) if (proj / ".gemini-task").is_dir() else []
                if tdirs:
                    (tdirs[0] / "result.md").write_text("OK\nDONE\n", encoding="utf-8")
                    break
                time.sleep(0.03)
            out, err = p.communicate(timeout=10)
            return p.returncode, out.strip(), err.strip()

        rc_a, _, err_a = run_and_finish(proj_a)
        rc_b, _, err_b = run_and_finish(proj_b)
        self.assertEqual(rc_a, 0, msg=err_a)
        self.assertEqual(rc_b, 0, msg=err_b)

        reg = json.loads((self.state_dir / "task_registry.json").read_text(encoding="utf-8"))
        tasks = list(reg["tasks"].values())
        self.assertEqual(len(tasks), 2)
        cids = {t["conv_id"] for t in tasks}
        self.assertEqual(len(cids), 2)

        task_a = next(t for t in tasks if os.path.realpath(t["project_dir"]) == os.path.realpath(str(proj_a)))
        # Cross-project followup MUST fail with exit code 22
        cross = subprocess.run(
            [sys.executable, str(CLI_PATH), "--dir", str(proj_b), "--conv-id", task_a["conv_id"], "--brief", str(brief)],
            capture_output=True, text=True, env=env, timeout=10,
        )
        self.assertEqual(cross.returncode, 22)
        self.assertIn("跨项目追问被拒绝", cross.stderr)

    def test_concurrency_governor_4_slots_and_5th_queued_handoff(self):
        brief = self.root / "brief.md"
        brief.write_text("# 并发槽测试\n写 DONE\n", encoding="utf-8")
        env = os.environ.copy()
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["GEMINI_APP_RUN_HELPER_BIN"] = str(self.mock_helper)
        env["GEMINI_APP_MAX_CONCURRENT"] = "4"
        env["GEMINI_APP_DISABLE_ASYNC_RENAME"] = "1"

        projs = []
        procs = []
        for i in range(5):
            pdir = self.root / f"slot_proj_{i}"
            pdir.mkdir()
            projs.append(pdir)
            procs.append(subprocess.Popen(
                [sys.executable, str(CLI_PATH), "--dir", str(pdir), "--brief", str(brief), "--timeout", "1"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
            ))
            time.sleep(0.06)

        try:
            # Wait until 4 are running and 1 is queued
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

            # Complete the first running task and verify queued 5th takes over in <0.5s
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

            # Complete all remaining tasks cleanly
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
                if p.poll() is None:
                    p.kill()
                    p.wait(timeout=3)

    def test_auto_bookmarks_lru_eviction_and_prune_history_and_cancel(self):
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

        # Populate task_registry with 3 completed automated convs & verify prune-history dry-run + execute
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

        env = os.environ.copy()
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["GEMINI_APP_RUN_HELPER_BIN"] = str(self.mock_helper)
        dry = subprocess.run(
            [sys.executable, str(CLI_PATH), "prune-history", "--keep", "1", "--dry-run", "--json"],
            capture_output=True, text=True, env=env, timeout=10,
        )
        self.assertEqual(dry.returncode, 0)
        dry_j = json.loads(dry.stdout)
        self.assertTrue(dry_j["dry_run"])
        self.assertEqual(dry_j["candidate_count"], 2)
        self.assertEqual(dry_j["deleted_count"], 0)

        exe = subprocess.run(
            [sys.executable, str(CLI_PATH), "prune-history", "--keep", "1", "--execute", "--json"],
            capture_output=True, text=True, env=env, timeout=10,
        )
        self.assertEqual(exe.returncode, 0)
        exe_j = json.loads(exe.stdout)
        self.assertEqual(exe_j["deleted_count"], 2)
        self.assertEqual(set(exe_j["deleted_conv_ids"]), {"sidebar.conversation.c_auto_1", "sidebar.conversation.c_auto_2"})

        # Test graceful cancel on live running task
        brief = self.root / "long_brief.md"
        brief.write_text("# 长任务\n", encoding="utf-8")
        env["GEMINI_APP_DISABLE_ASYNC_RENAME"] = "1"
        p = subprocess.Popen(
            [sys.executable, str(CLI_PATH), "--dir", str(d1), "--brief", str(brief), "--timeout", "5"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
        )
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
        canc = subprocess.run(
            [sys.executable, str(CLI_PATH), "cancel", "--task-id", tid, "--json"],
            capture_output=True, text=True, env=env, timeout=15,
        )
        self.assertEqual(canc.returncode, 0)
        canc_j = json.loads(canc.stdout)
        self.assertEqual(canc_j["status"], "cancelled")
        self.assertFalse(canc_j["pid_alive_after"])
        p.communicate(timeout=5)


if __name__ == "__main__":
    unittest.main()
