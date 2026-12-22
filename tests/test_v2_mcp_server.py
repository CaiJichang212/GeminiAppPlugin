#!/usr/bin/env python3
"""Unit tests for mcp_server.py v2.0 (6 tools, takeoff handshake, kqueue wait_done, dir filter, cancel, prune_history)."""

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
        self.proc.stdin.write(json.dumps(req, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        return json.loads(line)

    def close(self):
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        self.proc.terminate()
        try:
            self.proc.wait(timeout=3)
        except Exception:
            self.proc.kill()


class TestMcpServerV2(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gapp_mcp_v2_")
        self.root = Path(self.tmp.name)
        self.state_dir = self.root / "state"
        self.state_dir.mkdir()
        self.mock_helper = make_mock_helper(self.root / "mock_helper.py", self.state_dir)
        self.env = os.environ.copy()
        self.env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        self.env["GEMINI_APP_RUN_HELPER_BIN"] = str(self.mock_helper)
        self.env["GEMINI_APP_RUN_BIN"] = str(CLI_PATH)
        self.env["GEMINI_APP_DISABLE_ASYNC_RENAME"] = "1"
        self.client = MCPClient(self.env)

    def tearDown(self):
        self.client.close()
        self.tmp.cleanup()

    def test_initialize_and_six_tools_schema(self):
        init = self.client.rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}})
        self.assertEqual(init["result"]["serverInfo"]["version"], "2.0.0")
        lst = self.client.rpc("tools/list")
        names = {t["name"] for t in lst["result"]["tools"]}
        self.assertEqual(names, {"dispatch", "followup", "wait_done", "status", "cancel", "prune_history"})

    def test_dispatch_takeoff_wait_done_kqueue_and_status_dir_filter(self):
        proj_a = self.root / "proj_a"
        proj_b = self.root / "proj_b"
        proj_a.mkdir()
        proj_b.mkdir()

        # Dispatch task in proj_a with background=true (default) -> takeoff handshake returns running + conv_id
        resp = self.client.rpc("tools/call", {
            "name": "dispatch",
            "arguments": {
                "dir": str(proj_a),
                "brief_text": "# 补齐单元测试\n写 DONE\n",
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
        tid = body["task_id"]
        result_path = Path(body["result_path"])

        # Writer writes DONE after 0.1s; wait_done should wake via kqueue in <0.8s
        def finish_it():
            time.sleep(0.1)
            result_path.write_text("MCP_OK\nDONE\n", encoding="utf-8")

        th = threading.Thread(target=finish_it)
        th.start()
        t0 = time.monotonic()
        wd = self.client.rpc("tools/call", {"name": "wait_done", "arguments": {"task_id": tid, "wait_seconds": 10}})
        elapsed = time.monotonic() - t0
        th.join()
        wd_body = json.loads(wd["result"]["content"][0]["text"])
        self.assertEqual(wd_body["status"], "done")
        self.assertIn("MCP_OK", wd_body["result"])
        self.assertLess(elapsed, 0.9)

        # Cross-project followup via MCP must fail with exit 22
        fu = self.client.rpc("tools/call", {
            "name": "followup",
            "arguments": {"task_id": tid, "dir": str(proj_b), "text": "越界追问"},
        })
        self.assertTrue(fu["result"].get("isError"))
        self.assertIn("exit 22", fu["result"]["content"][0]["text"])

        # Status dir filter isolates proj_a vs proj_b
        st_b = self.client.rpc("tools/call", {"name": "status", "arguments": {"dir": str(proj_b), "all": True}})
        st_b_body = json.loads(st_b["result"]["content"][0]["text"])
        self.assertEqual(len(st_b_body["recent"]), 0)

        # Prune history dry-run
        pr = self.client.rpc("tools/call", {"name": "prune_history", "arguments": {"keep": 0, "dry_run": True}})
        pr_body = json.loads(pr["result"]["content"][0]["text"])
        self.assertTrue(pr_body["dry_run"])
        self.assertEqual(pr_body["candidate_count"], 1)


if __name__ == "__main__":
    unittest.main()
