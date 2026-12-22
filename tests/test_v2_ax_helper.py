#!/usr/bin/env python3
"""Unit tests for compiled gemini-ax-helper v2.0 (offline & isolated plist, zero UI touch)."""

from __future__ import annotations

import json
import os
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parent.parent
def _resolve_helper_bin() -> Path:
    if os.environ.get("GEMINI_APP_RUN_HELPER_BIN"):
        return Path(os.environ["GEMINI_APP_RUN_HELPER_BIN"])
    installed = Path.home() / ".local" / "share" / "geminidock" / "gemini-ax-helper"
    try:
        if installed.is_file():
            return installed
    except OSError:
        pass
    return REPO_DIR / "gemini-ax-helper"


HELPER_BIN = _resolve_helper_bin()


def run_helper(args: list[str], env: dict[str, str] | None = None) -> tuple[int, dict]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    proc = subprocess.run([str(HELPER_BIN)] + args, capture_output=True, text=True, env=merged_env, timeout=15)
    data = json.loads(proc.stdout.strip().splitlines()[-1])
    return proc.returncode, data


class TestAxHelperV2(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not HELPER_BIN.is_file():
            raise unittest.SkipTest(f"gemini-ax-helper not compiled at {HELPER_BIN}")

    def test_model_normalization_chinese_english_and_single_char_guard(self):
        cases = [
            ("代码和复杂工作", "Carbon"),
            ("Carbon", "Carbon"),
            ("碳", "Carbon"),
            ("c", "Carbon"),
            ("code", "Carbon"),
            ("更深入的分析", "Neon"),
            ("Neon", "Neon"),
            ("氖", "Neon"),
            ("n", "Neon"),
            ("analysis", "Neon"),
            ("日常帮助", "Helium"),
            ("氦", "Helium"),
            ("Helium", "Helium"),
            ("h", "Helium"),
            ("fast", "Helium"),
            # Must NOT substring-match single letters 'c'/'n'/'h' inside unrelated names
            ("自动", "自动"),
            ("CustomOther", "CustomOther"),
        ]
        for raw, expected in cases:
            rc, data = run_helper(["self-test-model-normalize", "--raw", raw])
            self.assertEqual(rc, 0, msg=f"raw={raw}")
            self.assertEqual(data["actual_model"], expected, msg=f"raw={raw}")

    def test_isolated_plist_bookmark_inject_resolve_and_remove(self):
        with tempfile.TemporaryDirectory(prefix="gapp_bm_test_") as td:
            root = Path(td)
            proj_a = root / "proj_a"
            proj_a.mkdir()
            plist_file = root / "test_prefs.plist"
            plist_file.write_bytes(plistlib.dumps({}))
            env = {
                "GEMINI_APP_RUN_PLIST": str(plist_file),
                "GEMINI_APP_RUN_USER_ALIAS": "user1",
            }

            rc0, d0 = run_helper(["resolve-mount", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc0, 0)
            self.assertEqual(d0["folder_mode"], "unconnected")

            rc1, d1 = run_helper(["ensure-bookmark", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc1, 0)
            self.assertTrue(d1["ok"])
            self.assertTrue(d1["bookmark_injected"])
            bm_key = d1["bookmark_key"]
            self.assertTrue(len(bm_key) >= 32)

            # Second call should detect existing bookmark and not re-inject
            rc2, d2 = run_helper(["ensure-bookmark", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc2, 0)
            self.assertFalse(d2["bookmark_injected"])
            self.assertEqual(d2["bookmark_key"], bm_key)

            # Resolve mount now hits exact
            rc3, d3 = run_helper(["resolve-mount", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc3, 0)
            self.assertEqual(d3["folder_mode"], "exact")
            self.assertEqual(os.path.realpath(d3["mount_dir"]), os.path.realpath(str(proj_a)))

            # Remove bookmark cleanly removes it
            rc4, d4 = run_helper(["remove-bookmark", "--key", bm_key], env=env)
            self.assertEqual(rc4, 0)
            self.assertTrue(d4["deleted"])

            rc5, d5 = run_helper(["resolve-mount", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc5, 0)
            self.assertEqual(d5["folder_mode"], "unconnected")

    def test_plan_desktop_restore_always_hides_or_minimizes(self):
        rc, d = run_helper(["plan-desktop-restore", "--gemini-state", "front", "--has-prev-app", "--has-prev-focus"])
        self.assertEqual(rc, 0)
        self.assertIn("hide_gemini", d["restore_steps"])
        self.assertIn("reactivate_prev_app", d["restore_steps"])
        self.assertIn("restore_prev_focus", d["restore_steps"])

    def test_allow_button_and_rename_fixtures(self):
        rc1, d1 = run_helper(["self-test-allow-button", "--id", "tab_stop_允许"])
        self.assertEqual(rc1, 0)
        self.assertEqual(d1["message"], "matched")

        rc2, d2 = run_helper(["self-test-rename-fixture", "--mode", "confirm", "--id", "tab_stop_确认", "--enabled", "true"])
        self.assertEqual(rc2, 0)
        self.assertTrue(d2["renamed"])


if __name__ == "__main__":
    unittest.main()
