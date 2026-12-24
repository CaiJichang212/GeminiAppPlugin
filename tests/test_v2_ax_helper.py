#!/usr/bin/env python3
"""Unit tests for compiled gemini-ax-helper v2.1 (compiles repo ax_helper.swift to TemporaryDirectory, zero UI touch)."""

from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parent.parent
HELPER_SRC = REPO_DIR / "ax_helper.swift"


def _compile_repo_helper(dst: Path) -> Path:
    swiftc = shutil.which("swiftc")
    if not swiftc:
        raise RuntimeError("swiftc not found in PATH")
    cache_dir = Path(tempfile.gettempdir()) / "geminidock_swift_cache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    proc = subprocess.run(
        [
            swiftc,
            "-module-cache-path",
            str(cache_dir),
            "-O",
            "-framework",
            "Cocoa",
            "-framework",
            "ApplicationServices",
            str(HELPER_SRC),
            "-o",
            str(dst),
        ],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"Failed to compile ax_helper.swift:\n{proc.stderr}")
    os.chmod(dst, 0o755)
    return dst


class TestAxHelperV2(unittest.TestCase):
    _tmp_bin_dir: tempfile.TemporaryDirectory | None = None
    helper_bin: Path | None = None

    @classmethod
    def setUpClass(cls):
        env_override = os.environ.get("GEMINI_APP_RUN_HELPER_BIN", "").strip()
        if env_override and Path(env_override).is_file():
            cls.helper_bin = Path(env_override)
            return
        cls._tmp_bin_dir = tempfile.TemporaryDirectory(prefix="gapp_ax_v21_bin_")
        cls.helper_bin = _compile_repo_helper(Path(cls._tmp_bin_dir.name) / "gemini-ax-helper")

    @classmethod
    def tearDownClass(cls):
        if cls._tmp_bin_dir is not None:
            cls._tmp_bin_dir.cleanup()
            cls._tmp_bin_dir = None

    def run_helper(self, args: list[str], env: dict[str, str] | None = None) -> tuple[int, dict]:
        assert self.helper_bin is not None
        merged_env = os.environ.copy()
        if env:
            merged_env.update(env)
        proc = subprocess.run([str(self.helper_bin)] + args, capture_output=True, text=True, env=merged_env, timeout=15)
        data = json.loads(proc.stdout.strip().splitlines()[-1])
        return proc.returncode, data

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
            rc, data = self.run_helper(["self-test-model-normalize", "--raw", raw])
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

            rc0, d0 = self.run_helper(["resolve-mount", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc0, 0)
            self.assertEqual(d0["folder_mode"], "unconnected")

            rc1, d1 = self.run_helper(["ensure-bookmark", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc1, 0)
            self.assertTrue(d1["ok"])
            self.assertTrue(d1["bookmark_injected"])
            bm_key = d1["bookmark_key"]
            self.assertTrue(len(bm_key) >= 32)

            # Second call should detect existing bookmark and not re-inject
            rc2, d2 = self.run_helper(["ensure-bookmark", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc2, 0)
            self.assertFalse(d2["bookmark_injected"])
            self.assertEqual(d2["bookmark_key"], bm_key)

            # Resolve mount now hits exact
            rc3, d3 = self.run_helper(["resolve-mount", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc3, 0)
            self.assertEqual(d3["folder_mode"], "exact")
            self.assertEqual(os.path.realpath(d3["mount_dir"]), os.path.realpath(str(proj_a)))

            # Remove bookmark cleanly removes it
            rc4, d4 = self.run_helper(["remove-bookmark", "--key", bm_key], env=env)
            self.assertEqual(rc4, 0)
            self.assertTrue(d4["deleted"])

            rc5, d5 = self.run_helper(["resolve-mount", "--dir", str(proj_a)], env=env)
            self.assertEqual(rc5, 0)
            self.assertEqual(d5["folder_mode"], "unconnected")

    def test_plan_desktop_restore_hide_and_keep_corner_active(self):
        rc, d = self.run_helper(["plan-desktop-restore", "--gemini-state", "front", "--has-prev-app", "--has-prev-focus"])
        self.assertEqual(rc, 0)
        self.assertIn("hide_gemini", d["restore_steps"])
        self.assertIn("reactivate_prev_app", d["restore_steps"])
        self.assertIn("restore_prev_focus", d["restore_steps"])

        rc2, d2 = self.run_helper(["plan-desktop-restore", "--gemini-state", "behind", "--has-prev-app", "--keep-corner-active"])
        self.assertEqual(rc2, 0)
        self.assertIn("park_corner", d2["restore_steps"])
        self.assertNotIn("hide_gemini", d2["restore_steps"])

    def test_confirmation_card_priority_and_deny_guard(self):
        # Single button match (legacy & shortcut badges)
        rc1, d1 = self.run_helper(["self-test-allow-button", "--id", "tab_stop_允许"])
        self.assertEqual(rc1, 0)
        self.assertEqual(d1["message"], "matched")
        self.assertEqual(d1["tool_allowed"], "允许")

        # Critical negative guard: "不允许 Esc" MUST NEVER match allow!
        rc_neg, d_neg = self.run_helper(["self-test-allow-button", "--title", "不允许 Esc", "--action", "allow"])
        self.assertEqual(rc_neg, 0)
        self.assertEqual(d_neg["message"], "not_matched")

        # Critical deny match
        rc_deny, d_deny = self.run_helper(["self-test-allow-button", "--title", "不允许 Esc", "--action", "deny"])
        self.assertEqual(rc_deny, 0)
        self.assertEqual(d_deny["message"], "matched")
        self.assertEqual(d_deny["tool_allowed"], "不允许")

        # Screenshot 2: 3-button card -> Priority 1 MUST pick "在此对话中允许" over "允许一次"
        rc_3cn, d_3cn = self.run_helper([
            "self-test-allow-button",
            "--card-buttons",
            "不允许 Esc|允许一次 ⌘↩|在此对话中允许 ⌥⌘↩",
            "--action",
            "allow",
        ])
        self.assertEqual(rc_3cn, 0)
        self.assertEqual(d_3cn["message"], "allow_in_chat")
        self.assertEqual(d_3cn["tool_allowed"], "在此对话中允许")

        # Screenshot 2 (English 3-button card)
        rc_3en, d_3en = self.run_helper([
            "self-test-allow-button",
            "--card-buttons",
            "Don't allow Esc|Allow once ⌘↩|Allow in this chat ⌥⌘↩",
            "--action",
            "allow",
        ])
        self.assertEqual(rc_3en, 0)
        self.assertEqual(d_3en["message"], "allow_in_chat")
        self.assertEqual(d_3en["tool_allowed"], "Allow in this chat")

        # Screenshot 1: 2-button card -> Priority 2 picks "允许" and deny picks "拒绝"
        rc_2cn, d_2cn = self.run_helper([
            "self-test-allow-button",
            "--card-buttons",
            "拒绝 Esc|允许 ⌘↩",
            "--action",
            "allow",
        ])
        self.assertEqual(rc_2cn, 0)
        self.assertEqual(d_2cn["message"], "allow")
        self.assertEqual(d_2cn["tool_allowed"], "允许")

        rc_2deny, d_2deny = self.run_helper([
            "self-test-allow-button",
            "--card-buttons",
            "拒绝 Esc|允许 ⌘↩",
            "--action",
            "deny",
        ])
        self.assertEqual(rc_2deny, 0)
        self.assertEqual(d_2deny["message"], "deny")
        self.assertEqual(d_2deny["tool_allowed"], "拒绝")

    def test_triple_blank_draft_gate_and_conv_id_dedup(self):
        # Clean blank page passes
        rc0, d0 = self.run_helper(["self-test-blank-draft-gate"])
        self.assertEqual(rc0, 0)
        self.assertTrue(d0["ok"])

        # Fails when any sidebar conversation is selected
        _, d_sel = self.run_helper(["self-test-blank-draft-gate", "--selected", "sidebar.conversation.c_running"])
        self.assertFalse(d_sel["ok"])
        self.assertIn("sidebar_selected", d_sel["message"])

        # Fails when stop button, confirmation card, turn scrubber, feedback toolbar, or non-empty composer exist
        for flag in ("--has-stop", "--has-card", "--has-scrubber", "--has-feedback", "--has-waiting", "--has-history-row", "--no-composer"):
            _, df = self.run_helper(["self-test-blank-draft-gate", flag])
            self.assertFalse(df["ok"], msg=f"expected fail for {flag}")

        _, d_draft = self.run_helper(["self-test-blank-draft-gate", "--composer-val", "已有草稿文本"])
        self.assertFalse(d_draft["ok"])
        self.assertIn("composer_not_empty", d_draft["message"])

        # Candidate selection skips beforeIds, excludedIds, AND pinned ("，已固定") rows
        _, d_pick = self.run_helper([
            "self-test-blank-draft-gate",
            "--before", "sidebar.conversation.c_old",
            "--excluded", "sidebar.conversation.c_global_used",
            "--candidates",
            "sidebar.conversation.c_pin=大模型时代，已固定|"
            "sidebar.conversation.c_old=旧对话|"
            "sidebar.conversation.c_global_used=跨项目已占用|"
            "sidebar.conversation.c_fresh=新派发任务",
        ])
        self.assertTrue(d_pick["ok"])
        self.assertEqual(d_pick["conv_id"], "sidebar.conversation.c_fresh")

    def test_row_scoped_rename_isolation_and_pinned_detection(self):
        # Confirm button match
        rc2, d2 = self.run_helper(["self-test-rename-fixture", "--mode", "confirm", "--id", "tab_stop_确认", "--enabled", "true"])
        self.assertEqual(rc2, 0)
        self.assertTrue(d2["renamed"])

        # Non-target-cell menu WITHOUT Y alignment MUST be rejected (no more frameWidth>0 wildcard!)
        _, d_no_y = self.run_helper([
            "self-test-rename-fixture",
            "--mode", "menu",
            "--conv-id", "sidebar.conversation.c_target",
            "--menu-id", "",
            "--has-rename", "true",
            "--frame-w", "180",
            "--in-cell", "false",
        ])
        self.assertFalse(d_no_y["renamed"])

        # Foreign row menu far away in Y MUST be rejected
        _, d_far = self.run_helper([
            "self-test-rename-fixture",
            "--mode", "menu",
            "--conv-id", "sidebar.conversation.c_target",
            "--menu-id", "",
            "--has-rename", "true",
            "--frame-w", "180",
            "--in-cell", "false",
            "--menu-min-y", "420",
            "--target-mid-y", "200",
            "--target-h", "32",
        ])
        self.assertFalse(d_far["renamed"])

        # Aligned Y menu for target row accepted
        _, d_near = self.run_helper([
            "self-test-rename-fixture",
            "--mode", "menu",
            "--conv-id", "sidebar.conversation.c_target",
            "--menu-id", "",
            "--has-rename", "true",
            "--frame-w", "180",
            "--in-cell", "false",
            "--menu-min-y", "210",
            "--target-mid-y", "200",
            "--target-h", "32",
            "--screen-max-y", "956",
        ])
        self.assertTrue(d_near["renamed"])

        # Stealth-corner parked row (targetMidY below screenMaxY=956): macOS clamps NSMenu onto visible screen
        _, d_corner_ok = self.run_helper([
            "self-test-rename-fixture",
            "--mode", "menu",
            "--conv-id", "sidebar.conversation.c_target",
            "--menu-id", "",
            "--has-rename", "true",
            "--frame-w", "180",
            "--in-cell", "false",
            "--menu-min-y", "760",
            "--target-mid-y", "1080",
            "--target-h", "32",
            "--screen-max-y", "956",
            "--menu-h", "140",
        ])
        self.assertTrue(d_corner_ok["renamed"])

        # Even in stealth-corner mode, a menu far above the clamped zone (e.g. top of screen y=100) MUST be rejected
        _, d_corner_far = self.run_helper([
            "self-test-rename-fixture",
            "--mode", "menu",
            "--conv-id", "sidebar.conversation.c_target",
            "--menu-id", "",
            "--has-rename", "true",
            "--frame-w", "180",
            "--in-cell", "false",
            "--menu-min-y", "100",
            "--target-mid-y", "1080",
            "--target-h", "32",
            "--screen-max-y", "956",
            "--menu-h", "140",
        ])
        self.assertFalse(d_corner_far["renamed"])

        # Pinned detection: Chinese real AX label "，已固定", "已置顶", "📌", English ", Pinned"
        for pinned_desc in (
            "大模型时代的架构转型与破局（12月），已固定",
            "重要笔记，已置顶",
            "📌 核心方案",
            "Architecture Guide, Pinned",
        ):
            _, dp = self.run_helper(["self-test-sidebar-flags", "--desc", pinned_desc])
            self.assertTrue(dp["protected_pinned"], msg=f"should be pinned: {pinned_desc}")

        # Non-pinned titles (even containing English word "Pinned" in middle) must NOT false-trigger
        for normal_desc in (
            "[proj] Pinned memory bugfix",
            "南宫婉视频素材收集",
            "[proj_a] 单测补齐，进行中",
        ):
            _, dn = self.run_helper(["self-test-sidebar-flags", "--desc", normal_desc])
            self.assertFalse(dn["protected_pinned"], msg=f"should not be pinned: {normal_desc}")


if __name__ == "__main__":
    unittest.main()
