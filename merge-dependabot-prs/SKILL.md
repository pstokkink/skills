---
name: merge-dependabot-prs
description: 'Merge eligible Dependabot updates across the Datadiensten team. Use when asked to approve or merge Dependabot PRs, preview eligible updates, or process dependency updates across team repositories.'
user-invocable: true
argument-hint: '[--dry-run]'
---

# Merge Dependabot PRs

Process every eligible Dependabot pull request in non-archived repositories linked to the `Datadiensten` GitHub team and tagged with the `team-datadiensten` topic. Run repositories in sorted order and process each repository's PRs serially so later PRs can rebase after earlier merges.

## Eligibility

Approve and merge only a PR that meets every condition:

- The author is exactly `dependabot[bot]`.
- Every dependency update in the PR is confidently classified as a SemVer minor or patch update, or is a major update of a dependency explicitly declared in a development-only group or file. A major development-dependency update is eligible only when at least one CI check exists and every check passes. Major production/runtime updates, ambiguous security updates, prerelease changes, and unclassifiable updates are excluded.
- The PR does not upgrade the Python interpreter/runtime. Python package and library updates remain eligible under the SemVer rules above.
- The PR is open, mergeable, and has no merge conflicts.
- If checks are reported for the current head, they must complete successfully and every result must pass. If no checks are reported, minor/patch updates may proceed; major development-dependency updates may not.

Treat missing version or dependency-scope evidence as ineligible. Do not treat an unreadable check result as “no checks.” Leave excluded PRs open and report why. Never bypass repository rules, required reviews, checks, or merge queues.

## Mode

Run normally to approve and merge eligible PRs. When invoked with `--dry-run` (or when the user asks for a dry run), perform discovery, classification, rebase/readiness checks, and CI checks, but do not approve or merge any PR. Report eligible PRs as “would approve and merge” with the selected merge method.

## Procedure

### 1. Resolve the team repositories

Use the authenticated GitHub CLI identity and its API host consistently:

1. Run `gh auth status`. Stop and report the error if authentication is missing or invalid.
2. Resolve the exact team with `gh api "orgs/Amsterdam/teams/datadiensten"`. If it cannot be read, stop and report the access or team lookup error.
3. Enumerate its repositories with `gh api --paginate "orgs/Amsterdam/teams/datadiensten/repos?per_page=100" --jq '.[] | select(.archived == false) | select((.topics // []) | index("team-datadiensten")) | .full_name'`. This keeps only non-archived repositories whose topics include the exact `team-datadiensten` topic.
4. Sort and deduplicate repository names before processing. If repository enumeration fails or returns no repositories, stop and report the error rather than assuming a partial list is complete.

Completion criterion: the complete, deduplicated list of non-archived `Amsterdam/Datadiensten` repositories tagged with `team-datadiensten` is available, or processing has stopped with the access/discovery failure identified.

### 2. Inventory open Dependabot PRs

For each repository in sorted order, read the repository's merge-method settings with `gh api "repos/$REPO" --jq '{allow_squash_merge,allow_merge_commit,allow_rebase_merge}'`. Use squash when enabled, otherwise merge commit when enabled, otherwise rebase. If none are enabled, report the repository as blocked.

List open PRs using the paginated API, but emit only the fields needed for inventory. Avoid returning every PR body and release note:

```bash
gh api --paginate "repos/$REPO/pulls?state=open&per_page=100" \
  --jq '.[] | select(.user.login == "dependabot[bot]") |
    {number, title, labels: [.labels[].name], head_sha: .head.sha, base: .base.ref}'
```

Sort the resulting PRs by ascending PR number and record each emitted field. Fetch the title/body and changed-file evidence only for PRs that need classification; extract Dependabot's `Updates \`package\` from x to y` lines rather than printing the full body with its release notes.

Classify each dependency update from Dependabot's version-update label when present and corroborate it against the PR title/body and changed manifest. Without a usable label, compare the old and new stable `major.minor.patch` versions shown in the PR title/body or manifest diff:

- Same major and minor, with a higher patch: patch.
- Same major, with a higher minor: minor.
- A changed major, downgrade, prerelease transition, missing version, or conflicting evidence: exclude.

For grouped PRs, classify every dependency separately; exclude the whole PR if any update is major outside the development-only exception or cannot be classified. If any update is a major development dependency, require checks for the whole PR. Treat a dependency as development-only only when the changed manifest puts it in an explicit dev, test, lint, or docs group/file; do not infer scope from the package name or PR title. Exclude the whole PR if it includes a Python interpreter/runtime upgrade, such as changing the Python version selected by a toolchain or a `.python-version` file. Do not treat Python library/package updates as runtime upgrades. Exclude security updates unless their changes independently and unambiguously satisfy the existing minor/patch security rule; the development-only major exception does not override it.

Completion criterion: every open Dependabot PR in every repository has a recorded eligibility decision and a specific reason for each exclusion.

### 3. Process each repository serially

Handle one PR at a time, in repository and PR-number order. After classification, use the reusable helper for each eligible PR:

```bash
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --dry-run
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --merge
```

Run exactly one mode. For a major development-dependency update, add `--require-checks` to the helper invocation; this prevents the no-check policy from applying:

```bash
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --dry-run --require-checks
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --merge --require-checks
```

The helper re-reads the repository's merge settings and the PR's current state, waits for a current mergeable head, runs and verifies any reported CI, and compares the head SHA before acting. `--dry-run` performs no approval or merge. `--merge` approves only after the applicable check policy passes, confirms the PR is still clean at the checked SHA, then merges with the selected method and `--match-head-commit` to close the final head-change race. If the head changes, it reruns readiness and CI for that head. GitHub CLI automatically enrolls a ready PR in a required merge queue; the helper waits for GitHub to confirm the PR is merged. If GitHub instead requires auto-merge, it uses `--auto` with the selected method. A nonzero exit or `BLOCKED` result means skip that PR and report the observed reason; never bypass required reviews, checks, queues, or repository rules.

When waiting for a Dependabot rebase or a queued merge, the helper uses `gh event listen` for pull-request head/conflict/state changes where available, then re-fetches the PR. Event subscriptions are preview-only on `github.com`, do not replay earlier events, and may miss events during a disconnect; the helper therefore rechecks state at bounded intervals and falls back to polling if event listening is unavailable. If checks exist, the helper waits with `gh pr checks --watch` and requires every result to pass. Major development-dependency updates also require at least one reported check.

If a PR is excluded or blocked, continue to the next PR in number order unless the GitHub API/authentication failure prevents reliable processing of the repository. Never start a later PR in the same repository until the preceding merge is confirmed or explicitly skipped.

Completion criterion: in normal mode, each eligible PR is confirmed merged or has a reported blocking error; in dry-run mode, each eligible PR has a readiness result and a “would approve and merge” or blocking outcome. Each ineligible PR remains open with its reason recorded, and no later PR in a repository was processed before its predecessor's outcome was known.

## Report

State whether this was a dry run. Summarize the organizations and repositories enumerated, then list each processed PR as merged, would merge, excluded, or blocked with its reason. Include repositories that had no open Dependabot PRs. State any API/authentication errors that made the inventory incomplete.
