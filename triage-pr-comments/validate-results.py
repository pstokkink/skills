#!/usr/bin/env python3
"""Validate complete comment coverage and recheck the triage snapshot."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

from triage import TriageError, load_snapshot, require, verify


def text(value: Any, field: str) -> None:
    require(isinstance(value, str) and bool(value.strip()), f"{field} must be nonempty text.")


def validate(snapshot: dict[str, Any], results: Any) -> dict[str, int]:
    require(
        isinstance(results, dict)
        and type(results.get("schema_version")) is int and results["schema_version"] == 1,
        "Unsupported results schema.",
    )
    require(results.get("snapshot_id") == snapshot["snapshot_id"], "Results belong to a different snapshot.")
    comments = {
        comment["id"]
        for thread in snapshot["threads"]
        for comment in thread["comments"]
    }
    assessments = results.get("assessments")
    require(isinstance(assessments, list), "assessments must be an array.")
    seen: set[str] = set()
    counts = dict.fromkeys(("valid", "invalid", "blocked", "contextual"), 0)
    root = Path(snapshot["checkout"]["directory"]).resolve()
    for item in assessments:
        require(isinstance(item, dict), "Each assessment must be an object.")
        comment_id = item.get("comment_id")
        require(isinstance(comment_id, str) and comment_id in comments, f"Unknown comment ID: {comment_id}.")
        require(comment_id not in seen, f"Duplicate assessment: {comment_id}.")
        seen.add(comment_id)
        status = item.get("status")
        require(isinstance(status, str) and status in counts, f"Invalid assessment status: {status}.")
        counts[status] += 1
        if status == "contextual":
            text(item.get("reason"), f"{comment_id}.reason")
            continue
        text(item.get("problem"), f"{comment_id}.problem")
        require("\n" not in item["problem"] and "\r" not in item["problem"], "Problem must be one line.")
        if status == "blocked":
            text(item.get("blocker"), f"{comment_id}.blocker")
            continue
        for field in ("reasoning", "solution", "verification"):
            text(item.get(field), f"{comment_id}.{field}")
        assumptions = item.get("assumptions")
        require(isinstance(assumptions, list) and bool(assumptions), f"{comment_id}.assumptions must be a nonempty array.")
        for assumption in assumptions:
            text(assumption, f"{comment_id}.assumptions[]")
        evidence = item.get("evidence")
        require(isinstance(evidence, list) and bool(evidence), f"{comment_id}.evidence must be a nonempty array.")
        for location in evidence:
            require(isinstance(location, dict), "Evidence must be an object.")
            text(location.get("path"), "evidence.path")
            relative = Path(location["path"])
            path = (root / relative).resolve()
            require(not relative.is_absolute() and path.is_relative_to(root), "Evidence must name a repository-relative file.")
            require(path.is_file(), f"Evidence file does not exist: {path}.")
            line = location.get("line")
            require(type(line) is int and line > 0, "Evidence line must be a positive integer.")
            with path.open("rb") as source:
                require(line <= sum(1 for _ in source), f"Evidence line does not exist: {path}:{line}.")
            text(location.get("explanation"), "evidence.explanation")
    require(seen == comments, f"Missing assessments: {', '.join(sorted(comments - seen))}.")
    return counts


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("results", type=Path)
    args = parser.parse_args()
    try:
        snapshot = load_snapshot(args.snapshot)
        results = json.loads(args.results.read_text(encoding="utf-8"))
        counts = validate(snapshot, results)
        verify(snapshot)
        print(json.dumps({
            "verified": True, "snapshot_id": snapshot["snapshot_id"], "counts": counts,
        }, indent=2))
    except (TriageError, OSError, ValueError, KeyError, TypeError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
