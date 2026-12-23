#!/usr/bin/env python3
"""Render a validated Dependabot preview snapshot as Markdown."""

from __future__ import annotations

import argparse
import json
import re
import sys
from datetime import datetime
from pathlib import Path
from typing import Any


REPOSITORY_PATTERN = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
HEAD_SHA_PATTERN = re.compile(r"^[0-9a-fA-F]{40}$")
MERGE_METHODS = {"squash", "merge", "rebase"}
CHECK_RESULTS = {"pass", "fail", "pending", "skipping", "cancel", "unknown"}
CHECK_STATUSES = {
    "passed",
    "none",
    "failed",
    "pending",
    "unreadable",
    "not_checked",
}
PREVIEW_STATUSES = {"ready", "blocked", "not_run"}


class SnapshotError(ValueError):
    """Raised when a preview snapshot is incomplete or inconsistent."""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SnapshotError(message)


def require_string(value: Any, field: str, *, allow_empty: bool = False) -> str:
    require(isinstance(value, str), f"{field} must be a string")
    require(allow_empty or bool(value.strip()), f"{field} must not be empty")
    require("\n" not in value and "\r" not in value, f"{field} must be one line")
    return value


def validate_snapshot(data: Any) -> dict[str, Any]:
    require(isinstance(data, dict), "snapshot root must be an object")
    schema_version = data.get("schema_version")
    require(
        isinstance(schema_version, int)
        and not isinstance(schema_version, bool)
        and schema_version == 1,
        "schema_version must be 1",
    )
    require_string(data.get("organization"), "organization")
    require_string(data.get("team"), "team")
    require_string(data.get("team_name"), "team_name")
    require_string(data.get("topic"), "topic", allow_empty=True)
    captured_at = require_string(data.get("captured_at"), "captured_at")
    try:
        parsed_generated_at = datetime.fromisoformat(captured_at.replace("Z", "+00:00"))
    except ValueError as error:
        raise SnapshotError("captured_at must be an ISO 8601 timestamp") from error
    require(
        parsed_generated_at.tzinfo is not None,
        "captured_at must include a timezone",
    )

    discovery_errors = data.get("discovery_errors")
    require(isinstance(discovery_errors, list), "discovery_errors must be an array")
    for index, error in enumerate(discovery_errors):
        require_string(error, f"discovery_errors[{index}]")

    repositories = data.get("repositories")
    require(isinstance(repositories, list), "repositories must be an array")
    seen_repositories: set[str] = set()
    seen_pull_requests: set[tuple[str, int]] = set()
    for repo_index, repository in enumerate(repositories):
        prefix = f"repositories[{repo_index}]"
        require(isinstance(repository, dict), f"{prefix} must be an object")
        name = require_string(repository.get("name"), f"{prefix}.name")
        require(REPOSITORY_PATTERN.fullmatch(name) is not None, f"{prefix}.name is invalid")
        require(name not in seen_repositories, f"duplicate repository: {name}")
        seen_repositories.add(name)

        merge_method = repository.get("merge_method")
        require(
            merge_method is None
            or (isinstance(merge_method, str) and merge_method in MERGE_METHODS),
            f"{prefix}.merge_method must be squash, merge, rebase, or null",
        )
        inventory_error = repository.get("inventory_error")
        require(
            inventory_error is None or isinstance(inventory_error, str),
            f"{prefix}.inventory_error must be a string or null",
        )
        if inventory_error is not None:
            require_string(inventory_error, f"{prefix}.inventory_error")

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
            require_string(pull_request.get("title"), f"{pr_prefix}.title")

            head_sha = pull_request.get("head_sha")
            require(
                head_sha is None
                or (isinstance(head_sha, str) and HEAD_SHA_PATTERN.fullmatch(head_sha) is not None),
                f"{pr_prefix}.head_sha must be a 40-character SHA or null",
            )

            eligibility = pull_request.get("eligibility")
            require(
                isinstance(eligibility, str)
                and eligibility in {"eligible", "excluded"},
                f"{pr_prefix}.eligibility must be eligible or excluded",
            )
            eligibility_reason = pull_request.get("eligibility_reason")
            require(
                eligibility_reason is None or isinstance(eligibility_reason, str),
                f"{pr_prefix}.eligibility_reason must be a string or null",
            )
            if eligibility == "excluded":
                require(
                    isinstance(eligibility_reason, str) and bool(eligibility_reason.strip()),
                    f"{pr_prefix}.eligibility_reason is required for excluded PRs",
                )
                require_string(eligibility_reason, f"{pr_prefix}.eligibility_reason")
            else:
                require(
                    eligibility_reason is None,
                    f"{pr_prefix}.eligibility_reason must be null for eligible PRs",
                )

            require_checks = pull_request.get("require_checks")
            require(isinstance(require_checks, bool), f"{pr_prefix}.require_checks must be a boolean")
            preview_status = pull_request.get("preview_status")
            require(
                isinstance(preview_status, str) and preview_status in PREVIEW_STATUSES,
                f"{pr_prefix}.preview_status is invalid",
            )
            preview_reason = pull_request.get("preview_reason")
            require(
                preview_reason is None or isinstance(preview_reason, str),
                f"{pr_prefix}.preview_reason must be a string or null",
            )
            route = pull_request.get("route")
            require(
                route is None
                or (
                    isinstance(route, str)
                    and (route in MERGE_METHODS or route == "merge queue")
                ),
                f"{pr_prefix}.route is invalid",
            )
            checks_status = pull_request.get("checks_status")
            require(
                isinstance(checks_status, str) and checks_status in CHECK_STATUSES,
                f"{pr_prefix}.checks_status is invalid",
            )
            checks = pull_request.get("checks")
            require(isinstance(checks, list), f"{pr_prefix}.checks must be an array")
            for check_index, check in enumerate(checks):
                check_prefix = f"{pr_prefix}.checks[{check_index}]"
                require(isinstance(check, dict), f"{check_prefix} must be an object")
                require_string(check.get("name"), f"{check_prefix}.name")
                require(
                    isinstance(check.get("result"), str)
                    and check["result"] in CHECK_RESULTS,
                    f"{check_prefix}.result is invalid",
                )
            if checks_status == "failed":
                require(
                    any(check["result"] in {"fail", "skipping", "cancel"} for check in checks),
                    f"{pr_prefix}: failed checks must include a non-passing result",
                )
            elif checks_status == "pending":
                require(
                    any(check["result"] == "pending" for check in checks),
                    f"{pr_prefix}: pending checks must include a pending result",
                )
            elif checks_status in {"none", "unreadable", "not_checked"}:
                require(
                    not checks,
                    f"{pr_prefix}: checks must be empty when status is {checks_status}",
                )

            if eligibility == "excluded":
                require(
                    preview_status == "not_run"
                    and preview_reason is None
                    and route is None
                    and checks_status == "not_checked"
                    and not checks,
                    f"{pr_prefix}: excluded PRs must not have preview or CI results",
                )
                continue

            require(
                preview_status != "not_run",
                f"{pr_prefix}: eligible PRs must have a preview outcome",
            )
            if preview_status == "ready":
                require(preview_reason is None, f"{pr_prefix}.preview_reason must be null when ready")
                require(route is not None, f"{pr_prefix}.route is required when ready")
                require(
                    checks_status in {"passed", "none"},
                    f"{pr_prefix}: ready previews require passing checks or no reported checks",
                )
                if require_checks:
                    require(
                        checks_status == "passed",
                        f"{pr_prefix}: required checks must be reported and pass",
                    )
                if checks_status == "passed":
                    require(bool(checks), f"{pr_prefix}: passed checks must include results")
                    require(
                        all(check["result"] == "pass" for check in checks),
                        f"{pr_prefix}: every reported check must pass",
                    )
                else:
                    require(not checks, f"{pr_prefix}: checks must be empty when none were reported")
            else:
                require(
                    isinstance(preview_reason, str) and bool(preview_reason.strip()),
                    f"{pr_prefix}.preview_reason is required for blocked previews",
                )
                require_string(preview_reason, f"{pr_prefix}.preview_reason")

    return data


def markdown_escape(text: str) -> str:
    text = " ".join(text.split())
    return re.sub(r"([\\`*_{}\[\]()#+.!|>])", r"\\\1", text)


def check_summary(pull_request: dict[str, Any]) -> str:
    status = pull_request["checks_status"]
    checks = pull_request["checks"]
    if status == "none":
        return "no checks reported"
    if status == "passed":
        return f"{len(checks)} check{'s' if len(checks) != 1 else ''} passed"
    if status == "not_checked":
        return "checks not run"
    if checks:
        results = ", ".join(
            f"{markdown_escape(check['name'])}: {check['result']}" for check in checks
        )
        return results
    return f"checks {status}"


def render_report(snapshot: dict[str, Any]) -> str:
    repositories = sorted(snapshot["repositories"], key=lambda item: item["name"])
    pull_requests = [
        (repository, pull_request)
        for repository in repositories
        for pull_request in sorted(
            repository["pull_requests"], key=lambda item: item["number"]
        )
    ]
    ready = [
        item
        for item in pull_requests
        if item[1]["eligibility"] == "eligible"
        and item[1]["preview_status"] == "ready"
    ]
    blocked = [
        item
        for item in pull_requests
        if item[1]["eligibility"] == "eligible"
        and item[1]["preview_status"] == "blocked"
    ]
    excluded = [
        item for item in pull_requests if item[1]["eligibility"] == "excluded"
    ]
    no_pull_requests = [
        repository
        for repository in repositories
        if not repository["pull_requests"] and repository["inventory_error"] is None
    ]
    inventory_errors = [
        f"{repository['name']}: {repository['inventory_error']}"
        for repository in repositories
        if repository["inventory_error"] is not None
    ]
    no_merge_methods = [
        f"{repository['name']}: no enabled merge method"
        for repository in repositories
        if repository["merge_method"] is None and repository["inventory_error"] is None
    ]
    errors = [
        *snapshot["discovery_errors"],
        *inventory_errors,
        *no_merge_methods,
    ]

    topic = snapshot["topic"] or "all repositories"
    lines = [
        f"# Dependabot preview: {markdown_escape(snapshot['organization'])} / "
        f"{markdown_escape(snapshot['team_name'])} ({markdown_escape(snapshot['team'])})",
        "",
        f"- Topic filter: {markdown_escape(topic)}",
        f"- Inventory captured: {markdown_escape(snapshot['captured_at'])}",
        f"- Repositories enumerated: {len(repositories)}",
        f"- Inventory completeness: {'incomplete' if snapshot['discovery_errors'] or inventory_errors else 'complete'}",
        f"- Open Dependabot PRs: {len(pull_requests)} "
        f"(would proceed: {len(ready)}, blocked: {len(blocked)}, excluded: {len(excluded)})",
        "- Approval does not guarantee merge; GitHub repository rules may still reject or queue it.",
        "",
        "## Would approve and merge or enqueue",
    ]
    if ready:
        for repository, pull_request in ready:
            url = f"https://github.com/{repository['name']}/pull/{pull_request['number']}"
            title = markdown_escape(pull_request["title"])
            route = markdown_escape(pull_request["route"])
            if pull_request["route"] == "merge queue":
                action = "would approve and enqueue through the merge queue"
            else:
                action = f"would approve and attempt merge via {route}"
            lines.append(
                f"- **{markdown_escape(repository['name'])}** — "
                f"[#{pull_request['number']} {title}]({url}) — "
                f"{action}; "
                f"{check_summary(pull_request)}."
            )
    else:
        lines.append("- None.")

    lines.extend(["", "## Blocked"])
    if blocked:
        for repository, pull_request in blocked:
            url = f"https://github.com/{repository['name']}/pull/{pull_request['number']}"
            title = markdown_escape(pull_request["title"])
            reason = markdown_escape(pull_request["preview_reason"])
            lines.append(
                f"- **{markdown_escape(repository['name'])}** — "
                f"[#{pull_request['number']} {title}]({url}) — blocked: {reason} "
                f"({check_summary(pull_request)})."
            )
    else:
        lines.append("- None.")

    lines.extend(["", "## Excluded"])
    if excluded:
        for repository, pull_request in excluded:
            url = f"https://github.com/{repository['name']}/pull/{pull_request['number']}"
            title = markdown_escape(pull_request["title"])
            reason = markdown_escape(pull_request["eligibility_reason"])
            lines.append(
                f"- **{markdown_escape(repository['name'])}** — "
                f"[#{pull_request['number']} {title}]({url}) — excluded: {reason}."
            )
    else:
        lines.append("- None.")

    lines.extend(["", "## Repositories with no open Dependabot PRs"])
    if no_pull_requests:
        lines.extend(f"- {markdown_escape(repository['name'])}" for repository in no_pull_requests)
    else:
        lines.append("- None.")

    lines.extend(["", "## Discovery, inventory, and repository issues"])
    if errors:
        lines.extend(f"- {markdown_escape(error)}" for error in errors)
    else:
        lines.append("- None.")

    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Render a validated Dependabot preview JSON snapshot as Markdown."
    )
    parser.add_argument("snapshot", type=Path, help="preview report JSON snapshot")
    parser.add_argument(
        "output",
        nargs="?",
        type=Path,
        help="Markdown output path (default: standard output)",
    )
    args = parser.parse_args()

    try:
        data = json.loads(args.snapshot.read_text(encoding="utf-8"))
        snapshot = validate_snapshot(data)
        report = render_report(snapshot)
        if args.output is None:
            sys.stdout.write(report)
        else:
            args.output.write_text(report, encoding="utf-8")
    except (OSError, json.JSONDecodeError, SnapshotError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
