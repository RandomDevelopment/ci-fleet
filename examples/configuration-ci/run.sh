#!/usr/bin/env bash
set -Eeuo pipefail
[[ $# == 1 && -f $1/input/source.bundle && -f $1/input/suite/scripts/check_selective_adopter.py ]] || {
  echo 'usage: run.sh PACKAGE_DIRECTORY' >&2
  exit 64
}
CONFIGURATION_INPUT=$(cd -- "$1/input" && pwd -P)
export CONFIGURATION_INPUT
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# Include all ownership fields before truncating. A fresh nonce isolates reruns.
read -r nonce < /proc/sys/kernel/random/uuid
export CONFIGURATION_RUN_ID=${GITHUB_RUN_ID:-local-$$}
owner=$(printf '%s\0' "${GITHUB_REPOSITORY:-local/configuration}" "$CONFIGURATION_RUN_ID" \
  "${GITHUB_RUN_ATTEMPT:-1}" check 1of1 "$nonce" | sha256sum)
export COMPOSE_PROJECT_NAME="ci-${owner:0:32}"
compose=(docker compose --env-file /dev/null --project-name "$COMPOSE_PROJECT_NAME" -f compose.yaml)
pid=
cleanup() {
  local status=$? down=0
  trap - EXIT INT TERM
  if [[ -n "$pid" ]]; then
    if kill -TERM -- "-$pid" 2>/dev/null; then
      sleep 2
      kill -KILL -- "-$pid" 2>/dev/null || true
    else
      # Cancellation can arrive before setsid creates the group.
      kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  fi
  timeout --kill-after=2s 30s "${compose[@]}" down --remove-orphans --volumes --rmi local || down=$?
  if (( status == 0 )); then status=$down; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
run_compose() {
  setsid "${compose[@]}" "$@" &
  pid=$!
  local status=0
  wait "$pid" || status=$?
  pid=
  return "$status"
}
printf 'Configuration check project %s\n' "$COMPOSE_PROJECT_NAME"
run_compose build check
run_compose run --rm -T --no-deps check
