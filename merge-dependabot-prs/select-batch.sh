#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s OWNER/REPO#PR_NUMBER [...]\n' "$0" >&2
  exit 2
}

[ "$#" -gt 0 ] || usage

cache_dir=$HOME/.cache/merge-dependabot-prs
batch_file=$cache_dir/batch.tsv
if [ ! -f "$batch_file" ] || [ ! -r "$batch_file" ]; then
  printf 'ERROR: ready-to-merge batch file is not readable: %s\n' "$batch_file" >&2
  exit 1
fi

declare -A requested=()
declare -A found=()
for selection in "$@"; do
  if [[ ! "$selection" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([1-9][0-9]*)$ ]]; then
    usage
  fi
  if [ -n "${requested[$selection]:-}" ]; then
    printf 'ERROR: duplicate PR selection: %s\n' "$selection" >&2
    exit 1
  fi
  requested["$selection"]=yes
done

temporary_file=$(mktemp "$cache_dir/batch.tsv.XXXXXX")
trap 'rm -f -- "$temporary_file"' EXIT
line_number=0
while IFS= read -r line || [ -n "$line" ]; do
  line_number=$((line_number + 1))
  IFS=$'\t' read -r repo number require_checks head_sha extra <<<"$line"
  if [ -n "${extra:-}" ] ||
    [[ ! "${repo:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
    [[ ! "${number:-}" =~ ^[1-9][0-9]*$ ]] ||
    [[ "${require_checks:-}" != yes && "${require_checks:-}" != no ]] ||
    [[ ! "${head_sha:-}" =~ ^[[:xdigit:]]{40}$ ]]; then
    printf 'ERROR: malformed ready batch row %s\n' "$line_number" >&2
    exit 1
  fi

  key=$repo#$number
  if [ -n "${requested[$key]:-}" ]; then
    printf '%s\t%s\t%s\t%s\n' "$repo" "$number" "$require_checks" \
      "$head_sha" >>"$temporary_file"
    found["$key"]=yes
  fi
done <"$batch_file"

for selection in "$@"; do
  if [ -z "${found[$selection]:-}" ]; then
    printf 'ERROR: selected PR is not in the ready-to-merge batch: %s\n' \
      "$selection" >&2
    exit 1
  fi
done

mv -f -- "$temporary_file" "$batch_file"
trap - EXIT
printf 'Selected %s authorized PR(s) in %s\n' "$#" "$batch_file"
