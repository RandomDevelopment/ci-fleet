#!/usr/bin/env bash
set -Eeuo pipefail

# Load diagnostics from the same pinned policy as this command plan.
# shellcheck source=scripts/validation_diagnostics.sh
source "$(dirname "${BASH_SOURCE[0]}")/validation_diagnostics.sh"

repo_root=${CI_FLEET_VALIDATION_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
cd "$repo_root"
case ${1:-} in
  ''|--quick|--containers) ;;
  *) printf 'unknown validation profile\n' >&2; exit 2 ;;
esac

if [[ ${1:-} != --containers ]]; then
validation_command syntax-list env -u GIT_DIR -u GIT_COMMON_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
  git ls-files -z -- '*.sh' |
  while IFS= read -r -d '' script; do
    validation_command "syntax:$script" bash -n -- "./$script"
  done
validation_command python-compile-list env -u GIT_DIR -u GIT_COMMON_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
  git ls-files -z -- '*.py' |
  while IFS= read -r -d '' source; do
    validation_command "python-compile:$source" python3 -m py_compile -- "./$source"
  done
task_args=(--root "$repo_root")
if [[ -n ${CI_FLEET_TASK_OUTPUT:-} ]]; then task_args+=(--output "$CI_FLEET_TASK_OUTPUT"); fi
if [[ -n ${CI_FLEET_TASK_RESUME:-} ]]; then task_args+=(--resume-from "$CI_FLEET_TASK_RESUME"); fi
validation_command regressions python3 "$(dirname "${BASH_SOURCE[0]}")/validation_tasks.py" "${task_args[@]}"

fi
if [[ ${1:-} == --quick ]]; then exit 0; fi

tmp=$(mktemp)
cleanup_validation() {
  result=$?
  rm -f "$tmp"
  if [[ -n ${CI_FLEET_VALIDATION_ID:-} ]]; then
    if ! docker info >/dev/null 2>&1; then
      result=1
    else
      if remaining=$(docker container ls --all --quiet --filter "name=^/${CI_FLEET_VALIDATION_ID}-runner-inspect$"); then
        if [[ -n $remaining ]]; then
          docker rm -f "${CI_FLEET_VALIDATION_ID}-runner-inspect" >/dev/null || result=1
        fi
      else
        result=1
      fi
      for image in "$CI_FLEET_RUNNER_IMAGE" "$CI_FLEET_CONTROLLER_IMAGE"; do
        if remaining=$(docker image ls --quiet "$image"); then
          if [[ -n $remaining ]]; then
            docker image rm "$image" >/dev/null || result=1
          fi
        else
          result=1
        fi
      done
    fi
  fi
  return "$result"
}
trap cleanup_validation EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf '%s\n' 'validation-only-not-a-private-key' >"$tmp"
export CI_FLEET_GITHUB_URL=https://github.com/EXAMPLE-ORG
export CI_FLEET_INSTANCE=validation
export CI_FLEET_GITHUB_APP_CLIENT_ID=validation
export CI_FLEET_GITHUB_APP_INSTALLATION_ID=1
export CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE="$tmp"
export CI_FLEET_DOCKER_GID=999
export CI_FLEET_RUNNER_IMAGE=${CI_FLEET_RUNNER_IMAGE:-ci-fleet-runner:dev}
export CI_FLEET_CONTROLLER_IMAGE=${CI_FLEET_CONTROLLER_IMAGE:-ci-fleet-controller:dev}
if validation_command reject-unpinned-compose env -u CI_FLEET_RUNNER_IMAGE_DIGEST -u CI_FLEET_CONTROLLER_IMAGE_DIGEST docker compose -f deploy/compose.yaml config --quiet; then
  printf 'FAIL: an incumbent installer can load runtime Compose without reviewed image IDs\n' >&2
  exit 1
fi
export CI_FLEET_RUNNER_IMAGE_DIGEST=sha256:4444444444444444444444444444444444444444444444444444444444444444
export CI_FLEET_CONTROLLER_IMAGE_DIGEST=sha256:3333333333333333333333333333333333333333333333333333333333333333
export CI_FLEET_RUNNER_RUNTIME_IMAGE_ID=$CI_FLEET_RUNNER_IMAGE_DIGEST
export CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID=$CI_FLEET_CONTROLLER_IMAGE_DIGEST
validation_command compose-config docker compose -f deploy/compose.yaml config --quiet
validation_command compose-json docker compose -f deploy/compose.yaml config --format json | validation_command compose-image-check python3 -I -c 'import json, os, sys; config = json.load(sys.stdin); assert config["services"]["controller"]["environment"]["CI_FLEET_RUNNER_IMAGE"] == os.environ["CI_FLEET_RUNNER_IMAGE_DIGEST"]'

export CI_FLEET_COMMIT
CI_FLEET_COMMIT=$(git rev-parse HEAD)
export CI_FLEET_VERSION=${CI_FLEET_COMMIT:0:12}
validation_command reference-images bash "$(dirname "${BASH_SOURCE[0]}")/build-validation-images.sh"
validation_command runner-inspect docker run --name "${CI_FLEET_VALIDATION_ID:-ci-fleet-validation}-runner-inspect" --rm --entrypoint /bin/bash "$CI_FLEET_RUNNER_IMAGE" -c './bin/Runner.Listener --version && docker --version && docker compose version && git --version'
validation_command proxy-memory python3 scripts/test_proxy_memory.py --image "$CI_FLEET_CONTROLLER_IMAGE"
cache_args=(--reference-runner "$CI_FLEET_RUNNER_IMAGE" --reference-controller "$CI_FLEET_CONTROLLER_IMAGE")
case ${CI_FLEET_IMAGE_COMPARISON:-required} in
  required) ;;
  unaffected) cache_args+=(--skip-managed-comparison) ;;
  *) printf 'invalid image comparison selection\n' >&2; exit 2 ;;
esac
validation_command apt-cache-e2e python3 scripts/test_apt_cache_e2e.py "${cache_args[@]}"
validation_command deployer-ingress unshare --mount --propagation private python3 scripts/test_deployer_ingress.py
validation_command cleanup-e2e bash scripts/test-cleanup-e2e.sh
CI_FLEET_INSTANCE=${CI_FLEET_VALIDATION_ID:-validation} validation_command runner-cleanup scripts/cleanup.sh

validation_command secrets python3 scripts/scan_committed_secrets.py
