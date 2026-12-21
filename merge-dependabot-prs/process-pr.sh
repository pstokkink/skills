#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s OWNER/REPO PR_NUMBER (--dry-run|--merge) [--require-checks]\n' "$0" >&2
  exit 2
}

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then usage; fi
repo=$1
number=$2
mode=$3
require_checks=no
if [ "$#" -eq 4 ]; then
  [ "$4" = --require-checks ] || usage
  require_checks=yes
fi
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
[[ "$number" =~ ^[1-9][0-9]*$ ]] || usage
case "$mode" in
  --dry-run|--merge) ;;
  *) usage ;;
esac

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
  IFS=$'\t' read -r state merged mergeable merge_state head_sha author title < <(
    printf '%s' "$response" | jq -r '[
      .state,
      (.merged | tostring),
      (if .mergeable == null then "null" else (.mergeable | tostring) end),
      (.mergeable_state // "unknown"),
      .head.sha,
      .user.login,
      .title
    ] | @tsv'
  )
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

wait_until_ready() {
  local deadline=$((SECONDS + 900))
  while true; do
    [ "$state" = open ] || {
      printf 'BLOCKED: PR is no longer open (state=%s)\n' "$state" >&2
      return 1
    }
    if [ "$mergeable" = true ] &&
      [ "$merge_state" != behind ] &&
      [ "$merge_state" != dirty ] &&
      [ "$merge_state" != unknown ]; then
      return 0
    fi
    if [ "$merge_state" = dirty ]; then
      printf 'BLOCKED: PR has merge conflicts\n' >&2
      return 1
    fi
    if [ "$mergeable" = false ] &&
      [ "$merge_state" != behind ] &&
      [ "$merge_state" != unknown ]; then
      printf 'BLOCKED: mergeable=%s merge_state=%s\n' "$mergeable" "$merge_state" >&2
      return 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf 'BLOCKED: mergeability did not become ready within 15 minutes (mergeable=%s merge_state=%s)\n' \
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
  done
}

read_checks() {
  local output
  if output=$(gh pr checks "$number" --repo "$repo" --json name,state,bucket 2>&1); then
    if ! printf '%s' "$output" | jq -e 'type == "array"' >/dev/null; then
      check_error="unexpected check response: $output"
      return 1
    fi
    check_json=$output
    return 0
  fi
  if [[ "$output" == *'no checks reported'* ]]; then
    check_json='[]'
    return 0
  fi
  check_error=$output
  return 1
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
printf 'PR %s#%s: %s\n' "$repo" "$number" "$title"

attempt=1
while [ "$attempt" -le 5 ]; do
  wait_until_ready || exit 1
  checked_sha=$head_sha
  if ! read_checks; then
    printf 'BLOCKED: unable to read CI results\n%s\n' "$check_error" >&2
    exit 1
  fi
  check_count=$(printf '%s' "$check_json" | jq 'length')
  if [ "$check_count" -eq 0 ]; then
    if [ "$require_checks" = yes ]; then
      printf 'BLOCKED: this update requires checks, but none were reported\n' >&2
      exit 1
    fi
    printf 'CI: no checks reported; proceeding under the minor/patch no-check policy\n'
  else
    if check_output=$(gh pr checks "$number" --repo "$repo" --watch 2>&1); then
      check_exit=0
    else
      check_exit=$?
    fi
    if [ "$check_exit" -ne 0 ]; then
      printf 'BLOCKED: CI command exited %s\n%s\n' "$check_exit" "$check_output" >&2
      exit 1
    fi
    if ! read_checks; then
      printf 'BLOCKED: unable to read completed CI results\n%s\n' "$check_error" >&2
      exit 1
    fi
    check_count=$(printf '%s' "$check_json" | jq 'length')
    if [ "$check_count" -eq 0 ]; then
      if [ "$require_checks" = yes ]; then
        printf 'BLOCKED: no checks remained after waiting\n' >&2
        exit 1
      fi
      printf 'CI: no checks reported after waiting; proceeding under the minor/patch no-check policy\n'
    elif ! printf '%s' "$check_json" | jq -e 'all(.[]; .bucket == "pass")' >/dev/null; then
      check_summary=$(printf '%s' "$check_json" | jq -r '
        map(select(.bucket != "pass") | "\(.name): \(.bucket)") | join(", ")
      ')
      printf 'BLOCKED: CI did not pass (%s)\n' "$check_summary" >&2
      exit 1
    else
      printf 'CI: %s checks passed\n' "$check_count"
    fi
  fi

  fetch_pr || {
    printf 'BLOCKED: unable to re-fetch PR after CI\n' >&2
    exit 1
  }
  [ "$state" = open ] || {
    printf 'BLOCKED: PR state changed to %s after CI\n' "$state" >&2
    exit 1
  }
  if [ "$head_sha" != "$checked_sha" ]; then
    printf 'Head changed during CI; rechecking %s\n' "$head_sha"
    attempt=$((attempt + 1))
    continue
  fi
  wait_until_ready || exit 1
  if [ "$head_sha" != "$checked_sha" ]; then
    printf 'Head changed while refreshing readiness; rechecking %s\n' "$head_sha"
    attempt=$((attempt + 1))
    continue
  fi

  if [ "$mode" = --dry-run ]; then
    printf 'WOULD APPROVE AND MERGE (%s): %s#%s\n' "$method" "$repo" "$number"
    exit 0
  fi

  if ! gh pr review "$number" --repo "$repo" --approve; then
    printf 'BLOCKED: PR approval failed\n' >&2
    exit 1
  fi
  printf 'Approved %s#%s\n' "$repo" "$number"
  fetch_pr || {
    printf 'BLOCKED: unable to verify PR after approval\n' >&2
    exit 1
  }
  if [ "$state" != open ]; then
    if [ "$state" = closed ] && [ "$merged" = true ]; then
      printf 'MERGED by another actor: %s#%s\n' "$repo" "$number"
      exit 0
    fi
    printf 'BLOCKED: PR state changed to %s after approval\n' "$state" >&2
    exit 1
  fi
  wait_until_ready || exit 1
  if [ "$head_sha" != "$checked_sha" ]; then
    printf 'Head changed after approval; rechecking %s\n' "$head_sha"
    attempt=$((attempt + 1))
    continue
  fi
  if [ "$mergeable" != true ] || [ "$merge_state" != clean ]; then
    printf 'BLOCKED: after approval mergeable=%s merge_state=%s; not merging\n' \
      "$mergeable" "$merge_state" >&2
    exit 1
  fi

  if merge_output=$(gh pr merge "$number" --repo "$repo" "--$method" \
    --match-head-commit "$checked_sha" 2>&1); then
    merge_exit=0
  else
    merge_exit=$?
  fi
  if [ "$merge_exit" -ne 0 ]; then
    printf 'Merge attempt failed: %s\n' "$merge_output" >&2
    if printf '%s' "$merge_output" | grep -Eiq 'merge queue|queue.*required|require.*queue'; then
      if merge_output=$(gh pr merge "$number" --repo "$repo" "--$method" \
        --match-head-commit "$checked_sha" --auto 2>&1); then
        merge_exit=0
      else
        merge_exit=$?
      fi
    fi
  fi
  if [ "$merge_exit" -ne 0 ] &&
    printf '%s' "$merge_output" | grep -Eiq 'head.*(match|sha)|match.*head'; then
    fetch_pr || {
      printf 'BLOCKED: merge head changed and current PR state could not be fetched\n' >&2
      exit 1
    }
    if [ "$state" = open ] && [ "$head_sha" != "$checked_sha" ]; then
      printf 'Head changed before merge; rechecking %s\n' "$head_sha"
      attempt=$((attempt + 1))
      continue
    fi
  fi
  if [ "$merge_exit" -ne 0 ]; then
    printf 'BLOCKED: merge failed: %s\n' "$merge_output" >&2
    exit 1
  fi
  printf 'Merge submitted with %s: %s\n' "$method" "$merge_output"

  merge_deadline=$((SECONDS + 900))
  while true; do
    fetch_pr || {
      printf 'BLOCKED: merge submitted but final state could not be fetched\n' >&2
      exit 1
    }
    if [ "$state" = closed ] && [ "$merged" = true ]; then
      printf 'MERGED (%s): %s#%s\n' "$method" "$repo" "$number"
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
done

printf 'BLOCKED: head changed repeatedly during checks\n' >&2
exit 1
