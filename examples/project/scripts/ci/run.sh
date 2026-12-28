#!/usr/bin/env bash
set -Eeuo pipefail

task="${1:-}"
shift || true

fast=(lint:1 syntax:1 unit:4)
full=("${fast[@]}" integration:3 database:2 browser:1 security:1)

if [[ $task == fast || $task == full ]]; then
  (( $# == 0 )) || exit 64
  if [[ $task == fast ]]; then tasks=("${fast[@]}"); else tasks=("${full[@]}"); fi
  for spec in "${tasks[@]}"; do
    total=${spec#*:}
    for ((i=1; i<=total; i++)); do
      "$0" "${spec%%:*}" --shard "$i/$total"
    done
  done
  exit 0
fi

if [[ $# != 2 || $1 != --shard || ! $2 =~ ^([1-9][0-9]{0,2})/([1-9][0-9]{0,2})$ ]]; then
  echo "usage: $0 <fast|full> or $0 <task> --shard INDEX/TOTAL" >&2
  exit 64
fi
shard_index=${BASH_REMATCH[1]}
shard_total=${BASH_REMATCH[2]}
if [[ ! $task =~ ^[a-z0-9-]+$ || " ${full[*]} " != *" $task:$shard_total "* ]] || (( shard_index > shard_total )); then
  echo "unknown task or invalid shard" >&2
  exit 64
fi

# Hash the complete identity so truncating a long repository or task cannot merge owners.
owner="$(printf '%s\0' "${GITHUB_REPOSITORY:-local/project}" "${GITHUB_RUN_ID:-local-$$}" \
  "${GITHUB_RUN_ATTEMPT:-1}" "$task" "$shard_index" "$shard_total" | sha256sum)"
export COMPOSE_PROJECT_NAME="ci-${owner:0:32}"

compose=(docker compose -f compose.ci.yaml)

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  local cleanup_status=0
  "${compose[@]}" down --remove-orphans --volumes || cleanup_status=$?
  if (( status == 0 )); then status=$cleanup_status; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"${compose[@]}" build --pull test

case "$task" in
  integration|database|browser)
    "${compose[@]}" up -d --wait database
    ;;
esac

# Replace these sample scripts with project-owned task implementations. A
# sharding-aware test framework should receive both values deterministically.
"${compose[@]}" run --rm \
  -e "CI_FLEET_TASK=${task}" \
  -e "CI_FLEET_SHARD_INDEX=${shard_index}" \
  -e "CI_FLEET_SHARD_TOTAL=${shard_total}" \
  test "./scripts/test-${task}.sh" "$shard_index" "$shard_total"
