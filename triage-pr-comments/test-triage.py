#!/usr/bin/env python3
"""Offline tests using real disposable Git repositories and a mocked GitHub CLI."""

from __future__ import annotations

import copy
import importlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from typing import Any
from unittest.mock import patch

import triage


validator = importlib.import_module("validate-results")
REAL_RUN = triage.run
URL = "https://github.com/acme/widget/pull/7"


def connection(nodes: list[dict[str, Any]], total: int, cursor: str | None = None) -> dict[str, Any]:
    return {
        "nodes": nodes, "totalCount": total,
        "pageInfo": {"hasNextPage": cursor is not None, "endCursor": cursor},
    }


def comment(identifier: str) -> dict[str, Any]:
    return {
        "id": identifier, "url": f"{URL}#discussion_{identifier}",
        "body": "Check the empty-input path.", "author": {"login": "reviewer"},
        "createdAt": "2026-12-23T12:00:00Z", "updatedAt": "2026-12-23T12:00:00Z",
        "path": "app.txt", "line": 1, "originalLine": 1, "diffHunk": "@@ -1 +1 @@",
    }


class TriageTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.parent = Path(self.temporary.name)
        self.root = self.parent / "repo"
        self.remote = self.parent / "remote.git"
        self.root.mkdir()
        triage.git(self.parent, "init", "--bare", str(self.remote))
        triage.git(self.root, "init", "-b", "main")
        triage.git(self.root, "config", "user.name", "Test")
        triage.git(self.root, "config", "user.email", "test@example.invalid")
        triage.git(self.root, "config", "commit.gpgsign", "false")
        triage.git(self.root, "config", "core.hooksPath", "/dev/null")
        (self.root / "app.txt").write_text("old\n", encoding="utf-8")
        triage.git(self.root, "add", "app.txt")
        triage.git(self.root, "commit", "-m", "base")
        triage.git(self.root, "checkout", "-b", "feature")
        (self.root / "app.txt").write_text("new\n", encoding="utf-8")
        triage.git(self.root, "commit", "-am", "feature")
        self.sha = triage.git(self.root, "rev-parse", "HEAD").strip()
        triage.git(self.root, "remote", "add", "origin", str(self.remote))
        triage.git(self.root, "push", "origin", "feature")
        triage.git(self.root, "remote", "set-url", "origin", "https://github.com/acme/widget.git")
        triage.git(self.root, "checkout", "main")
        self.checkout_error: str | None = None
        self.api_error: list[dict[str, str]] | None = None
        self.calls: list[list[str]] = []
        self.thread_pages = {
            None: connection([
                {"id": "T2", "isResolved": False, "isOutdated": True, "path": "app.txt", "line": None, "originalLine": 1},
                {"id": "T0", "isResolved": True, "isOutdated": False, "path": "app.txt", "line": 1, "originalLine": 1},
            ], 3, "threads-next"),
            "threads-next": connection([
                {"id": "T1", "isResolved": False, "isOutdated": False, "path": "app.txt", "line": 1, "originalLine": 1},
            ], 3),
        }
        self.comment_pages = {
            ("T1", None): connection([comment("C1")], 2, "comments-next"),
            ("T1", "comments-next"): connection([comment("C2")], 2),
            ("T2", None): connection([comment("C3")], 1),
        }
        self.mock_run = patch.object(triage, "run", side_effect=self.run_command)
        self.mock_run.start()
        self.addCleanup(self.mock_run.stop)

    def run_command(
        self, args: list[str], cwd: Path, *, input_text: str | None = None
    ) -> subprocess.CompletedProcess[str]:
        self.calls.append(args)
        if args[:3] == ["gh", "pr", "checkout"]:
            if self.checkout_error is not None:
                return subprocess.CompletedProcess(args, 1, "", self.checkout_error)
            return REAL_RUN(["git", "checkout", "feature"], cwd)
        if args[:2] == ["gh", "api"]:
            if args[4] != "graphql":
                data = {
                    "number": 7,
                    "head": {"ref": "feature", "sha": self.sha, "repo": {"full_name": "fork/widget"}},
                    "base": {"repo": {"full_name": "acme/widget"}},
                }
            else:
                assert input_text is not None
                payload = json.loads(input_text)
                variables = payload["variables"]
                if payload["query"] == triage.THREADS_QUERY:
                    data = {"data": {"repository": {"pullRequest": {
                        "reviewThreads": self.thread_pages[variables["cursor"]]
                    }}}}
                elif payload["query"] == triage.COMMENTS_QUERY:
                    data = {"data": {"node": {
                        "comments": self.comment_pages[(variables["id"], variables["cursor"])]
                    }}}
                else:
                    raise AssertionError(f"Unexpected query: {payload['query']}")
                if self.api_error is not None:
                    data["errors"] = self.api_error
            return subprocess.CompletedProcess(args, 0, json.dumps(copy.deepcopy(data)), "")
        if args[:3] == ["git", "--no-pager", "fetch"]:
            args = [str(self.remote) if value == "origin" else value for value in args]
            args = [value.replace("refs/pull/7/head", "refs/heads/feature") for value in args]
        self.assertNotEqual(args[0], "gh", f"Unexpected GitHub command: {args}")
        return REAL_RUN(args, cwd, input_text=input_text)

    def pr(self) -> dict[str, Any]:
        return triage.metadata(triage.parse_url(URL), self.root)

    def snapshot(self) -> dict[str, Any]:
        pr = self.pr()
        return triage.capture(pr, triage.setup(pr, self.root))

    def results(self, snapshot: dict[str, Any]) -> dict[str, Any]:
        return {
            "schema_version": 1, "snapshot_id": snapshot["snapshot_id"],
            "assessments": [
                {
                    "comment_id": "C1", "status": "valid", "problem": "Empty input fails.",
                    "assumptions": ["The caller supplies empty input."],
                    "reasoning": "The input reaches the failing branch without validation.",
                    "evidence": [{"path": "app.txt", "line": 1, "explanation": "The failing branch."}],
                    "solution": "Validate using the existing boundary helper.",
                    "verification": "Run the existing empty-input test.",
                },
                {"comment_id": "C2", "status": "contextual", "reason": "Acknowledgement."},
                {"comment_id": "C3", "status": "blocked", "problem": "Timing may lose updates.", "blocker": "Runtime configuration is unavailable."},
            ],
        }

    def invoke(self, main: Any, *args: str) -> tuple[int, str, str]:
        stdout, stderr = io.StringIO(), io.StringIO()
        with (
            patch.object(sys, "argv", ["script", *args]),
            patch.object(Path, "cwd", return_value=self.root),
            redirect_stdout(stdout), redirect_stderr(stderr),
        ):
            status = main()
        return status, stdout.getvalue(), stderr.getvalue()

    def test_prepare_and_validate_cli_round_trip(self) -> None:
        path = self.parent / "snapshot.json"
        status, stdout, stderr = self.invoke(triage.main, "prepare", URL, "--output", str(path))
        self.assertEqual(status, 0, stderr)
        self.assertEqual(json.loads(stdout)["comments"], 3)
        snapshot = triage.load_snapshot(path)
        self.assertEqual(snapshot["checkout"]["state"]["branch"], "feature")
        self.assertFalse(snapshot["checkout"]["created_worktree"])
        self.assertEqual([thread["id"] for thread in snapshot["threads"]], ["T1", "T2"])
        self.assertEqual([node["id"] for node in snapshot["threads"][0]["comments"]], ["C1", "C2"])
        self.assertTrue(snapshot["threads"][1]["isOutdated"])
        status, stdout, stderr = self.invoke(triage.main, "verify", str(path))
        self.assertEqual(status, 0, stderr)
        self.assertTrue(json.loads(stdout)["verified"])
        results_path = self.parent / "results.json"
        results_path.write_text(json.dumps(self.results(snapshot)), encoding="utf-8")
        status, stdout, stderr = self.invoke(validator.main, str(path), str(results_path))
        self.assertEqual(status, 0, stderr)
        self.assertEqual(json.loads(stdout)["counts"], {"valid": 1, "invalid": 0, "blocked": 1, "contextual": 1})
        triage.verify(snapshot)

    def test_stays_on_current_pr_branch_and_preserves_local_overlay(self) -> None:
        triage.git(self.root, "checkout", "feature")
        (self.root / "app.txt").write_text("local overlay\n", encoding="utf-8")
        before = triage.local_state(self.root)
        snapshot = self.snapshot()
        self.assertEqual(snapshot["checkout"]["state"], before)
        self.assertNotIn(["gh", "pr", "checkout", URL], self.calls)
        triage.verify(snapshot)

    def test_conflicting_edits_use_worktree_without_touching_original_and_reuse_it(self) -> None:
        (self.root / "app.txt").write_text("local work\n", encoding="utf-8")
        before = triage.local_state(self.root)
        checkout = triage.setup(self.pr(), self.root)
        self.assertTrue(checkout["created_worktree"])
        self.assertIn("would be overwritten", checkout["checkout_blocker"])
        self.assertEqual(triage.local_state(self.root), before)
        worktree = Path(checkout["directory"])
        self.assertEqual((worktree / "app.txt").read_text(), "new\n")
        self.assertEqual(checkout["state"]["branch"], "triage/pr-7-1")
        self.calls.clear()
        again = triage.setup(self.pr(), worktree)
        self.assertEqual(again["directory"], str(worktree))
        self.assertNotIn(["gh", "pr", "checkout", URL], self.calls)

    def test_branch_in_another_worktree_uses_fresh_worktree(self) -> None:
        occupied = self.parent / "occupied"
        triage.git(self.root, "worktree", "add", str(occupied), "feature")
        checkout = triage.setup(self.pr(), self.root)
        self.assertTrue(checkout["created_worktree"])
        self.assertEqual(triage.git(occupied, "branch", "--show-current").strip(), "feature")

    def test_existing_triage_branch_fast_forwards_and_rejects_unpushed_commits(self) -> None:
        self.advance_remote()
        triage.git(self.root, "checkout", "-b", "triage/pr-7-1", "feature")
        checkout = triage.setup(self.pr(), self.root)
        self.assertEqual(checkout["state"]["branch"], "triage/pr-7-1")
        self.assertEqual(checkout["state"]["head_sha"], self.sha)
        self.assertFalse(checkout["created_worktree"])
        self.assertNotIn(["gh", "pr", "checkout", URL], self.calls)
        (self.root / "app.txt").write_text("local commit\n", encoding="utf-8")
        triage.git(self.root, "commit", "-am", "local only")
        with self.assertRaisesRegex(triage.TriageError, "ahead or diverged"):
            triage.setup(self.pr(), self.root)

    def test_untracked_checkout_conflict_and_worktree_name_collisions(self) -> None:
        triage.git(self.root, "checkout", "feature")
        (self.root / "added.txt").write_text("PR file\n", encoding="utf-8")
        triage.git(self.root, "add", "added.txt")
        triage.git(self.root, "commit", "-m", "add file")
        self.sha = triage.git(self.root, "rev-parse", "HEAD").strip()
        triage.git(self.root, "push", str(self.remote), "feature")
        triage.git(self.root, "checkout", "main")
        (self.root / "added.txt").write_text("untracked work\n", encoding="utf-8")
        (self.parent / "repo-pr-7-1").mkdir()
        triage.git(self.root, "branch", "triage/pr-7-2")
        before = triage.local_state(self.root)
        checkout = triage.setup(self.pr(), self.root)
        self.assertEqual(checkout["state"]["branch"], "triage/pr-7-3")
        self.assertEqual(triage.local_state(self.root), before)

    def test_ignored_local_files_are_not_silently_overwritten(self) -> None:
        triage.git(self.root, "checkout", "feature")
        (self.root / "local.env").write_text("PR configuration\n", encoding="utf-8")
        triage.git(self.root, "add", "local.env")
        triage.git(self.root, "commit", "-m", "add configuration")
        self.sha = triage.git(self.root, "rev-parse", "HEAD").strip()
        triage.git(self.root, "push", str(self.remote), "feature")
        triage.git(self.root, "checkout", "main")
        (self.root / ".git" / "info" / "exclude").write_text("local.env\n", encoding="utf-8")
        (self.root / "local.env").write_text("preserve local configuration\n", encoding="utf-8")
        with self.assertRaisesRegex(triage.TriageError, "Ignored local file could be overwritten"):
            triage.setup(self.pr(), self.root)
        self.assertEqual((self.root / "local.env").read_text(), "preserve local configuration\n")
        self.assertNotIn(["gh", "pr", "checkout", URL], self.calls)

    def test_ignored_file_directory_conflicts_are_also_protected(self) -> None:
        triage.git(self.root, "checkout", "feature")
        (self.root / "folder").mkdir()
        (self.root / "folder" / "child.txt").write_text("PR file\n", encoding="utf-8")
        triage.git(self.root, "add", "folder")
        triage.git(self.root, "commit", "-m", "add directory")
        target = triage.git(self.root, "rev-parse", "HEAD").strip()
        triage.git(self.root, "checkout", "main")
        (self.root / ".git" / "info" / "exclude").write_text("folder\n", encoding="utf-8")
        (self.root / "folder").write_text("ignored local file\n", encoding="utf-8")
        with self.assertRaisesRegex(triage.TriageError, "Ignored local file could be overwritten"):
            triage.protect_ignored_files(self.root, target)

    def test_checkout_network_failure_does_not_trigger_worktree_even_when_dirty(self) -> None:
        (self.root / "app.txt").write_text("local work\n", encoding="utf-8")
        before = triage.local_state(self.root)
        self.checkout_error = "HTTP 401: Bad credentials"
        with self.assertRaisesRegex(triage.TriageError, "PR checkout failed"):
            triage.setup(self.pr(), self.root)
        self.assertEqual(triage.local_state(self.root), before)
        self.assertEqual(list(self.parent.glob("repo-pr-*")), [])

    def advance_remote(self) -> None:
        triage.git(self.root, "checkout", "-b", "new-head", "feature")
        (self.root / "app.txt").write_text("new remote code\n", encoding="utf-8")
        triage.git(self.root, "commit", "-am", "advance remote")
        self.sha = triage.git(self.root, "rev-parse", "HEAD").strip()
        triage.git(self.root, "push", str(self.remote), "HEAD:feature")
        triage.git(self.root, "checkout", "main")

    def test_fast_forwards_clean_branch_but_blocks_dirty_update(self) -> None:
        self.advance_remote()
        (self.root / "untracked.txt").write_text("preserve\n", encoding="utf-8")
        with self.assertRaisesRegex(triage.TriageError, "requires a clean worktree"):
            triage.setup(self.pr(), self.root)
        triage.git(self.root, "add", "untracked.txt")
        triage.git(self.root, "commit", "-m", "keep local main work")
        checkout = triage.setup(self.pr(), self.root)
        self.assertEqual(checkout["state"]["head_sha"], self.sha)
        self.assertFalse(checkout["created_worktree"])

    def test_ahead_branch_and_in_progress_operations_stop_before_checkout(self) -> None:
        triage.git(self.root, "checkout", "feature")
        (self.root / "app.txt").write_text("local commit\n", encoding="utf-8")
        triage.git(self.root, "commit", "-am", "local only")
        triage.git(self.root, "checkout", "main")
        with self.assertRaisesRegex(triage.TriageError, "ahead or diverged"):
            triage.setup(self.pr(), self.root)
        (self.root / ".git" / "MERGE_HEAD").write_text(self.sha + "\n", encoding="utf-8")
        with self.assertRaisesRegex(triage.TriageError, "in-progress Git operation"):
            triage.setup(self.pr(), self.root)
        self.assertNotIn(["gh", "pr", "checkout", URL], self.calls)

    def test_unrelated_repository_and_fetch_head_drift_stop(self) -> None:
        triage.git(self.root, "remote", "set-url", "origin", "git@github.com:other/repo.git")
        with self.assertRaisesRegex(triage.TriageError, "No remote matches"):
            triage.setup(self.pr(), self.root)
        triage.git(self.root, "remote", "set-url", "origin", "git@github.com:acme/widget.git")
        pr = self.pr()
        pr["head_sha"] = "0" * 40
        with self.assertRaisesRegex(triage.TriageError, "head changed during fetch"):
            triage.setup(pr, self.root)

    def test_graphql_partial_error_does_not_write_a_snapshot(self) -> None:
        self.api_error = [{"message": "Access denied"}]
        path = self.parent / "snapshot.json"
        status, stdout, stderr = self.invoke(triage.main, "prepare", URL, "--output", str(path))
        self.assertEqual(status, 1)
        self.assertIn("GraphQL errors", stderr)
        self.assertEqual(stdout, "")
        self.assertFalse(path.exists())

    def test_local_verification_checks_content_not_only_status(self) -> None:
        triage.git(self.root, "checkout", "feature")
        for name in ("app.txt", "untracked.txt"):
            with self.subTest(name=name):
                path = self.root / name
                path.write_text("first edit\n", encoding="utf-8")
                snapshot = self.snapshot()
                path.write_text("other edit\n", encoding="utf-8")
                self.assertEqual(triage.local_state(self.root)["status"], snapshot["checkout"]["state"]["status"])
                with self.assertRaisesRegex(triage.TriageError, "file contents changed"):
                    triage.verify(snapshot)

    def test_fingerprint_includes_dirty_initialized_submodule_contents(self) -> None:
        triage.git(self.root, "-c", "protocol.file.allow=always", "submodule", "add", "-b", "feature", str(self.remote), "vendor")
        path = self.root / "vendor" / "app.txt"
        path.write_text("first edit\n", encoding="utf-8")
        before = triage.local_state(self.root)
        path.write_text("other edit\n", encoding="utf-8")
        after = triage.local_state(self.root)
        self.assertEqual(before["status"], after["status"])
        self.assertNotEqual(before["fingerprint"], after["fingerprint"])

    def test_no_unresolved_threads_is_a_complete_verifiable_snapshot(self) -> None:
        self.thread_pages = {None: connection([], 0)}
        snapshot = self.snapshot()
        self.assertEqual(snapshot["threads"], [])
        results = {"schema_version": 1, "snapshot_id": snapshot["snapshot_id"], "assessments": []}
        self.assertEqual(sum(validator.validate(snapshot, results).values()), 0)
        triage.verify(snapshot)

    def test_verification_detects_head_reply_edit_and_resolution_changes(self) -> None:
        snapshot = self.snapshot()
        original_sha = self.sha
        self.sha = "0" * 40
        with self.assertRaisesRegex(triage.TriageError, "PR head/metadata changed"):
            triage.verify(snapshot)
        self.sha = original_sha
        original_pages = copy.deepcopy(self.comment_pages)
        for change in ("reply", "edit", "resolved"):
            with self.subTest(change=change):
                if change == "reply":
                    self.comment_pages[("T2", None)] = connection([comment("C3"), comment("C4")], 2)
                elif change == "edit":
                    self.comment_pages[("T2", None)]["nodes"][0]["body"] = "A revised concern."
                else:
                    self.thread_pages["threads-next"]["nodes"][0]["isResolved"] = True
                with self.assertRaisesRegex(triage.TriageError, "threads or comments changed"):
                    triage.verify(snapshot)
                self.comment_pages = copy.deepcopy(original_pages)

    def test_result_coverage_and_required_evidence(self) -> None:
        snapshot = self.snapshot()
        results = self.results(snapshot)
        self.assertEqual(validator.validate(snapshot, results)["valid"], 1)
        invalid = copy.deepcopy(results)
        invalid["assessments"][0]["status"] = "invalid"
        self.assertEqual(validator.validate(snapshot, invalid)["invalid"], 1)
        mutations = [
            ("Unsupported results schema", lambda data: data.update(schema_version=True)),
            ("Missing assessments", lambda data: data["assessments"].pop()),
            ("Duplicate assessment", lambda data: data["assessments"].append(data["assessments"][0])),
            ("Unknown comment", lambda data: data["assessments"][0].update(comment_id="unknown")),
            ("different snapshot", lambda data: data.update(snapshot_id="wrong")),
            ("evidence must be a nonempty", lambda data: data["assessments"][0].update(evidence=[])),
            ("assumptions must be a nonempty", lambda data: data["assessments"][0].update(assumptions=[])),
            ("blocker must be nonempty", lambda data: data["assessments"][2].pop("blocker")),
            ("reason must be nonempty", lambda data: data["assessments"][1].pop("reason")),
            ("line does not exist", lambda data: data["assessments"][0]["evidence"][0].update(line=500)),
            ("repository-relative", lambda data: data["assessments"][0]["evidence"][0].update(path="../outside")),
        ]
        for message, mutate in mutations:
            with self.subTest(message=message):
                data = copy.deepcopy(results)
                mutate(data)
                with self.assertRaisesRegex(triage.TriageError, message):
                    validator.validate(snapshot, data)

    def test_prepare_refuses_source_tree_output_and_existing_snapshots(self) -> None:
        for path in (self.root / "snapshot.json", self.parent / "existing.json"):
            with self.subTest(path=path):
                if path.parent == self.parent:
                    path.write_text("preserve", encoding="utf-8")
                status, _, _ = self.invoke(triage.main, "prepare", URL, "--output", str(path))
                self.assertEqual(status, 1)
                self.assertNotIn(["gh", "pr", "checkout", URL], self.calls)
                if path.exists():
                    self.assertEqual(path.read_text(), "preserve")


class PaginationTests(unittest.TestCase):
    def test_rejects_missing_pages_duplicate_nodes_and_repeated_cursors(self) -> None:
        cases = [
            [connection([{"id": "C1"}], 2)],
            [connection([{"id": "C1"}], 2, "next"), connection([{"id": "C1"}], 2)],
            [connection([{"id": "C1"}], 3, "next"), connection([{"id": "C2"}], 3, "next")],
            [connection([{"id": "C1"}], 2, "next"), connection([{"id": "C2"}], 3)],
        ]
        for responses in cases:
            with self.subTest(responses=responses):
                with self.assertRaises(triage.TriageError):
                    triage.pages(unittest.mock.Mock(side_effect=responses))

    def test_rejects_malformed_urls_before_running_commands(self) -> None:
        for url in ("7", "http://github.com/acme/widget/pull/7", "https://token@github.com/acme/widget/pull/7", "https://github.com/acme/widget/issues/7"):
            with self.subTest(url=url), self.assertRaises(triage.TriageError):
                triage.parse_url(url)


if __name__ == "__main__":
    unittest.main()
