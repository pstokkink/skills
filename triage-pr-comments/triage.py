#!/usr/bin/env python3
"""Prepare a PR checkout and capture or verify an unresolved-review snapshot."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable
from urllib.parse import urlsplit


THREADS_QUERY = """
query Threads($owner: String!, $repo: String!, $number: Int!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $cursor) {
        totalCount
        nodes { id isResolved isOutdated path line originalLine }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
}
"""
COMMENTS_QUERY = """
query Comments($id: ID!, $cursor: String) {
  node(id: $id) {
    ... on PullRequestReviewThread {
      comments(first: 100, after: $cursor) {
        totalCount
        nodes {
          id url body createdAt updatedAt author { login }
          path line originalLine diffHunk
        }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
}
"""


class TriageError(ValueError):
    """An explicit setup, retrieval, or verification failure."""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise TriageError(message)


def run(
    args: list[str], cwd: Path, *, input_text: str | None = None
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args, cwd=cwd, input=input_text, text=True, capture_output=True,
        env={**os.environ, "LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0", "GH_PROMPT_DISABLED": "1"},
        check=False,
    )


def checked(args: list[str], cwd: Path, *, input_text: str | None = None) -> str:
    result = run(args, cwd, input_text=input_text)
    if result.returncode:
        raise TriageError(f"{' '.join(args[:3])} failed: {result.stderr.strip()}")
    return result.stdout


def git(cwd: Path, *args: str) -> str:
    return checked(["git", "--no-pager", *args], cwd)


def digest(value: Any) -> str:
    return hashlib.sha256(
        json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode()
    ).hexdigest()


def parse_url(url: str) -> dict[str, Any]:
    parsed = urlsplit(url)
    require(
        parsed.scheme == "https"
        and parsed.netloc == parsed.hostname
        and re.fullmatch(r"[A-Za-z0-9.-]+", parsed.netloc) is not None,
        "Provide an HTTPS GitHub PR URL without credentials or a port.",
    )
    match = re.fullmatch(r"/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)/?", parsed.path)
    require(match is not None, "Expected https://HOST/OWNER/REPO/pull/NUMBER.")
    assert match is not None
    owner, repo, number = match.groups()
    require(owner not in {".", ".."} and repo not in {".", ".."}, "Invalid repository.")
    host = parsed.netloc.lower()
    return {
        "host": host, "owner": owner, "repository": repo, "number": int(number),
        "url": f"https://{host}/{owner}/{repo}/pull/{number}",
    }


def api(pr: dict[str, Any], cwd: Path, endpoint: str, payload: Any = None) -> Any:
    args = ["gh", "api", "--hostname", pr["host"], endpoint]
    if payload is not None:
        args.extend(["--input", "-"])
    data = json.loads(checked(
        args, cwd, input_text=None if payload is None else json.dumps(payload)
    ))
    require(isinstance(data, dict), "GitHub returned a non-object response.")
    require(not data.get("errors"), f"GitHub GraphQL errors: {data.get('errors')}")
    return data


def metadata(identity: dict[str, Any], cwd: Path) -> dict[str, Any]:
    data = api(
        identity, cwd,
        f"repos/{identity['owner']}/{identity['repository']}/pulls/{identity['number']}",
    )
    require(data.get("number") == identity["number"], "GitHub returned a different PR.")
    head, base = data["head"], data["base"]
    require(head.get("repo") is not None, "The PR head repository is unavailable.")
    head_repo, base_repo = head["repo"]["full_name"], base["repo"]["full_name"]
    for repo in (head_repo, base_repo):
        require(
            isinstance(repo, str) and re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo) is not None,
            "Invalid repository in GitHub metadata.",
        )
    require(
        base_repo.lower() == f"{identity['owner']}/{identity['repository']}".lower(),
        "GitHub returned a different base repository.",
    )
    require(re.fullmatch(r"[0-9a-f]{40}", head["sha"]) is not None, "Invalid PR head SHA.")
    require(
        run(["git", "check-ref-format", "--branch", head["ref"]], cwd).returncode == 0,
        "Invalid PR head branch.",
    )
    return {
        **identity, "base_repository": base_repo, "head_repository": head_repo,
        "head_branch": head["ref"], "head_sha": head["sha"],
    }


def repository_id(url: str) -> tuple[str, str] | None:
    if "://" not in url:
        match = re.fullmatch(r"(?:[^@/:]+@)?([^/:]+):(.+)", url)
        if not match:
            return None
        host, path = match.groups()
    else:
        parsed = urlsplit(url)
        host, path = parsed.hostname, parsed.path
        if host is None:
            return None
    path = path.strip("/")
    if path.endswith(".git"):
        path = path[:-4]
    return host.lower(), path.lower()


def matching_remote(pr: dict[str, Any], cwd: Path) -> tuple[str, str]:
    matches = []
    for remote in sorted(git(cwd, "remote").splitlines()):
        identity = repository_id(git(cwd, "remote", "get-url", remote).strip())
        if identity == (pr["host"], pr["base_repository"].lower()):
            matches.append((0, remote, f"refs/pull/{pr['number']}/head"))
        elif identity == (pr["host"], pr["head_repository"].lower()):
            matches.append((1, remote, f"refs/heads/{pr['head_branch']}"))
    require(bool(matches), "No remote matches the PR base or head repository; use the correct checkout.")
    _, remote, ref = sorted(matches)[0]
    return remote, ref


def local_state(cwd: Path) -> dict[str, Any]:
    branch = run(["git", "symbolic-ref", "--quiet", "--short", "HEAD"], cwd)
    require(branch.returncode in {0, 1}, branch.stderr)
    index = git(cwd, "ls-files", "--stage", "-z")
    paths = git(cwd, "ls-files", "--cached", "--others", "--exclude-standard", "-z")
    files = []
    for name in sorted(set(paths.split("\0")) - {""}):
        path = cwd / name
        if path.is_symlink():
            content = {"symlink": os.readlink(path)}
        elif path.is_file():
            hasher = hashlib.sha256()
            with path.open("rb") as source:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    hasher.update(chunk)
            content = {"sha256": hasher.hexdigest()}
        elif path.is_dir() and (path / ".git").exists():
            content = {"submodule": local_state(path)}
        else:
            require(not path.exists() or path.is_dir(), f"Unsupported file type: {path}")
            content = {"missing_or_uninitialized": True}
        files.append([name, content])
    return {
        "head_sha": git(cwd, "rev-parse", "HEAD").strip(),
        "branch": branch.stdout.strip() if branch.returncode == 0 else None,
        "status": git(cwd, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"),
        "fingerprint": digest({"index": index, "files": files}),
    }


def branch_exists(cwd: Path, branch: str) -> bool:
    result = run(["git", "show-ref", "--verify", "--quiet", f"refs/heads/{branch}"], cwd)
    require(result.returncode in {0, 1}, result.stderr)
    return result.returncode == 0


def protect_ignored_files(cwd: Path, head_sha: str) -> None:
    ignored = set(git(cwd, "ls-files", "--others", "--ignored", "--exclude-standard", "-z").split("\0")) - {""}
    if not ignored:
        return
    target = set(git(cwd, "ls-tree", "-r", "--name-only", "-z", head_sha).split("\0")) - {""}
    target_directories = {
        str(parent) for name in target for parent in Path(name).parents
    } - {"."}
    for name in ignored:
        ancestors = {str(parent) for parent in Path(name).parents} - {"."}
        require(
            name not in target and name not in target_directories and not ancestors.intersection(target),
            f"Ignored local file could be overwritten by checkout/update: {name}; ask the user.",
        )


def setup(pr: dict[str, Any], root: Path) -> dict[str, Any]:
    before = local_state(root)
    require(not git(root, "ls-files", "--unmerged"), "Resolve the current merge conflicts first.")
    for operation in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG"):
        path = Path(git(root, "rev-parse", "--git-path", operation).strip())
        require(not (root / path).exists(), f"Finish the in-progress Git operation: {operation}.")
    remote, ref = matching_remote(pr, root)
    git(root, "fetch", "--no-tags", "--", remote, ref)
    require(
        git(root, "rev-parse", "FETCH_HEAD").strip() == pr["head_sha"],
        "PR head changed during fetch; run prepare again.",
    )
    if before["head_sha"] != pr["head_sha"]:
        protect_ignored_files(root, pr["head_sha"])
    on_worktree_branch = (
        before["branch"] is not None
        and re.fullmatch(rf"triage/pr-{pr['number']}-[1-9][0-9]*", before["branch"]) is not None
    )
    branch = before["branch"] if on_worktree_branch else pr["head_branch"]
    if branch_exists(root, branch):
        local_head = git(root, "rev-parse", f"refs/heads/{branch}").strip()
        if local_head != pr["head_sha"]:
            ancestry = run(["git", "merge-base", "--is-ancestor", local_head, pr["head_sha"]], root)
            require(ancestry.returncode in {0, 1}, ancestry.stderr)
            require(ancestry.returncode == 0, "Local PR branch is ahead or diverged; ask the user before proceeding.")
            require(not before["status"], "Updating the PR branch requires a clean worktree; ask the user.")
    cwd, blocker, expected_branch = root, None, branch
    if before["branch"] != branch:
        result = run(["gh", "pr", "checkout", pr["url"]], root)
        if result.returncode:
            stderr = result.stderr
            worktrees = git(root, "worktree", "list", "--porcelain", "-z").split("\0")
            occupied = (
                f"branch refs/heads/{branch}" in worktrees
                and any(marker in stderr for marker in (
                    "already checked out at", "already used by worktree at",
                    "refusing to fetch into branch",
                ))
            )
            edits_blocked = bool(before["status"]) and any(
                marker in stderr for marker in (
                    "Your local changes to the following files would be overwritten by checkout",
                    "The following untracked working tree files would be overwritten by checkout",
                )
            )
            require(occupied or edits_blocked, f"PR checkout failed: {stderr.strip()}")
            require(local_state(root) == before, "Failed checkout changed local state; inspect it before proceeding.")
            blocker = stderr.strip()
            registered_paths = {
                Path(field.removeprefix("worktree ")).resolve()
                for field in worktrees if field.startswith("worktree ")
            }
            for suffix in range(1, 1001):
                name = f"triage/pr-{pr['number']}-{suffix}"
                candidate = root.parent / f"{root.name}-pr-{pr['number']}-{suffix}"
                if (
                    not candidate.exists() and not candidate.is_symlink()
                    and candidate not in registered_paths and not branch_exists(root, name)
                ):
                    cwd = candidate
                    git(root, "worktree", "add", "-b", name, str(cwd), pr["head_sha"])
                    expected_branch = name
                    break
            else:
                raise TriageError("No unused worktree path/branch among suffixes 1..1000.")
    if git(cwd, "rev-parse", "HEAD").strip() != pr["head_sha"]:
        require(not local_state(cwd)["status"], "Fast-forward requires a clean worktree; ask the user.")
        git(cwd, "-c", "core.hooksPath=/dev/null", "merge", "--ff-only", pr["head_sha"])
    state = local_state(cwd)
    require(
        state["head_sha"] == pr["head_sha"] and state["branch"] == expected_branch,
        "PR checkout verification failed.",
    )
    return {
        "directory": str(cwd), "original_directory": str(root),
        "created_worktree": cwd != root, "checkout_blocker": blocker, "state": state,
    }


def pages(fetch: Callable[[str | None], dict[str, Any]]) -> list[dict[str, Any]]:
    nodes: list[dict[str, Any]] = []
    cursor = None
    seen_cursors: set[str] = set()
    seen_ids: set[str] = set()
    total = None
    while True:
        connection = fetch(cursor)
        count = connection["totalCount"]
        require(type(count) is int and count >= 0, "Invalid GraphQL totalCount.")
        require(total is None or total == count, "Connection changed during pagination; retry.")
        total = count
        require(isinstance(connection["nodes"], list), "Missing GraphQL nodes.")
        for node in connection["nodes"]:
            require(isinstance(node, dict) and isinstance(node.get("id"), str), "Missing GraphQL node ID.")
            require(node["id"] not in seen_ids, "Duplicate GraphQL node; retry the snapshot.")
            seen_ids.add(node["id"])
            nodes.append(node)
        info = connection["pageInfo"]
        require(type(info["hasNextPage"]) is bool, "Invalid GraphQL pageInfo.")
        if not info["hasNextPage"]:
            break
        cursor = info["endCursor"]
        require(isinstance(cursor, str) and bool(cursor) and cursor not in seen_cursors, "Invalid/repeated GraphQL cursor.")
        seen_cursors.add(cursor)
    require(len(nodes) == total, "Incomplete GraphQL connection; retry the snapshot.")
    return nodes


def threads(pr: dict[str, Any], cwd: Path) -> list[dict[str, Any]]:
    def fetch_threads(cursor: str | None) -> dict[str, Any]:
        data = api(pr, cwd, "graphql", {
            "query": THREADS_QUERY,
            "variables": {"owner": pr["owner"], "repo": pr["repository"], "number": pr["number"], "cursor": cursor},
        })
        return data["data"]["repository"]["pullRequest"]["reviewThreads"]

    unresolved = []
    for thread in pages(fetch_threads):
        require(type(thread["isResolved"]) is bool, "Missing thread resolution state.")
        if thread["isResolved"]:
            continue

        def fetch_comments(cursor: str | None) -> dict[str, Any]:
            data = api(pr, cwd, "graphql", {
                "query": COMMENTS_QUERY, "variables": {"id": thread["id"], "cursor": cursor},
            })
            return data["data"]["node"]["comments"]

        comments = pages(fetch_comments)
        require(bool(comments), "An unresolved thread has no readable comments.")
        thread["comments"] = sorted(comments, key=lambda comment: (comment["createdAt"], comment["id"]))
        unresolved.append(thread)
    return sorted(unresolved, key=lambda thread: thread["id"])


def capture(pr: dict[str, Any], checkout: dict[str, Any]) -> dict[str, Any]:
    cwd = Path(checkout["directory"])
    result = threads(pr, cwd)
    require(metadata(parse_url(pr["url"]), cwd) == pr, "PR metadata changed; prepare again.")
    require(local_state(cwd) == checkout["state"], "Local code changed during capture; prepare again.")
    snapshot = {
        "schema_version": 1, "captured_at": datetime.now(timezone.utc).isoformat(),
        "pr": pr, "checkout": checkout, "threads": result,
    }
    return {**snapshot, "snapshot_id": digest(snapshot)}


def load_snapshot(path: Path) -> dict[str, Any]:
    snapshot = json.loads(path.read_text(encoding="utf-8"))
    require(
        isinstance(snapshot, dict)
        and type(snapshot.get("schema_version")) is int and snapshot["schema_version"] == 1,
        "Unsupported snapshot schema.",
    )
    contents = {key: value for key, value in snapshot.items() if key != "snapshot_id"}
    require(snapshot.get("snapshot_id") == digest(contents), "Snapshot integrity check failed.")
    return snapshot


def verify(snapshot: dict[str, Any]) -> None:
    cwd = Path(snapshot["checkout"]["directory"])
    require(local_state(cwd) == snapshot["checkout"]["state"], "Local branch, index, or file contents changed; prepare and reassess.")
    pr = metadata(parse_url(snapshot["pr"]["url"]), cwd)
    require(pr == snapshot["pr"], "PR head/metadata changed; prepare and reassess.")
    require(threads(pr, cwd) == snapshot["threads"], "Review threads or comments changed; prepare and reassess.")
    require(metadata(parse_url(pr["url"]), cwd) == pr, "PR changed during verification; prepare and reassess.")
    require(local_state(cwd) == snapshot["checkout"]["state"], "Local code changed during verification; prepare and reassess.")


def write_snapshot(path: Path, snapshot: dict[str, Any]) -> None:
    serialized = json.dumps(snapshot, indent=2, ensure_ascii=True) + "\n"
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as output:
            temporary = Path(output.name)
            output.write(serialized)
        os.link(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare = commands.add_parser("prepare")
    prepare.add_argument("url")
    prepare.add_argument("--output", type=Path, required=True)
    check = commands.add_parser("verify")
    check.add_argument("snapshot", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "verify":
            snapshot = load_snapshot(args.snapshot)
            verify(snapshot)
            print(json.dumps({"verified": True, "snapshot_id": snapshot["snapshot_id"]}))
        else:
            identity = parse_url(args.url)
            root = Path(git(Path.cwd(), "rev-parse", "--show-toplevel").strip()).resolve()
            output = args.output.resolve()
            require(not output.is_relative_to(root), "Save the snapshot outside the repository.")
            require(output.parent.is_dir() and not output.exists(), "Use a new snapshot path in an existing directory.")
            pr = metadata(identity, root)
            checkout = setup(pr, root)
            print(f"PR checkout: {checkout['directory']} ({checkout['state']['branch']})", file=sys.stderr)
            require(not output.is_relative_to(Path(checkout["directory"])), "Save the snapshot outside the worktree.")
            snapshot = capture(pr, checkout)
            write_snapshot(output, snapshot)
            print(json.dumps({
                "snapshot": str(output), "snapshot_id": snapshot["snapshot_id"],
                "checkout": checkout, "unresolved_threads": len(snapshot["threads"]),
                "comments": sum(len(thread["comments"]) for thread in snapshot["threads"]),
            }, indent=2))
    except (TriageError, OSError, ValueError, KeyError, TypeError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
