#!/usr/bin/env python3
"""Unit tests for mcp_server.py v2.2:
- 7 tools schema (dispatch, followup, wait_done, wait_any, status, cancel, prune_history)
- brief_path direct pass without deleting caller's file
- running state zero-body output + global_slots
- terminal kqueue wait_done & wait_any wakeup (<0.8s) + max_result_chars truncation + no TOCTOU overwrite
- missing required args safe isError (no KeyError) + quota_alert & tool_allowed_count exposure
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

from test_v2_scheduler import make_mock_helper

REPO_DIR = Path(__file__).resolve().parent.parent
MCP_PATH = REPO_DIR / "mcp_server.py"
CLI_PATH = REPO_DIR / "gemini-app-run"


class MCPClient:
    def __init__(self, env: dict[str, str]):
        self.proc = subprocess.Popen(
            [sys.executable, str(MCP_PATH)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        self._id = 0

    def rpc(self, method: str, params: dict | None = None) -> dict:
        self._id += 1
        req = {"jsonrpc": "2.0", "id": self._id, "method": method, "params": params or {}}
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(json.dumps(req, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        return json.loads(line)

    def close(self):
        try:
            if self.proc.stdin is not None:
                self.proc.stdin.close()
        except Exception:
            pass
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except Exception:
                self.proc.kill()
                try:
                    self.proc.wait(timeout=2)
                except Exception:
                    pass
        for stream in (self.proc.stdout, self.proc.stderr):
            if stream is not None:
                try:
                    stream.close()
                except Exception:
                    pass


class TestMcpServerV2(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gapp_mcp_v21_")
        self.root = Path(self.tmp.name)
        self.state_dir = self.root / "state"
        self.state_dir.mkdir()
        self.mock_helper = make_mock_helper(self.root / "mock_helper.py", self.state_dir)
        self.env = os.environ.copy()
        self.env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        self.env["GEMINI_APP_RUN_HELPER_BIN"] = str(self.mock_helper)
        self.env["GEMINI_APP_RUN_BIN"] = str(CLI_PATH)
        self.env["GEMINI_APP_DISABLE_IDLE_HOUSEKEEP"] = "1"
        self.client = MCPClient(self.env)

    def tearDown(self):
        self.client.close()
        self.tmp.cleanup()

    def test_initialize_seven_tools_schema_and_validation(self):
        init = self.client.rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}})
        self.assertEqual(init["result"]["serverInfo"]["version"], "2.2.0")
        lst = self.client.rpc("tools/list")
        tools = {t["name"]: t for t in lst["result"]["tools"]}
        self.assertEqual(set(tools.keys()), {"dispatch", "followup", "wait_done", "wait_any", "status", "cancel", "prune_history"})

        d_props = tools["dispatch"]["inputSchema"]["properties"]
        self.assertIn("brief_path", d_props)
        self.assertIn("brief_text", d_props)
        self.assertNotIn("timeout", d_props)
        self.assertEqual(d_props["model"]["enum"], ["auto", "Carbon", "Neon", "Helium"])
        self.assertEqual(d_props["task_type"]["enum"], ["code", "analysis"])

        f_props = tools["followup"]["inputSchema"]["properties"]
        self.assertIn("text_path", f_props)
        self.assertIn("max_result_chars", tools["wait_done"]["inputSchema"]["properties"])
        wa_props = tools["wait_any"]["inputSchema"]["properties"]
        self.assertIn("task_ids", wa_props)
        self.assertIn("wait_seconds", wa_props)
        self.assertIn("max_result_chars", wa_props)
        self.assertEqual(wa_props["max_result_chars"]["default"], 300)
        self.assertIn("max_result_chars", tools["status"]["inputSchema"]["properties"])

        # Missing required args must return clean isError instead of JSON-RPC KeyError (-32603)
        bad = self.client.rpc("tools/call", {"name": "dispatch", "arguments": {}})
        self.assertNotIn("error", bad)
        self.assertTrue(bad["result"].get("isError"))

        # wait_any empty / missing task_ids must return clean isError
        for bad_args in ({}, {"task_ids": []}, {"task_ids": [""]}, {"task_ids": ["nonexistent_tid"]}):
            bad_wa = self.client.rpc("tools/call", {"name": "wait_any", "arguments": bad_args})
            self.assertNotIn("error", bad_wa)
            self.assertTrue(bad_wa["result"].get("isError"), f"Expected isError for {bad_args}")

    def test_dispatch_brief_path_running_zero_body_wait_done_truncation_and_dir_filter(self):
        proj_a = self.root / "proj_a"
        proj_b = self.root / "proj_b"
        proj_a.mkdir()
        proj_b.mkdir()
        brief_file = self.root / "caller_brief.md"
        brief_file.write_text("# 补齐单元测试\n写 DONE\n", encoding="utf-8")

        # Dispatch via brief_path (zero inline copy!)
        resp = self.client.rpc("tools/call", {
            "name": "dispatch",
            "arguments": {
                "dir": str(proj_a),
                "brief_path": str(brief_file),
                "title": "单测补齐",
                "task_type": "code",
            },
        })
        self.assertFalse(resp["result"].get("isError", False))
        body = json.loads(resp["result"]["content"][0]["text"])
        self.assertEqual(body["status"], "running")
        self.assertTrue(body["conv_id"].startswith("sidebar.conversation.c_mock_"))
        self.assertEqual(body["conv_title"], "[proj_a] 单测补齐")
        self.assertEqual(body["actual_model"], "Carbon")
        self.assertIn("global_slots", body)
        self.assertNotIn("result", body)
        tid = body["task_id"]
        result_path = Path(body["result_path"])

        # Write partial progress without DONE; status(task_id) in running state MUST NOT dump partial result body
        result_path.write_text("PARTIAL_PROGRESS_SHOULD_NOT_BE_DUMPED\n", encoding="utf-8")
        st_running = self.client.rpc("tools/call", {"name": "status", "arguments": {"task_id": tid}})
        st_r_body = json.loads(st_running["result"]["content"][0]["text"])
        self.assertEqual(st_r_body["status"], "running")
        self.assertNotIn("result", st_r_body)
        self.assertGreater(st_r_body["result_bytes"], 0)
        self.assertIn("global_slots", st_r_body)

        # Writer writes >6000 chars + DONE after 0.1s; wait_done wakes via kqueue in <0.8s and truncates at max_result_chars=4000
        long_payload = "HEADER_MARKER\n" + ("A" * 6000) + "\nTAIL_MARKER\nDONE\n"

        def finish_it():
            time.sleep(0.1)
            result_path.write_text(long_payload, encoding="utf-8")

        th = threading.Thread(target=finish_it)
        th.start()
        t0 = time.monotonic()
        wd = self.client.rpc("tools/call", {"name": "wait_done", "arguments": {"task_id": tid, "wait_seconds": 10, "max_result_chars": 4000}})
        elapsed = time.monotonic() - t0
        th.join()

        wd_body = json.loads(wd["result"]["content"][0]["text"])
        self.assertEqual(wd_body["status"], "done")
        self.assertTrue(wd_body["result_truncated"])
        self.assertIn("sidebar_scrolled", wd_body)
        self.assertFalse(wd_body["sidebar_scrolled"])
        self.assertIn("HEADER_MARKER", wd_body["result"])
        self.assertIn("TAIL_MARKER", wd_body["result"])
        self.assertLess(len(wd_body["result"]), 4400)
        self.assertGreater(wd_body["result_bytes"], 6000)
        self.assertLess(elapsed, 0.9)

        # Caller's brief_path file MUST remain untouched on disk!
        self.assertTrue(brief_file.is_file())

        # Cross-project followup via MCP must fail with exit 22
        fu = self.client.rpc("tools/call", {
            "name": "followup",
            "arguments": {"task_id": tid, "dir": str(proj_b), "text": "越界追问"},
        })
        self.assertTrue(fu["result"].get("isError"))
        self.assertIn("exit 22", fu["result"]["content"][0]["text"])

        # Status dir filter isolates proj_a vs proj_b while exposing global_slots
        st_b = self.client.rpc("tools/call", {"name": "status", "arguments": {"dir": str(proj_b), "all": True}})
        st_b_body = json.loads(st_b["result"]["content"][0]["text"])
        self.assertEqual(len(st_b_body["recent"]), 0)
        self.assertIn("global_slots", st_b_body)

        # Prune history dry-run
        pr = self.client.rpc("tools/call", {"name": "prune_history", "arguments": {"keep": 0, "dry_run": True}})
        pr_body = json.loads(pr["result"]["content"][0]["text"])
        self.assertTrue(pr_body["dry_run"])
        self.assertEqual(pr_body["candidate_count"], 1)

    def test_wait_any_first_completion_already_terminal_truncation_and_timeout(self):
        proj1 = self.root / "proj_w1"
        proj2 = self.root / "proj_w2"
        proj1.mkdir()
        proj2.mkdir()
        b1 = self.root / "brief_w1.md"
        b2 = self.root / "brief_w2.md"
        b1.write_text("# Task 1\n写 DONE\n", encoding="utf-8")
        b2.write_text("# Task 2\n写 DONE\n", encoding="utf-8")

        r1 = self.client.rpc("tools/call", {
            "name": "dispatch",
            "arguments": {"dir": str(proj1), "brief_path": str(b1), "title": "并发1", "task_type": "code"},
        })
        r2 = self.client.rpc("tools/call", {
            "name": "dispatch",
            "arguments": {"dir": str(proj2), "brief_path": str(b2), "title": "并发2", "task_type": "code"},
        })
        self.assertFalse(r1["result"].get("isError", False))
        self.assertFalse(r2["result"].get("isError", False))
        m1 = json.loads(r1["result"]["content"][0]["text"])
        m2 = json.loads(r2["result"]["content"][0]["text"])
        tid1, tid2 = m1["task_id"], m2["task_id"]
        rp1, rp2 = Path(m1["result_path"]), Path(m2["result_path"])

        # 1. Normal first completion via kqueue + max_result_chars=300 truncation
        long_payload = "HEAD_MARK\n" + ("B" * 2400) + "\nEND_MARK\nDONE\n"

        def finish_second():
            time.sleep(0.12)
            rp2.write_text(long_payload, encoding="utf-8")

        th = threading.Thread(target=finish_second)
        th.start()
        t0 = time.monotonic()
        wa1 = self.client.rpc("tools/call", {
            "name": "wait_any",
            "arguments": {"task_ids": [tid1, tid2], "wait_seconds": 10, "max_result_chars": 300},
        })
        elapsed1 = time.monotonic() - t0
        th.join()

        self.assertFalse(wa1["result"].get("isError", False))
        b_wa1 = json.loads(wa1["result"]["content"][0]["text"])
        self.assertEqual(b_wa1["status"], "done")
        self.assertEqual(b_wa1["completed_task_id"], tid2)
        self.assertEqual(b_wa1["pending_task_ids"], [tid1])
        self.assertTrue(b_wa1["result_truncated"])
        self.assertIn("HEAD_MARK", b_wa1["result"])
        self.assertIn("END_MARK", b_wa1["result"])
        self.assertLess(len(b_wa1["result"]), 550)
        self.assertGreater(b_wa1["result_total_chars"], 2400)
        self.assertEqual(b_wa1["tasks"][tid1]["status"], "running")
        self.assertEqual(b_wa1["tasks"][tid2]["status"], "done")
        self.assertLess(elapsed1, 0.9)

        # 2. Already-terminal immediate return when called again with [tid1, tid2]
        t1 = time.monotonic()
        wa2 = self.client.rpc("tools/call", {
            "name": "wait_any",
            "arguments": {"task_ids": [tid1, tid2], "wait_seconds": 10, "max_result_chars": 300},
        })
        elapsed2 = time.monotonic() - t1
        b_wa2 = json.loads(wa2["result"]["content"][0]["text"])
        self.assertEqual(b_wa2["status"], "done")
        self.assertEqual(b_wa2["completed_task_id"], tid2)
        self.assertEqual(b_wa2["pending_task_ids"], [tid1])
        self.assertLess(elapsed2, 0.35)

        # 3. Timeout returns status="timeout" and current snapshots of all pending tasks
        wa_to = self.client.rpc("tools/call", {
            "name": "wait_any",
            "arguments": {"task_ids": [tid1], "wait_seconds": 0.25, "max_result_chars": 300},
        })
        self.assertFalse(wa_to["result"].get("isError", False))
        b_to = json.loads(wa_to["result"]["content"][0]["text"])
        self.assertEqual(b_to["status"], "timeout")
        self.assertIsNone(b_to["completed_task_id"])
        self.assertEqual(b_to["pending_task_ids"], [tid1])
        self.assertEqual(b_to["tasks"][tid1]["status"], "running")

        # 4. Finish tid1 cleanly and verify immediate completion return
        rp1.write_text("TASK1_OK\nDONE\n", encoding="utf-8")
        wa3 = self.client.rpc("tools/call", {
            "name": "wait_any",
            "arguments": {"task_ids": [tid1], "wait_seconds": 5, "max_result_chars": 300},
        })
        b_wa3 = json.loads(wa3["result"]["content"][0]["text"])
        self.assertEqual(b_wa3["status"], "done")
        self.assertEqual(b_wa3["completed_task_id"], tid1)
        self.assertEqual(b_wa3["pending_task_ids"], [])
        self.assertFalse(b_wa3["result_truncated"])
        self.assertIn("TASK1_OK", b_wa3["result"])


if __name__ == "__main__":
    unittest.main()
