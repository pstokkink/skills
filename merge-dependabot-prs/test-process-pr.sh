#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
mkdir "$tmp_dir/bin"

cat >"$tmp_dir/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$FAKE_GH_LOG"

if [ "$1" = auth ] && [ "$2" = status ]; then exit 0; fi
if [ "$1" = event ] && [ "$2" = listen ] && [ "$3" = --help ]; then exit 0; fi
if [ "$1" = event ] && [ "$2" = listen ]; then
  printf clean >"$FAKE_GH_STATE"
  printf '%s\n' 'com.github.pull_request.head.changed.v1'
  exit 0
fi

if [ "$1" = api ]; then
  case "$2" in
    repos/example/project)
      printf '%s\n' '{"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":true}'
      exit 0
      ;;
    repos/example/project/pulls/42)
      state=$(cat "$FAKE_GH_STATE")
      if [ "$state" = merged ]; then
        printf '%s\n' '{"state":"closed","merged":true,"mergeable":true,"mergeable_state":"clean","head":{"sha":"abc123"},"user":{"login":"dependabot[bot]"},"title":"Bump package from 1.2.3 to 1.2.4"}'
      elif [ "$state" = clean ]; then
        printf '%s\n' '{"state":"open","merged":false,"mergeable":true,"mergeable_state":"clean","head":{"sha":"abc123"},"user":{"login":"dependabot[bot]"},"title":"Bump package from 1.2.3 to 1.2.4"}'
      elif [ "$state" = behind ]; then
        printf '%s\n' '{"state":"open","merged":false,"mergeable":true,"mergeable_state":"behind","head":{"sha":"abc123"},"user":{"login":"dependabot[bot]"},"title":"Bump package from 1.2.3 to 1.2.4"}'
      else
        printf '%s\n' '{"state":"open","merged":false,"mergeable":true,"mergeable_state":"blocked","head":{"sha":"abc123"},"user":{"login":"dependabot[bot]"},"title":"Bump package from 1.2.3 to 1.2.4"}'
      fi
      exit 0
      ;;
  esac
fi

if [ "$1" = pr ] && [ "$2" = checks ]; then
  if [[ " $* " == *" --watch "* ]]; then
    if [ "${FAKE_GH_CHECK_BUCKET:-pass}" = empty ]; then
      printf 'no checks reported\n'
      exit 0
    fi
    if [ "${FAKE_GH_CHECK_BUCKET:-pass}" = pass ]; then
      printf 'test\tpass\t1s\thttps://example.invalid/check\n'
      exit 0
    fi
    printf 'test\tfail\t1s\thttps://example.invalid/check\n'
    exit 1
  fi
  if [ "${FAKE_GH_CHECK_BUCKET:-pass}" = empty ]; then
    printf '[]\n'
    exit 0
  fi
  printf '%s\n' "[{\"name\":\"test\",\"state\":\"${FAKE_GH_CHECK_BUCKET:-pass}\",\"bucket\":\"${FAKE_GH_CHECK_BUCKET:-pass}\"}]"
  exit 0
fi

if [ "$1" = pr ] && [ "$2" = review ]; then
  printf clean >"$FAKE_GH_STATE"
  exit 0
fi

if [ "$1" = pr ] && [ "$2" = merge ]; then
  printf merged >"$FAKE_GH_STATE"
  exit 0
fi

printf 'Unexpected fake gh call: %s\n' "$*" >&2
exit 2
MOCK
chmod +x "$tmp_dir/bin/gh"

run_helper() {
  local mode=$1
  shift
  PATH="$tmp_dir/bin:$PATH" \
    FAKE_GH_LOG="$tmp_dir/gh.log" \
    FAKE_GH_STATE="$tmp_dir/state" \
    FAKE_GH_CHECK_BUCKET="${FAKE_GH_CHECK_BUCKET:-pass}" \
    bash "$script_dir/process-pr.sh" example/project 42 "$mode" "$@"
}

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
dry_run_output=$(run_helper --dry-run)
[[ "$dry_run_output" == *'WOULD APPROVE AND MERGE (squash)'* ]]
if grep -Eq '^pr (review|merge) ' "$tmp_dir/gh.log"; then
  printf 'Dry run attempted a mutating PR command\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
merge_output=$(run_helper --merge)
[[ "$merge_output" == *'MERGED (squash)'* ]]
grep -q '^pr review 42 .*--approve' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--squash' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--match-head-commit abc123' "$tmp_dir/gh.log"

: >"$tmp_dir/gh.log"
printf behind >"$tmp_dir/state"
event_output=$(FAKE_GH_EVENT=head-changed run_helper --dry-run)
[[ "$event_output" == *'Observed PR event: com.github.pull_request.head.changed.v1'* ]]
[[ "$event_output" == *'WOULD APPROVE AND MERGE (squash)'* ]]
grep -q '^event listen ' "$tmp_dir/gh.log"

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
empty_output=$(FAKE_GH_CHECK_BUCKET=empty run_helper --dry-run)
[[ "$empty_output" == *'no checks reported; proceeding'* ]]
[[ "$empty_output" == *'WOULD APPROVE AND MERGE (squash)'* ]]
if grep -q '^pr checks 42 .*--watch' "$tmp_dir/gh.log"; then
  printf 'No-check dry run unnecessarily started check watching\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
empty_merge_output=$(FAKE_GH_CHECK_BUCKET=empty run_helper --merge)
[[ "$empty_merge_output" == *'MERGED (squash)'* ]]
grep -q '^pr review 42 .*--approve' "$tmp_dir/gh.log"
grep -q '^pr merge 42 .*--squash' "$tmp_dir/gh.log"

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_BUCKET=fail run_helper --merge >"$tmp_dir/failure.out" 2>&1; then
  printf 'Failing checks unexpectedly allowed processing\n' >&2
  exit 1
fi
grep -q 'BLOCKED: CI command exited' "$tmp_dir/failure.out"
if grep -Eq '^pr (review|merge) ' "$tmp_dir/gh.log"; then
  printf 'Failing checks were followed by a mutating PR command\n' >&2
  exit 1
fi

: >"$tmp_dir/gh.log"
printf blocked >"$tmp_dir/state"
if FAKE_GH_CHECK_BUCKET=empty run_helper --merge --require-checks >"$tmp_dir/empty.out" 2>&1; then
  printf 'Empty checks unexpectedly allowed a required-check update\n' >&2
  exit 1
fi
grep -q 'BLOCKED: this update requires checks, but none were reported' "$tmp_dir/empty.out"
if grep -Eq '^pr (review|merge) ' "$tmp_dir/gh.log"; then
  printf 'Required-check update without checks was followed by a mutating PR command\n' >&2
  exit 1
fi

printf 'process-pr tests passed\n'
