#!/usr/bin/env python3
"""Build the preview batch from a fully classified inventory snapshot."""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tempfile
from pathlib import Path
from typing import Any


REPOSITORY_PATTERN = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
HEAD_SHA_PATTERN = re.compile(r"^[0-9a-fA-F]{40}$")


class SnapshotError(ValueError):
    """Raised when classification data is incomplete or inconsistent."""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SnapshotError(message)


def build_batch(snapshot: Any) -> list[str]:
    require(isinstance(snapshot, dict), "snapshot root must be an object")
    schema_version = snapshot.get("schema_version")
    require(
        isinstance(schema_version, int)
        and not isinstance(schema_version, bool)
        and schema_version == 1,
        "schema_version must be 1",
    )
    repositories = snapshot.get("repositories")
    require(isinstance(repositories, list), "repositories must be an array")
    discovery_errors = snapshot.get("discovery_errors")
    require(isinstance(discovery_errors, list), "discovery_errors must be an array")
    require(not discovery_errors, "repository discovery has errors; refusing to prepare preview")

    rows: list[tuple[str, int, str, str]] = []
    seen_repositories: set[str] = set()
    seen_pull_requests: set[tuple[str, int]] = set()
    for repo_index, repository in enumerate(repositories):
        prefix = f"repositories[{repo_index}]"
        require(isinstance(repository, dict), f"{prefix} must be an object")
        name = repository.get("name")
        require(
            isinstance(name, str) and REPOSITORY_PATTERN.fullmatch(name) is not None,
            f"{prefix}.name is invalid",
        )
        require(name not in seen_repositories, f"duplicate repository: {name}")
        seen_repositories.add(name)
        require(
            repository.get("inventory_error") is None,
            f"{name}: repository inventory has an error",
        )
        pull_requests = repository.get("pull_requests")
        require(isinstance(pull_requests, list), f"{prefix}.pull_requests must be an array")

        for pr_index, pull_request in enumerate(pull_requests):
            pr_prefix = f"{prefix}.pull_requests[{pr_index}]"
            require(isinstance(pull_request, dict), f"{pr_prefix} must be an object")
            number = pull_request.get("number")
            require(
                isinstance(number, int) and not isinstance(number, bool) and number > 0,
                f"{pr_prefix}.number must be a positive integer",
            )
            pr_key = (name, number)
            require(pr_key not in seen_pull_requests, f"duplicate pull request: {name}#{number}")
            seen_pull_requests.add(pr_key)

            eligibility = pull_request.get("eligibility")
            require(
                isinstance(eligibility, str)
                and eligibility in {"eligible", "excluded"},
                f"{name}#{number}: eligibility must be classified as eligible or excluded",
            )
            if eligibility == "excluded":
                reason = pull_request.get("eligibility_reason")
                require(
                    isinstance(reason, str) and bool(reason.strip()),
                    f"{name}#{number}: excluded PR needs an eligibility reason",
                )
                continue

            require(
                pull_request.get("eligibility_reason") is None,
                f"{name}#{number}: eligible PR must not have an exclusion reason",
            )
            head_sha = pull_request.get("head_sha")
            require(
                isinstance(head_sha, str) and HEAD_SHA_PATTERN.fullmatch(head_sha) is not None,
                f"{name}#{number}: eligible PR needs a classified 40-character head SHA",
            )
            require_checks = pull_request.get("require_checks")
            require(
                isinstance(require_checks, bool),
                f"{name}#{number}: require_checks must be a boolean",
            )
            rows.append(
                (name, number, "yes" if require_checks else "no", head_sha)
            )

    rows.sort(key=lambda row: (row[0], row[1]))
    return ["\t".join((repo, str(number), checks, head_sha)) for repo, number, checks, head_sha in rows]


def write_atomic(output: Path, contents: str) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary_path: str | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=output.parent,
            prefix=f".{output.name}.",
            delete=False,
        ) as temporary_file:
            temporary_path = temporary_file.name
            temporary_file.write(contents)
            temporary_file.flush()
            os.fsync(temporary_file.fileno())
        os.replace(temporary_path, output)
    except OSError:
        if temporary_path is not None:
            try:
                os.unlink(temporary_path)
            except FileNotFoundError:
                pass
        raise


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Build the Dependabot preview TSV from a classified inventory snapshot."
    )
    parser.add_argument("snapshot", type=Path, help="inventory/report JSON snapshot")
    parser.add_argument("output", type=Path, help="preview-batch.tsv output path")
    args = parser.parse_args()

    try:
        snapshot = json.loads(args.snapshot.read_text(encoding="utf-8"))
        rows = build_batch(snapshot)
        contents = "\n".join(rows)
        if rows:
            contents += "\n"
        write_atomic(args.output, contents)
    except (OSError, json.JSONDecodeError, SnapshotError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1

    print(f"Prepared {len(rows)} preview row(s) in {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
