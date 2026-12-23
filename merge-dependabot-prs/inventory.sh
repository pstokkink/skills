#!/usr/bin/env bash
set -euo pipefail

command -v gh >/dev/null || {
  printf 'ERROR: gh is not installed\n' >&2
  exit 1
}
command -v jq >/dev/null || {
  printf 'ERROR: jq is not installed\n' >&2
  exit 1
}

config_root=${XDG_CONFIG_HOME:-$HOME/.config}
config_file=$config_root/merge-dependabot-prs/config.json
if [ ! -f "$config_file" ]; then
  printf 'ERROR: no saved team configuration at %s; ask the user to configure it first\n' \
    "$config_file" >&2
  exit 1
fi
if ! jq -e '
  type == "object"
  and (.organization | type == "string")
  and (.team | type == "string")
  and (.topic | type == "string")
' "$config_file" >/dev/null; then
  printf 'ERROR: invalid team configuration in %s\n' "$config_file" >&2
  exit 1
fi
organization=$(jq -r '.organization' "$config_file")
team=$(jq -r '.team' "$config_file")
topic=$(jq -r '.topic' "$config_file")
if [[ ! "$organization" =~ ^[A-Za-z0-9_.-]+$ ]] ||
  [[ ! "$team" =~ ^[A-Za-z0-9_.-]+$ ]] ||
  [[ ! "$topic" =~ ^[A-Za-z0-9_.-]{0,50}$ ]]; then
  printf 'ERROR: invalid organization, team, or topic in %s\n' "$config_file" >&2
  exit 1
fi

if ! gh auth status >/dev/null; then
  printf 'ERROR: GitHub CLI authentication is missing or invalid\n' >&2
  exit 1
fi

if ! team_info=$(gh api "orgs/$organization/teams/$team"); then
  printf 'ERROR: unable to resolve configured team %s/%s\n' \
    "$organization" "$team" >&2
  exit 1
fi
if ! printf '%s' "$team_info" | jq -e '
  (.name | type == "string")
  and (.slug | type == "string")
  and (.organization.login | type == "string")
' >/dev/null; then
  printf 'ERROR: configured team %s/%s returned invalid data\n' \
    "$organization" "$team" >&2
  exit 1
fi
team_name=$(printf '%s' "$team_info" | jq -r '.name')

if ! repository_pages=$(gh api --paginate --slurp \
  "orgs/$organization/teams/$team/repos?per_page=100"); then
  printf 'ERROR: unable to enumerate repositories for %s/%s\n' \
    "$organization" "$team" >&2
  exit 1
fi
if ! repositories=$(printf '%s' "$repository_pages" | jq -r --arg topic "$topic" '
  add
  | map(select(.archived == false))
  | if $topic == "" then . else map(select((.topics // []) | index($topic))) end
  | map(.full_name)
  | unique
  | .[]
'); then
  printf 'ERROR: unable to filter repositories for %s/%s\n' \
    "$organization" "$team" >&2
  exit 1
fi
if [ -z "$repositories" ]; then
  if [ -z "$topic" ]; then
    printf 'ERROR: repository enumeration returned no repositories for %s/%s\n' \
      "$organization" "$team" >&2
  else
    printf 'ERROR: no repositories for %s/%s have topic %s\n' \
      "$organization" "$team" "$topic" >&2
  fi
  exit 1
fi

repository_records=()
while IFS= read -r repo; do
  if ! repository=$(gh api "repos/$repo"); then
    printf 'ERROR: unable to read merge settings for %s\n' "$repo" >&2
    exit 1
  fi
  if ! printf '%s' "$repository" | jq -e '
    (.allow_squash_merge | type == "boolean")
    and (.allow_merge_commit | type == "boolean")
    and (.allow_rebase_merge | type == "boolean")
  ' >/dev/null; then
    printf 'ERROR: invalid merge settings for %s\n' "$repo" >&2
    exit 1
  fi
  if ! merge_settings=$(printf '%s' "$repository" | jq -c '{
    allow_squash_merge,
    allow_merge_commit,
    allow_rebase_merge,
    selected_merge_method: (
      if .allow_squash_merge then "squash"
      elif .allow_merge_commit then "merge"
      elif .allow_rebase_merge then "rebase"
      else null
      end
    )
  }'); then
    printf 'ERROR: unable to parse merge settings for %s\n' "$repo" >&2
    exit 1
  fi

  if ! pull_pages=$(gh api --paginate --slurp \
    "repos/$repo/pulls?state=open&per_page=100"); then
    printf 'ERROR: unable to inventory open pull requests for %s\n' "$repo" >&2
    exit 1
  fi
  if ! pull_requests=$(printf '%s' "$pull_pages" | jq -c '
    add
    | map(select(.user.login == "dependabot[bot]"))
    | sort_by(.number)
    | map({
        number,
        title,
        author: .user.login,
        labels: [(.labels // [])[].name] | sort,
        head_sha: .head.sha,
        base: .base.ref,
        eligibility: "unclassified",
        eligibility_reason: null,
        require_checks: false,
        preview_status: "not_run",
        preview_reason: null,
        route: null,
        checks_status: "not_checked",
        checks: []
      })
  '); then
    printf 'ERROR: unable to parse pull request inventory for %s\n' "$repo" >&2
    exit 1
  fi

  if ! repository_record=$(jq -cn \
    --arg name "$repo" \
    --argjson merge_settings "$merge_settings" \
    --argjson pull_requests "$pull_requests" \
    '{
      name: $name,
      merge_method: $merge_settings.selected_merge_method,
      merge_settings: $merge_settings,
      inventory_error: null,
      pull_requests: $pull_requests
    }'); then
    printf 'ERROR: unable to build inventory record for %s\n' "$repo" >&2
    exit 1
  fi
  repository_records+=("$repository_record")
done <<<"$repositories"

if ! repositories_json=$(printf '%s\n' "${repository_records[@]}" | jq -s '.'); then
  printf 'ERROR: unable to assemble repository inventory\n' >&2
  exit 1
fi
if ! jq -n \
  --arg organization "$organization" \
  --arg team "$team" \
  --arg team_name "$team_name" \
  --arg topic "$topic" \
  --arg captured_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --argjson repositories "$repositories_json" \
  '{
    schema_version: 1,
    organization: $organization,
    team: $team,
    team_name: $team_name,
    topic: $topic,
    captured_at: $captured_at,
    discovery_errors: [],
    repositories: $repositories
  }'; then
  printf 'ERROR: unable to serialize repository inventory\n' >&2
  exit 1
fi
