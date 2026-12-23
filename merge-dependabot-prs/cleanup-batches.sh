#!/usr/bin/env bash
set -euo pipefail

cache_dir=$HOME/.cache/merge-dependabot-prs
for batch_file in "$cache_dir/preview-batch.tsv" "$cache_dir/batch.tsv"; do
  if [ -e "$batch_file" ] || [ -L "$batch_file" ]; then
    if [ ! -f "$batch_file" ] && [ ! -L "$batch_file" ]; then
      printf 'ERROR: refusing to remove non-file batch path: %s\n' "$batch_file" >&2
      exit 1
    fi
    if ! rm -f -- "$batch_file"; then
      printf 'ERROR: unable to remove batch file: %s\n' "$batch_file" >&2
      exit 1
    fi
  fi
done

printf 'Temporary Dependabot batch files cleaned up\n'
