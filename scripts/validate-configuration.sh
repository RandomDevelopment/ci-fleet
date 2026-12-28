#!/usr/bin/env bash
set -Eeuo pipefail
cd "${CI_FLEET_VALIDATION_ROOT:?source checkout is required}"
BASE_SHA=${CI_FLEET_VALIDATION_BASE:?base commit is required}
NO_PRIOR_STATE=0000000000000000000000000000000000000000
for variable in "${!GIT_@}"; do unset "$variable"; done
export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null GIT_OPTIONAL_LOCKS=0
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=advice.graftFileDeprecated GIT_CONFIG_VALUE_0=false
trusted_template=$(cd "$(dirname "${BASH_SOURCE[0]}")/../templates/config-repository" && pwd)
validator=$trusted_template/scripts/validate.py
temporary_directory=$(mktemp -d)
trap 'rm -rf "$temporary_directory"' EXIT
if [[ "$BASE_SHA" == "$NO_PRIOR_STATE" ]]; then
  # No integrated controller can supply capability or rollout evidence yet.
  printf '{"managed_images":{},"controllers":{}}\n' >"$temporary_directory/previous-fleet.json"
elif ! git show "$BASE_SHA:fleet.json" >"$temporary_directory/previous-fleet.json"; then
  echo 'nonzero base is missing its committed fleet.json' >&2
  exit 1
fi

for required in scripts/{init.sh,validate.sh,init.py,validate.py,test_policy.py,scan_committed_secrets.py}; do
  [[ -f "$required" ]] || { echo "missing required script: $required" >&2; exit 1; }
done
# mapfile alone cannot report a failed discovery pipeline.
mapfile -d '' shell_scripts < <(find scripts -name '*.sh' -print0 | sort -z)
wait "$!"
mapfile -d '' python_scripts < <(find scripts -name '*.py' -print0 | sort -z)
wait "$!"
(( ${#shell_scripts[@]} && ${#python_scripts[@]} )) || exit 1
for script in "${shell_scripts[@]}"; do bash -n "$script"; done
shellcheck "${shell_scripts[@]}"
python3 -I -m py_compile "${python_scripts[@]}"

# Policy tests use the pinned public fixtures, not an initialized adopter's fleet.
python3 "$trusted_template/scripts/test_policy.py"
git ls-tree -rz --name-only HEAD >"$temporary_directory/tree-paths"
current=(--config "$PWD/fleet.json" --tree-paths "$temporary_directory/tree-paths")
if [[ -f engine-rollout-evidence.json ]]; then current+=(--rollout-evidence "$PWD/engine-rollout-evidence.json"); fi
if [[ -f next-engine-rollout-evidence.json ]]; then current+=(--next-engine-rollout-evidence "$PWD/next-engine-rollout-evidence.json"); fi

args=(--previous-config "$temporary_directory/previous-fleet.json")
if [[ "$BASE_SHA" != "$NO_PRIOR_STATE" ]]; then
  if git cat-file -e "$BASE_SHA:engine-rollout-evidence.json" 2>/dev/null; then
    git show "$BASE_SHA:engine-rollout-evidence.json" >"$temporary_directory/previous-rollout-evidence.json"
    args+=(--previous-rollout-evidence "$temporary_directory/previous-rollout-evidence.json")
  fi
  if git cat-file -e "$BASE_SHA:next-engine-rollout-evidence.json" 2>/dev/null; then
    git show "$BASE_SHA:next-engine-rollout-evidence.json" >"$temporary_directory/previous-next-engine-rollout-evidence.json"
    args+=(--previous-next-engine-rollout-evidence "$temporary_directory/previous-next-engine-rollout-evidence.json")
  fi
fi
python3 "$validator" --strict "${current[@]}" "${args[@]}"
python3 "$validator" --config "$PWD/examples/multi-host/fleet.json" --tree-paths "$temporary_directory/tree-paths"


engine_ref=$(python3 -I -c 'import json; value = json.load(open("fleet.json", encoding="utf-8")); print(next(iter(value["controllers"].values()))["engine_ref"])')
bash "$trusted_template/../../scripts/validate-initializer.sh" ./scripts/init.sh "$engine_ref" "$temporary_directory"
python3 "$validator" --config "${temporary_directory}/fleet.json" --skip-path-scan
