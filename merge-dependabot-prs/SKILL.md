---
name: merge-dependabot-prs
description: 'Process eligible Dependabot updates across the Datadiensten team, summarize them, and request approval before merging.'
user-invocable: true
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

## Preview and approval

Always begin with a preview: discover and classify PRs, check readiness and CI, then present the complete preview report before asking for approval. Do not approve or merge anything before that report is shown. Then use the `ask_user` tool to ask “Do you want to merge the eligible PRs?” Provide Yes/No options with Yes as the default, and accept free-text selections.

- “Yes” authorizes all PRs reported as eligible and ready to merge.
- “No”, a declined prompt, or a cancelled prompt authorizes no merges.
- A free-text response may select a subset of eligible PRs or exclude specific PRs. Merge only the PRs clearly authorized by the response; clarify ambiguous selections before acting.
- Excluded or blocked PRs are never included in the authorized set.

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

### 3. Preview each repository serially

Handle one PR at a time, in repository and PR-number order. For every eligible PR, use the reusable helper in preview mode:

```bash
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --dry-run
```

For a major development-dependency update, add `--require-checks` to the helper invocation; this prevents the no-check policy from applying:

```bash
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --dry-run --require-checks
```

The helper re-reads the repository's merge settings and the PR's current state, waits for a current mergeable head, runs and verifies any reported CI, and compares the head SHA. A successful preview reports “WOULD APPROVE AND MERGE” with the selected method; a nonzero exit or `BLOCKED` result means report the observed reason and do not treat that PR as eligible for approval.

When waiting for a Dependabot rebase or a queued merge, the helper uses `gh event listen` for pull-request head/conflict/state changes where available, then re-fetches the PR. Event subscriptions are preview-only on `github.com`, do not replay earlier events, and may miss events during a disconnect; the helper therefore rechecks state at bounded intervals and falls back to polling if event listening is unavailable. If checks exist, the helper waits with `gh pr checks --watch` and requires every result to pass. Major development-dependency updates also require at least one reported check.

If a PR is excluded or blocked, continue to the next PR in number order unless the GitHub API/authentication failure prevents reliable processing of the repository.

Completion criterion: every open Dependabot PR has a preview outcome, and every preview-eligible PR has either a successful readiness/CI result or a specific blocking reason.

### 4. Present the preview report

Before asking for approval, summarize the organizations and repositories enumerated, then list each Dependabot PR with the repo, its title, status, and reason. Make each PR title a clickable link to its GitHub pull request URL, for example `[<REPO>: Bump package from 1.2.3 to 1.2.4](https://github.com/OWNER/REPO/pull/123)`. Include repositories that had no open Dependabot PRs and state any API/authentication errors that made the inventory incomplete.

Report successful candidates as “would approve and merge” with the selected merge method, and list excluded or blocked PRs with their reasons. The full report must be presented before the approval prompt.

Completion criterion: the user has received the complete linked-PR preview report before being asked to approve any merges.

### 5. Ask for approval, then merge

After presenting the preview report, use the `ask_user` tool as described in Preview and approval. Process only the PRs the user authorized, one at a time in repository and ascending PR-number order, using the merge mode of the helper:

```bash
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --merge
```

For a major development-dependency update, add `--require-checks`:

```bash
bash merge-dependabot-prs/process-pr.sh "$REPO" "$NUMBER" --merge --require-checks
```

The helper rechecks current readiness and CI before approval and merge. If a PR is blocked or fails, report the observed reason and continue to the next authorized PR. Never bypass required reviews, checks, queues, or repository rules, and never process a later PR in the same repository until the earlier authorized PR is confirmed merged or explicitly skipped.

After processing, report each authorized PR as merged or blocked, retaining its title and clickable link. Keep the preview outcomes for unauthorized, excluded, and blocked PRs in the report.

Completion criterion: every authorized PR is confirmed merged or has a reported blocking error; every unauthorized, excluded, or blocked PR remains unmerged with its reason recorded.
