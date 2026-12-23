#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
mkdir "$tmp_dir/bin"
head_sha=0123456789abcdef0123456789abcdef01234567

cat >"$tmp_dir/clock.sh" <<'MOCK'
unset SECONDS
SECONDS=0
sleep() {
  printf '%s\n' "$1" >>"$FAKE_GH_SLEEP_LOG"
  SECONDS=$((SECONDS + $1))
  if [ "${FAKE_GH_UPDATE_HEAD_WHILE_WAITING:-no}" = yes ]; then
    printf changed >"$FAKE_GH_STATE"
  fi
}
MOCK

cat >"$tmp_dir/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$FAKE_GH_LOG"

wait_for_marker() {
  local attempt
  for ((attempt = 0; attempt < 500; attempt++)); do
    [ ! -f "$FAKE_GH_PARALLEL_DIR/violation" ] || return 1
    if [ -f "$FAKE_GH_PARALLEL_DIR/$1" ]; then
      return 0
    fi
    command sleep 0.01
  done
  printf 'Timed out waiting for concurrency marker %s\n' "$1" >&2
  return 1
}

if [ "$1" = api ] && [[ "${*: -1}" =~ ^repos/example/[^/]+/pulls/[0-9]+/commits\?per_page=100$ ]]; then
  if [ "${FAKE_GH_COMMIT_ERROR:-no}" = yes ]; then
    printf 'Commit API unavailable\n' >&2
    exit 1
  fi
  if [ "${FAKE_GH_UPDATE_HEAD_DURING_COMMITS:-no}" = yes ]; then
    printf changed >"$FAKE_GH_STATE"
  fi
  default_commit_pages='[[{"sha":"0123456789abcdef0123456789abcdef01234567","author":{"login":"dependabot[bot]"}}]]'
  printf '%s\n' "${FAKE_GH_COMMIT_PAGES:-$default_commit_pages}"
  exit 0
fi

if [ "$1" = api ] && [[ "$2" =~ ^repos/example/(parallel-[a-d])(/pulls/([0-9]+)(/reviews)?)?$ ]]; then
  parallel_repo=${BASH_REMATCH[1]}
  parallel_number=${BASH_REMATCH[3]}
  if [ -z "${BASH_REMATCH[2]}" ]; then
    if [ ! -f "$FAKE_GH_PARALLEL_DIR/started-$parallel_repo" ]; then
      printf 'START %s\n' "$parallel_repo" >>"$FAKE_GH_PARALLEL_DIR/events"
      touch "$FAKE_GH_PARALLEL_DIR/started-$parallel_repo"
    fi
    if [ "$parallel_repo" != parallel-d ]; then
      wait_for_marker started-parallel-a
      wait_for_marker started-parallel-b
      wait_for_marker started-parallel-c
    fi
    printf '%s\n' '{"allow_squash_merge":true}'
  elif [ -n "${BASH_REMATCH[4]}" ]; then
    printf '%s\n' '{"commit_id":"0123456789abcdef0123456789abcdef01234567","state":"APPROVED"}'
  else
    if [ "$parallel_number" = 43 ] &&
      [ ! -f "$FAKE_GH_PARALLEL_DIR/merged-$parallel_repo-42" ] &&
      [ "$FAKE_GH_BATCH_MODE" = --merge-batch ]; then
      touch "$FAKE_GH_PARALLEL_DIR/violation"
      printf 'Later PR started before the earlier merge was confirmed\n' >&2
      exit 1
    fi
    if [ -f "$FAKE_GH_PARALLEL_DIR/merged-$parallel_repo-$parallel_number" ]; then
      printf '%s\n' '{"state":"closed","merged":true,"mergeable":true,"mergeable_state":"clean","head":{"sha":"0123456789abcdef0123456789abcdef01234567"},"user":{"login":"dependabot[bot]"},"draft":false,"commits":1,"title":"Parallel dependency update"}'
    else
      printf '%s\n' '{"state":"open","merged":false,"mergeable":true,"mergeable_state":"clean","head":{"sha":"0123456789abcdef0123456789abcdef01234567"},"user":{"login":"dependabot[bot]"},"draft":false,"commits":1,"title":"Parallel dependency update"}'
    fi
  fi
  exit 0
fi

if [ "$1" = pr ] && [[ "$2" = checks || "$2" = merge ]] &&
  [[ "$5" =~ ^example/(parallel-[a-d])$ ]]; then
  parallel_repo=${BASH_REMATCH[1]}
  if [ "$2" = merge ]; then
    touch "$FAKE_GH_PARALLEL_DIR/merged-$parallel_repo-$3"
    if [ "$parallel_repo" != parallel-a ] || [ "$3" = 43 ]; then
      printf 'DONE %s\n' "$parallel_repo" >>"$FAKE_GH_PARALLEL_DIR/events"
      touch "$FAKE_GH_PARALLEL_DIR/done-$parallel_repo"
    fi
    exit 0
  fi
  if [ "$parallel_repo" = parallel-a ] && [ "$3" = 42 ]; then
    if [ ! -f "$FAKE_GH_PARALLEL_DIR/waiting" ]; then
      touch "$FAKE_GH_PARALLEL_DIR/waiting"
      if [ "${FAKE_GH_PARALLEL_FAIL:-no}" = yes ]; then
        printf '%s\n' '[{"name":"test","state":"FAILURE","bucket":"fail"}]'
        printf 'DONE parallel-a\n' >>"$FAKE_GH_PARALLEL_DIR/events"
        exit 1
      fi
      printf '%s\n' '[{"name":"test","state":"IN_PROGRESS","bucket":"pending"}]'
      exit 8
    fi
    wait_for_marker done-parallel-d
  else
    wait_for_marker waiting
  fi
  if [ "$parallel_repo" = parallel-d ] && [ "$FAKE_GH_BATCH_MODE" = --dry-run-batch ]; then
    touch "$FAKE_GH_PARALLEL_DIR/done-parallel-d"
  fi
  printf '%s\n' '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  exit 0
fi

if [ "$1" = auth ] && [ "$2" = status ]; then exit 0; fi
if [ "$1" = event ] && [ "$2" = listen ] && [ "$3" = --help ]; then exit 0; fi
if [ "$1" = event ] && [ "$2" = listen ]; then
  if [ "$(cat "$FAKE_GH_STATE")" = queued ]; then
    printf merged >"$FAKE_GH_STATE"
  else
    printf clean >"$FAKE_GH_STATE"
  fi
  printf '%s\n' 'com.github.pull_request.head.changed.v1'
  exit 0
fi

if [ "$1" = api ] && [ "$2" = graphql ]; then
  if [ "${FAKE_GH_ROUTE_ERROR:-no}" = yes ]; then
    printf '{"errors":[{"message":"Forbidden"}],"data":{"repository":null}}\n'
    exit 1
  fi
  jq -n --argjson queue "${FAKE_GH_QUEUE_ENABLED:-false}" '
    {data: {repository: {pullRequest: {
      headRefOid: "0123456789abcdef0123456789abcdef01234567",
      isMergeQueueEnabled: $queue
    }}}}'
  exit 0
fi

if [ "$1" = api ]; then
  case "$2" in
    repos/example/project)
      printf '%s\n' '{"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":true}'
      exit 0
      ;;
    repos/example/project/pulls/42|repos/example/project/pulls/43)
      state=$(cat "$FAKE_GH_STATE")
      pr_state=open
      pr_merged=false
      pr_sha=0123456789abcdef0123456789abcdef01234567
      merge_state=$state
      if [ "$state" = merged ]; then
        pr_state=closed
        pr_merged=true
        merge_state=clean
      elif [ "$state" = changed ]; then
        pr_sha=abcdef0123456789abcdef0123456789abcdef01
        merge_state=clean
      fi
      jq -n --arg state "$pr_state" --arg original_state "$state" \
        --arg merge_state "$merge_state" --arg sha "$pr_sha" \
        --argjson merged "$pr_merged" --argjson count "${FAKE_GH_COMMIT_COUNT:-1}" '
        {state: $state, merged: $merged,
         mergeable: (if $merge_state == "unknown" then null else $merge_state != "dirty" end),
         mergeable_state: $merge_state, head: {sha: $sha},
         user: {login: "dependabot[bot]"}, draft: ($original_state == "draft"),
         commits: $count, title: "Bump package from 1.2.3 to 1.2.4"}'
      exit 0
      ;;
  esac
fi

if [ "$1" = pr ] && [ "$2" = checks ]; then
  if [[ " $* " == *" --watch "* ]]; then
    printf 'Unexpected unbounded CI watch\n' >&2
    exit 2
  fi
  check_bucket=${FAKE_GH_CHECK_BUCKET:-pass}
  if [ -n "${FAKE_GH_CHECK_SEQUENCE:-}" ] && [ "$3" = 42 ]; then
    read -r -a sequence <<<"$FAKE_GH_CHECK_SEQUENCE"
    read -r check_index <"$FAKE_GH_STATE.checks"
    check_bucket=${sequence[check_index]}
    if [ "$check_index" -lt "$((${#sequence[@]} - 1))" ]; then
      printf '%s\n' "$((check_index + 1))" >"$FAKE_GH_STATE.checks"
    fi
  fi
  if [[ " ${FAKE_GH_FAIL_ON:-} " == *" $3 "* ]]; then
    check_bucket=fail
  fi
  if [ "${FAKE_GH_UPDATE_HEAD_DURING_CHECKS:-no}" = yes ]; then
    printf changed >"$FAKE_GH_STATE"
  fi
  case "$check_bucket" in
    empty) printf '[]\n'; exit 0 ;;
    none) printf 'no checks reported\n'; exit 1 ;;
    error) printf 'API unavailable\n'; exit 4 ;;
    malformed) printf '{"not":"an array"}\n'; exit 0 ;;
  esac
  printf '%s\n' "[{\"name\":\"test\",\"state\":\"$check_bucket\",\"bucket\":\"$check_bucket\"}]"
  case "$check_bucket" in
    pending) exit 8 ;;
    fail|cancel) exit 1 ;;
    *) exit 0 ;;
  esac
fi

if [ "$1" = api ] &&
  [[ "$2" = repos/example/project/pulls/42/reviews ||
    "$2" = repos/example/project/pulls/43/reviews ]]; then
  if [ "${FAKE_GH_UPDATE_HEAD_AFTER_APPROVAL:-no}" = yes ]; then
    printf changed >"$FAKE_GH_STATE"
  else
    printf '%s' "${FAKE_GH_AFTER_APPROVAL_STATE:-clean}" >"$FAKE_GH_STATE"
  fi
  printf '%s\n' '{"commit_id":"0123456789abcdef0123456789abcdef01234567","state":"APPROVED"}'
  exit 0
fi

if [ "$1" = pr ] && [ "$2" = merge ]; then
  if [ "${FAKE_GH_MERGE_ERROR:-no}" = yes ]; then
    printf 'GitHub: required reviews are still missing\n' >&2
    exit 1
  fi
  if [ "${FAKE_GH_QUEUE_DELAY:-no}" = yes ]; then
    printf queued >"$FAKE_GH_STATE"
  else
    printf merged >"$FAKE_GH_STATE"
  fi
  exit 0
fi

printf 'Unexpected fake gh call: %s\n' "$*" >&2
exit 2
MOCK
chmod +x "$tmp_dir/bin/gh"

run_batch() {
  local batch_mode=$1
  printf '0\n' >"$tmp_dir/state.checks"
  : >"$tmp_dir/sleeps.log"
  PATH="$tmp_dir/bin:$PATH" \
    BASH_ENV="$tmp_dir/clock.sh" \
    HOME="$tmp_dir/home" \
    FAKE_GH_LOG="$tmp_dir/gh.log" \
    FAKE_GH_SLEEP_LOG="$tmp_dir/sleeps.log" \
    FAKE_GH_STATE="$tmp_dir/state" \
    FAKE_GH_BATCH_MODE="$batch_mode" \
    FAKE_GH_PARALLEL_DIR="${FAKE_GH_PARALLEL_DIR:-$tmp_dir/parallel}" \
    FAKE_GH_PARALLEL_FAIL="${FAKE_GH_PARALLEL_FAIL:-no}" \
    FAKE_GH_COMMIT_PAGES="${FAKE_GH_COMMIT_PAGES:-}" \
    FAKE_GH_COMMIT_COUNT="${FAKE_GH_COMMIT_COUNT:-1}" \
    FAKE_GH_COMMIT_ERROR="${FAKE_GH_COMMIT_ERROR:-no}" \
    FAKE_GH_UPDATE_HEAD_DURING_COMMITS="${FAKE_GH_UPDATE_HEAD_DURING_COMMITS:-no}" \
    FAKE_GH_ROUTE_ERROR="${FAKE_GH_ROUTE_ERROR:-no}" \
    FAKE_GH_AFTER_APPROVAL_STATE="${FAKE_GH_AFTER_APPROVAL_STATE:-clean}" \
    FAKE_GH_MERGE_ERROR="${FAKE_GH_MERGE_ERROR:-no}" \
    FAKE_GH_QUEUE_ENABLED="${FAKE_GH_QUEUE_ENABLED:-false}" \
    FAKE_GH_QUEUE_DELAY="${FAKE_GH_QUEUE_DELAY:-no}" \
    FAKE_GH_CHECK_BUCKET="${FAKE_GH_CHECK_BUCKET:-pass}" \
    FAKE_GH_CHECK_SEQUENCE="${FAKE_GH_CHECK_SEQUENCE:-}" \
    FAKE_GH_UPDATE_HEAD_DURING_CHECKS="${FAKE_GH_UPDATE_HEAD_DURING_CHECKS:-no}" \
    FAKE_GH_UPDATE_HEAD_WHILE_WAITING="${FAKE_GH_UPDATE_HEAD_WHILE_WAITING:-no}" \
    FAKE_GH_UPDATE_HEAD_AFTER_APPROVAL="${FAKE_GH_UPDATE_HEAD_AFTER_APPROVAL:-no}" \
    FAKE_GH_FAIL_ON="${FAKE_GH_FAIL_ON:-}" \
    bash "$script_dir/process-pr.sh" "$batch_mode" "$tmp_dir/batch.tsv"
}

run_one_row_batch() {
  local mode=$1
  local batch_mode=--dry-run-batch
  local require_checks=no
  if [ "$mode" = --merge ]; then
    batch_mode=--merge-batch
  fi
  if [ "$#" -gt 1 ]; then
    [ "$2" = --require-checks ] || return 2
    require_checks=yes
  fi
  printf 'example/project\t42\t%s\t%s\n' "$require_checks" "$head_sha" >"$tmp_dir/batch.tsv"
  run_batch "$batch_mode"
}

run_merge_batch() {
  run_batch --merge-batch
}

if bash "$script_dir/process-pr.sh" example/project 42 --dry-run >"$tmp_dir/single.out" 2>&1; then
  printf 'Single-PR CLI invocation unexpectedly succeeded\n' >&2
  exit 1
fi
grep -q 'Usage: .*--dry-run-batch.*--merge-batch' "$tmp_dir/single.out"

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
dry_run_output=$(run_one_row_batch --dry-run)
[[ "$dry_run_output" == *'WOULD APPROVE AND ATTEMPT MERGE (squash)'* ]]
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Dry run attempted a mutating PR command\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
merge_output=$(run_one_row_batch --merge)
[[ "$merge_output" == *'MERGED (squash)'* ]]
grep -q '^api repos/example/project/pulls/42/reviews --method POST -f event=APPROVE -f commit_id=0123456789abcdef0123456789abcdef01234567$' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--squash' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--match-head-commit 0123456789abcdef0123456789abcdef01234567' "$tmp_dir/gh.log"

commit_pages='[[{"sha":"older-commit","author":{"login":"dependabot[bot]"},"committer":{"login":"someone"}}],[{"sha":"0123456789abcdef0123456789abcdef01234567","author":{"login":"dependabot[bot]"}}]]'
: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
authored_output=$(FAKE_GH_COMMIT_PAGES="$commit_pages" FAKE_GH_COMMIT_COUNT=2 run_one_row_batch --merge)
[[ "$authored_output" == *'MERGED (squash)'* ]]
grep -q '^api --paginate --slurp repos/example/project/pulls/42/commits?per_page=100$' "$tmp_dir/gh.log"

for blocker in mixed-author missing-author empty malformed truncated stale unreadable head-change; do
  : >"$tmp_dir/gh.log"
  printf blocked >"$tmp_dir/state"
  if (
    case "$blocker" in
      mixed-author)
        export FAKE_GH_COMMIT_PAGES='[[{"sha":"older-commit","author":{"login":"someone"}}],[{"sha":"0123456789abcdef0123456789abcdef01234567","author":{"login":"dependabot[bot]"}}]]'
        export FAKE_GH_COMMIT_COUNT=2
        ;;
      missing-author) export FAKE_GH_COMMIT_PAGES='[[{"sha":"0123456789abcdef0123456789abcdef01234567","author":null}]]' ;;
      empty) export FAKE_GH_COMMIT_PAGES='[[]]' ;;
      malformed) export FAKE_GH_COMMIT_PAGES='{"message":"unexpected"}' ;;
      truncated) export FAKE_GH_COMMIT_COUNT=2 ;;
      stale) export FAKE_GH_COMMIT_PAGES='[[{"sha":"different-head","author":{"login":"dependabot[bot]"}}]]' ;;
      unreadable) export FAKE_GH_COMMIT_ERROR=yes ;;
      head-change) export FAKE_GH_UPDATE_HEAD_DURING_COMMITS=yes ;;
    esac
    run_one_row_batch --merge
  ) >"$tmp_dir/commits-blocked.out" 2>&1; then
    printf 'Commit evidence %s unexpectedly allowed a merge\n' "$blocker" >&2
    exit 1
  fi
  grep -q 'BLOCKED:' "$tmp_dir/commits-blocked.out"
  if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
    printf 'Rejected commit evidence was followed by an approval or merge\n' >&2
    exit 1
  fi
done

for blocker in draft dirty future; do
  : >"$tmp_dir/gh.log"
  printf '%s' "$blocker" >"$tmp_dir/state"
  if run_one_row_batch --merge >"$tmp_dir/readiness-blocked.out" 2>&1; then
    printf 'Readiness blocker %s unexpectedly allowed a merge\n' "$blocker" >&2
    exit 1
  fi
  grep -q 'BLOCKED:' "$tmp_dir/readiness-blocked.out"
  if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
    printf 'Readiness blocker was followed by an approval or merge\n' >&2
    exit 1
  fi
done

: >"$tmp_dir/gh.log"
printf clean >"$tmp_dir/state"
if FAKE_GH_ROUTE_ERROR=yes run_one_row_batch --merge >"$tmp_dir/queue-error.out" 2>&1; then
  printf 'Unreadable merge queue settings unexpectedly allowed a merge\n' >&2
  exit 1
fi
grep -q 'BLOCKED: unable to read merge queue settings' "$tmp_dir/queue-error.out"
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Unreadable queue settings were followed by an approval or merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf unstable >"$tmp_dir/state"
unstable_output=$(run_one_row_batch --dry-run)
[[ "$unstable_output" == *'WOULD APPROVE AND ATTEMPT MERGE (squash)'* ]]
[[ ! -s "$tmp_dir/sleeps.log" ]]

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_AFTER_APPROVAL_STATE=blocked FAKE_GH_MERGE_ERROR=yes \
  run_one_row_batch --merge >"$tmp_dir/rejected-merge.out" 2>&1; then
  printf 'GitHub merge rejection unexpectedly reported success\n' >&2
  exit 1
fi
grep -q 'Approved example/project#42' "$tmp_dir/rejected-merge.out"
grep -q 'BLOCKED: merge failed: GitHub: required reviews are still missing' "$tmp_dir/rejected-merge.out"
[[ "$(grep -c '^pr merge ' "$tmp_dir/gh.log")" -eq 1 ]]

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
queue_preview=$(FAKE_GH_QUEUE_ENABLED=true run_one_row_batch --dry-run)
[[ "$queue_preview" == *'WOULD APPROVE AND ENQUEUE (merge queue)'* ]]
[[ "$(cat "$tmp_dir/home/.cache/merge-dependabot-prs/batch.tsv")" = "$(printf 'example/project\t42\tno\t%s' "$head_sha")" ]]
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Queue preview attempted an approval or merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
queue_output=$(FAKE_GH_QUEUE_ENABLED=true FAKE_GH_AFTER_APPROVAL_STATE=blocked \
  FAKE_GH_QUEUE_DELAY=yes run_one_row_batch --merge)
[[ "$queue_output" == *'MERGED (merge queue)'* ]]
grep -q '^pr merge 42 --repo example/project --match-head-commit 0123456789abcdef0123456789abcdef01234567$' "$tmp_dir/gh.log"
grep -q '^event listen --resource .*com.github.pull_request.state.changed.v1' "$tmp_dir/gh.log"
if grep -Eq '^pr merge .*--(admin|auto|squash|merge|rebase)( |$)' "$tmp_dir/gh.log"; then
  printf 'Queue submission used a direct merge or bypass flag\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf behind >"$tmp_dir/state"
event_output=$(FAKE_GH_EVENT=head-changed run_one_row_batch --dry-run)
[[ "$event_output" == *'Observed PR event: com.github.pull_request.head.changed.v1'* ]]
[[ "$event_output" == *'WOULD APPROVE AND ATTEMPT MERGE (squash)'* ]]
grep -q '^event listen ' "$tmp_dir/gh.log"

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
empty_output=$(FAKE_GH_CHECK_BUCKET=none run_one_row_batch --dry-run)
[[ "$empty_output" == *'no checks reported; proceeding'* ]]
[[ "$empty_output" == *'WOULD APPROVE AND ATTEMPT MERGE (squash)'* ]]
[[ ! -s "$tmp_dir/sleeps.log" ]]

: >"$tmp_dir/gh.log"
printf changed >"$tmp_dir/state"
if run_one_row_batch --dry-run >"$tmp_dir/stale-head.out" 2>&1; then
  printf 'Changed head unexpectedly passed preview\n' >&2
  exit 1
fi
grep -q 'BLOCKED: PR head changed since classification' "$tmp_dir/stale-head.out"
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Changed head was followed by an approval or merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_UPDATE_HEAD_DURING_CHECKS=yes run_one_row_batch --merge \
  >"$tmp_dir/head-change-during-checks.out" 2>&1; then
  printf 'Head change during CI unexpectedly allowed a merge\n' >&2
  exit 1
fi
grep -q 'BLOCKED: PR head changed since classification' \
  "$tmp_dir/head-change-during-checks.out"
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Head change during CI was followed by an approval or merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_UPDATE_HEAD_AFTER_APPROVAL=yes run_one_row_batch --merge \
  >"$tmp_dir/head-change-after-approval.out" 2>&1; then
  printf 'Head change after approval unexpectedly allowed a merge\n' >&2
  exit 1
fi
grep -q 'BLOCKED: PR head changed since classification' \
  "$tmp_dir/head-change-after-approval.out"
grep -q '^api repos/example/project/pulls/42/reviews --method POST -f event=APPROVE -f commit_id=0123456789abcdef0123456789abcdef01234567$' "$tmp_dir/gh.log"
if grep -q '^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Head change after approval was followed by a merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
empty_merge_output=$(FAKE_GH_CHECK_BUCKET=empty run_one_row_batch --merge)
[[ "$empty_merge_output" == *'MERGED (squash)'* ]]
grep -q '^api repos/example/project/pulls/42/reviews --method POST -f event=APPROVE -f commit_id=0123456789abcdef0123456789abcdef01234567$' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--squash' "$tmp_dir/gh.log"

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_BUCKET=fail run_one_row_batch --merge >"$tmp_dir/failure.out" 2>&1; then
  printf 'Failing checks unexpectedly allowed processing\n' >&2
  exit 1
fi
grep -q 'BLOCKED: CI did not pass (test: fail)' "$tmp_dir/failure.out"
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Failing checks were followed by a mutating PR command\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
pending_output=$(FAKE_GH_CHECK_SEQUENCE='pending pass' run_one_row_batch --merge)
[[ "$pending_output" == *'CI: 1 checks passed'* ]]
[[ "$pending_output" == *'MERGED (squash)'* ]]
[[ "$(cat "$tmp_dir/sleeps.log")" = 30 ]]
[[ "$(grep -c '^pr checks ' "$tmp_dir/gh.log")" -eq 2 ]]

for check_bucket in cancel skipping; do
  : >"$tmp_dir/gh.log"
  printf blocked >"$tmp_dir/state"
  if FAKE_GH_CHECK_BUCKET="$check_bucket" run_one_row_batch --merge \
    >"$tmp_dir/check-result.out" 2>&1; then
    printf 'Non-passing check %s unexpectedly allowed a merge\n' "$check_bucket" >&2
    exit 1
  fi
  grep -q "BLOCKED: CI did not pass (test: $check_bucket)" "$tmp_dir/check-result.out"
  [[ ! -s "$tmp_dir/sleeps.log" ]]
  if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
    printf 'Non-passing checks were followed by an approval or merge\n' >&2
    exit 1
  fi
done

for check_bucket in empty error malformed unknown; do
  : >"$tmp_dir/gh.log"
  printf blocked >"$tmp_dir/state"
  if FAKE_GH_CHECK_SEQUENCE="pending $check_bucket" run_one_row_batch --merge \
    >"$tmp_dir/unreadable-checks.out" 2>&1; then
    printf 'Missing or unreadable CI unexpectedly allowed a merge\n' >&2
    exit 1
  fi
  if [ "$check_bucket" = empty ]; then
    grep -q 'BLOCKED: previously reported CI checks disappeared' "$tmp_dir/unreadable-checks.out"
  else
    grep -q 'BLOCKED: unable to read CI results' "$tmp_dir/unreadable-checks.out"
  fi
  [[ "$(cat "$tmp_dir/sleeps.log")" = 30 ]]
  if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
    printf 'Missing or unreadable CI was followed by an approval or merge\n' >&2
    exit 1
  fi
done

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_SEQUENCE='pending pass' FAKE_GH_UPDATE_HEAD_WHILE_WAITING=yes \
  run_one_row_batch --merge >"$tmp_dir/head-change-while-waiting.out" 2>&1; then
  printf 'Head change between CI polls unexpectedly allowed a merge\n' >&2
  exit 1
fi
grep -q 'BLOCKED: PR head changed since classification' "$tmp_dir/head-change-while-waiting.out"
[[ "$(grep -c '^pr checks ' "$tmp_dir/gh.log")" -eq 1 ]]
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Head change between CI polls was followed by an approval or merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_BUCKET=pending run_one_row_batch --merge >"$tmp_dir/ci-timeout.out" 2>&1; then
  printf 'Pending CI unexpectedly passed its deadline\n' >&2
  exit 1
fi
grep -q 'BLOCKED: CI did not pass within 15 minutes' "$tmp_dir/ci-timeout.out"
jq -s -e 'length == 30 and add == 900 and all(.[]; . == 30)' "$tmp_dir/sleeps.log" >/dev/null
[[ "$(grep -c '^pr checks ' "$tmp_dir/gh.log")" -eq 31 ]]
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'CI timeout was followed by an approval or merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_BUCKET=empty run_one_row_batch --merge --require-checks >"$tmp_dir/empty.out" 2>&1; then
  printf 'Empty checks unexpectedly allowed a required-check update\n' >&2
  exit 1
fi
grep -q 'BLOCKED: this update requires checks, but none were reported' "$tmp_dir/empty.out"
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Required-check update without checks was followed by a mutating PR command\n' >&2
  exit 1
fi

printf 'example/project\t42\tno\t%s\nexample/project\t43\tyes\t%s\n' \
  "$head_sha" "$head_sha" >"$tmp_dir/batch.tsv"
: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
batch_output=$(run_batch --dry-run-batch)
[[ "$batch_output" == *'WOULD APPROVE AND ATTEMPT MERGE (squash): example/project#42'* ]]
[[ "$batch_output" == *'WOULD APPROVE AND ATTEMPT MERGE (squash): example/project#43'* ]]
[[ "$batch_output" == *'Batch dry-run complete: 2 PR(s), 0 blocked'* ]]
ready_batch_file=$tmp_dir/home/.cache/merge-dependabot-prs/batch.tsv
[[ "$(cat "$ready_batch_file")" = "$(printf 'example/project\t42\tno\t%s\nexample/project\t43\tyes\t%s' "$head_sha" "$head_sha")" ]]
HOME="$tmp_dir/home" bash "$script_dir/select-batch.sh" example/project#43
[[ "$(cat "$ready_batch_file")" = "$(printf 'example/project\t43\tyes\t%s' "$head_sha")" ]]
if HOME="$tmp_dir/home" bash "$script_dir/select-batch.sh" example/project#42 \
  >"$tmp_dir/select.out" 2>&1; then
  printf 'Selection of a PR absent from the ready batch unexpectedly succeeded\n' >&2
  exit 1
fi
[[ "$(cat "$ready_batch_file")" = "$(printf 'example/project\t43\tyes\t%s' "$head_sha")" ]]
number_42_line=$(grep -n '^api repos/example/project/pulls/42$' "$tmp_dir/gh.log" | head -n 1 | cut -d: -f1)
number_43_line=$(grep -n '^api repos/example/project/pulls/43$' "$tmp_dir/gh.log" | head -n 1 | cut -d: -f1)
[[ "$number_42_line" -lt "$number_43_line" ]]
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Batch dry-run attempted a mutating PR command\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_SEQUENCE=pending run_batch --dry-run-batch >"$tmp_dir/batch-timeout.out" 2>&1; then
  printf 'Batch preview unexpectedly succeeded with timed-out CI\n' >&2
  exit 1
fi
grep -q 'BLOCKED: CI did not pass within 15 minutes' "$tmp_dir/batch-timeout.out"
grep -q 'WOULD APPROVE AND ATTEMPT MERGE (squash): example/project#43' "$tmp_dir/batch-timeout.out"
[[ "$(cat "$ready_batch_file")" = "$(printf 'example/project\t43\tyes\t%s' "$head_sha")" ]]
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Timed-out batch preview attempted an approval or merge\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_FAIL_ON=42 run_batch --dry-run-batch >"$tmp_dir/batch-failure.out" 2>&1; then
  printf 'Batch with a failing first PR unexpectedly succeeded\n' >&2
  exit 1
fi
grep -q 'Batch preview blocked: example/project#42' "$tmp_dir/batch-failure.out"
grep -q 'WOULD APPROVE AND ATTEMPT MERGE (squash): example/project#43' "$tmp_dir/batch-failure.out"
grep -q 'Batch dry-run complete: 2 PR(s), 1 blocked' "$tmp_dir/batch-failure.out"
[[ "$(cat "$ready_batch_file")" = "$(printf 'example/project\t43\tyes\t%s' "$head_sha")" ]]
grep -q '^api repos/example/project/pulls/43$' "$tmp_dir/gh.log"
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Blocked batch dry-run attempted a mutating PR command\n' >&2
  exit 1
fi

printf 'example/project\t42\tyes\t%s\n' "$head_sha" >"$tmp_dir/batch.tsv"
: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
merge_batch_output=$(run_merge_batch)
[[ "$merge_batch_output" == *'MERGED (squash): example/project#42'* ]]
[[ "$merge_batch_output" == *'Batch merge complete: 1 PR(s), 0 blocked, 0 skipped'* ]]
grep -q '^api repos/example/project/pulls/42/reviews --method POST -f event=APPROVE -f commit_id=0123456789abcdef0123456789abcdef01234567$' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--squash' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--match-head-commit 0123456789abcdef0123456789abcdef01234567' "$tmp_dir/gh.log"

printf 'example/project\t42\tno\t%s\nexample/project\t43\tyes\t%s\n' \
  "$head_sha" "$head_sha" >"$tmp_dir/batch.tsv"
: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_FAIL_ON=42 run_merge_batch >"$tmp_dir/merge-batch-failure.out" 2>&1; then
  printf 'Batch merge with a failing first PR unexpectedly succeeded\n' >&2
  exit 1
fi
grep -q 'Batch merge blocked: example/project#42' "$tmp_dir/merge-batch-failure.out"
grep -q 'SKIPPED: example/project#43' "$tmp_dir/merge-batch-failure.out"
grep -q 'Batch merge complete: 2 PR(s), 1 blocked, 1 skipped' \
  "$tmp_dir/merge-batch-failure.out"
if grep -q '^api repos/example/project/pulls/43$' "$tmp_dir/gh.log"; then
  printf 'Batch merge processed a later PR in a repository after a failure\n' >&2
  exit 1
fi
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Failed batch merge unexpectedly approved or merged a PR\n' >&2
  exit 1
fi

printf 'example/project\t42\tyes\t%s\n' "$head_sha" >"$tmp_dir/batch.tsv"
: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_BUCKET=empty run_merge_batch >"$tmp_dir/merge-batch-empty.out" 2>&1; then
  printf 'Batch merge with required checks unexpectedly passed without checks\n' >&2
  exit 1
fi
grep -q 'BLOCKED: this update requires checks, but none were reported' \
  "$tmp_dir/merge-batch-empty.out"
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Missing required checks were followed by a mutating batch command\n' >&2
  exit 1
fi

printf 'example/project\t43\tyes\t%s\n' "$head_sha" >"$tmp_dir/batch.tsv"
: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_BUCKET=empty run_batch --dry-run-batch >"$tmp_dir/batch-empty.out" 2>&1; then
  printf 'Batch required-check PR unexpectedly passed with no checks\n' >&2
  exit 1
fi
grep -q 'BLOCKED: this update requires checks, but none were reported' "$tmp_dir/batch-empty.out"
grep -q 'Batch dry-run complete: 1 PR(s), 1 blocked' "$tmp_dir/batch-empty.out"
[[ ! -s "$ready_batch_file" ]]
if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
  printf 'Blocked batch dry-run attempted a mutating PR command\n' >&2
  exit 1
fi

for parallel_mode in --dry-run-batch --merge-batch; do
  parallel_dir=$tmp_dir/parallel-${parallel_mode#--}
  mkdir "$parallel_dir"
  printf 'example/parallel-d\t42\tno\t%s\nexample/parallel-a\t42\tno\t%s\nexample/parallel-b\t42\tno\t%s\nexample/parallel-a\t43\tyes\t%s\nexample/parallel-c\t42\tno\t%s\n' \
    "$head_sha" "$head_sha" "$head_sha" "$head_sha" "$head_sha" >"$tmp_dir/batch.tsv"
  : >"$tmp_dir/gh.log"
  parallel_output=$(FAKE_GH_PARALLEL_DIR="$parallel_dir" run_batch "$parallel_mode")
  [[ ! -f "$parallel_dir/violation" ]]
  [[ "$parallel_output" == *'5 PR(s), 0 blocked'* ]]
  reported_repos=$(printf '%s\n' "$parallel_output" |
    sed -n 's/^== Batch .* \(example\/parallel-[a-d]\)#.*/\1/p')
  [[ "$reported_repos" = $'example/parallel-a\nexample/parallel-a\nexample/parallel-b\nexample/parallel-c\nexample/parallel-d' ]]
  if [ "$parallel_mode" = --dry-run-batch ]; then
    expected_ready=$(printf 'example/parallel-a\t42\tno\t%s\nexample/parallel-a\t43\tyes\t%s\nexample/parallel-b\t42\tno\t%s\nexample/parallel-c\t42\tno\t%s\nexample/parallel-d\t42\tno\t%s' \
      "$head_sha" "$head_sha" "$head_sha" "$head_sha" "$head_sha")
    [[ "$(cat "$ready_batch_file")" = "$expected_ready" ]]
    if grep -Eq '^api .*reviews|^pr merge ' "$tmp_dir/gh.log"; then
      printf 'Concurrent preview attempted an approval or merge\n' >&2
      exit 1
    fi
  else
    jq -R -s -e '
      split("\n") | map(select(length > 0) | split(" ")) |
      reduce .[] as $event ({active: 0, peak: 0, valid: true};
        .active += (if $event[0] == "START" then 1 else -1 end) |
        .peak = ([.peak, .active] | max) |
        .valid = (.valid and .active >= 0 and .active <= 3)
      ) | .valid and .peak == 3 and .active == 0
    ' "$parallel_dir/events" >/dev/null
    [[ "$(grep -c '^pr merge ' "$tmp_dir/gh.log")" -eq 5 ]]
    [[ -f "$parallel_dir/merged-parallel-a-43" ]]
  fi
done

parallel_dir=$tmp_dir/parallel-failure
mkdir "$parallel_dir"
: >"$tmp_dir/gh.log"
if FAKE_GH_PARALLEL_DIR="$parallel_dir" FAKE_GH_PARALLEL_FAIL=yes \
  run_batch --merge-batch >"$tmp_dir/parallel-failure.out" 2>&1; then
  printf 'Concurrent merge with a failing repository unexpectedly succeeded\n' >&2
  exit 1
fi
grep -q 'SKIPPED: example/parallel-a#43' "$tmp_dir/parallel-failure.out"
grep -q '5 PR(s), 1 blocked, 1 skipped' "$tmp_dir/parallel-failure.out"
if grep -q '^api repos/example/parallel-a/pulls/43' "$tmp_dir/gh.log"; then
  printf 'Failed repository processed a later PR\n' >&2
  exit 1
fi
[[ "$(grep -c '^pr merge ' "$tmp_dir/gh.log")" -eq 3 ]]
[[ -f "$parallel_dir/merged-parallel-d-42" ]]

printf 'preview contents\n' >"$tmp_dir/home/.cache/merge-dependabot-prs/preview-batch.tsv"
HOME="$tmp_dir/home" bash "$script_dir/cleanup-batches.sh"
[[ ! -e "$ready_batch_file" ]]
[[ ! -e "$tmp_dir/home/.cache/merge-dependabot-prs/preview-batch.tsv" ]]

printf 'process-pr tests passed\n'
