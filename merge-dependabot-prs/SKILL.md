---
name: merge-dependabot-prs
description: 'Process eligible Dependabot updates for a configured GitHub team and optional repository topic, summarize them, and request approval before merging.'
user-invocable: true
---

# Merge Dependabot PRs

Process every eligible Dependabot pull request in non-archived repositories belonging to the configured GitHub team. When a topic is configured, include only repositories with that exact topic; when the topic is empty, include every repository in the team. Start repositories in sorted order, with up to three repositories running concurrently. Process each repository's PRs serially so later PRs can rebase after earlier merges.

## Eligibility

Approve and merge only a PR that meets every condition:

- The author is exactly `dependabot[bot]`.
- Every commit in the PR has GitHub's linked author login `dependabot[bot]`. Who pushed the commits does not affect eligibility; missing or unreadable commit authorship excludes the PR.
- Every dependency update in the PR is confidently classified as a SemVer minor or patch update, or is a major update of a dependency explicitly declared in a development-only group or file. A major development-dependency update is eligible only when at least one CI check exists and every check passes. Major production/runtime updates, ambiguous security updates, prerelease changes, and unclassifiable updates are excluded.
- The PR does not upgrade the Python interpreter/runtime. Python package and library updates remain eligible under the SemVer rules above.
- The PR is open, mergeable, and has no merge conflicts.
- If checks are reported for the current head, they must complete successfully and every result must pass. If no checks are reported, minor/patch updates may proceed; major development-dependency updates may not.

Treat missing version or dependency-scope evidence as ineligible. Do not treat an unreadable check result as “no checks.” Leave excluded PRs open and report why. Never bypass repository rules, required reviews, checks, or merge queues.

Eligibility is tied to the exact head SHA whose dependency changes were classified. Any head update requires fresh evidence, classification, commit-author and CI checks, preview, and user approval for the new SHA.

## Preview and approval

Always begin with a preview: discover and classify PRs, check readiness and CI, then present the complete preview report before asking for approval. Do not approve or merge anything before that report is shown. Then use the `ask_user` tool to ask “Do you want to merge the eligible PRs?” Provide Yes/No options with Yes as the default, and accept free-text selections.

- “Yes” authorizes approval and a merge or queue submission for all successful preview candidates at exactly the head SHAs shown. GitHub enforces repository requirements; an approval may remain on a PR whose merge is rejected.
- “No”, a declined prompt, or a cancelled prompt authorizes no merges.
- A free-text response may select a subset of eligible PRs or exclude specific PRs. Merge only the PRs clearly authorized by the response; clarify ambiguous selections before acting.
- Excluded or blocked PRs are never included in the authorized set.

## Procedure

### 1. Resolve the team repositories

Configuration is stored in `${XDG_CONFIG_HOME:-$HOME/.config}/merge-dependabot-prs/config.json`. On first use, if that file does not exist, ask the user for the organization, team slug, and optional repository topic. Use `Amsterdam`, `datadiensten`, and `team-datadiensten` as defaults; an empty topic includes every repository in the team. Save the answers with:

```bash
bash merge-dependabot-prs/configure.sh "$ORGANIZATION" "$TEAM_SLUG" "$TOPIC"
```

Do not ask again when a valid configuration already exists. If it is invalid, report the error; only replace it after the user provides updated settings. To change settings later at the user's request, run `configure.sh` with the new values.

Run the checked-in inventory script:

```bash
bash merge-dependabot-prs/inventory.sh
```

The script checks GitHub CLI authentication, resolves the configured team, enumerates and sorts its non-archived repositories, applies the exact topic filter when non-empty, and inventories merge settings and open Dependabot PRs. Stop and report any script error; never assume a partial or empty result means discovery succeeded.

Completion criterion: the complete, deduplicated repository list and inventory are available, or processing has stopped with the access or discovery error identified.

### 2. Inventory open Dependabot PRs

Use the inventory output for every repository, processed in sorted order. It includes the repository's merge-method settings and selects squash when enabled, otherwise merge commit when enabled, otherwise rebase; if none are enabled, report the repository as blocked.

Open Dependabot PRs are listed in ascending PR-number order with only the fields needed for inventory. For a PR that needs classification, run the evidence script:

```bash
bash merge-dependabot-prs/pr-evidence.sh "$REPO" "$NUMBER"
```

It reports the title, author, labels, state, head SHA, Dependabot's `Updates \`package\` from x to y` lines, and changed-file patches without printing release notes or lockfile diffs. Use it only for PRs requiring classification; missing required version or scope evidence remains ineligible.
Record the reported head SHA with the eligibility decision. The decision applies only to that SHA.

Classify each dependency update from Dependabot's version-update label when present and corroborate it against the PR title/body and changed manifest. Without a usable label, compare the old and new stable `major.minor.patch` versions shown in the PR title/body or manifest diff:

- Same major and minor, with a higher patch: patch.
- Same major, with a higher minor: minor.
- A changed major, downgrade, prerelease transition, missing version, or conflicting evidence: exclude.

For grouped PRs, classify every dependency separately; exclude the whole PR if any update is major outside the development-only exception or cannot be classified. If any update is a major development dependency, require checks for the whole PR. Treat a dependency as development-only only when the changed manifest puts it in an explicit dev, test, lint, or docs group/file; do not infer scope from the package name or PR title. Exclude the whole PR if it includes a Python interpreter/runtime upgrade, such as changing the Python version selected by a toolchain or a `.python-version` file. Do not treat Python library/package updates as runtime upgrades. Exclude security updates unless their changes independently and unambiguously satisfy the existing minor/patch security rule; the development-only major exception does not override it.

Completion criterion: every open Dependabot PR in every repository has a recorded eligibility decision and a specific reason for each exclusion; any missing version or scope evidence is recorded as ineligible.

### 3. Preview repositories concurrently

Write the eligible, classified PRs to the fixed per-user cache path `$HOME/.cache/merge-dependabot-prs/preview-batch.tsv`, in repository and PR-number order. Create its parent directory if needed and overwrite the file for each run. Use one row per PR with four tab-separated fields: `OWNER/REPO`, PR number, `yes` or `no` for whether checks are mandatory, and the exact head SHA recorded during classification. Set the check field to `yes` for any PR containing a major development-dependency update; otherwise use `no`. Do not include excluded or blocked PRs.

```bash
bash merge-dependabot-prs/process-pr.sh --dry-run-batch "$HOME/.cache/merge-dependabot-prs/preview-batch.tsv"
```

The batch helper requires Bash 5.1 or newer. It runs up to three repository workers concurrently, starting the next repository whenever a worker finishes; PRs within each repository retain their input order. Each worker writes isolated logs and results. The parent combines them in repository order and is the only writer of the ready-to-merge batch, so CI polling in one repository does not delay another repository's work.

Preview applies the per-row check requirement and continues after blocked PRs so every candidate receives an outcome. It exits nonzero if any row is malformed or any preview is blocked; record each printed result, rather than treating a nonzero batch status as an inventory failure. The mode is dry-run-only and cannot approve or merge. It atomically writes `$HOME/.cache/merge-dependabot-prs/batch.tsv` with only rows whose preview succeeded, preserving the check requirement and classified SHA. This ready-to-merge file is not authorization; keep it until the approval decision, then clean up both batch files at the end.

For each row, the helper re-reads the repository's merge settings and PR state, requires the current head to equal the classified SHA, verifies CI, and checks every PR commit's linked author using paginated results. It requires the complete commit count and classified head to match the evidence. A changed head blocks the row; never silently retry against a different SHA.

The helper waits up to 15 minutes for `behind` or `unknown` mergeability, and blocks drafts, conflicts, and unsupported states. Non-conflicting `clean`, `blocked`, and `unstable` states may proceed after the commit-author and CI checks. GitHub, rather than a local reimplementation of branch protection, decides whether the eventual merge is allowed.

A successful preview reports “WOULD APPROVE AND ATTEMPT MERGE” or “WOULD APPROVE AND ENQUEUE”, with the selected method or queue route. These are approval candidates, not guarantees that repository requirements will allow merging; a `BLOCKED` result is excluded from approval.

When waiting for a Dependabot rebase or a queued merge, the helper uses `gh event listen` for pull-request head/conflict/state changes where available, then re-fetches the PR. Event subscriptions are preview-only on `github.com`, do not replay earlier events, and may miss events during a disconnect; the helper therefore rechecks state at bounded intervals and falls back to polling if event listening is unavailable.

For CI, the helper polls `gh pr checks --json name,state,bucket` every 30 seconds for up to 15 minutes, verifying the classified SHA before and after each poll. Every result must pass; a failed, cancelled, or skipped check blocks immediately. Pending checks block on timeout. An unreadable response or checks disappearing after being reported also blocks the PR. Initially absent checks follow the existing no-check policy; major development-dependency updates require at least one reported check. Preview continues after a timeout; merge mode retains its stop-on-failure behavior for later rows in the same repository.

If a PR is excluded or blocked, continue to the next PR in number order unless the GitHub API/authentication failure prevents reliable processing of the repository.

Completion criterion: every open Dependabot PR has a preview outcome, and every preview-eligible PR has either a successful readiness/CI result for its classified SHA or a specific blocking reason.

### 4. Present the preview report

Before asking for approval, summarize the organizations and repositories enumerated, then list each Dependabot PR with the repo, its title, status, and reason. Make each PR title a clickable link to its GitHub pull request URL, for example `[<REPO>: Bump package from 1.2.3 to 1.2.4](https://github.com/OWNER/REPO/pull/123)`. Include repositories that had no open Dependabot PRs and state any API/authentication errors that made the inventory incomplete.

Report each successful candidate using its actual preview outcome and merge method or queue route. Explain that GitHub may still reject a merge after approval. List excluded or blocked PRs with their reasons. The full report must be presented before the approval prompt.

Completion criterion: the user has received the complete linked-PR preview report before being asked to approve any merges.

### 5. Ask for approval, then merge

After presenting the preview report, use the `ask_user` tool as described in Preview and approval. Approval applies only to the exact head SHAs shown in that report. The dry-run batch already created `batch.tsv` with the preview-ready PRs. A “Yes” response authorizes all its entries. For a clearly selected subset, run the selection script with only the exact authorized IDs; it retains their check requirements, classified SHAs, and original order:

```bash
bash merge-dependabot-prs/select-batch.sh OWNER/REPO#PR_NUMBER [...]
```

The selection script rejects IDs that are not in the ready-to-merge batch. A “No”, declined, or cancelled prompt authorizes no merges; do not run merge mode.

```bash
bash merge-dependabot-prs/process-pr.sh --merge-batch "$HOME/.cache/merge-dependabot-prs/batch.tsv"
```

Run merge mode only after authorization, and only when `batch.tsv` has authorized entries. It uses the same repository worker pool as preview, while keeping merges serial within each repository. The helper repeats the commit-author and CI checks, requires the current head to match the classified SHA, and pins the approval review and merge submission to that SHA. GitHub enforces branch protection; report a rejected submission as blocked, even if approval succeeded. For a required merge queue, it submits through GitHub CLI's queue path without a direct merge-method flag, admin bypass, or speculative auto-merge fallback. It waits up to 15 minutes for a confirmed merge.

If a head changes, the helper blocks that PR and skips later rows for that repository. Re-run evidence and classification, then preview and request approval for the new SHA before merging; do not carry the old authorization forward. The new head remains eligible only if all its PR commits are authored by Dependabot, regardless of who pushed them. Workers for other repositories continue independently. Report each result. Never bypass required reviews, checks, queues, or repository rules.

After processing (or when the user declines), remove temporary batch files with:

```bash
bash merge-dependabot-prs/cleanup-batches.sh
```

After processing, report each authorized PR as merged or blocked, retaining its title and clickable link. Keep the preview outcomes for unauthorized, excluded, and blocked PRs in the report.

Completion criterion: every authorized PR is confirmed merged at its authorized SHA or has a reported blocking error; every unauthorized, excluded, or blocked PR remains unmerged with its reason recorded.
