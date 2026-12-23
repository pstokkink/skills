#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
mkdir "$tmp_dir/bin"

cat >"$tmp_dir/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail

if [ "$1" = auth ] && [ "$2" = status ]; then exit 0; fi
if [ "$1" = api ]; then
  case "$*" in
    *orgs/Example/teams/ops/repos*)
      printf '%s\n' '[[
        {"full_name":"Amsterdam/zeta","archived":false,"topics":["team-datadiensten"]},
        {"full_name":"Amsterdam/ignored","archived":false,"topics":["other"]},
        {"full_name":"Amsterdam/alpha","archived":false,"topics":["team-datadiensten"]},
        {"full_name":"Amsterdam/archived","archived":true,"topics":["team-datadiensten"]}
      ]]'
      exit 0
      ;;
    *orgs/Example/teams/ops*)
      printf '%s\n' '{"name":"Ops","slug":"ops","organization":{"login":"Example"}}'
      exit 0
      ;;
    *repos/Amsterdam/alpha)
      printf '%s\n' '{"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":true}'
      exit 0
      ;;
    *repos/Amsterdam/zeta)
      printf '%s\n' '{"allow_squash_merge":false,"allow_merge_commit":true,"allow_rebase_merge":true}'
      exit 0
      ;;
    *repos/Amsterdam/ignored)
      printf '%s\n' '{"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false}'
      exit 0
      ;;
    *repos/Amsterdam/alpha/pulls\?state=open*)
      printf '%s\n' '[[]]'
      exit 0
      ;;
    *repos/Amsterdam/ignored/pulls\?state=open*)
      printf '%s\n' '[[]]'
      exit 0
      ;;
    *repos/Amsterdam/zeta/pulls\?state=open*)
      printf '%s\n' '[[
        {"number":12,"title":"later","user":{"login":"dependabot[bot]"},"labels":[],"head":{"sha":"abc"},"base":{"ref":"main"}},
        {"number":3,"title":"earlier","user":{"login":"dependabot[bot]"},"labels":[],"head":{"sha":"def"},"base":{"ref":"main"}},
        {"number":1,"title":"not Dependabot","user":{"login":"someone"},"labels":[],"head":{"sha":"ghi"},"base":{"ref":"main"}}
      ]]'
      exit 0
      ;;
    *repos/Amsterdam/zeta/pulls/3)
      printf '%s\n' '{"title":"Bump package","user":{"login":"dependabot[bot]"},"state":"open","mergeable":true,"mergeable_state":"clean","labels":[{"name":"dependencies"}],"head":{"sha":"abc"},"base":{"ref":"main"},"body":"Updates `package` from 1.0.0 to 1.0.1\nRelease note: omit this text"}'
      exit 0
      ;;
    *repos/Amsterdam/zeta/pulls/3/files*)
      printf '%s\n' '[[
        {"filename":"pyproject.toml","patch":"-    \"package==1.0.0\"\n+    \"package==1.0.1\""},
        {"filename":"uv.lock","patch":"large lockfile patch"}
      ]]'
      exit 0
      ;;
  esac
fi
printf 'Unexpected fake gh call: %s\n' "$*" >&2
exit 2
MOCK
chmod +x "$tmp_dir/bin/gh"
PATH="$tmp_dir/bin:$PATH"
export PATH
XDG_CONFIG_HOME=$tmp_dir/config
export XDG_CONFIG_HOME

bash "$script_dir/configure.sh" Example ops team-datadiensten >/dev/null
config_file=$XDG_CONFIG_HOME/merge-dependabot-prs/config.json
[[ "$(jq -r '.organization' "$config_file")" = Example ]]
[[ "$(jq -r '.team' "$config_file")" = ops ]]
[[ "$(jq -r '.topic' "$config_file")" = team-datadiensten ]]
inventory=$(bash "$script_dir/inventory.sh")
[[ "$inventory" == *'Amsterdam/alpha'* ]]
[[ "$inventory" == *'Amsterdam/zeta'* ]]
[[ "$inventory" == *'"organization": "Example"'* ]]
[[ "$inventory" != *'Amsterdam/ignored'* ]]
[[ "$inventory" != *'Amsterdam/archived'* ]]
[[ "$inventory" != *'not Dependabot'* ]]
alpha_line=$(printf '%s\n' "$inventory" | grep -n '^== Amsterdam/alpha ==$' | cut -d: -f1)
zeta_line=$(printf '%s\n' "$inventory" | grep -n '^== Amsterdam/zeta ==$' | cut -d: -f1)
[[ "$alpha_line" -lt "$zeta_line" ]]
first_pr=$(printf '%s\n' "$inventory" | grep -n '"number":3' | cut -d: -f1)
second_pr=$(printf '%s\n' "$inventory" | grep -n '"number":12' | cut -d: -f1)
[[ "$first_pr" -lt "$second_pr" ]]

bash "$script_dir/configure.sh" Example ops "" >/dev/null
all_team_inventory=$(bash "$script_dir/inventory.sh")
[[ "$all_team_inventory" == *'Amsterdam/ignored'* ]]
[[ "$all_team_inventory" != *'Amsterdam/archived'* ]]

evidence=$(bash "$script_dir/pr-evidence.sh" Amsterdam/zeta 3)
[[ "$evidence" == *'Updates `package` from 1.0.0 to 1.0.1'* ]]
[[ "$evidence" != *'Release note: omit this text'* ]]
[[ "$evidence" == *'pyproject.toml'* ]]
[[ "$evidence" == *'lockfile patch omitted'* ]]
[[ "$evidence" != *'large lockfile patch'* ]]

printf 'inventory and evidence tests passed\n'
