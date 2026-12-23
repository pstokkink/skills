#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s (--dry-run-batch|--merge-batch) TSV_FILE\n' "$0" >&2
  exit 2
}

process_pr() (
repo=$1
number=$2
mode=$3
require_checks=$4
expected_head_sha=$5
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
[[ "$number" =~ ^[1-9][0-9]*$ ]] || usage
case "$mode" in
  --dry-run|--merge) ;;
  *) usage ;;
esac
[[ "$require_checks" = yes || "$require_checks" = no ]] || usage
[[ "$expected_head_sha" =~ ^[[:xdigit:]]{40}$ ]] || usage

command -v gh >/dev/null || { printf 'BLOCKED: gh is not installed\n' >&2; exit 1; }
command -v jq >/dev/null || { printf 'BLOCKED: jq is not installed\n' >&2; exit 1; }
gh auth status >/dev/null || { printf 'BLOCKED: GitHub CLI authentication is unavailable\n' >&2; exit 1; }

if ! repo_json=$(gh api "repos/$repo"); then
  printf 'BLOCKED: unable to read repository merge settings\n' >&2
  exit 1
fi
method=$(printf '%s' "$repo_json" | jq -r '
  if .allow_squash_merge then "squash"
  elif .allow_merge_commit then "merge"
  elif .allow_rebase_merge then "rebase"
  else empty
  end')
if [ -z "$method" ]; then
  printf 'BLOCKED: repository has no enabled merge method\n' >&2
  exit 1
fi

event_url="https://github.com/$repo/pull/$number"
event_error=$(mktemp)
trap 'rm -f "$event_error"' EXIT
if gh event listen --help >/dev/null 2>&1; then
  events_available=yes
else
  events_available=no
fi

fetch_pr() {
  local response
  response=$(gh api "repos/$repo/pulls/$number") || return 1
  IFS=$'\t' read -r state merged mergeable merge_state head_sha author draft commit_count title < <(
    printf '%s' "$response" | jq -r '[
      .state,
      (.merged | tostring),
      (if .mergeable == null then "null" else (.mergeable | tostring) end),
      (.mergeable_state // "unknown"),
      .head.sha,
      .user.login,
      (.draft | tostring),
      (.commits | tostring),
      .title
    ] | @tsv'
  )
}

check_expected_head() {
  if [ "$head_sha" != "$expected_head_sha" ]; then
    printf 'BLOCKED: PR head changed since classification (expected %s, current %s)\n' \
      "$expected_head_sha" "$head_sha" >&2
    return 1
  fi
}

wait_for_event_or_poll() {
  local event_types=$1 event_output event_status
  if [ "$events_available" = yes ]; then
    if event_output=$(gh event listen \
      --resource "$event_url" \
      --event "$event_types" \
      --timeout 30s \
      --jq '.type' 2>"$event_error"); then
      printf 'Observed PR event: %s\n' "$event_output"
      return
    else
      event_status=$?
      if [ "$event_status" -eq 8 ]; then
        printf 'No matching PR event within 30 seconds; refreshing state.\n'
        return
      fi
      events_available=no
      printf 'Event listener unavailable; falling back to 30-second polling: %s\n' \
        "$(tr '\n' ' ' <"$event_error")"
    fi
  fi
  sleep 30
}

check_commit_authors() {
  local pages
  if ! pages=$(gh api --paginate --slurp "repos/$repo/pulls/$number/commits?per_page=100"); then
    printf 'BLOCKED: unable to read PR commits\n' >&2
    return 1
  fi
  if ! printf '%s' "$pages" | jq -e --arg sha "$expected_head_sha" --argjson count "$commit_count" '
    type == "array" and all(.[]; type == "array") and
    (add | length > 0 and length == $count and .[-1].sha == $sha and
      all(.[]; .author.login == "dependabot[bot]"))
  ' >/dev/null; then
    printf 'BLOCKED: cannot confirm that every PR commit is authored by dependabot[bot] at the classified head\n' >&2
    return 1
  fi
}

read_merge_route() {
  local response
  if ! response=$(gh api graphql \
    -f owner="${repo%/*}" -f name="${repo#*/}" -F number="$number" \
    -f query='
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) {
            headRefOid isMergeQueueEnabled
          }
        }
      }'); then
    printf 'BLOCKED: unable to read merge queue settings\n' >&2
    return 1
  fi
  if ! printf '%s' "$response" | jq -e '
    .errors == null and
    (.data.repository.pullRequest |
      (.headRefOid | type == "string") and
      (.isMergeQueueEnabled | type == "boolean")
    )
  ' >/dev/null; then
    printf 'BLOCKED: merge queue settings are unreadable\n' >&2
    return 1
  fi
  head_sha=$(printf '%s' "$response" | jq -r '.data.repository.pullRequest.headRefOid')
  check_expected_head || return 1
  queue_enabled=$(printf '%s' "$response" | jq -r '.data.repository.pullRequest.isMergeQueueEnabled')
}

wait_until_ready() {
  local deadline=$((SECONDS + 900))
  while true; do
    check_expected_head || return 1
    [ "$state" = open ] || {
      printf 'BLOCKED: PR is no longer open (state=%s)\n' "$state" >&2
      return 1
    }
    case "$draft" in
      false) ;;
      true) printf 'BLOCKED: PR is a draft\n' >&2; return 1 ;;
      *) printf 'BLOCKED: PR draft status is unreadable\n' >&2; return 1 ;;
    esac
    if [ "$mergeable" = false ]; then
      printf 'BLOCKED: PR has merge conflicts\n' >&2
      return 1
    fi
    case "$merge_state" in
      clean|blocked|unstable)
        if [ "$mergeable" = true ]; then
          return 0
        fi
        ;;
      behind|unknown) ;;
      dirty)
        printf 'BLOCKED: PR has merge conflicts\n' >&2
        return 1
        ;;
      *)
        printf 'BLOCKED: unsupported merge state %s\n' "$merge_state" >&2
        return 1
        ;;
    esac
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf 'BLOCKED: readiness did not become ready within 15 minutes (mergeable=%s merge_state=%s)\n' \
        "$mergeable" "$merge_state" >&2
      return 1
    fi
    if [ "$merge_state" = behind ]; then
      wait_for_event_or_poll \
        'com.github.pull_request.head.changed.v1,com.github.pull_request.merge_conflict.v1,com.github.pull_request.state.changed.v1'
    else
      sleep 30
    fi
    fetch_pr || {
      printf 'BLOCKED: unable to refresh PR readiness\n' >&2
      return 1
    }
    check_expected_head || return 1
  done
}

read_checks() {
  local output check_status
  if output=$(gh pr checks "$number" --repo "$repo" --json name,state,bucket 2>&1); then
    check_status=0
  else
    check_status=$?
  fi
  case "$check_status" in
    0|1|8) ;;
    *)
      check_error="CI command exited $check_status: $output"
      return 1
      ;;
  esac
  if printf '%s' "$output" | jq -e '
    type == "array" and all(.[];
      (.name | type == "string") and
      (.state | type == "string") and
      (.bucket | IN("pass", "fail", "pending", "skipping", "cancel"))
    )
  ' >/dev/null 2>&1; then
    check_json=$output
    return 0
  fi
  if [ "$check_status" -eq 1 ] && [[ "$output" == *'no checks reported'* ]]; then
    check_json='[]'
    return 0
  fi
  check_error="unexpected check response (exit $check_status): $output"
  return 1
}

wait_for_checks() {
  local deadline=$((SECONDS + 900)) checks_seen=no
  local check_count check_summary remaining
  while true; do
    fetch_pr || {
      printf 'BLOCKED: unable to refresh PR before reading CI\n' >&2
      return 1
    }
    check_expected_head || return 1
    [ "$state" = open ] || {
      printf 'BLOCKED: PR state changed to %s while waiting for CI\n' "$state" >&2
      return 1
    }
    if ! read_checks; then
      printf 'BLOCKED: unable to read CI results\n%s\n' "$check_error" >&2
      return 1
    fi
    fetch_pr || {
      printf 'BLOCKED: unable to refresh PR after reading CI\n' >&2
      return 1
    }
    check_expected_head || return 1
    [ "$state" = open ] || {
      printf 'BLOCKED: PR state changed to %s while waiting for CI\n' "$state" >&2
      return 1
    }

    check_count=$(printf '%s' "$check_json" | jq 'length')
    if [ "$check_count" -eq 0 ]; then
      if [ "$checks_seen" = yes ]; then
        printf 'BLOCKED: previously reported CI checks disappeared\n' >&2
        return 1
      fi
      if [ "$require_checks" = yes ]; then
        printf 'BLOCKED: this update requires checks, but none were reported\n' >&2
        return 1
      fi
      printf 'CI: no checks reported; proceeding under the minor/patch no-check policy\n'
      return 0
    fi
    checks_seen=yes
    if printf '%s' "$check_json" | jq -e 'any(.[]; .bucket != "pass" and .bucket != "pending")' >/dev/null; then
      check_summary=$(printf '%s' "$check_json" | jq -r '
        map(select(.bucket != "pass" and .bucket != "pending") | "\(.name): \(.bucket)") | join(", ")
      ')
      printf 'BLOCKED: CI did not pass (%s)\n' "$check_summary" >&2
      return 1
    fi
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -lt 0 ]; then
      printf 'BLOCKED: CI did not pass within 15 minutes\n' >&2
      return 1
    fi
    if printf '%s' "$check_json" | jq -e 'all(.[]; .bucket == "pass")' >/dev/null; then
      printf 'CI: %s checks passed\n' "$check_count"
      return 0
    fi
    if [ "$remaining" -eq 0 ]; then
      printf 'BLOCKED: CI did not pass within 15 minutes\n' >&2
      return 1
    fi
    printf 'CI: checks pending; refreshing in %s seconds\n' "$((remaining < 30 ? remaining : 30))"
    sleep "$((remaining < 30 ? remaining : 30))"
  done
}

if ! fetch_pr; then
  printf 'BLOCKED: unable to read pull request\n' >&2
  exit 1
fi
if [ "$state" = closed ] && [ "$merged" = true ]; then
  printf 'ALREADY MERGED: %s#%s\n' "$repo" "$number"
  exit 0
fi
if [ "$state" != open ] || [ "$author" != 'dependabot[bot]' ]; then
  printf 'BLOCKED: PR state=%s author=%s\n' "$state" "$author" >&2
  exit 1
fi
check_expected_head || exit 1
printf 'PR %s#%s: %s\n' "$repo" "$number" "$title"

wait_until_ready || exit 1
wait_for_checks || exit 1
check_commit_authors || exit 1
fetch_pr || {
  printf 'BLOCKED: unable to re-fetch PR after checking CI and commits\n' >&2
  exit 1
}
wait_until_ready || exit 1
read_merge_route || exit 1

if [ "$mode" = --dry-run ]; then
  if [ "$queue_enabled" = true ]; then
    printf 'WOULD APPROVE AND ENQUEUE (merge queue): %s#%s\n' "$repo" "$number"
  else
    printf 'WOULD APPROVE AND ATTEMPT MERGE (%s): %s#%s\n' "$method" "$repo" "$number"
  fi
  exit 0
fi

if ! approval=$(gh api "repos/$repo/pulls/$number/reviews" \
  --method POST \
  -f event=APPROVE \
  -f "commit_id=$expected_head_sha"); then
  printf 'BLOCKED: PR approval failed\n' >&2
  exit 1
fi
if ! printf '%s' "$approval" | jq -e \
  --arg sha "$expected_head_sha" '.commit_id == $sha and .state == "APPROVED"' >/dev/null; then
  printf 'BLOCKED: GitHub did not confirm approval for the classified head\n' >&2
  exit 1
fi
printf 'Approved %s#%s\n' "$repo" "$number"
fetch_pr || {
  printf 'BLOCKED: unable to verify PR after approval\n' >&2
  exit 1
}
check_expected_head || exit 1
if [ "$state" != open ]; then
  if [ "$state" = closed ] && [ "$merged" = true ]; then
    printf 'MERGED by another actor: %s#%s\n' "$repo" "$number"
    exit 0
  fi
  printf 'BLOCKED: PR state changed to %s after approval\n' "$state" >&2
  exit 1
fi
read_merge_route || exit 1

merge_args=("--match-head-commit" "$expected_head_sha")
merge_route=$method
if [ "$queue_enabled" = true ]; then
  merge_route='merge queue'
  printf 'Submitting through the required merge queue\n'
else
  merge_args+=("--$method")
fi
if ! merge_output=$(gh pr merge "$number" --repo "$repo" "${merge_args[@]}" 2>&1); then
  printf 'BLOCKED: merge failed: %s\n' "$merge_output" >&2
  exit 1
fi
printf 'Merge submitted with %s: %s\n' "$merge_route" "$merge_output"

merge_deadline=$((SECONDS + 900))
while true; do
  fetch_pr || {
    printf 'BLOCKED: merge submitted but final state could not be fetched\n' >&2
    exit 1
  }
  check_expected_head || exit 1
  if [ "$state" = closed ] && [ "$merged" = true ]; then
    printf 'MERGED (%s): %s#%s\n' "$merge_route" "$repo" "$number"
    exit 0
  fi
  if [ "$state" = closed ]; then
    printf 'BLOCKED: PR closed without merged=true\n' >&2
    exit 1
  fi
  if [ "$SECONDS" -ge "$merge_deadline" ]; then
    printf 'BLOCKED: merge was not confirmed within 15 minutes\n' >&2
    exit 1
  fi
  wait_for_event_or_poll 'com.github.pull_request.state.changed.v1'
done
)

if [ "$#" -ne 2 ] ||
  [[ "$1" != --dry-run-batch && "$1" != --merge-batch ]]; then
  usage
fi

batch_mode=$1
batch_file=$2
if [ ! -f "$batch_file" ] || [ ! -r "$batch_file" ]; then
  printf 'BLOCKED: batch file is not a readable regular file\n' >&2
  exit 1
fi

batch_output_file=
batch_output_tmp=
worker_dir=
declare -A active_workers=()
declare -A failed_workers=()
cleanup_batch() {
  local pid
  for pid in "${!active_workers[@]}"; do
    if ! wait "$pid"; then
      printf 'BLOCKED: repository worker %s failed during cleanup\n' "$pid" >&2
    fi
  done
  if [ -n "$batch_output_tmp" ]; then
    rm -f -- "$batch_output_tmp"
  fi
  if [ -n "$worker_dir" ]; then
    rm -rf -- "$worker_dir"
  fi
}
trap cleanup_batch EXIT

if ((BASH_VERSINFO[0] < 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] < 1))); then
  printf 'BLOCKED: repository workers require Bash 5.1 or newer\n' >&2
  exit 1
fi
umask 077
if ! worker_dir=$(mktemp -d); then
  printf 'BLOCKED: unable to create repository worker directory\n' >&2
  exit 1
fi
if [ "$batch_mode" = --dry-run-batch ]; then
  cache_dir=$HOME/.cache/merge-dependabot-prs
  batch_output_file=$cache_dir/batch.tsv
  if [ -e "$batch_output_file" ] && [ "$batch_file" -ef "$batch_output_file" ]; then
    printf 'BLOCKED: preview input and ready-to-merge output must be different files\n' >&2
    exit 1
  fi
  mkdir -p "$cache_dir"
  if ! rm -f -- "$batch_output_file"; then
    printf 'BLOCKED: unable to clear previous ready-to-merge batch\n' >&2
    exit 1
  fi
  if ! batch_output_tmp=$(mktemp "$cache_dir/batch.tsv.XXXXXX"); then
    printf 'BLOCKED: unable to create temporary ready-to-merge batch\n' >&2
    exit 1
  fi
fi

batch_count=0
blocked_count=0
skipped_count=0
ready_count=0
line_number=0
declare -A repository_jobs=()
while IFS= read -r line || [ -n "$line" ]; do
  line_number=$((line_number + 1))
  if [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]]; then
    continue
  fi

  IFS=$'\t' read -r batch_repo batch_number batch_require_checks batch_head_sha extra <<<"$line"
  if [ -n "${extra:-}" ] ||
    [[ ! "${batch_repo:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
    [[ ! "${batch_number:-}" =~ ^[1-9][0-9]*$ ]] ||
    [[ "${batch_require_checks:-}" != yes && "${batch_require_checks:-}" != no ]] ||
    [[ ! "${batch_head_sha:-}" =~ ^[[:xdigit:]]{40}$ ]]; then
    printf 'BLOCKED: malformed batch row %s; expected OWNER/REPO<TAB>PR_NUMBER<TAB>yes|no<TAB>HEAD_SHA\n' \
      "$line_number" >&2
    blocked_count=$((blocked_count + 1))
    if [ "$batch_mode" = --merge-batch ] &&
      [[ "${batch_repo:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
      line=BLOCKED
    else
      continue
    fi
  else
    batch_count=$((batch_count + 1))
    printf -v line '%s\t%s\t%s\t%s' \
      "$batch_repo" "$batch_number" "$batch_require_checks" "$batch_head_sha"
  fi

  if [ -z "${repository_jobs[$batch_repo]:-}" ]; then
    job_dir=$worker_dir/${#repository_jobs[@]}
    mkdir -- "$job_dir"
    repository_jobs["$batch_repo"]=$job_dir
  fi
  printf '%s\n' "$line" >>"${repository_jobs[$batch_repo]}/input.tsv"
done <"$batch_file"

if [ "$batch_count" -eq 0 ] && [ "$blocked_count" -eq 0 ]; then
  printf 'BLOCKED: batch file contains no PRs\n' >&2
  exit 1
fi

process_repository() (
  job_dir=$1
  repository_blocked=no
  worker_blocked=0
  worker_skipped=0
  worker_ready=0
  : >"$job_dir/ready.tsv"
  mode=--dry-run
  if [ "$batch_mode" = --merge-batch ]; then
    mode=--merge
  fi
  while IFS= read -r line; do
    if [ "$line" = BLOCKED ]; then
      repository_blocked=yes
      continue
    fi
    IFS=$'\t' read -r batch_repo batch_number batch_require_checks batch_head_sha <<<"$line"
    if [ "$batch_mode" = --merge-batch ] && [ "$repository_blocked" = yes ]; then
      printf 'SKIPPED: %s#%s because an earlier PR in %s was not confirmed merged\n' \
        "$batch_repo" "$batch_number" "$batch_repo"
      worker_skipped=$((worker_skipped + 1))
      continue
    fi
    printf '\n== Batch %s %s#%s (require checks: %s, classified head: %s) ==\n' \
      "${batch_mode#--}" "$batch_repo" "$batch_number" "$batch_require_checks" "$batch_head_sha"
    if process_output=$(process_pr "$batch_repo" "$batch_number" "$mode" \
      "$batch_require_checks" "$batch_head_sha" 2>&1); then
      printf '%s\n' "$process_output"
      if [ "$batch_mode" = --dry-run-batch ] &&
        [[ "$process_output" == *'WOULD APPROVE'* ]]; then
        printf '%s\n' "$line" >>"$job_dir/ready.tsv"
        worker_ready=$((worker_ready + 1))
      fi
    else
      printf '%s\n' "$process_output"
      worker_blocked=$((worker_blocked + 1))
      if [ "$batch_mode" = --dry-run-batch ]; then
        printf 'Batch preview blocked: %s#%s\n' "$batch_repo" "$batch_number" >&2
      else
        printf 'Batch merge blocked: %s#%s\n' "$batch_repo" "$batch_number" >&2
        repository_blocked=yes
      fi
    fi
  done <"$job_dir/input.tsv"
  printf '%s\t%s\t%s\n' "$worker_blocked" "$worker_skipped" "$worker_ready" >"$job_dir/counts.tsv"
)

wait_for_worker() {
  local completed_pid
  if ! wait -n -p completed_pid "${!active_workers[@]}"; then
    failed_workers["${active_workers[$completed_pid]}"]=yes
  fi
  unset 'active_workers[$completed_pid]'
}

repositories=()
if [ "${#repository_jobs[@]}" -gt 0 ]; then
  mapfile -t repositories < <(printf '%s\n' "${!repository_jobs[@]}" | LC_ALL=C sort)
fi
for batch_repo in "${repositories[@]}"; do
  job_dir=${repository_jobs[$batch_repo]}
  process_repository "$job_dir" >"$job_dir/output.log" 2>&1 &
  active_workers["$!"]=$job_dir
  if [ "${#active_workers[@]}" -ge 3 ]; then
    wait_for_worker
  fi
done
while [ "${#active_workers[@]}" -gt 0 ]; do
  wait_for_worker
done

for batch_repo in "${repositories[@]}"; do
  job_dir=${repository_jobs[$batch_repo]}
  cat -- "$job_dir/output.log"
  if [ -n "${failed_workers[$job_dir]:-}" ] || [ ! -f "$job_dir/counts.tsv" ]; then
    printf 'BLOCKED: repository worker failed for %s; results are incomplete\n' "$batch_repo" >&2
    blocked_count=$((blocked_count + 1))
    continue
  fi
  IFS=$'\t' read -r worker_blocked worker_skipped worker_ready <"$job_dir/counts.tsv"
  blocked_count=$((blocked_count + worker_blocked))
  skipped_count=$((skipped_count + worker_skipped))
  ready_count=$((ready_count + worker_ready))
  if [ "$batch_mode" = --dry-run-batch ]; then
    cat -- "$job_dir/ready.tsv" >>"$batch_output_tmp"
  fi
done

if [ "$batch_mode" = --dry-run-batch ]; then
  if ! mv -f -- "$batch_output_tmp" "$batch_output_file"; then
    printf 'BLOCKED: unable to write ready-to-merge batch file\n' >&2
    exit 1
  fi
  batch_output_tmp=
  printf '\nBatch dry-run complete: %s PR(s), %s blocked\n' \
    "$batch_count" "$blocked_count"
  printf 'Ready-to-merge batch: %s (%s PRs)\n' \
    "$batch_output_file" "$ready_count"
else
  printf '\nBatch merge complete: %s PR(s), %s blocked, %s skipped\n' \
    "$batch_count" "$blocked_count" "$skipped_count"
fi
if [ "$blocked_count" -gt 0 ] || [ "$skipped_count" -gt 0 ]; then
  exit 1
fi
exit 0
