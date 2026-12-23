#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s OWNER/REPO PR_NUMBER\n' "$0" >&2
  exit 2
}

[ "$#" -eq 2 ] || usage
repo=$1
number=$2
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
[[ "$number" =~ ^[1-9][0-9]*$ ]] || usage

command -v gh >/dev/null || {
  printf 'ERROR: gh is not installed\n' >&2
  exit 1
}
command -v jq >/dev/null || {
  printf 'ERROR: jq is not installed\n' >&2
  exit 1
}
if ! gh auth status >/dev/null; then
  printf 'ERROR: GitHub CLI authentication is missing or invalid\n' >&2
  exit 1
fi

if ! pull_request=$(gh api "repos/$repo/pulls/$number"); then
  printf 'ERROR: unable to read %s pull request %s\n' "$repo" "$number" >&2
  exit 1
fi
if ! printf '%s' "$pull_request" | jq '{
  title,
  author: .user.login,
  state,
  mergeable,
  mergeable_state,
  labels: [.labels[].name],
  head_sha: .head.sha,
  base: .base.ref,
  body_updates: [
    (.body // "")
    | split("\n")[]
    | select(test("^Updates `[^`]+` from [^[:space:]]+ to [^[:space:]]+$"; "i"))
  ]
}'; then
  printf 'ERROR: unable to parse %s pull request %s\n' "$repo" "$number" >&2
  exit 1
fi

if ! file_pages=$(gh api --paginate --slurp \
  "repos/$repo/pulls/$number/files?per_page=100"); then
  printf 'ERROR: unable to read changed files for %s pull request %s\n' \
    "$repo" "$number" >&2
  exit 1
fi
if ! printf '%s' "$file_pages" | jq -c '
  add
  | sort_by(.filename)[]
  | {
      filename,
      patch: (
        if (.filename | test("(^|/)([^/]*\\.lock|package-lock\\.json|npm-shrinkwrap\\.json|yarn\\.lock|pnpm-lock\\.yaml)$"; "i"))
        then "[lockfile patch omitted]"
        else .patch
        end
      )
    }
'; then
  printf 'ERROR: unable to parse changed-file evidence for %s pull request %s\n' \
    "$repo" "$number" >&2
  exit 1
fi
