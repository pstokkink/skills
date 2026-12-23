#!/usr/bin/env python3
"""Tests for preparing the preview batch from the inventory snapshot."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any


SCRIPT = Path(__file__).with_name("prepare-preview.py")
HEAD_A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
HEAD_B = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"


class PreparePreviewTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary_directory.cleanup)
        self.root = Path(self.temporary_directory.name)
        self.snapshot_path = self.root / "snapshot.json"
        self.batch_path = self.root / "preview-batch.tsv"

    def run_preparer(self, snapshot: Any) -> subprocess.CompletedProcess[str]:
        self.snapshot_path.write_text(json.dumps(snapshot), encoding="utf-8")
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(self.snapshot_path), str(self.batch_path)],
            capture_output=True,
            check=False,
            text=True,
        )

    def snapshot(self) -> dict[str, Any]:
        def eligible(number: int, head_sha: str, require_checks: bool) -> dict[str, Any]:
            return {
                "number": number,
                "title": f"Bump dependency #{number}",
                "head_sha": head_sha,
                "eligibility": "eligible",
                "eligibility_reason": None,
                "require_checks": require_checks,
                "preview_status": "not_run",
                "preview_reason": None,
                "route": None,
                "checks_status": "not_checked",
                "checks": [],
            }

        excluded = {
            "number": 3,
            "title": "Bump major",
            "head_sha": HEAD_B,
            "eligibility": "excluded",
            "eligibility_reason": "Major production dependency update",
            "require_checks": False,
            "preview_status": "not_run",
            "preview_reason": None,
            "route": None,
            "checks_status": "not_checked",
            "checks": [],
        }
        return {
            "schema_version": 1,
            "discovery_errors": [],
            "repositories": [
                {
                    "name": "Example/zeta",
                    "inventory_error": None,
                    "pull_requests": [
                        eligible(12, HEAD_A, True),
                        excluded,
                        eligible(5, HEAD_B, False),
                    ],
                },
                {
                    "name": "Example/alpha",
                    "inventory_error": None,
                    "pull_requests": [eligible(20, HEAD_A, False)],
                },
            ],
        }

    def test_generates_sorted_batch_rows_and_omits_excluded_prs(self) -> None:
        result = self.run_preparer(self.snapshot())

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.batch_path.read_text(encoding="utf-8"),
            (
                f"Example/alpha\t20\tno\t{HEAD_A}\n"
                f"Example/zeta\t5\tno\t{HEAD_B}\n"
                f"Example/zeta\t12\tyes\t{HEAD_A}\n"
            ),
        )

    def test_rejects_unclassified_pr_without_replacing_output(self) -> None:
        self.batch_path.write_text("existing\n", encoding="utf-8")
        snapshot = self.snapshot()
        snapshot["repositories"][0]["pull_requests"][0]["eligibility"] = "unclassified"

        result = self.run_preparer(snapshot)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("eligibility must be classified", result.stderr)
        self.assertEqual(self.batch_path.read_text(encoding="utf-8"), "existing\n")

    def test_rejects_incomplete_repository_discovery(self) -> None:
        snapshot = self.snapshot()
        snapshot["discovery_errors"] = ["team repository listing failed"]

        result = self.run_preparer(snapshot)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("repository discovery has errors", result.stderr)
        self.assertFalse(self.batch_path.exists())


if __name__ == "__main__":
    unittest.main()
