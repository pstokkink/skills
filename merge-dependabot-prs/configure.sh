#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s ORGANIZATION TEAM_SLUG TOPIC\n' "$0" >&2
  printf 'Use an empty TOPIC to include all repositories in the team.\n' >&2
  exit 2
}

[ "$#" -eq 3 ] || usage
organization=$1
team=$2
topic=$3

[[ "$organization" =~ ^[A-Za-z0-9_.-]+$ ]] || usage
[[ "$team" =~ ^[A-Za-z0-9_.-]+$ ]] || usage
[[ "$topic" =~ ^[A-Za-z0-9_.-]{0,50}$ ]] || usage

command -v jq >/dev/null || {
  printf 'ERROR: jq is not installed\n' >&2
  exit 1
}

config_root=${XDG_CONFIG_HOME:-$HOME/.config}
config_dir=$config_root/merge-dependabot-prs
config_file=$config_dir/config.json
mkdir -p "$config_dir"
chmod 700 "$config_dir"
umask 077
temporary_file=$(mktemp "$config_dir/config.json.XXXXXX")
trap 'rm -f -- "$temporary_file"' EXIT

jq -n \
  --arg organization "$organization" \
  --arg team "$team" \
  --arg topic "$topic" \
  '{organization: $organization, team: $team, topic: $topic}' >"$temporary_file"
mv -f -- "$temporary_file" "$config_file"
trap - EXIT

printf 'Saved configuration to %s\n' "$config_file"
