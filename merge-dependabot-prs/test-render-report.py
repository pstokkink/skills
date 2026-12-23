#!/usr/bin/env python3
"""Tests for the deterministic Dependabot preview report renderer."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any


SCRIPT = Path(__file__).with_name("render-report.py")
HEAD_SHA = "0123456789abcdef0123456789abcdef01234567"


def ready_pr(number: int, title: str) -> dict[str, object]:
    return {
        "number": number,
        "title": title,
        "head_sha": HEAD_SHA,
        "eligibility": "eligible",
        "eligibility_reason": None,
        "require_checks": False,
        "preview_status": "ready",
        "preview_reason": None,
        "route": "squash",
        "checks_status": "passed",
        "checks": [{"name": "tests", "result": "pass"}],
    }


class RenderReportTests(unittest.TestCase):
    def run_renderer(self, snapshot: Any) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as temporary_directory:
            snapshot_path = Path(temporary_directory) / "snapshot.json"
            snapshot_path.write_text(json.dumps(snapshot), encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(SCRIPT), str(snapshot_path)],
                capture_output=True,
                check=False,
                text=True,
            )

    def valid_snapshot(self) -> dict[str, Any]:
        excluded = {
            "number": 7,
            "title": "Bump python",
            "head_sha": HEAD_SHA,
            "eligibility": "excluded",
            "eligibility_reason": "Python interpreter/runtime upgrade",
            "require_checks": False,
            "preview_status": "not_run",
            "preview_reason": None,
            "route": None,
            "checks_status": "not_checked",
            "checks": [],
        }
        blocked = {
            "number": 4,
            "title": "Bump web package",
            "head_sha": HEAD_SHA,
            "eligibility": "eligible",
            "eligibility_reason": None,
            "require_checks": False,
            "preview_status": "blocked",
            "preview_reason": "Docker check failed",
            "route": None,
            "checks_status": "failed",
            "checks": [{"name": "Docker", "result": "fail"}],
        }
        return {
            "schema_version": 1,
            "organization": "Amsterdam",
            "team": "datadiensten",
            "team_name": "Datadiensten",
            "topic": "team-datadiensten",
            "captured_at": "2026-12-23T12:00:00+01:00",
            "discovery_errors": [],
            "repositories": [
                {
                    "name": "Amsterdam/zeta",
                    "merge_method": "squash",
                    "inventory_error": None,
                    "pull_requests": [
                        excluded,
                        ready_pr(3, "Bump newest"),
                        ready_pr(2, "Bump [package]"),
                    ],
                },
                {
                    "name": "Amsterdam/alpha",
                    "merge_method": "squash",
                    "inventory_error": None,
                    "pull_requests": [ready_pr(8, "Bump alpha")],
                },
                {
                    "name": "Amsterdam/empty",
                    "merge_method": "squash",
                    "inventory_error": None,
                    "pull_requests": [],
                },
                {
                    "name": "Amsterdam/beta",
                    "merge_method": "squash",
                    "inventory_error": None,
                    "pull_requests": [blocked],
                },
            ],
        }

    def test_sorts_and_renders_all_report_outcomes_deterministically(self) -> None:
        snapshot = self.valid_snapshot()
        first = self.run_renderer(snapshot)
        second = self.run_renderer(snapshot)

        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout, second.stdout)
        report = first.stdout
        self.assertIn("Open Dependabot PRs: 5 (would proceed: 3, blocked: 1, excluded: 1)", report)
        ready_section = report.split("## Would approve and merge or enqueue\n", 1)[1].split(
            "\n## Blocked", 1
        )[0]
        self.assertLess(ready_section.index("Amsterdam/alpha"), ready_section.index("Amsterdam/zeta"))
        self.assertLess(ready_section.index("[#2"), ready_section.index("[#3"))
        self.assertIn(
            "[#2 Bump \\[package\\]](https://github.com/Amsterdam/zeta/pull/2)",
            report,
        )
        self.assertIn("blocked: Docker check failed (Docker: fail)", report)
        self.assertIn("excluded: Python interpreter/runtime upgrade", report)
        self.assertIn("Repositories with no open Dependabot PRs\n- Amsterdam/empty", report)

    def test_rejects_ready_preview_without_required_checks(self) -> None:
        snapshot = self.valid_snapshot()
        ready = snapshot["repositories"][0]["pull_requests"][2]
        ready["require_checks"] = True
        ready["checks_status"] = "none"
        ready["checks"] = []

        result = self.run_renderer(snapshot)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("required checks must be reported and pass", result.stderr)

    def test_requires_an_exclusion_reason(self) -> None:
        snapshot = self.valid_snapshot()
        excluded = snapshot["repositories"][0]["pull_requests"][0]
        excluded["eligibility_reason"] = None

        result = self.run_renderer(snapshot)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("eligibility_reason is required for excluded PRs", result.stderr)

    def test_describes_merge_queue_route_as_enqueue(self) -> None:
        snapshot = self.valid_snapshot()
        ready = snapshot["repositories"][0]["pull_requests"][2]
        ready["route"] = "merge queue"

        result = self.run_renderer(snapshot)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("would approve and enqueue through the merge queue", result.stdout)

    def test_reports_inventory_errors_instead_of_claiming_no_prs(self) -> None:
        snapshot = self.valid_snapshot()
        repository = snapshot["repositories"][2]
        repository["inventory_error"] = "unable to list open PRs"

        result = self.run_renderer(snapshot)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Amsterdam/empty: unable to list open PRs", result.stdout)
        self.assertNotIn("Repositories with no open Dependabot PRs\n- Amsterdam/empty", result.stdout)


if __name__ == "__main__":
    unittest.main()
