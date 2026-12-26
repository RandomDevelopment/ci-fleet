#!/usr/bin/env bash
set -Eeuo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
bash "$repo_root/scripts/test-capacity-unit-stop.sh"
health_timer=$repo_root/host/systemd/ci-fleet-health.timer
grep -Fqx 'OnActiveSec=2min' "$health_timer" || { printf 'FAIL: health timer lacks activation-relative initial trigger\n' >&2; exit 1; }
! grep -Fq 'OnBootSec=' "$health_timer" || { printf 'FAIL: health timer initial trigger is boot-relative\n' >&2; exit 1; }
grep -Fq 'export CI_FLEET_HEALTH_SUPPRESS_DELIVERY=1' "$repo_root/scripts/install-worker-controller.sh" || { printf 'FAIL: installer health check can submit monitoring reports\n' >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Historical inputs are fetched before the fake Git transport. Never fall back
# to a live remote from an installed synthetic engine during a fixture phase.
prepare_historical_engine_inputs() {
  local source=$1 target=$2 revision origin
  shift 2
  for revision in "$@"; do
    origin=$source
    if ! git -C "$source" cat-file -e "$revision^{commit}" 2>/dev/null; then
      origin=https://github.com/RandomDevelopment/ci-fleet.git
    fi
    git -C "$target" fetch -q --no-tags --update-shallow "$origin" "$revision" || {
      printf 'FAIL historical engine fixture input unavailable: %s\n' "$revision" >&2
      return 1
    }
    [[ $(git -C "$target" rev-parse 'FETCH_HEAD^{commit}') == "$revision" ]] || {
      printf 'FAIL historical engine fixture input identity mismatch: %s\n' "$revision" >&2
      return 1
    }
  done
}
# Synthetic engine commits belong to the fixture, not the reviewed source checkout.
fixture_repo=$tmp/core
git init -q "$fixture_repo"
git -C "$fixture_repo" fetch -q --no-tags "$repo_root" "$(git -C "$repo_root" rev-parse HEAD)"
git -C "$fixture_repo" checkout -q --detach FETCH_HEAD
git --no-optional-locks -c diff.autoRefreshIndex=false -C "$repo_root" diff --no-ext-diff --binary HEAD | git -C "$fixture_repo" apply --binary --allow-empty
prepare_historical_engine_inputs "$repo_root" "$fixture_repo" \
  791a15b8c474c6f1053237ff0b86b6b37cf0ac92 \
  af9c0c13cd12866ce75dd6c43a4cda01915507e1 \
  8bd27a2e7451806a1e37f79a15eeb7c677a12c3e \
  003de44f7e27d7bfe5bb753098efb6eb5f9712f1
repo_root=$fixture_repo
# Existing transaction regressions model historical opaque-ID runtime sources.
# Portable content proofs have separate parser and lifecycle regressions.
python3 - "$repo_root" <<'PYTHON'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
manifest = root / "engine-capabilities.json"
value = json.loads(manifest.read_text())
value["capabilities"]["portable_managed_image_ids"] = False
manifest.write_text(json.dumps(value, indent=2) + "\n")
compose = root / "deploy/compose.yaml"
text = compose.read_text().replace("${CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID:?verified controller runtime image ID is required}", "${CI_FLEET_CONTROLLER_IMAGE:-ci-fleet-controller:dev}")
text = text.replace("${CI_FLEET_RUNNER_RUNTIME_IMAGE_ID:?verified runner runtime image ID is required}", "${CI_FLEET_RUNNER_IMAGE_DIGEST:?reviewed runner image ID is required}")
compose.write_text(text)
PYTHON
git -C "$fixture_repo" add -A
git -C "$fixture_repo" -c user.name=fixture -c user.email=fixture@invalid.example commit -qm 'test: model opaque runtime sources'
fake_bin=$tmp/bin
mkdir -p "$fake_bin"
# The installer passes only FAKE_* fixture variables into Compose.
export FAKE_REAL_STAT
FAKE_REAL_STAT=$(command -v stat)
export REAL_TAR
REAL_TAR=$(command -v tar)
export REAL_GIT
REAL_GIT=$(command -v git)
export FAKE_ENGINE_GIT_SOURCE=$fixture_repo
export REAL_DF
REAL_DF=$(command -v df)
export REAL_MV
REAL_MV=$(command -v mv)
export REAL_PYTHON3
REAL_PYTHON3=$(command -v python3)
export FAKE_REAL_PYTHON3=$REAL_PYTHON3
export REAL_TIMEOUT
REAL_TIMEOUT=$(command -v timeout)
FAKE_DEFAULT_BUILDX_VERSION=$(python3 "$repo_root/scripts/buildx_pin.py" --version)
export FAKE_DEFAULT_BUILDX_VERSION

cat >"$fake_bin/docker" <<'EOF'
#!/usr/bin/env bash
set -u
[[ -z "${FAKE_TRANSACTION_LOG:-}" ]] || printf 'docker %s\n' "$*" >>"$FAKE_TRANSACTION_LOG"
state=${FAKE_DOCKER_STATE:?}
status_file=${FAKE_CONTROLLER_STATUS_FILE:-}
paused_state=${FAKE_PAUSED_STATE:-}
stopped_state=${FAKE_STOPPED_CONTROLLER_STATE:-}
controller_id=$(printf 'a%.0s' {1..64})
image_paths() {
  if [[ $image == "${FAKE_RUNNER_IMAGE:-}"-staged-* || $image == "${FAKE_RUNNER_IMAGE:-}" || $image == "${FAKE_PRIOR_RUNNER_IMAGE:-}" || $image == "${FAKE_PREVIOUS_RUNNER_IMAGE:-}" ]]; then
    image_kind=runner
    image_state=${FAKE_RUNNER_IMAGE_STATE:-}
    image_id_state=${FAKE_RUNNER_IMAGE_ID_STATE:-}
  elif [[ $image == "${FAKE_CONTROLLER_IMAGE:-}"-staged-* || $image == "${FAKE_CONTROLLER_IMAGE:-}" || $image == "${FAKE_PRIOR_CONTROLLER_IMAGE:-}" || $image == "${FAKE_PREVIOUS_CONTROLLER_IMAGE:-}" ]]; then
    image_kind=controller
    image_state=${FAKE_CONTROLLER_IMAGE_STATE:-}
    image_id_state=${FAKE_CONTROLLER_IMAGE_ID_STATE:-}
  else
    return 1
  fi
  staged_image=false
  if [[ $image == "${FAKE_RUNNER_IMAGE:-}"-staged-* || $image == "${FAKE_CONTROLLER_IMAGE:-}"-staged-* ]]; then
    staged_image=true
    image_state=$image_state.stage
    image_id_state=$image_id_state.stage
  fi
  if [[ "$staged_image" != true && -n ${FAKE_PRIOR_IMAGE_STATES:-} && $image != "${FAKE_RUNNER_IMAGE:-}" && $image != "${FAKE_CONTROLLER_IMAGE:-}" ]]; then
    image_state=$FAKE_PRIOR_IMAGE_STATES/$image_kind-state
    image_id_state=$FAKE_PRIOR_IMAGE_STATES/$image_kind-id
  fi
}
if [[ -n ${FAKE_REQUIRE_LOCAL_DOCKER_ENDPOINT:-} ]]; then
  expected_socket=${CI_FLEET_ROOT_PREFIX:-}/var/run/docker.sock
  [[ ${DOCKER_HOST:-} == "unix://$expected_socket" ]] || {
    printf 'expected local Docker socket %s, got %s\n' "unix://$expected_socket" "${DOCKER_HOST:-<unset>}" >&2
    exit 91
  }
fi
case "${1:-}" in
  info)
    if [[ -n ${FAKE_DOCKER_INFO_FAIL_AFTER_IMAGE_INSPECT:-} && -f $FAKE_DOCKER_INFO_FAIL_AFTER_IMAGE_INSPECT ]]; then exit 1; fi
    [[ "$*" != *DockerRootDir* ]] || printf '%s\n' "${CI_FLEET_DOCKER_ROOT:?}"
    [[ "$*" != *Swarm.LocalNodeState* ]] || printf 'inactive\n'
    exit 0
    ;;
  buildx)
    case "${2:-}" in
      version) [[ ${FAKE_BUILDX_UNAVAILABLE:-0} == 0 ]] || exit 1; printf 'github.com/docker/buildx %s\n' "${FAKE_BUILDX_VERSION:-${FAKE_DEFAULT_BUILDX_VERSION:?}}" ;;
      inspect) [[ ${FAKE_FAIL_BUILDER_BOOTSTRAP:-0} == 0 ]] || exit 1; printf 'Name: ci-fleet-managed\nDriver: docker-container\nNodes:\nBuildKit version: %s\n' "${FAKE_BUILDKIT_VERSION-v0.35.2}" ;;
      create|rm)
        [[ -z ${FAKE_BUILDER_LOG:-} ]] || printf '%s|%s\n' "$2" "$*" >>"$FAKE_BUILDER_LOG"
        [[ "$2" != create || ${FAKE_FAIL_BUILDER_CREATE:-0} == 0 ]] || exit 1 ;;
      build)
        [[ "$*" == *'--build-arg SOURCE_DATE_EPOCH=1786752000'* ]] || exit 94
        [[ -z "${FAKE_COMPOSE_LOG:-}" ]] || printf 'build|%s\n' "$*" >>"$FAKE_COMPOSE_LOG"
        [[ -z "${FAKE_FAIL_BUILD:-}" ]] || exit 46
        image=''
        previous=''
        for argument in "$@"; do
          [[ "$previous" != --tag ]] || image=$argument
          if [[ "$previous" == --secret && -n ${FAKE_APT_SECRET_CONFIG:-} ]]; then
            [[ "$argument" == id=ci_fleet_apt,src=* ]] || exit 95
            cp -- "${argument#*src=}" "$FAKE_APT_SECRET_CONFIG"
          fi
          previous=$argument
        done
        image_paths || exit 1
        if [[ "$image_kind" == runner ]]; then
          if [[ -n "${FAKE_PARTIAL_BUILD_FAIL:-}" ]]; then
            printf '%s\n' "${FAKE_PARTIAL_RUNNER_IMAGE_ID:?}" >>"${FAKE_AVAILABLE_IMAGE_IDS:?}"
            printf '%s\n' "$FAKE_PARTIAL_RUNNER_IMAGE_ID" >"$image_id_state"
            exit 46
          fi
          printf '%s\n' "$CI_FLEET_ENGINE_REF" >"$image_state"
          printf '%s\n' "${FAKE_BUILT_RUNNER_IMAGE_ID:-$CI_FLEET_RUNNER_IMAGE_DIGEST}" >"$image_id_state"
          [[ -z "${FAKE_AVAILABLE_IMAGE_IDS:-}" ]] || printf '%s\n' "${FAKE_BUILT_RUNNER_IMAGE_ID:-$CI_FLEET_RUNNER_IMAGE_DIGEST}" >>"$FAKE_AVAILABLE_IMAGE_IDS"
        elif [[ "$image_kind" == controller ]]; then
          printf '%s\n' "$CI_FLEET_ENGINE_REF" >"$image_state"
          printf '%s\n' "${FAKE_BUILT_CONTROLLER_IMAGE_ID:-$CI_FLEET_CONTROLLER_IMAGE_DIGEST}" >"$image_id_state"
          [[ -z "${FAKE_AVAILABLE_IMAGE_IDS:-}" ]] || printf '%s\n' "${FAKE_BUILT_CONTROLLER_IMAGE_ID:-$CI_FLEET_CONTROLLER_IMAGE_DIGEST}" >>"$FAKE_AVAILABLE_IMAGE_IDS"
        else
          exit 1
        fi
        [[ -z "${FAKE_DISK_USED_PERCENT_AFTER_BUILD:-}" || -z "${FAKE_DISK_USED_PERCENT_FILE:-}" ]] || printf '%s\n' "$FAKE_DISK_USED_PERCENT_AFTER_BUILD" >"$FAKE_DISK_USED_PERCENT_FILE"
        ;;
      *) exit 1 ;;
    esac
    ;;
  inspect)
    [[ -f "$state" || -n "$stopped_state" && -f "$stopped_state" ]] || exit 1
    if [[ "$*" == *'com.docker.compose.service'* ]]; then
      printf '%s ci-fleet controller\n' "$controller_id"
    elif [[ "$*" == *'.HostConfig.RestartPolicy.Name'* ]]; then
      [[ ${!#} == "$controller_id" && -f "$state.restart-disabled" ]] || exit 1
      printf '%s no\n' "$(<"$status_file")"
    elif [[ "$*" == *'.Config.Env'* ]]; then
      [[ -n "${FAKE_CONTROLLER_ENV_FILE:-}" && -f "$FAKE_CONTROLLER_ENV_FILE" ]] || exit 1
      cat "$FAKE_CONTROLLER_ENV_FILE"
    elif [[ "$*" == *'.Mounts'* ]]; then
      if [[ -f "$state.observer-mount" ]]; then printf 'bind %s/var/lib/ci-fleet-observer/private true\n' "${CI_FLEET_ROOT_PREFIX:?}"; fi
    elif [[ "$*" == *'org.opencontainers.image.revision'* ]]; then
      if [[ -n "${FAKE_CONTROLLER_PROVENANCE_FILE:-}" && -f "$FAKE_CONTROLLER_PROVENANCE_FILE" ]]; then cat "$FAKE_CONTROLLER_PROVENANCE_FILE"; else printf '%s\n' "${FAKE_ENGINE_REF:?}"; fi
    elif [[ "$*" == *'io.randomdevelopment.ci-fleet.network-cleanup-lock'* ]]; then
      if [[ -n "${FAKE_CONTROLLER_PROTOCOL_FILE:-}" && -f "$FAKE_CONTROLLER_PROTOCOL_FILE" ]]; then cat "$FAKE_CONTROLLER_PROTOCOL_FILE"; else printf 'v1\n'; fi
    elif [[ "$*" == *'{{.Image}}'* ]]; then
      [[ -n "${FAKE_CONTROLLER_IMAGE_ID_FILE:-}" && -f "$FAKE_CONTROLLER_IMAGE_ID_FILE" ]] || exit 1
      cat "$FAKE_CONTROLLER_IMAGE_ID_FILE"
    elif [[ "$*" == *'.State.Status'* ]]; then
      if [[ -n "$paused_state" && -f "$paused_state" ]]; then printf 'paused\n'; elif [[ -n "$status_file" && -f "$status_file" ]]; then cat "$status_file"; elif [[ -n "$stopped_state" && -f "$stopped_state" ]]; then printf 'exited\n'; else printf '%s\n' "${FAKE_CONTROLLER_STATUS:-running}"; fi
    elif [[ "$*" == *'.State.Paused'* ]]; then
      if [[ -n "$paused_state" && -f "$paused_state" ]]; then printf 'true\n'; else printf 'false\n'; fi
    else
      printf 'running\n'
    fi
    ;;
  exec)
    [[ $# == 4 && ${3:-} == /usr/local/bin/ci-fleet-controller && ${4:-} == --check-docker-socket-proxy ]] || exit 1
    [[ -f "$state" && ( -z "$paused_state" || ! -f "$paused_state" ) && ( -z "$status_file" || ! -f "$status_file" || $(<"$status_file") == running ) && ${FAKE_CONTROLLER_STATUS:-running} == running ]] || exit 1
    [[ ${FAKE_DOCKER_PROXY_UNAVAILABLE:-0} == 0 ]] || exit 1
    [[ -z ${FAKE_PROXY_STATE:-} || -f "$FAKE_PROXY_STATE" && $(<"$FAKE_PROXY_STATE") == healthy ]] || exit 1
    ;;
  update)
    [[ $# == 3 && $2 == --restart=no && $3 == "$controller_id" && -f "$state" ]] || exit 1
    : >"$state.restart-disabled"
    ;;
  kill)
    [[ $# == 2 && $2 == "$controller_id" && -f "$state.restart-disabled" ]] || exit 1
    [[ -z ${FAKE_COMPOSE_LOG:-} ]] || printf 'killed|%s\n' "$2" >>"$FAKE_COMPOSE_LOG"
    if [[ -n ${FAKE_RUNNER_ON_RESTART:-} && ! -e "$state.kill-retry" ]]; then
      : >"$state.kill-retry"
    else
      printf 'exited\n' >"$status_file"
    fi
    ;;
  ps)
    if [[ "$*" == *'name=^/ci-fleet-controller-1$'* ]]; then
      if [[ -f "$state" || -n "$stopped_state" && -f "$stopped_state" ]]; then echo "$controller_id"; fi
      exit 0
    fi
    [[ -z "${FAKE_DOCKER_PS_LOG:-}" ]] || printf '%s\n' "$*" >>"$FAKE_DOCKER_PS_LOG"
    if [[ "$*" == *'--all'* && -n "${FAKE_ALL_RUNNER_STATE:-}" && -f "$FAKE_ALL_RUNNER_STATE" ]]; then
      printf 'managed-runner-all-state\n'
    elif [[ "$*" == *'--all'* && -n "${FAKE_RUNNER_STATE_ONCE:-}" && -f "$FAKE_RUNNER_STATE_ONCE" ]]; then
      printf 'managed-runner\n'
    elif [[ -n "${FAKE_RUNNER_STATE_ONCE:-}" && -f "$FAKE_RUNNER_STATE_ONCE" ]]; then
      rm -f "$FAKE_RUNNER_STATE_ONCE"
      [[ -z ${FAKE_COMPOSE_LOG:-} ]] || printf 'runner-draining\n' >>"$FAKE_COMPOSE_LOG"
      printf 'managed-runner\n'
    elif [[ -n "${FAKE_RUNNER_STATE:-}" && -f "$FAKE_RUNNER_STATE" ]]; then
      printf 'managed-runner\n'
    elif [[ "$*" != *'io.randomdevelopment.ci-fleet.kind=runner'* && -n "${FAKE_ACTIVE_MANAGED_STATE:-}" && -f "$FAKE_ACTIVE_MANAGED_STATE" ]]; then
      printf 'active-managed-container\n'
    fi
    exit 0
    ;;
  image)
    case "${2:-}" in
      inspect)
        image=${!#}
        if [[ $image =~ ^sha256:[0-9a-f]{64}$ ]]; then
          if [[ -f ${FAKE_AVAILABLE_IMAGE_IDS:-} ]] && grep -Fxq "$image" "$FAKE_AVAILABLE_IMAGE_IDS"; then
            if [[ "$*" == *'{{eq '* && "$*" =~ \"([0-9a-f]{40})\" ]]; then
              if grep -Fxq "$image ${BASH_REMATCH[1]}" "$FAKE_AVAILABLE_IMAGE_IDS.revisions" 2>/dev/null; then
                # Fixture IDs span revisions; select the label verified for this object.
                printf '%s %s\n' "$image" "${BASH_REMATCH[1]}" >>"$FAKE_AVAILABLE_IMAGE_IDS.revisions"
                printf 'true\n'
              else printf 'false\n'; fi
            else
              printf '%s\n' "$image"
            fi
            exit 0
          fi
          printf 'Error: No such image: %s\n' "$image" >&2
          exit 1
        fi
        [[ -z "${FAKE_IMAGE_INSPECT_LOG:-}" ]] || printf '%s\n' "$image" >>"$FAKE_IMAGE_INSPECT_LOG"
        image_paths || exit 1
        [[ ! -f "$image_state" ]] || cp "$image_state" "$image_state.provenance"
        # Fixture IDs are reused across engine refs; retain each observed revision.
        if [[ -f "$image_state" && -f "$image_id_state" ]]; then
          printf '%s %s\n' "$(<"$image_id_state")" "$(<"$image_state")" >>"$FAKE_AVAILABLE_IMAGE_IDS.revisions"
        fi
        if [[ "$*" == *'{{.Id}}'* ]]; then
          if [[ ! -f "$image_id_state" ]]; then
            [[ -z ${FAKE_DOCKER_INFO_FAIL_AFTER_IMAGE_INSPECT:-} ]] || : >"$FAKE_DOCKER_INFO_FAIL_AFTER_IMAGE_INSPECT"
            exit 1
          fi
          cat "$image_id_state"
        else
          [[ -f "$image_state" ]] && cat "$image_state"
        fi
        ;;
      tag)
        image_id=${3:-}
        image=${4:-}
        if [[ "$image" == "${FAKE_RUNNER_IMAGE:-}" && -n ${FAKE_FAIL_RUNNER_TAG_ONCE:-} && -f "$FAKE_FAIL_RUNNER_TAG_ONCE" ]]; then
          rm -f "$FAKE_FAIL_RUNNER_TAG_ONCE"
          exit 47
        fi
        [[ -n "${FAKE_AVAILABLE_IMAGE_IDS:-}" && -f "$FAKE_AVAILABLE_IMAGE_IDS" ]] || exit 1
        grep -Fxq "$image_id" "$FAKE_AVAILABLE_IMAGE_IDS" || exit 1
        image_paths || exit 1
        if [[ -f "$image_id_state.stage" && $(<"$image_id_state.stage") == "$image_id" ]]; then
          cp "$image_state.stage" "$image_state"
        fi
        revision=$(awk -v identifier="$image_id" '$1 == identifier && length($2) == 40 && $2 ~ /^[0-9a-f]+$/ {revision=$2} END {print revision}' "$FAKE_AVAILABLE_IMAGE_IDS.revisions" 2>/dev/null || true)
        [[ -z "$revision" ]] || printf '%s\n' "$revision" >"$image_state"
        [[ -f "$image_state" || ! -f "$image_state.provenance" ]] || cp "$image_state.provenance" "$image_state"
        printf '%s\n' "$image_id" >"$image_id_state"
        [[ -z "${FAKE_COMPOSE_LOG:-}" ]] || printf 'image-tag|%s|%s\n' "$image_id" "$image" >>"$FAKE_COMPOSE_LOG"
        ;;
      rm)
        image=${!#}
        force=false
        for argument in "${@:3}"; do
          [[ "$argument" != -f && "$argument" != --force ]] || force=true
        done
        image_paths || exit 1
        if [[ "$staged_image" != true && "$image_kind" == runner && -n "${FAKE_ALL_RUNNER_STATE:-}" && -f "$FAKE_ALL_RUNNER_STATE" ]]; then
          [[ -z "${FAKE_COMPOSE_LOG:-}" ]] || printf 'image-rm-blocked|%s\n' "$image" >>"$FAKE_COMPOSE_LOG"
          exit 48
        fi
        if [[ "$staged_image" != true && -n "$stopped_state" && -f "$stopped_state" && -n "${FAKE_CONTROLLER_IMAGE_ID_FILE:-}" && -f "$FAKE_CONTROLLER_IMAGE_ID_FILE" && -f "$image_id_state" ]] \
          && cmp -s "$FAKE_CONTROLLER_IMAGE_ID_FILE" "$image_id_state"; then
          [[ -z "${FAKE_COMPOSE_LOG:-}" ]] || printf 'image-rm-blocked|%s\n' "$image" >>"$FAKE_COMPOSE_LOG"
          exit 48
        fi
        if [[ "$staged_image" != true && -n "${FAKE_REJECT_RUNNING_IMAGE_RM:-}" && "$image_kind" == controller && "$force" != true && -f "$state" && -n "${FAKE_CONTROLLER_IMAGE_ID_FILE:-}" && -f "$FAKE_CONTROLLER_IMAGE_ID_FILE" && -f "$image_id_state" ]] \
          && cmp -s "$FAKE_CONTROLLER_IMAGE_ID_FILE" "$image_id_state"; then
          [[ -z "${FAKE_COMPOSE_LOG:-}" ]] || printf 'image-rm-blocked|%s\n' "$image" >>"$FAKE_COMPOSE_LOG"
          exit 48
        fi
        rm -f "$image_state" "$image_id_state"
        if [[ -n "${FAKE_COMPOSE_LOG:-}" ]]; then
          if $force; then printf 'image-rm-force|%s\n' "$image" >>"$FAKE_COMPOSE_LOG"; else printf 'image-rm|%s\n' "$image" >>"$FAKE_COMPOSE_LOG"; fi
        fi
        ;;
      *) exit 1 ;;
    esac
    ;;
  rm)
    (($# >= 2)) || exit 1
    [[ -z "${FAKE_COMPOSE_LOG:-}" ]] || printf 'container-rm|%s\n' "$*" >>"$FAKE_COMPOSE_LOG"
    if [[ "$*" == *managed-runner* && -n "${FAKE_RUNNER_STATE_ONCE:-}" && -f "$FAKE_RUNNER_STATE_ONCE" ]]; then
      [[ -z "${FAKE_COMPOSE_LOG:-}" ]] || printf 'container-rm-blocked-running|%s\n' "$*" >>"$FAKE_COMPOSE_LOG"
      printf 'Error response from daemon: cannot remove running container managed-runner\n' >&2
      exit 48
    fi
    if [[ -n "${FAKE_FAIL_CONTAINER_RM_ONCE:-}" && -f "$FAKE_FAIL_CONTAINER_RM_ONCE" ]]; then
      rm -f "$FAKE_FAIL_CONTAINER_RM_ONCE"
      exit 48
    fi
    [[ -z "${FAKE_ALL_RUNNER_STATE:-}" ]] || rm -f "$FAKE_ALL_RUNNER_STATE"
    ;;
  volume|network)
    [[ "${2:-}" == ls ]] && exit 0
    [[ "${2:-}" == inspect ]] && exit 1
    exit 0
    ;;
  compose)
    if [[ "${2:-}" == version ]]; then exit 0; fi
    [[ -z "${COMPOSE_PROJECT_NAME:-}" && -z "${CI_FLEET_MAX_RUNNERS:-}" ]] || exit 44
    command= env_file= compose_file= previous=
    for argument in "$@"; do
      [[ "$previous" != --env-file ]] || env_file=$argument
      [[ "$previous" != -f || -n "$compose_file" ]] || compose_file=$argument
      case "$argument" in config|build|up|stop|pause|unpause|kill|down|logs|rm) command=$argument ;; esac
      previous=$argument
    done
    if [[ -n "${FAKE_COMPOSE_LOG:-}" ]]; then
      instance=
      [[ ! -f "$env_file" ]] || instance=$(awk -F= '$1 == "CI_FLEET_INSTANCE" {print $2}' "$env_file")
      printf '%s|%s|%s|%s\n' "$command" "$env_file" "$instance" "$*" >>"$FAKE_COMPOSE_LOG"
    fi
    case "$command" in
      up)
        [[ -z ${FAKE_RUNNER_ON_RESTART:-} || ! -f "$FAKE_RUNNER_ON_RESTART" ]] || exit 52
        if [[ " $* " == *'/deploy/compose.observer.yaml '* ]]; then
          : >"$state.observer-mount"
        else
          rm -f "$state.observer-mount"
        fi
        if grep -Fq 'target: /run/ci-fleet-disk-admission' "$compose_file"; then
          export_dir=${CI_FLEET_ROOT_PREFIX:?}/var/lib/ci-fleet/disk-admission
          if [[ -L "$export_dir" || ! -d "$export_dir" || $(stat -c '%u:%a' "$export_dir") != 0:700 ]]; then
            printf 'disk admission export was not prepared before Compose startup\n' >&2
            exit 49
          fi
        fi
        if [[ -n ${FAKE_PROXY_STATE:-} ]]; then
          if grep -q '^  docker-socket-proxy:' "$compose_file"; then
            "$FAKE_REAL_PYTHON3" - "$compose_file" <<'PY' || exit 51
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as source:
    services = yaml.safe_load(source)["services"]
assert services["controller"]["depends_on"]["docker-socket-proxy"]["condition"] == "service_healthy"
healthcheck = services["docker-socket-proxy"]["healthcheck"]
assert healthcheck["test"] and healthcheck["test"] != ["NONE"] and not healthcheck.get("disable")
PY
            if [[ " $* " != *' --no-deps '* ]]; then
              if [[ ${FAKE_FAIL_PROXY_START:-0} == 1 ]]; then
                printf 'unhealthy\n' >"$FAKE_PROXY_STATE"
                printf 'dependency docker-socket-proxy failed to start\n' >&2
                exit 50
              fi
              printf 'healthy\n' >"$FAKE_PROXY_STATE"
            fi
            [[ -f "$FAKE_PROXY_STATE" && $(<"$FAKE_PROXY_STATE") == healthy ]] || exit 50
          elif [[ " $* " == *' --remove-orphans '* ]]; then
            rm -f "$FAKE_PROXY_STATE"
          fi
        fi
        controller_image=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_IMAGE" {print substr($0, index($0, "=") + 1)}' "$env_file")
        controller_image_id=$("$0" image inspect --format '{{.Id}}' "$controller_image" 2>/dev/null) || {
          printf 'configured controller image is unavailable: %s\n' "$controller_image" >&2
          exit 49
        }
        if [[ -n "${FAKE_DELAY_UP_ONCE:-}" && -f "$FAKE_DELAY_UP_ONCE" ]]; then
          delay_marker=$FAKE_DELAY_UP_ONCE
          rm -f "$delay_marker"
          : >"${delay_marker}.entered"
          sleep 2
        fi
        if [[ -n "${FAKE_FAIL_UP_ONCE:-}" && -f "$FAKE_FAIL_UP_ONCE" ]]; then
          rm -f "$FAKE_FAIL_UP_ONCE"
          exit 42
        fi
        : >"$state"
        rm -f "$state.restart-disabled"
        if [[ -n ${FAKE_PROXY_STATE:-} && -n ${FAKE_COMPOSE_LOG:-} ]]; then
          printf 'started|%s\n' "$controller_image_id" >>"$FAKE_COMPOSE_LOG"
        fi
        [[ -z "$stopped_state" ]] || rm -f "$stopped_state"
        [[ -z "${FAKE_CONTROLLER_PROVENANCE_FILE:-}" ]] || "$0" image inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$controller_image" >"$FAKE_CONTROLLER_PROVENANCE_FILE"
        [[ -z "${FAKE_CONTROLLER_IMAGE_ID_FILE:-}" ]] || printf '%s\n' "$controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
        [[ -z "${FAKE_CONTROLLER_ENV_FILE:-}" ]] || cp "$env_file" "$FAKE_CONTROLLER_ENV_FILE"
        if [[ -n ${FAKE_CONTROLLER_ENV_FILE:-} ]] && grep -Fq 'CI_FLEET_RUNNER_IMAGE: ${CI_FLEET_RUNNER_IMAGE_DIGEST:' "$compose_file"; then
          runner_digest=$(awk -F= '$1 == "CI_FLEET_RUNNER_IMAGE_DIGEST" {print $2}' "$env_file")
          sed -i "s|^CI_FLEET_RUNNER_IMAGE=.*|CI_FLEET_RUNNER_IMAGE=$runner_digest|" "$FAKE_CONTROLLER_ENV_FILE"
        fi
        if [[ -n "${FAKE_CONTROLLER_PROTOCOL_FILE:-}" ]]; then
          printf '<no value>\n' >"$FAKE_CONTROLLER_PROTOCOL_FILE"
          for protocol in v1 v2; do
            if grep -Fq "io.randomdevelopment.ci-fleet.network-cleanup-lock=\"$protocol\"" "${compose_file%/deploy/compose.yaml}/controller/Dockerfile" 2>/dev/null; then
              printf '%s\n' "$protocol" >"$FAKE_CONTROLLER_PROTOCOL_FILE"
            fi
          done
        fi
        if [[ -n "${FAKE_RESTART_AFTER_UP:-}" && -f "$FAKE_RESTART_AFTER_UP" ]]; then
          rm -f "$FAKE_RESTART_AFTER_UP"
          printf 'restarting\n' >"$status_file"
        elif [[ -n "$status_file" ]]; then
          rm -f "$status_file"
        fi
        ;;
      stop)
        if [[ -n "$paused_state" && -f "$paused_state" ]]; then exit 42; fi
        if [[ -n "${FAKE_STOP_FAIL:-}" && -f "$FAKE_STOP_FAIL" ]]; then exit 42; fi
        if [[ -n ${FAKE_RUNNER_ON_RESTART:-} && -f "$FAKE_RUNNER_ON_RESTART" ]]; then
          rm -f "$FAKE_RUNNER_ON_RESTART"
          printf 'runner-cancelled\n' >>"$FAKE_COMPOSE_LOG"
        fi
        rm -f "$state"; [[ -z "$status_file" ]] || rm -f "$status_file"; [[ -z "$paused_state" ]] || rm -f "$paused_state"
        if [[ -n "$stopped_state" ]]; then
          : >"$stopped_state"
        else
          [[ -z "${FAKE_CONTROLLER_PROVENANCE_FILE:-}" ]] || rm -f "$FAKE_CONTROLLER_PROVENANCE_FILE"; [[ -z "${FAKE_CONTROLLER_IMAGE_ID_FILE:-}" ]] || rm -f "$FAKE_CONTROLLER_IMAGE_ID_FILE"; [[ -z "${FAKE_CONTROLLER_ENV_FILE:-}" ]] || rm -f "$FAKE_CONTROLLER_ENV_FILE"
        fi
        [[ -z "${FAKE_ACTIVE_MANAGED_AFTER_STOP:-}" ]] || : >"$FAKE_ACTIVE_MANAGED_AFTER_STOP"
        ;;
      down|rm)
        [[ "$command" != down || -z ${FAKE_PROXY_STATE:-} ]] || rm -f "$FAKE_PROXY_STATE"
        rm -f "$state"; [[ -z "$status_file" ]] || rm -f "$status_file"; [[ -z "$paused_state" ]] || rm -f "$paused_state"; [[ -z "$stopped_state" ]] || rm -f "$stopped_state"; [[ -z "${FAKE_CONTROLLER_PROVENANCE_FILE:-}" ]] || rm -f "$FAKE_CONTROLLER_PROVENANCE_FILE"; [[ -z "${FAKE_CONTROLLER_IMAGE_ID_FILE:-}" ]] || rm -f "$FAKE_CONTROLLER_IMAGE_ID_FILE"; [[ -z "${FAKE_CONTROLLER_ENV_FILE:-}" ]] || rm -f "$FAKE_CONTROLLER_ENV_FILE" ;;
      pause)
        if [[ -n ${FAKE_RESTART_DURING_PAUSE:-} && "$compose_file" == "$FAKE_RESTART_DURING_PAUSE" ]]; then
          printf 'restarting\n' >"$status_file"
          : >"${FAKE_RUNNER_ON_RESTART:?}"
        fi
        if [[ -n "$status_file" && -f "$status_file" && $(<"$status_file") == restarting ]]; then
          printf 'Error response from daemon: container is restarting\n' >&2
          exit 42
        fi
        if [[ -n "$paused_state" && -f "$paused_state" ]]; then
          printf 'Error response from daemon: container is already paused\n' >&2
          exit 42
        fi
        [[ -z "$paused_state" ]] || : >"$paused_state"
        [[ -n "${FAKE_KEEP_RUNNER_ON_PAUSE:-}" || -z "${FAKE_RUNNER_STATE:-}" ]] || rm -f "$FAKE_RUNNER_STATE"
        ;;
      unpause) [[ -z "$paused_state" ]] || rm -f "$paused_state" ;;
      kill)
        if [[ -n "${FAKE_FAIL_KILL_ONCE:-}" && -f "$FAKE_FAIL_KILL_ONCE" ]]; then
          rm -f "$FAKE_FAIL_KILL_ONCE"
          exit 43
        fi
        [[ -z "$paused_state" ]] || rm -f "$paused_state"
        ;;
      build)
        [[ -z "${FAKE_FAIL_BUILD:-}" ]] || exit 46
        if [[ -n "${FAKE_PARTIAL_BUILD_FAIL:-}" ]]; then
          printf '%s\n' "${FAKE_PARTIAL_RUNNER_IMAGE_ID:?}" >>"${FAKE_AVAILABLE_IMAGE_IDS:?}"
          printf '%s\n' "$FAKE_PARTIAL_RUNNER_IMAGE_ID" >"${FAKE_RUNNER_IMAGE_ID_STATE:?}"
          exit 46
        fi
        [[ -z "${FAKE_RUNNER_IMAGE_STATE:-}" ]] || printf '%s\n' "${FAKE_ENGINE_REF:?}" >"$FAKE_RUNNER_IMAGE_STATE"
        [[ -z "${FAKE_CONTROLLER_IMAGE_STATE:-}" ]] || printf '%s\n' "${FAKE_ENGINE_REF:?}" >"$FAKE_CONTROLLER_IMAGE_STATE"
        [[ -z "${FAKE_RUNNER_IMAGE_ID_STATE:-}" ]] || printf '%s\n' "${FAKE_CANDIDATE_RUNNER_IMAGE_ID:?}" >"$FAKE_RUNNER_IMAGE_ID_STATE"
        [[ -z "${FAKE_CONTROLLER_IMAGE_ID_STATE:-}" ]] || printf '%s\n' "${FAKE_CANDIDATE_CONTROLLER_IMAGE_ID:?}" >"$FAKE_CONTROLLER_IMAGE_ID_STATE"
        [[ -z "${FAKE_AVAILABLE_IMAGE_IDS:-}" ]] || printf '%s\n%s\n' "$FAKE_CANDIDATE_RUNNER_IMAGE_ID" "$FAKE_CANDIDATE_CONTROLLER_IMAGE_ID" >>"$FAKE_AVAILABLE_IMAGE_IDS"
        [[ -z "${FAKE_DISK_USED_PERCENT_AFTER_BUILD:-}" || -z "${FAKE_DISK_USED_PERCENT_FILE:-}" ]] || printf '%s\n' "$FAKE_DISK_USED_PERCENT_AFTER_BUILD" >"$FAKE_DISK_USED_PERCENT_FILE"
        ;;
      config) [[ -z "${FAKE_FAIL_CONFIG:-}" ]] || exit 47 ;;
      logs) ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
EOF

cat >"$fake_bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ -z "${FAKE_SYSTEMCTL_LOG:-}" ]] || printf '%s\n' "$*" >>"$FAKE_SYSTEMCTL_LOG"
if [[ $1 == list-unit-files || $1 == list-units ]]; then
  case "$1" in
    list-unit-files)
      printf '%s\n' "${FAKE_SYSTEMD_UNIT_FILES:-}"
      [[ ${FAKE_SYSTEMD_UNIT_FILES_EXIT:-0} == 0 ]] || { printf 'inventory inspection failed\n' >&2; exit "$FAKE_SYSTEMD_UNIT_FILES_EXIT"; }
      ;;
    list-units)
      printf '%s\n' "${FAKE_SYSTEMD_LOADED_UNITS:-}"
      [[ ${FAKE_SYSTEMD_LOADED_UNITS_EXIT:-0} == 0 ]] || { printf 'inventory inspection failed\n' >&2; exit "$FAKE_SYSTEMD_LOADED_UNITS_EXIT"; }
      ;;
  esac
  if [[ -n ${FAKE_ISOLATED_INVENTORY_ERROR:-} ]]; then printf 'inventory inspection failed\n' >&2; exit "$FAKE_ISOLATED_INVENTORY_ERROR"; fi
  if [[ ${FAKE_ISOLATED_INVENTORY_EMPTY:-0} == 1 ]]; then [[ $1 != list-unit-files ]] || exit 1; exit 0; fi
  printf 'ci-fleet-health.service static\nci-fleet-status-receiver.service static\n'
  if [[ -n ${FAKE_ISOLATED_UNIT:-} && ${FAKE_ISOLATED_UNIT_KIND:-$1} == "$1" ]]; then printf '%s static\n' "$FAKE_ISOLATED_UNIT"; fi
  exit 0
fi
if [[ -n "${FAKE_FAIL_CAPACITY_STOP_ONCE:-}" && -f "$FAKE_FAIL_CAPACITY_STOP_ONCE" && "$*" == 'stop ci-fleet-capacity.service' ]]; then
  rm -f "$FAKE_FAIL_CAPACITY_STOP_ONCE"
  exit 96
fi
[[ -z "${FAKE_TRANSACTION_LOG:-}" ]] || printf 'systemctl %s\n' "$*" >>"$FAKE_TRANSACTION_LOG"
if [[ "$*" == *ci-fleet-observer* ]]; then
  observer_systemd="${CI_FLEET_ROOT_PREFIX:?}/etc/systemd/system"
  observer_boot_link() {
    case "$1" in
      *.socket) printf '%s/sockets.target.wants/%s\n' "$observer_systemd" "$1" ;;
      *.timer) printf '%s/timers.target.wants/%s\n' "$observer_systemd" "$1" ;;
    esac
  }
  case "$1" in
    show)
      case "$2" in
        --property=FragmentPath)
          if [[ -L "$observer_systemd/$4" ]]; then
            readlink "$observer_systemd/$4"
          elif [[ -f "$observer_systemd/.$4.active" && -f "${CI_FLEET_ROOT_PREFIX:?}/etc/ci-fleet/observer-units/$4" ]]; then
            printf '%s/etc/ci-fleet/observer-units/%s\n' "$CI_FLEET_ROOT_PREFIX" "$4"
          fi
          ;;
        --property=ActiveState) if [[ -f "$observer_systemd/.$4.active" ]]; then printf 'active\n'; else printf 'inactive\n'; fi ;;
        --property=Listen) printf '127.0.0.1:80 (Stream)\n' ;;
      esac
      ;;
    enable)
      [[ -z "${FAKE_OBSERVER_FAIL_ENABLE:-}" ]] || exit 1
      for unit in "${@:3}"; do
        boot_link=$(observer_boot_link "$unit")
        mkdir -p "${boot_link%/*}"
        ln -sfn "$(readlink "$observer_systemd/$unit")" "$boot_link"
        : >"$observer_systemd/.$unit.active"
      done
      ;;
    stop)
      [[ "${FAKE_OBSERVER_FAIL_STOP:-}" != "$2" ]] || exit 1
      rm -f "$observer_systemd/.$2.active"
      ;;
    disable) rm -f "$(observer_boot_link "$2")" "$observer_systemd/$2" ;;
    is-active) [[ -f "$observer_systemd/.$3.active" ]] || exit 1 ;;
    is-failed) exit 1 ;;
  esac
  exit 0
fi
if [[ "${1:-}" == show && "${2:-}" == --property=LoadState && "${3:-}" == --value ]]; then
  if [[ -e "${CI_FLEET_ROOT_PREFIX:?}/etc/systemd/system/${4:?}" ]]; then printf 'loaded\n'; else printf 'not-found\n'; fi
  exit 0
fi
if [[ -n "${FAKE_FAIL_CAPACITY_TIMER_ONCE:-}" && -f "$FAKE_FAIL_CAPACITY_TIMER_ONCE" && "$*" == 'disable --now ci-fleet-capacity.timer' ]]; then
  rm -f "$FAKE_FAIL_CAPACITY_TIMER_ONCE"
  exit 95
fi
if [[ "${1:-}" == show && "${2:-}" == --property=ActiveState && "${3:-}" == --value ]]; then
  case ${4:-} in
    ci-fleet-capacity.timer|ci-fleet-capacity.service) printf '%s\n' "${FAKE_CAPACITY_ACTIVE_STATE:-inactive}" ;;
    *) printf '%s\n' "${FAKE_RECONCILE_ACTIVE_STATE:-inactive}" ;;
  esac
  exit 0
fi
if [[ "${1:-}" == daemon-reload && -n "${FAKE_RECONCILE_UNIT_EXPECTED:-}" ]]; then
  cmp -s "$FAKE_RECONCILE_UNIT_EXPECTED" "${CI_FLEET_ROOT_PREFIX:?}/etc/systemd/system/ci-fleet-reconcile.service" || exit 96
fi
if [[ "${1:-}" == enable && "${2:-}" == --now && ! -f "${CI_FLEET_ROOT_PREFIX:-}/var/lib/ci-fleet/install-state.json" ]]; then
  exit 98
fi
if [[ -n "${FAKE_FAIL_TIMER_ENABLE:-}" && "${1:-}" == enable && "${2:-}" == --now && "$*" == *ci-fleet-reconcile.timer* ]]; then
  [[ -z "${FAKE_CREATE_STOPPED_RUNNER_ON_TIMER_FAILURE:-}" || -z "${FAKE_ALL_RUNNER_STATE:-}" ]] || : >"$FAKE_ALL_RUNNER_STATE"
  exit 97
fi
if [[ -n "${FAKE_DISABLED_TIMER:-}" && ( "${1:-}" == is-enabled || "${1:-}" == is-active ) && $# == 3 && "${3:-}" == "$FAKE_DISABLED_TIMER" ]]; then
  exit 1
fi
if [[ -n "${FAKE_PAUSE_SYSTEMCTL_ONCE:-}" && -f "$FAKE_PAUSE_SYSTEMCTL_ONCE" && "${1:-}" == enable && "${2:-}" == --now ]]; then
  pause=$FAKE_PAUSE_SYSTEMCTL_ONCE
  rm -f "$pause"
  printf '%s\n' "$$" >"$pause.entered"
  while [[ ! -f "$pause.continue" ]]; do sleep 0.05; done
fi
exit 0
EOF

cat >"$fake_bin/stat" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_WRONG_HOST_CONFIG_OWNER:-}" && "${1:-}" == -c && "${2:-}" == %u && "${3:-}" == "$FAKE_WRONG_HOST_CONFIG_OWNER" ]]; then
  printf '99999\n'
  exit 0
fi
if [[ -n "${FAKE_WRONG_INSTALL_STATE_OWNER:-}" && "${1:-}" == -c && "${2:-}" == %u && "${3:-}" == "$FAKE_WRONG_INSTALL_STATE_OWNER" ]]; then
  printf '99999\n'
  exit 0
fi
if [[ -n "${FAKE_WRONG_SOURCE_INSTALLER_OWNER:-}" && "${1:-}" == -c && "${2:-}" == %u && "${3:-}" == "$FAKE_WRONG_SOURCE_INSTALLER_OWNER" ]]; then
  printf '99999\n'
  exit 0
fi
exec "$FAKE_REAL_STAT" "$@"
EOF
chmod 700 "$fake_bin/docker" "$fake_bin/systemctl" "$fake_bin/stat"

cat >"$fake_bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *' --property=Before=ci-fleet-reconcile.service '* ]] || exit 1
exit 0
EOF
chmod 700 "$fake_bin/systemd-run"

cat >"$fake_bin/journalctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod 700 "$fake_bin/journalctl"

cat >"$fake_bin/dpkg" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --audit ]] || exit 1
EOF
chmod 700 "$fake_bin/dpkg"

cat >"$fake_bin/tar" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_FAIL_TAR_EXTRACT_ONCE:-}" && -f "$FAKE_FAIL_TAR_EXTRACT_ONCE" && " $* " == *' -xf '* ]]; then
  rm -f "$FAKE_FAIL_TAR_EXTRACT_ONCE"
  "$REAL_TAR" "$@"
  exit 45
fi
if [[ -n "${FAKE_FAIL_TAR_ONCE:-}" && -f "$FAKE_FAIL_TAR_ONCE" ]]; then
  rm -f "$FAKE_FAIL_TAR_ONCE"
  exit 45
fi
if [[ -n "${FAKE_GROUP_WRITABLE_ARCHIVE:-}" && " $* " == *' -xf '* ]]; then
  destination= previous=
  for argument in "$@"; do
    [[ "$previous" != -C ]] || destination=$argument
    previous=$argument
  done
  "$REAL_TAR" "$@" || exit $?
  mask=$((8#$(umask)))
  # Model mode 0775 archive entries: both extraction policy and umask must be safe.
  if [[ " $* " != *' --no-same-permissions '* ]] || (( (mask & 8#22) != 8#22 )); then
    chmod g+w "$destination" "$destination/scripts/docker-network-policy-adapter.sh" || exit $?
  fi
  exit 0
fi
exec "$REAL_TAR" "$@"
EOF
chmod 700 "$fake_bin/tar"

cat >"$fake_bin/mv" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_MV_LOG:-}" && " $* " == *' -Tf '* ]]; then
  source=${@: -2:1}
  destination=${@: -1}
  printf '%s|%s\n' "$source" "$destination" >>"$FAKE_MV_LOG"
fi
exec "$REAL_MV" "$@"
EOF
chmod 700 "$fake_bin/mv"

cat >"$fake_bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${FAKE_FAIL_GIT_ARCHIVE_ONCE:-} && -f "$FAKE_FAIL_GIT_ARCHIVE_ONCE" && " $* " == *" archive "* ]]; then
  rm -f "$FAKE_FAIL_GIT_ARCHIVE_ONCE"
  "$REAL_GIT" "$@" -- . ':(exclude)README.md'
  exit 90
fi
if [[ -n ${FAKE_FAIL_GIT_FETCH:-} && " $* " == *" fetch "* ]]; then
  exit 90
fi
if [[ " $* " == *" fetch "* ]]; then
  # Installed copies have no Git metadata; keep synthetic engine fetches local.
  exec "$REAL_GIT" -c "url.${FAKE_ENGINE_GIT_SOURCE:?}.insteadOf=https://github.com/RandomDevelopment/ci-fleet.git" "$@"
fi
exec "$REAL_GIT" "$@"
EOF
chmod 700 "$fake_bin/git"

cat >"$fake_bin/df" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${FAKE_DISK_USED_PERCENT_FILE:-} && -f $FAKE_DISK_USED_PERCENT_FILE ]]; then
  used=$(<"$FAKE_DISK_USED_PERCENT_FILE")
elif [[ -n ${FAKE_DISK_USED_PERCENT:-} ]]; then
  used=$FAKE_DISK_USED_PERCENT
else
  exec "$REAL_DF" "$@"
fi
if [[ -n ${used:-} ]]; then
  printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
  printf 'fixture 100 90 10 %s%% /fixture\n' "$used"
  exit 0
fi
EOF
chmod 700 "$fake_bin/df"

cat >"$fake_bin/python3" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${FAKE_APPROVAL_LOG:-} && ${1:-} == */verify_config_approval.py ]]; then
  printf '%s\n' "$@" >"$FAKE_APPROVAL_LOG"
  exit 2
fi
if [[ ${1:-} == */health.py ]]; then
  # The simulated controller must not inherit the shared test machine's load.
  exec "$REAL_PYTHON3" -c 'import os,runpy,sys; os.getloadavg=lambda: (0.0,0.0,0.0); sys.argv=sys.argv[1:]; sys.path.insert(0,os.path.dirname(sys.argv[0])); runpy.run_path(sys.argv[0],run_name="__main__")' "$@"
fi
if [[ ${1:-} == */cleanup_storage.py ]]; then
  # This installer fixture has a simulated CLI and no live Docker accounting socket.
  exec "$REAL_PYTHON3" -c 'import os,sys; sys.argv=sys.argv[1:]; sys.path.insert(0,os.path.dirname(sys.argv[0])); import cleanup_storage; cleanup_storage.docker_containers=lambda: []; cleanup_storage.docker_usage=lambda: {"Images": [], "Containers": [], "BuildCache": []}; cleanup_storage.disk_percent=lambda: 10; cleanup_storage.main()' "$@"
fi
if [[ -n "${FAKE_FAIL_ATOMIC_DIRECTORY_FSYNC_ONCE:-}" && -f "$FAKE_FAIL_ATOMIC_DIRECTORY_FSYNC_ONCE" && "${1:-}" == - ]]; then
  script=$(</dev/stdin)
  if [[ "$script" == *'renameat2(-100'* && "$script" == *'os.fsync(parent)'* ]]; then
    rm -f "$FAKE_FAIL_ATOMIC_DIRECTORY_FSYNC_ONCE"
    script=${script/'    os.fsync(parent)'/'    raise OSError("injected parent fsync failure")'}
  fi
  exec "$REAL_PYTHON3" "$@" <<<"$script"
elif [[ -n "${FAKE_FAIL_RECOVERY_CLEANUP_ONCE:-}" && -f "$FAKE_FAIL_RECOVERY_CLEANUP_ONCE" && "${1:-}" == - && "${2:-}" == "${FAKE_POLICY_CHECKPOINT_DIR:-}" ]]; then
  script=$(</dev/stdin)
  if [[ "$script" == *'shutil.rmtree(recovery)'* ]] && "$REAL_PYTHON3" -c 'import json, pathlib, sys; assert json.loads((pathlib.Path(sys.argv[1]) / "docker-network-policy.json").read_text())["verified_generation"]' "$2"; then
    rm -f "$FAKE_FAIL_RECOVERY_CLEANUP_ONCE"
    script=${script/'    shutil.rmtree(recovery)'/'    raise OSError("injected recovery deletion failure")'}
  fi
  exec "$REAL_PYTHON3" "$@" <<<"$script"
fi
exec "$REAL_PYTHON3" "$@"
EOF
chmod 700 "$fake_bin/python3"

fake_printf_env=$tmp/fake-printf-env.bash
cat >"$fake_printf_env" <<'EOF'
printf() {
  local value=${2:-}
  if [[ -n "${FAKE_FAIL_VALIDATED_CURRENT_WRITE_ONCE:-}" && -f "$FAKE_FAIL_VALIDATED_CURRENT_WRITE_ONCE" && "${1:-}" == %s \
    && -n "${FAKE_VALIDATED_CURRENT_VALUE:-}" && "$value" == "$FAKE_VALIDATED_CURRENT_VALUE" ]]; then
    rm -f "$FAKE_FAIL_VALIDATED_CURRENT_WRITE_ONCE"
    builtin printf '%s' "${value:0:1}"
    return 1
  fi
  builtin printf "$@"
}
EOF

missing_recovery_tools_env=$tmp/missing-recovery-tools-env.bash
cat >"$missing_recovery_tools_env" <<'EOF'
command() {
  if [[ "${1:-}" == -v && ( "${2:-}" == git || "${2:-}" == tar ) ]]; then return 1; fi
  builtin command "$@"
}
git() { return 127; }
tar() { return 127; }
EOF

cat >"$fake_bin/timeout" <<'EOF'
#!/usr/bin/env bash
"$REAL_TIMEOUT" "$@"
status=$?
if [[ -n "${FAKE_TIMEOUT_LOG:-}" && "$*" == *docker-network-policy-adapter.sh* ]]; then
  previous=
  for argument in "$@"; do
    if [[ "$previous" == *docker-network-policy-adapter.sh ]]; then
      printf '%s|%s\n' "$argument" "$status" >>"$FAKE_TIMEOUT_LOG"
      if [[ "$argument" == drain && "$status" == 2 && "${FAKE_RELEASE_RUNNER_AFTER_DRAIN:-0}" == 1 ]]; then
        rm -f "${FAKE_RUNNER_STATE:?}"
      fi
      break
    fi
    previous=$argument
  done
fi
exit "$status"
EOF
chmod 700 "$fake_bin/timeout"

export PATH="$fake_bin:$PATH"

# Build a PATH that mirrors the real one but omits openssl, so the
# installer's command-presence preflight can be exercised for the
# remote-reconciliation dependency without disturbing the rest of the test.
no_ssl_dir=$tmp/bin-no-ssl
mkdir -p "$no_ssl_dir"
IFS=: read -ra path_dirs <<< "$PATH"
for dir in "${path_dirs[@]}"; do
  [[ -d "$dir" ]] || continue
  for entry in "$dir"/*; do
    base=$(basename "$entry")
    [[ "$base" == openssl ]] && continue
    [[ -e "$no_ssl_dir/$base" ]] || ln -sf "$entry" "$no_ssl_dir/$base" 2>/dev/null
  done
done
export NO_SSL_PATH="$no_ssl_dir"

export FAKE_DOCKER_STATE=$tmp/docker-controller-running
export FAKE_CONTROLLER_STATUS_FILE=$tmp/docker-controller-status
export FAKE_PAUSED_STATE=$tmp/docker-controller-paused
export FAKE_CONTROLLER_PROVENANCE_FILE=$tmp/docker-controller-provenance
export FAKE_CONTROLLER_IMAGE_ID_FILE=$tmp/docker-controller-image-id
export FAKE_CONTROLLER_ENV_FILE=$tmp/docker-controller-env
export FAKE_CONTROLLER_PROTOCOL_FILE=$tmp/docker-controller-protocol
export FAKE_DOCKER_PS_LOG=$tmp/docker-ps.log
export CI_FLEET_TESTING=1
export CI_FLEET_DOCKER_GID_OVERRIDE=998
export CI_FLEET_STARTUP_WAIT_SECONDS=0
export CI_FLEET_DRAIN_TIMEOUT_SECONDS=2
export COMPOSE_PROJECT_NAME=caller-controlled-project
export CI_FLEET_MAX_RUNNERS=999

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
expect_success() {
  local output
  output=$("$@" 2>&1) || fail "expected success: $*; output=$output"
  printf '%s\n' "$output"
}
expect_failure() {
  local expected=$1 output
  shift
  if output=$("$@" 2>&1); then fail "expected failure [$expected] at line ${BASH_LINENO[0]}: $*; output: $output"; fi
  grep -Fq -- "$expected" <<<"$output" || fail "missing failure [$expected]: $output"
}
expect_command_failure() {
  local output
  if output=$("$@" 2>&1); then fail "expected failure: $*"; fi
}
refresh_release_digest() {
  local release=$1
  python3 - "$release" <<'PY' >"$release/.ci-fleet-tree-sha256"
import hashlib
import os
import stat
import sys

root = os.path.abspath(sys.argv[1])
excluded = {".ci-fleet-engine-ref", ".ci-fleet-tree-sha256"}
digest = hashlib.sha256()


def add(kind, relative, mode, payload=b""):
    for value in (kind, relative.encode("utf-8", "surrogateescape"), f"{mode:o}".encode("ascii"), payload):
        digest.update(value)
        digest.update(b"\0")


def visit(directory):
    for entry in sorted(os.scandir(directory), key=lambda item: item.name):
        relative = os.path.relpath(entry.path, root)
        if relative in excluded:
            continue
        metadata = entry.stat(follow_symlinks=False)
        mode = stat.S_IMODE(metadata.st_mode)
        if stat.S_ISDIR(metadata.st_mode):
            add(b"directory", relative, mode)
            visit(entry.path)
        elif stat.S_ISREG(metadata.st_mode):
            with open(entry.path, "rb") as handle:
                add(b"file", relative, mode, hashlib.sha256(handle.read()).digest())
        elif stat.S_ISLNK(metadata.st_mode):
            add(b"symlink", relative, mode, os.readlink(entry.path).encode("utf-8", "surrogateescape"))
        else:
            raise SystemExit(1)


visit(root)
print(digest.hexdigest())
PY
}
wait_for_file() {
  local path=$1 label=$2 attempt
  for ((attempt = 0; attempt < 1200; attempt++)); do
    [[ ! -f "$path" ]] || return 0
    sleep 0.05
  done
  fail "$label"
}
descendant_pids() {
  local parent=$1 child
  [[ -r "/proc/$parent/task/$parent/children" ]] || return 0
  for child in $(<"/proc/$parent/task/$parent/children"); do
    printf '%s\n' "$child"
    descendant_pids "$child"
  done
}

engine_ref=$(git -C "$repo_root" rev-parse 'HEAD^{commit}')
controller_image_digest=$(printf '3%.0s' {1..64})
runner_image_digest=$(printf '4%.0s' {1..64})
export FAKE_ENGINE_REF=$engine_ref
runner_image="ci-fleet-runner:${engine_ref:0:12}"
export FAKE_RUNNER_IMAGE=$runner_image
export FAKE_CONTROLLER_IMAGE=ci-fleet-controller:${engine_ref:0:12}
export FAKE_RUNNER_IMAGE_STATE=$tmp/runner-image-present
export FAKE_CONTROLLER_IMAGE_STATE=$tmp/controller-image-present
export FAKE_RUNNER_IMAGE_ID_STATE=$tmp/runner-image-id
export FAKE_CONTROLLER_IMAGE_ID_STATE=$tmp/controller-image-id
export FAKE_AVAILABLE_IMAGE_IDS=$tmp/available-image-ids
export FAKE_CANDIDATE_RUNNER_IMAGE_ID=sha256:4444444444444444444444444444444444444444444444444444444444444444
export FAKE_CANDIDATE_CONTROLLER_IMAGE_ID=sha256:3333333333333333333333333333333333333333333333333333333333333333
export FAKE_PARTIAL_RUNNER_IMAGE_ID=sha256:3333333333333333333333333333333333333333333333333333333333333333
export FAKE_IMAGE_INSPECT_LOG=$tmp/image-inspects
for dockerfile in "$repo_root/controller/Dockerfile" "$repo_root/runner/Dockerfile"; do
  grep -Fq "LABEL org.opencontainers.image.revision=\"\${CI_FLEET_COMMIT}\"" "$dockerfile" || fail "managed image lacks engine provenance label: $dockerfile"
  grep -Fq 'io.randomdevelopment.ci-fleet.managed="true"' "$dockerfile" || fail "managed image lacks fleet ownership label: $dockerfile"
done
grep -Fq '    user: "0:0"' "$repo_root/deploy/compose.yaml" || fail 'controller cannot read the required root-owned mode-0600 GitHub App PEM'
grep -Fq 'export PYTHONDONTWRITEBYTECODE=1' "$repo_root/scripts/install-worker-controller.sh" || fail 'managed validation may write Python bytecode into the immutable manager release'
grep -Fq 'sys.dont_write_bytecode = True' "$repo_root/scripts/health.py" || fail 'manual capacity reports may write Python bytecode into the immutable runtime release'
grep -Fq '    command: ["--docker-socket-proxy"]' "$repo_root/deploy/compose.yaml" || fail 'controller Docker proxy dependency is missing'
grep -Fq '      DOCKER_HOST: unix:///run/ci-fleet/locks/docker.sock' "$repo_root/deploy/compose.yaml" || fail 'controller bypasses the coordinated Docker endpoint'
# shellcheck disable=SC2016 # Match the literal Compose interpolation.
grep -Fq '      - ${CI_FLEET_ROOT_PREFIX:-}/run/lock/ci-fleet:/run/ci-fleet/locks' "$repo_root/deploy/compose.yaml" || fail 'Docker maintenance gate is not shared with the host'
# shellcheck disable=SC2016 # Match the literal Compose interpolation.
grep -Fq '      CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR: ${CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR:-}' "$repo_root/deploy/compose.yaml" || fail 'controller does not receive the optional default bridge CIDR for health verification'
for entrypoint in install-worker-controller.sh remote-reconcile.sh healthcheck.sh cleanup.sh; do
  grep -Fq 'export PYTHONDONTWRITEBYTECODE=1' "$repo_root/scripts/$entrypoint" || fail "$entrypoint may write Python bytecode into the immutable manager release"
done
grep -Fq '    trap - ERR' "$repo_root/scripts/install-worker-controller.sh" || fail 'warning health subprocess inherits the transactional rollback trap'
grep -Fq "CI_FLEET_COMMIT: \${CI_FLEET_COMMIT:-unknown}" "$repo_root/deploy/compose.yaml" || fail 'runner build lacks engine provenance argument'
[[ $(grep -Fc "SOURCE_DATE_EPOCH: \${SOURCE_DATE_EPOCH:-1786752000}" "$repo_root/deploy/compose.yaml") -eq 2 ]] || fail 'managed builds do not pass the reproducible timestamp to BuildKit'
grep -Fq "touch -d \"@\${SOURCE_DATE_EPOCH}\" /out/ci-fleet-controller" "$repo_root/controller/Dockerfile" || fail 'controller binary timestamp is not normalized'
grep -Fq 'RUN --mount=type=bind,from=build,source=/out,target=/out' "$repo_root/controller/Dockerfile" || fail 'controller binary is not installed in the normalized runtime layer'
[[ $(grep -Fhc '# syntax=docker/dockerfile:1.29.0@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183' "$repo_root/controller/Dockerfile" "$repo_root/runner/Dockerfile" | grep -Fc 1) -eq 2 ]] || fail 'Dockerfile frontend is not digest-pinned'
grep -Fq 'Acquire::Check-Valid-Until "false";' "$repo_root/runner/Dockerfile" || fail 'runner snapshot validity override is not persistent'
grep -Fq 'useradd --create-home --no-log-init' "$repo_root/runner/Dockerfile" || fail 'runner account initialization writes time-dependent login logs'
grep -Fq "chage -d \"\$((SOURCE_DATE_EPOCH / 86400))\" runner" "$repo_root/runner/Dockerfile" || fail 'runner shadow date is not deterministic'
[[ $(grep -Fc "find /etc /home /run /usr /var -xdev ! -path /etc/hostname ! -path /etc/hosts ! -path /etc/resolv.conf -newermt \"@\${SOURCE_DATE_EPOCH}\"" "$repo_root/runner/Dockerfile") -eq 3 ]] || fail 'runner filesystem timestamps are not normalized after every mutating step'
[[ $(grep -Fc '/var/cache/ldconfig/aux-cache' "$repo_root/runner/Dockerfile") -eq 2 ]] || fail 'runner build preserves nondeterministic ldconfig cache content'
config_repo=$tmp/config-repo
git init -q "$config_repo"
git -C "$config_repo" config user.name fixture
git -C "$config_repo" config user.email fixture@example.invalid

write_config() {
  local state=$1 maximum=$2 budget=$3
  local desired_engine=${4:-$engine_ref} reporting=${5:-false} network_policy=${6:-present} images=${7:-present} pool_size=${8:-}
  python3 - "$repo_root/templates/config-repository/fleet.json" "$config_repo/fleet.json" "$config_repo/engine-rollout-evidence.json" "$desired_engine" "$state" "$maximum" "$budget" "$reporting" "$network_policy" "$images" "$pool_size" <<'PY'
import json
import sys
source, target, evidence_target, engine_ref, state, maximum, budget, reporting, network_policy, images, pool_size = sys.argv[1:]
value = json.load(open(source, encoding="utf-8"))
value["organization"]["slug"] = "fixture-org"
value["runner_pools"]["trusted-ci"]["allowed_repositories"] = ["fixture-org/example-app"]
value["projects"]["example-app"]["repository"] = "fixture-org/example-app"
value["managed_images"] = {engine_ref: {"amd64": {"controller": "sha256:" + "3" * 64, "runner": "sha256:" + "4" * 64}}}
if images == "omit":
    value.pop("managed_images", None)
controller = value["controllers"]["example-ci-01"]
controller["docker_network_policy"]["default_address_pools"][0]["base"] = "10.64.0.0/24"
if pool_size:
    controller["docker_network_policy"]["default_address_pools"][0]["size"] = int(pool_size)
controller["engine_ref"] = engine_ref
controller["state"] = state
controller["max_runners"] = int(maximum)
if network_policy == "omit":
    controller.pop("docker_network_policy")
if reporting == "omit":
    controller.pop("status_reporting", None)
else:
    controller["status_reporting"] = {
        "enabled": reporting == "true",
        "config_file": "/etc/ci-fleet/monitoring.env",
    }
value["runner_pools"]["trusted-ci"]["capacity_budget"] = int(budget)
from pathlib import Path
import subprocess
prior_path = Path(target)
prior = json.loads(prior_path.read_text()) if prior_path.exists() else None
proof = {"engine_ref": engine_ref, "status_reporting_config": True,
         "required_status_reporting": True, "docker_network_policy_config": network_policy != "omit"}
if (prior and "managed_images" in prior
        and prior["controllers"]["example-ci-01"]["engine_ref"] == engine_ref
        and "docker_network_policy" not in prior["controllers"]["example-ci-01"]
        and network_policy != "omit"):
    # These callers model the same already-verified runtime before adding policy.
    evidence_path = Path(evidence_target)
    evidence = json.loads(evidence_path.read_text())
    incumbent = evidence["status_reporting_engine_capabilities"].get("example-ci-01", {})
    if incumbent.get("engine_ref") == engine_ref and incumbent != proof:
        evidence["status_reporting_engine_capabilities"]["example-ci-01"] = proof
        evidence_path.write_text(json.dumps(evidence, indent=2) + "\n")
        subprocess.run(["git", "-C", str(prior_path.parent), "add", str(evidence_path)], check=True)
        subprocess.run(["git", "-C", str(prior_path.parent), "commit", "-qm", "fixture verified runtime capabilities", "--", str(evidence_path)], check=True)
pending_path = prior_path.parent / "next-engine-rollout-evidence.json"
if prior and "managed_images" in prior and prior["controllers"]["example-ci-01"]["engine_ref"] == engine_ref and pending_path.exists():
    pending_record = json.loads(pending_path.read_text())["status_reporting_engine_capabilities"].get("example-ci-01")
    if pending_record == proof:
        pending_path.unlink()
        subprocess.run(["git", "-C", str(prior_path.parent), "add", str(pending_path)], check=True)
if prior and prior["controllers"]["example-ci-01"]["engine_ref"] != engine_ref:
    pending = prior_path.parent / "next-engine-rollout-evidence.json"
    existing = json.loads(pending.read_text())["status_reporting_engine_capabilities"].get("example-ci-01") if pending.exists() else None
    if existing != proof:
        pending.write_text(json.dumps({"schema_version": 1, "status_reporting_engine_capabilities": {"example-ci-01": proof}}))
        subprocess.run(["git", "-C", str(prior_path.parent), "add", str(pending)], check=True)
        subprocess.run(["git", "-C", str(prior_path.parent), "commit", "-qm", "fixture pending engine"], check=True)
    pending.unlink()
    subprocess.run(["git", "-C", str(prior_path.parent), "add", str(pending)], check=True)
with open(target, "w", encoding="utf-8") as handle:
    json.dump(value, handle, indent=2)
    handle.write("\n")
with open(evidence_target, "w", encoding="utf-8") as handle:
    json.dump({
        "schema_version": 1,
        "status_reporting_engine_capabilities": {
            "example-ci-01": proof,
        },
    }, handle, indent=2)
    handle.write("\n")
PY
  git -C "$config_repo" add fleet.json engine-rollout-evidence.json
  git -C "$config_repo" commit -q -m "fixture $state $maximum"
  git -C "$config_repo" rev-parse HEAD
}

root=$tmp/host
export CI_FLEET_ROOT_PREFIX=$root
export CI_FLEET_DOCKER_ROOT=$root/var/lib/docker
mkdir -p "$root/etc/ci-fleet/secrets" "$root/etc/ssl/certs" "$root/etc/docker" "$root/var/run" "$root/proc/sys/kernel/random" "$CI_FLEET_DOCKER_ROOT"
printf '11111111-1111-4111-8111-111111111111\n' >"$root/proc/sys/kernel/random/boot_id"
printf 'ID=debian\nVERSION_ID="12"\n' >"$root/etc/os-release"
printf 'fixture CA bundle\n' >"$root/etc/ssl/certs/ca-certificates.crt"
: >"$root/var/run/docker.sock"
pem=$root/etc/ci-fleet/secrets/github-app.pem
printf 'fixture only\n' >"$pem"
chmod 600 "$pem"
host_config=$root/etc/ci-fleet/host.env
printf '%s\n' \
  'CI_FLEET_GITHUB_APP_CLIENT_ID=Iv1.EXAMPLE' \
  'CI_FLEET_GITHUB_APP_INSTALLATION_ID=123456' \
  "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE=$pem" \
  'CI_FLEET_RUNNER_TTL=6h' >"$host_config"
chmod 600 "$host_config"

ref_one=$(write_config active 1 1)
printf 'fixture only\n' >"$config_repo/.env"
git -C "$config_repo" add -f .env
git -C "$config_repo" commit -q -m 'forbidden config path fixture'
forbidden_ref=$(git -C "$config_repo" rev-parse HEAD)
git -C "$config_repo" reset -q --hard "$ref_one"
printf 'ghp_%020d\n' 0 >"$config_repo/README.md"
git -C "$config_repo" add README.md
git -C "$config_repo" commit -q -m 'forbidden config content fixture'
secret_ref=$(git -C "$config_repo" rev-parse HEAD)
git -C "$config_repo" reset -q --hard "$ref_one"
installer=$repo_root/scripts/install-worker-controller.sh
base_args=(--config-repo "$config_repo" --controller example-ci-01)
export FAKE_BUILDX_VERSION=v0.0.0
expect_failure "reviewed Docker Buildx $FAKE_DEFAULT_BUILDX_VERSION is required" "$repo_root/scripts/build-managed-images.sh" "$repo_root" "$tmp/unused-build.env"
unset FAKE_BUILDX_VERSION

expect_failure 'alternate Docker endpoints are not supported' env DOCKER_HOST=tcp://example.invalid:2376 "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_failure 'alternate Docker contexts are not supported' env DOCKER_CONTEXT=remote "$installer" --check "${base_args[@]}" --ref "$ref_one"
printf 'ID=example\nVERSION_ID="1"\n' >"$root/etc/os-release"
expect_failure 'supported Linux is Debian 12 or newer' "$installer" --check "${base_args[@]}" --ref "$ref_one"
printf 'ID=debian\nVERSION_ID="12"\n' >"$root/etc/os-release"
export FAKE_DISK_USED_PERCENT=80
disk_rejection_result=$tmp/disk-rejection-result.json
expect_failure 'Docker filesystem must remain below 80% utilization' env CI_FLEET_TRANSACTION_RESULT_FD=7 "$installer" --check "${base_args[@]}" --ref "$ref_one" 7>"$disk_rejection_result"
python3 - "$disk_rejection_result" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8")) == {
    "schema_version": 1, "outcome": "rejected", "phase": "pre_transaction",
    "reason": "docker_disk_capacity",
}
PY
unset FAKE_DISK_USED_PERCENT

# Adoption may extract host.env before discovering an unusable credential path.
early_adopt_result=$tmp/early-adopt-result.json
early_adopt_rendered=$root/etc/ci-fleet/ci-fleet.env
early_adopt_etc_mode=$(stat -c %a "$root/etc/ci-fleet")
mv "$host_config" "$tmp/early-adopt-host.env"
printf '%s\n' \
  'CI_FLEET_GITHUB_APP_CLIENT_ID=Iv1.EXAMPLE' \
  'CI_FLEET_GITHUB_APP_INSTALLATION_ID=123456' \
  "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE=$tmp/missing-adoption-key.pem" >"$early_adopt_rendered"
chmod 600 "$early_adopt_rendered"
expect_failure 'GitHub App PEM file is missing' env CI_FLEET_TRANSACTION_RESULT_FD=7 "$installer" --adopt "${base_args[@]}" --ref "$ref_one" 7>"$early_adopt_result"
[[ -s "$host_config" ]] || fail 'adoption regression did not extract host.env'
[[ ! -s "$early_adopt_result" ]] || fail 'adoption emitted early rejection after writing host.env'
mv "$tmp/early-adopt-host.env" "$host_config"
rm -- "$early_adopt_rendered"
chmod "$early_adopt_etc_mode" "$root/etc/ci-fleet"

# The installed maintenance scripts must pin the local Docker daemon themselves,
# not just inherit it from the installer.
export FAKE_REQUIRE_LOCAL_DOCKER_ENDPOINT=1
expect_success "$repo_root/scripts/cleanup.sh" --apply
unset FAKE_REQUIRE_LOCAL_DOCKER_ENDPOINT

# Remote reconciliation enables the ci-fleet-reconcile timer during install,
# and reconciliation signs the GitHub App JWT with openssl. Require openssl
# before install/check so the enabled timer cannot fail at runtime.
expect_failure 'openssl is required' env PATH="$NO_SSL_PATH" "$installer" --check "${base_args[@]}" --ref "$ref_one"

staged_checkpoint="$root/var/lib/ci-fleet/checkpoints/.checkpoint.staging.interrupted"
mkdir -p "$staged_checkpoint"
: >"$staged_checkpoint/.complete"
mv "$root/etc/os-release" "$root/etc/os-release.missing"
expect_failure 'no controller checkpoint is available' "$installer" --rollback
mv "$root/etc/os-release.missing" "$root/etc/os-release"
rm -rf "$staged_checkpoint"
expect_failure 'secret-bearing files are forbidden' "$installer" --check "${base_args[@]}" --ref "$forbidden_ref"
expect_failure 'possible committed secret detected' "$installer" --check "${base_args[@]}" --ref "$secret_ref"
export FAKE_WRONG_HOST_CONFIG_OWNER=$host_config
expect_failure 'host configuration must be owned by root' "$installer" --install "${base_args[@]}" --ref "$ref_one"
unset FAKE_WRONG_HOST_CONFIG_OWNER
expect_failure 'managed installs require the default' "$installer" --check "${base_args[@]}" --ref "$ref_one" --host-config "$tmp/custom-host.env"

# A controller must never install onto a deployer host.
mkdir -p "$root/etc/systemd/system" "$root/var/lib/ci-fleet-deployer"
printf '[Unit]\n' >"$root/etc/systemd/system/ci-fleet-deployer.service"
expect_failure 'deployer host state is present' "$installer" --install "${base_args[@]}" --ref "$ref_one"
rm "$root/etc/systemd/system/ci-fleet-deployer.service"
cp "$host_config" "$root/etc/ci-fleet/ci-fleet.env"
mv "$host_config" "$tmp/adopt-role-host.env.saved"
expect_failure 'deployer host state is present' "$installer" --adopt "${base_args[@]}" --ref "$ref_one"
[[ ! -e "$host_config" ]] || fail 'rejected adopt materialized controller credential state'
rm "$root/etc/ci-fleet/ci-fleet.env"
mv "$tmp/adopt-role-host.env.saved" "$host_config"
rmdir "$root/var/lib/ci-fleet-deployer"
for marker in /opt/ci-fleet-deployer /var/lib/ci-fleet-deployer /etc/ci-fleet-deployer /var/lib/ci-fleet-deployer-container-credentials; do
  mkdir -p "$(dirname "$root$marker")"
  ln -s /missing "$root$marker"
  expect_failure 'deployer host state is present' "$installer" --install "${base_args[@]}" --ref "$ref_one"
  rm "$root$marker"
done

for marker in /opt/ci-fleet-tester /var/lib/ci-fleet-tester /etc/ci-fleet-tester /etc/systemd/system/ci-fleet-tester-cleanup.timer \
  /opt/ci-fleet-tester/current /opt/ci-fleet-tester/tester-runtime; do
  mkdir -p "$(dirname "$root$marker")"
  ln -s /missing "$root$marker"
  expect_failure 'tester host state is present' "$installer" --install "${base_args[@]}" --ref "$ref_one"
  rm "$root$marker"
  [[ $marker != /opt/ci-fleet-tester/* ]] || rmdir "$(dirname "$root$marker")"
done

for inventory_kind in list-unit-files list-units; do
  for role in tester deployer; do
    expect_failure "$role host state is present" env FAKE_ISOLATED_UNIT=ci-fleet-$role-health.service FAKE_ISOLATED_UNIT_KIND=$inventory_kind "$installer" --install "${base_args[@]}" --ref "$ref_one"
  done
done
for inventory in FAKE_SYSTEMD_UNIT_FILES FAKE_SYSTEMD_LOADED_UNITS; do
  for role_unit in ci-fleet-deployer.service ci-fleet-deployer-health.timer ci-fleet-deployer-adapter-transient.service; do
    export "$inventory=$role_unit loaded"
    expect_failure 'deployer host state is present' "$installer" --install "${base_args[@]}" --ref "$ref_one"
  done
  unset "$inventory"
done
FAKE_SYSTEMD_UNIT_FILES_EXIT=1 expect_failure 'isolated-role systemd unit inventory could not be inspected' "$installer" --install "${base_args[@]}" --ref "$ref_one"
FAKE_SYSTEMD_LOADED_UNITS_EXIT=1 expect_failure 'isolated-role systemd unit inventory could not be inspected' "$installer" --install "${base_args[@]}" --ref "$ref_one"
[[ ! -L "$root/opt/ci-fleet/current" ]] || fail 'mixed-role inventory admission published a controller'

# A rejected review must stop every direct candidate path before installation.
export FAKE_REAL_OPENSSL FAKE_REAL_CURL
FAKE_REAL_OPENSSL=$(command -v openssl)
FAKE_REAL_CURL=$(command -v curl)
cat >"$fake_bin/openssl" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${FAKE_APPROVAL_LOG:-} && ${1:-} == dgst ]]; then cat >/dev/null; printf 'fixture-signature'; exit 0; fi
exec "$FAKE_REAL_OPENSSL" "$@"
EOF
cat >"$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${FAKE_APPROVAL_LOG:-} ]]; then printf '{"token":"fixture-authentication"}'; exit 0; fi
exec "$FAKE_REAL_CURL" "$@"
EOF
chmod 0700 "$fake_bin/openssl" "$fake_bin/curl"
printf '{}\n' >"$root/etc/ci-fleet/config-review-policy.json"
printf '1\n' >"$root/etc/ci-fleet/config-review-required"
chmod 0600 "$root/etc/ci-fleet/config-review-policy.json" "$root/etc/ci-fleet/config-review-required"
export FAKE_APPROVAL_LOG=$tmp/approval-call
for approval_mode in check install adopt upgrade; do
  expect_failure 'configuration approval rejected' "$installer" "--$approval_mode" "${base_args[@]}" \
    --config-identity example-org/private-config --ref "$ref_one"
  grep -Fxq "$ref_one" "$FAKE_APPROVAL_LOG" || fail 'approval verifier did not receive the immutable config SHA'
  grep -Fxq example-org/private-config "$FAKE_APPROVAL_LOG" || fail 'approval verifier did not receive the config identity'
  [[ ! -e "$root/etc/ci-fleet/ci-fleet.env" && ! -e "$root/var/lib/ci-fleet/install-state.json" ]] || fail 'rejected approval mutated installed state'
done
rm "$root/etc/ci-fleet/config-review-policy.json"
expect_failure 'configuration approval rejected' "$installer" --upgrade "${base_args[@]}" --config-identity example-org/private-config --ref "$ref_one"
rm "$root/etc/ci-fleet/config-review-required"
unset FAKE_APPROVAL_LOG
rm "$fake_bin/openssl" "$fake_bin/curl"

# Install with the exact manager from #113, then stage the reviewed replacement.
test_legacy_manager_transition() {
  local legacy_ref=791a15b8c474c6f1053237ff0b86b6b37cf0ac92
  local legacy=$tmp/legacy-transition
  local legacy_config legacy_image stage_ref staged checked candidate_ref failure result status upgraded
  local -a legacy_args candidate injection
  mkdir -p "$legacy/prior-images"
  git -C "$repo_root" worktree add -qd "$legacy/source" "$legacy_ref"
  local -x CI_FLEET_ROOT_PREFIX=$legacy/host CI_FLEET_DOCKER_ROOT=$legacy/host/var/lib/docker
  cp -a "$root" "$CI_FLEET_ROOT_PREFIX"
  sed -i "s|$root/|$CI_FLEET_ROOT_PREFIX/|" "$CI_FLEET_ROOT_PREFIX/etc/ci-fleet/host.env"
  local config_repo=$legacy/config
  git init -q "$config_repo"
  git -C "$config_repo" config user.name fixture
  git -C "$config_repo" config user.email fixture@example.invalid
  legacy_args=(--config-repo "$config_repo" --controller example-ci-01)
  local installed=$CI_FLEET_ROOT_PREFIX/opt/ci-fleet
  local state=$CI_FLEET_ROOT_PREFIX/var/lib/ci-fleet/install-state.json
  local health=$CI_FLEET_ROOT_PREFIX/var/lib/ci-fleet/health/latest.json
  local -x FAKE_DOCKER_STATE=$legacy/running FAKE_PAUSED_STATE=$legacy/paused
  local -x FAKE_CONTROLLER_STATUS_FILE=$legacy/status FAKE_CONTROLLER_ENV_FILE=$legacy/controller-env
  local -x FAKE_CONTROLLER_PROVENANCE_FILE=$legacy/provenance FAKE_CONTROLLER_PROTOCOL_FILE=$legacy/protocol
  local -x FAKE_CONTROLLER_IMAGE_ID_FILE=$legacy/live-image FAKE_AVAILABLE_IMAGE_IDS=$legacy/image-ids
  local -x FAKE_PROXY_STATE=$legacy/proxy FAKE_COMPOSE_LOG=$legacy/compose
  local -x FAKE_PRIOR_IMAGE_STATES=$legacy/prior-images
  local -x FAKE_PRIOR_RUNNER_IMAGE=ci-fleet-runner:${legacy_ref:0:12}
  local -x FAKE_PRIOR_CONTROLLER_IMAGE=ci-fleet-controller:${legacy_ref:0:12}
  legacy_config=$(write_config active 1 1 "$legacy_ref" omit omit omit)
  legacy_image=sha256:$(printf '7%.0s' {1..64})
  expect_success env FAKE_ENGINE_REF="$legacy_ref" FAKE_RUNNER_IMAGE="$FAKE_PRIOR_RUNNER_IMAGE" \
    FAKE_CONTROLLER_IMAGE="$FAKE_PRIOR_CONTROLLER_IMAGE" \
    FAKE_RUNNER_IMAGE_STATE="$FAKE_PRIOR_IMAGE_STATES/runner-state" \
    FAKE_CONTROLLER_IMAGE_STATE="$FAKE_PRIOR_IMAGE_STATES/controller-state" \
    FAKE_RUNNER_IMAGE_ID_STATE="$FAKE_PRIOR_IMAGE_STATES/runner-id" \
    FAKE_CONTROLLER_IMAGE_ID_STATE="$FAKE_PRIOR_IMAGE_STATES/controller-id" \
    FAKE_CANDIDATE_RUNNER_IMAGE_ID="sha256:$(printf '8%.0s' {1..64})" \
    FAKE_CANDIDATE_CONTROLLER_IMAGE_ID="$legacy_image" \
    "$legacy/source/scripts/install-worker-controller.sh" --install "${legacy_args[@]}" --ref "$legacy_config" >/dev/null
  cmp "$legacy/source/scripts/install-worker-controller.sh" "$installed/manager/current/scripts/install-worker-controller.sh"
  grep -Eq '^up\|.* up -d --no-deps controller$' "$FAKE_COMPOSE_LOG" || fail 'historical manager did not execute its original activation'
  [[ ! -e "$FAKE_PROXY_STATE" && $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == "$legacy_image" ]] || fail 'pre-proxy installation did not start the historical image without a proxy'
  cp "$state" "$legacy/install-state.json"

  # Retain incumbent capability evidence while introducing the new manager and images.
  python3 - "$config_repo" "$engine_ref" <<'PY'
import json
from pathlib import Path
import sys

root, engine = Path(sys.argv[1]), sys.argv[2]
evidence = json.loads((root / "engine-rollout-evidence.json").read_text())
evidence["status_reporting_engine_capabilities"]["example-ci-01"]["engine_ref"] = engine
(root / "next-engine-rollout-evidence.json").write_text(json.dumps(evidence))
PY
  git -C "$config_repo" add next-engine-rollout-evidence.json
  git -C "$config_repo" commit -qm 'fixture review pending engine'
  python3 - "$config_repo/fleet.json" "$engine_ref" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
fleet = json.loads(path.read_text())
fleet["controllers"]["example-ci-01"]["engine_ref"] = sys.argv[2]
path.write_text(json.dumps(fleet))
PY
  git -C "$config_repo" commit -qam 'fixture select reviewed manager'
  stage_ref=$(git -C "$config_repo" rev-parse HEAD)
  : >"$FAKE_COMPOSE_LOG"
  staged=$(expect_success "$installer" --upgrade "${legacy_args[@]}" --ref "$stage_ref")
  grep -Fq 'MANAGER_STAGED' <<<"$staged" || fail 'reviewed installer did not stage the dependency-aware manager'
  checked=$(expect_success "$installer" --check "${legacy_args[@]}" --ref "$stage_ref")
  grep -Fq 'CHECK_STAGED' <<<"$checked" || fail 'reviewed installer did not verify manager staging'
  [[ $(readlink "$installed/current") == "$installed/releases/$legacy_ref" && $(readlink "$installed/manager/current") == "$installed/manager/releases/$engine_ref" ]] || fail 'manager staging did not preserve the legacy runtime'
  ! grep -Eq '^(up|pause|stop)\|' "$FAKE_COMPOSE_LOG" || fail 'manager staging touched the legacy runtime'
  cmp "$legacy/install-state.json" "$state"
  python3 - "$config_repo/fleet.json" "$engine_ref" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
fleet = json.loads(path.read_text())
fleet["managed_images"] = {sys.argv[2]: {"amd64": {"controller": "sha256:" + "3" * 64, "runner": "sha256:" + "4" * 64}}}
path.write_text(json.dumps(fleet))
PY
  git -C "$config_repo" commit -qam 'fixture review image values'
  candidate_ref=$(git -C "$config_repo" rev-parse HEAD)
  # Use the staged installer exactly as reconciliation would, while Docker and
  # systemd are simulated and the historical and candidate releases are real.
  candidate=("$installed/manager/current/scripts/install-worker-controller.sh" --upgrade "${legacy_args[@]}" --ref "$candidate_ref")
  local -x FAKE_RUNNER_IMAGE_STATE=$legacy/runner-state FAKE_CONTROLLER_IMAGE_STATE=$legacy/controller-state
  local -x FAKE_RUNNER_IMAGE_ID_STATE=$legacy/runner-id FAKE_CONTROLLER_IMAGE_ID_STATE=$legacy/controller-id
  for failure in proxy-start controller-restart; do
    : >"$FAKE_COMPOSE_LOG"
    result=$legacy/$failure.json
    status=0
    if [[ "$failure" == proxy-start ]]; then
      injection=(FAKE_FAIL_PROXY_START=1)
    else
      injection=(FAKE_DOCKER_PROXY_UNAVAILABLE=1 "FAKE_RESTART_DURING_PAUSE=$installed/releases/$engine_ref/deploy/compose.yaml" "FAKE_RUNNER_ON_RESTART=$legacy/rollback-runner" "FAKE_RUNNER_STATE_ONCE=$legacy/rollback-runner")
    fi
    env "${injection[@]}" CI_FLEET_TRANSACTION_RESULT_FD=7 "${candidate[@]}" 7>"$result" >"$legacy/$failure.log" 2>&1 || status=$?
    [[ "$status" == 20 && $(<"$result") == '{"schema_version":1,"outcome":"rollback_verified"}' ]] \
      || fail "$failure did not verify rollback: $(<"$legacy/$failure.log")"
    cmp "$legacy/install-state.json" "$state"
    [[ $(readlink "$installed/current") == "$installed/releases/$legacy_ref" && $(readlink "$installed/manager/current") == "$installed/manager/releases/$engine_ref" ]] \
      || fail "$failure changed the restored runtime or manager pointer"
    [[ -f "$FAKE_DOCKER_STATE" && ! -e "$FAKE_CONTROLLER_STATUS_FILE" && ! -e "$FAKE_PROXY_STATE" && $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == "$legacy_image" && $(<"$FAKE_CONTROLLER_PROVENANCE_FILE") == "$legacy_ref" ]] \
      || fail "$failure did not restore the pre-proxy runtime image and services"
    jq -e '.exit_code < 2' "$health" >/dev/null || fail "$failure did not restore a passing health report"
    if [[ "$failure" == proxy-start ]]; then
      ! grep -Fxq "started|$FAKE_CANDIDATE_CONTROLLER_IMAGE_ID" "$FAKE_COMPOSE_LOG" || fail 'controller started despite an unhealthy proxy'
    fi
  done
  grep -Fq 'dependency docker-socket-proxy failed to start' "$legacy/proxy-start.log" || fail 'proxy failure did not reach dependency startup'
  grep -Fq 'container is restarting' "$legacy/controller-restart.log" || fail 'candidate failure did not reach the pause race'
  [[ $(grep -c '^killed|' "$FAKE_COMPOSE_LOG") == 2 ]] || fail 'rollback did not retry the fence for the restarting controller'
  grep -Fxq 'runner-draining' "$FAKE_COMPOSE_LOG" || fail 'rollback skipped the active candidate runner'
  ! grep -Fxq 'runner-cancelled' "$FAKE_COMPOSE_LOG" || fail 'rollback cancelled a candidate runner'
  local -x FAKE_RUNNER_STATE_ONCE=$legacy/active-runner
  : >"$FAKE_RUNNER_STATE_ONCE"
  upgraded=$(expect_success "${candidate[@]}")
  grep -Fq 'DRAIN_OK managed_runners=0' <<<"$upgraded" || fail 'transition did not drain the incumbent'
  [[ ! -e "$FAKE_RUNNER_STATE_ONCE" ]] || fail 'transition left an active legacy runner'
  checked=$(expect_success "$installed/manager/current/scripts/install-worker-controller.sh" --check "${legacy_args[@]}" --ref "$candidate_ref")
  grep -Fq 'CHECK_OK' <<<"$checked" || fail 'candidate runtime did not pass its installed check'
  [[ $(<"$FAKE_PROXY_STATE") == healthy && $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == "$FAKE_CANDIDATE_CONTROLLER_IMAGE_ID" && $(<"$FAKE_CONTROLLER_PROVENANCE_FILE") == "$engine_ref" ]] \
    || fail 'candidate runtime did not start with a ready proxy and the reviewed image'
  jq -e --arg commit "$candidate_ref" --arg engine "$engine_ref" '.config_ref == $commit and .engine_ref == $engine' "$state" >/dev/null
  jq -e '.exit_code < 2 and any(.checks[]; .id == "docker_socket_proxy" and .status == "ok")' "$health" >/dev/null
  printf 'LEGACY_MANAGER_TRANSITION_OK\n'
}
test_legacy_manager_transition

export FAKE_PROXY_STATE=$tmp/fresh-socket-proxy
export FAKE_DOCKER_PROXY_UNAVAILABLE=1
export FAKE_COMPOSE_LOG=$tmp/fresh-health-rollback.log
fresh_health_output=$tmp/fresh-health-failure.out
if "$installer" --install "${base_args[@]}" --ref "$ref_one" >"$fresh_health_output" 2>&1; then
  fail 'fresh installation with an unhealthy proxy unexpectedly succeeded'
fi
unset FAKE_DOCKER_PROXY_UNAVAILABLE
grep -Fq 'ROLLBACK_RESTORED' "$fresh_health_output" || fail "fresh health failure did not recover: $(<"$fresh_health_output")"
grep -Eq '^down\|.*--project-name ci-fleet .*down --remove-orphans' "$FAKE_COMPOSE_LOG" || fail 'fresh rollback did not tear down the scoped Compose project'
[[ ! -e "$FAKE_PROXY_STATE" && ! -e "$FAKE_DOCKER_STATE" && ! -e "$root/etc/ci-fleet/ci-fleet.env" && ! -e "$root/var/lib/ci-fleet/install-state.json" ]] || fail 'fresh rollback retained candidate services or installed state'
unset FAKE_PROXY_STATE FAKE_COMPOSE_LOG

export FAKE_FAIL_RUNNER_TAG_ONCE=$tmp/fail-fresh-publication-once
: >"$FAKE_FAIL_RUNNER_TAG_ONCE"
fresh_publication_output=$tmp/fresh-publication-failure.out
if "$installer" --install "${base_args[@]}" --ref "$ref_one" >"$fresh_publication_output" 2>&1; then
  fail 'fresh partial canonical publication unexpectedly succeeded'
fi
unset FAKE_FAIL_RUNNER_TAG_ONCE
grep -Fq 'ROLLBACK_RESTORED' "$fresh_publication_output" || fail "fresh publication failure did not verify recovery: $(<"$fresh_publication_output")"
[[ ! -e "$FAKE_RUNNER_IMAGE_ID_STATE" && ! -e "$FAKE_CONTROLLER_IMAGE_ID_STATE" && ! -e "$FAKE_DOCKER_STATE" ]] || fail 'fresh publication failure retained canonical tags or controller activation'
[[ ! -e "$root/etc/ci-fleet/ci-fleet.env" && ! -e "$root/var/lib/ci-fleet/install-state.json" ]] || fail 'fresh publication failure retained installation state'
export FAKE_WRONG_SOURCE_INSTALLER_OWNER=$installer
first=$(expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one")
unset FAKE_WRONG_SOURCE_INSTALLER_OWNER
fresh_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); print $2; exit}' <<<"$first")
expect_success env DOCKER_CONTEXT=default "$installer" --check "${base_args[@]}" --ref "$ref_one"
grep -Fq 'CONVERGED mode=install' <<<"$first" || fail 'fresh install did not converge'
grep -Fq 'NETWORK_POLICY_APPLIED' <<<"$first" || fail 'fresh install did not apply the advertised Docker network policy through the staged callback'
[[ -L "$root/opt/ci-fleet/current" && -f "$root/var/lib/ci-fleet/install-state.json" ]] || fail 'fresh install state is incomplete'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$root/opt/ci-fleet/manager/releases/$engine_ref" ]] || fail 'installer manager did not activate the desired engine release'
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'active controller was not started'

expect_success env FAKE_ISOLATED_INVENTORY_EMPTY=1 "$installer" --check "${base_args[@]}" --ref "$ref_one" >/dev/null
for inventory_kind in list-unit-files list-units; do
  for role in tester deployer; do
    expect_failure "$role host state is present" env FAKE_ISOLATED_UNIT=ci-fleet-$role-health.service FAKE_ISOLATED_UNIT_KIND=$inventory_kind "$installer" --check "${base_args[@]}" --ref "$ref_one"
  done
done
for inventory_error in 1 7; do
  expect_failure 'isolated-role systemd unit inventory could not be inspected' env FAKE_ISOLATED_INVENTORY_ERROR=$inventory_error "$installer" --check "${base_args[@]}" --ref "$ref_one"
done
for marker in /opt/ci-fleet-deployer /var/lib/ci-fleet-deployer-container-credentials; do
  mkdir -p "$root$marker"
  expect_failure 'deployer host state is present' "$installer" --check "${base_args[@]}" --ref "$ref_one"
  rmdir "$root$marker"
  ln -s /missing "$root$marker"
  expect_failure 'deployer host state is present' "$installer" --check "${base_args[@]}" --ref "$ref_one"
  rm "$root$marker"
done
# Read-only checks must reject isolated-role drift on a converged controller.
for role in deployer tester; do
  for marker in /var/lib/ci-fleet-$role /etc/ci-fleet-$role; do
    mkdir -p "$root$marker"
    expect_failure "$role host state is present" "$installer" --check "${base_args[@]}" --ref "$ref_one"
    rmdir "$root$marker"
    ln -s /missing "$root$marker"
    expect_failure "$role host state is present" "$installer" --check "${base_args[@]}" --ref "$ref_one"
    rm "$root$marker"
  done
  printf '[Unit]\n' >"$root/etc/systemd/system/ci-fleet-$role-cleanup.timer"
  expect_failure "$role host state is present" "$installer" --check "${base_args[@]}" --ref "$ref_one"
  rm "$root/etc/systemd/system/ci-fleet-$role-cleanup.timer"
done
for marker in /opt/ci-fleet-tester /opt/ci-fleet-tester/current /opt/ci-fleet-tester/tester-runtime; do
  mkdir -p "$(dirname "$root$marker")"
  : >"$root$marker"
  expect_failure 'tester host state is present' "$installer" --check "${base_args[@]}" --ref "$ref_one"
  rm "$root$marker"
  ln -s /missing "$root$marker"
  expect_failure 'tester host state is present' "$installer" --check "${base_args[@]}" --ref "$ref_one"
  rm "$root$marker"
  [[ $marker != /opt/ci-fleet-tester/* ]] || rmdir "$(dirname "$root$marker")"
done
for inventory in FAKE_SYSTEMD_UNIT_FILES FAKE_SYSTEMD_LOADED_UNITS; do
  export "$inventory=ci-fleet-deployer.service loaded"
  for mode in --check --upgrade --rollback; do expect_failure 'deployer host state is present' "$installer" "$mode" "${base_args[@]}" --ref "$ref_one"; done
  unset "$inventory"
done
expect_success "$installer" --check "${base_args[@]}" --ref "$ref_one" >/dev/null

[[ $(<"$FAKE_CONTROLLER_PROTOCOL_FILE") == v2 ]] || fail 'current controller did not retain its cleanup protocol label'
publication_old_tag=sha256:6666666666666666666666666666666666666666666666666666666666666666
printf '%s\n' "$publication_old_tag" >>"$FAKE_AVAILABLE_IMAGE_IDS"
printf '%s\n' "$publication_old_tag" >"$FAKE_CONTROLLER_IMAGE_ID_STATE"
export FAKE_FAIL_RUNNER_TAG_ONCE=$tmp/fail-runner-publication-once
: >"$FAKE_FAIL_RUNNER_TAG_ONCE"
publication_output=$tmp/publication-failure.out
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_one" >"$publication_output" 2>&1; then
  fail 'partial canonical publication unexpectedly succeeded'
fi
unset FAKE_FAIL_RUNNER_TAG_ONCE
grep -Fq 'ROLLBACK_RESTORED' "$publication_output" || fail "publication failure did not restore its checkpoint: $(<"$publication_output")"
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_STATE") == "$publication_old_tag" ]] || fail 'publication failure did not restore the incumbent controller tag'
[[ $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == "sha256:$runner_image_digest" && -f "$FAKE_DOCKER_STATE" ]] || fail 'publication failure changed the runner tag or left the controller offline'
export FAKE_COMPOSE_LOG=$tmp/retained-object-convergence.log
FAKE_BUILDX_UNAVAILABLE=1 FAKE_FAIL_BUILD=1 expect_success "$installer" --upgrade "${base_args[@]}" --ref "$ref_one" >/dev/null
if grep -q '^build|' "$FAKE_COMPOSE_LOG"; then fail 'retained reviewed objects triggered a rebuild'; fi
[[ $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == "sha256:$runner_image_digest" && $(<"$FAKE_CONTROLLER_IMAGE_ID_STATE") == "sha256:$controller_image_digest" && -f "$FAKE_DOCKER_STATE" ]] || fail 'retained-object convergence did not restore reviewed tags and the controller'
unset FAKE_COMPOSE_LOG
export FAKE_DOCKER_PROXY_UNAVAILABLE=1
proxy_health_result=0
"$repo_root/scripts/healthcheck.sh" >/dev/null || proxy_health_result=$?
[[ "$proxy_health_result" == 2 ]] || fail 'manual healthcheck accepted an unavailable Docker proxy'
python3 - "$root/var/lib/ci-fleet/health/latest.json" <<'PY' || fail 'unavailable Docker proxy was not the failed health check'
import json, sys
checks = json.load(open(sys.argv[1], encoding="utf-8"))["checks"]
assert any(check["id"] == "docker_socket_proxy" and check["status"] == "critical" for check in checks)
PY
unset FAKE_DOCKER_PROXY_UNAVAILABLE
[[ ${CI_FLEET_TEST_STOP_AFTER_DOCKER_PROXY_HEALTH:-0} != 1 ]] || { printf 'DOCKER_PROXY_HEALTH_REGRESSION_OK\n'; exit 0; }

staging_failure_ref=$(write_config active 2 2)
export FAKE_FAIL_UP_ONCE=$tmp/staging-failure-up
export FAKE_RECONCILE_UNIT_EXPECTED=$repo_root/host/systemd/ci-fleet-reconcile.service
export FAKE_RECONCILE_ACTIVE_STATE=activating
: >"$FAKE_FAIL_UP_ONCE"
staging_failure_output=$tmp/staging-failure.out
if "$installer" --upgrade "${base_args[@]}" --ref "$staging_failure_ref" >"$staging_failure_output" 2>&1; then
  fail 'staging failure checkpoint fixture unexpectedly succeeded'
fi
unset FAKE_FAIL_UP_ONCE
grep -Fq 'ROLLBACK_RESTORED' "$staging_failure_output" || fail "activation failure did not verify rollback while its parent reconcile unit remained loaded: $(<"$staging_failure_output")"
staging_failure_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$staging_failure_output")
[[ -n "$staging_failure_checkpoint" ]] || fail 'staging failure checkpoint was not created'
active_release=$(readlink -f "$root/opt/ci-fleet/current")
manager_release=$(readlink -f "$root/opt/ci-fleet/manager/current")
printf '%s\n' "$manager_release" >"$staging_failure_checkpoint/release-target"
rm -f "$active_release/deploy/compose.yaml"
printf 'preserve\n' >"$active_release/preserve-on-staging-failure"

export FAKE_FAIL_GIT_ARCHIVE_ONCE=$tmp/fail-git-archive-once
: >"$FAKE_FAIL_GIT_ARCHIVE_ONCE"
expect_command_failure "$installer" --rollback
unset FAKE_FAIL_GIT_ARCHIVE_ONCE
[[ -f "$active_release/preserve-on-staging-failure" && ! -f "$active_release/deploy/compose.yaml" ]] || fail 'failed git archive replaced the existing final release'

export FAKE_FAIL_TAR_EXTRACT_ONCE=$tmp/fail-tar-extract-once
: >"$FAKE_FAIL_TAR_EXTRACT_ONCE"
expect_command_failure "$installer" --rollback
unset FAKE_FAIL_TAR_EXTRACT_ONCE
[[ -f "$active_release/preserve-on-staging-failure" && ! -f "$active_release/deploy/compose.yaml" ]] || fail 'failed archive extraction replaced the existing final release'

export FAKE_BUILDX_UNAVAILABLE=1
expect_success "$installer" --rollback >/dev/null
unset FAKE_BUILDX_UNAVAILABLE
unset FAKE_RECONCILE_UNIT_EXPECTED FAKE_RECONCILE_ACTIVE_STATE
[[ -f "$active_release/deploy/compose.yaml" && ! -e "$active_release/preserve-on-staging-failure" ]] || fail 'successful release staging did not replace the incomplete final release'
rm -rf "$staging_failure_checkpoint"
git -C "$config_repo" reset -q --hard "$ref_one"
[[ ${CI_FLEET_TEST_STOP_AFTER_RELEASE_STAGING_FAILURE:-0} != 1 ]] || { printf 'RELEASE_STAGING_FAILURE_REGRESSION_OK\n'; exit 0; }

daemon_config=$root/etc/docker/daemon.json
python3 - "$daemon_config" <<'PY' || fail 'fresh install did not apply the advertised Docker network policy'
import json
import sys

value = json.load(open(sys.argv[1], encoding="utf-8"))
assert value["default-address-pools"] == [{"base": "10.64.0.0/24", "size": 28}]
PY
policy_marker=$root/var/lib/ci-fleet/docker-network-policy/docker-network-policy.json
python3 -c 'import json, pathlib, sys; path = pathlib.Path(sys.argv[1]); value = json.loads(path.read_text()); value["prior_present"] = "false"; path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")' "$policy_marker"
strict_marker_output=$tmp/strict-policy-marker.out
set +e
"$installer" --check "${base_args[@]}" --ref "$ref_one" >"$strict_marker_output" 2>&1
strict_marker_status=$?
set -e
[[ "$strict_marker_status" == 3 ]] || fail "string prior_present marker drift returned $strict_marker_status instead of 3: $(<"$strict_marker_output")"
grep -Fq 'DRIFT docker_network_policy' "$strict_marker_output" || fail "string prior_present marker drift was not reported: $(<"$strict_marker_output")"
python3 -c 'import json, pathlib, sys; path = pathlib.Path(sys.argv[1]); value = json.loads(path.read_text()); value["prior_present"] = False; path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")' "$policy_marker"

python3 - "$policy_marker" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
value = json.loads(path.read_text())
value.update({"bip_managed": True, "prior_bip": None, "prior_bip_present": False})
path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
PY
expect_failure 'DRIFT docker_network_policy' "$installer" --check "${base_args[@]}" --ref "$ref_one"
python3 - "$policy_marker" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
value = json.loads(path.read_text())
for key in ("bip_managed", "prior_bip", "prior_bip_present"):
    value.pop(key)
path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
PY

policy_checkpoint_dir=$(dirname "$policy_marker")
chmod 0770 "$policy_checkpoint_dir"
untrusted_checkpoint_output=$tmp/untrusted-policy-checkpoint.out
set +e
"$installer" --check "${base_args[@]}" --ref "$ref_one" >"$untrusted_checkpoint_output" 2>&1
untrusted_checkpoint_status=$?
set -e
chmod 0700 "$policy_checkpoint_dir"
[[ "$untrusted_checkpoint_status" == 3 ]] || fail "group-writable policy checkpoint drift returned $untrusted_checkpoint_status instead of 3: $(<"$untrusted_checkpoint_output")"
grep -Fq 'DRIFT docker_network_policy' "$untrusted_checkpoint_output" || fail "group-writable policy checkpoint drift was not reported: $(<"$untrusted_checkpoint_output")"

assert_single_policy_transaction() {
  local log=$1
  [[ $(grep -Ec '^systemctl restart docker(\.service)?$' "$log") == 1 ]] || fail 'installer did not own exactly one Docker policy restart'
  [[ $(grep -Ec '^docker compose .* pause controller$' "$log") == 1 ]] || fail 'installer ran a sibling or missing controller drain'
  [[ $(grep -Ec '^docker compose .* stop .* controller$' "$log") == 1 ]] || fail 'installer ran a sibling or missing controller stop'
  [[ $(grep -Ec '^docker compose .* up .* controller$' "$log") == 1 ]] || fail 'installer ran a sibling or missing controller resume'
  [[ $(grep -Ec '^docker network create ' "$log") == 1 ]] || fail 'installer did not run exactly one bounded network probe'
  [[ $(grep -Ec '^docker network rm ' "$log") == 1 ]] || fail 'installer did not clean up exactly one bounded network probe'
}

export FAKE_TRANSACTION_LOG=$tmp/docker-policy-transaction.log
managed_daemon_snapshot=$tmp/managed-daemon.json
managed_marker_snapshot=$tmp/managed-policy-marker.json
malformed_daemon_snapshot=$tmp/malformed-daemon.json
cp "$daemon_config" "$managed_daemon_snapshot"
cp "$policy_marker" "$managed_marker_snapshot"
printf '{"unrelated-setting": "preserve"\n' >"$daemon_config"
cp "$daemon_config" "$malformed_daemon_snapshot"
export FAKE_COMPOSE_LOG=$tmp/malformed-daemon-compose.log
: >"$FAKE_COMPOSE_LOG"
: >"$FAKE_TRANSACTION_LOG"
malformed_checkpoint_count=$(find "$root/var/lib/ci-fleet/checkpoints" -mindepth 1 -maxdepth 1 -type d | wc -l)
malformed_daemon_output=$tmp/malformed-daemon.out
set +e
"$installer" --install "${base_args[@]}" --ref "$ref_one" >"$malformed_daemon_output" 2>&1
malformed_daemon_status=$?
set -e
((malformed_daemon_status != 0)) || fail 'malformed managed daemon.json was reconciled'
[[ $(find "$root/var/lib/ci-fleet/checkpoints" -mindepth 1 -maxdepth 1 -type d | wc -l) == "$malformed_checkpoint_count" ]] || fail 'malformed managed daemon.json created a checkpoint before rejection'
cmp -s "$malformed_daemon_snapshot" "$daemon_config" || fail 'malformed managed daemon.json changed before rejection'
cmp -s "$managed_marker_snapshot" "$policy_marker" || fail 'malformed managed daemon.json changed its policy marker before rejection'
malformed_policy_transaction_log=$tmp/malformed-policy-transaction.log
grep -E '^systemctl restart docker(\.service)?$|^docker (compose .* (pause|stop|up) .*controller|network (create|rm) )' "$FAKE_TRANSACTION_LOG" >"$malformed_policy_transaction_log" || true
[[ ! -s "$malformed_policy_transaction_log" ]] || fail "malformed managed daemon.json entered a policy transaction: $(<"$malformed_policy_transaction_log")"
if grep -Eq '^(pause|stop|up|kill|down|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'malformed managed daemon.json mutated the controller'; fi
cp "$managed_daemon_snapshot" "$daemon_config"
cp "$managed_marker_snapshot" "$policy_marker"
unset FAKE_COMPOSE_LOG

chmod 0660 "$daemon_config"
untrusted_daemon_output=$tmp/untrusted-daemon-metadata.out
set +e
"$installer" --check "${base_args[@]}" --ref "$ref_one" >"$untrusted_daemon_output" 2>&1
untrusted_daemon_status=$?
set -e
[[ "$untrusted_daemon_status" == 3 ]] || fail "group-writable daemon.json drift returned $untrusted_daemon_status instead of 3: $(<"$untrusted_daemon_output")"
grep -Fq 'DRIFT docker_network_policy' "$untrusted_daemon_output" || fail "group-writable daemon.json drift was not reported: $(<"$untrusted_daemon_output")"
cmp -s "$managed_daemon_snapshot" "$daemon_config" || fail 'daemon metadata fixture changed daemon.json bytes'
cmp -s "$managed_marker_snapshot" "$policy_marker" || fail 'daemon metadata fixture changed the verified policy generation'
chmod 0600 "$daemon_config"

daemon_config_dir=$(dirname "$daemon_config")
chmod 0770 "$daemon_config_dir"
untrusted_daemon_parent_output=$tmp/untrusted-daemon-parent.out
set +e
"$installer" --check "${base_args[@]}" --ref "$ref_one" >"$untrusted_daemon_parent_output" 2>&1
untrusted_daemon_parent_status=$?
set -e
chmod 0755 "$daemon_config_dir"
[[ "$untrusted_daemon_parent_status" == 3 ]] || fail "group-writable daemon config parent drift returned $untrusted_daemon_parent_status instead of 3: $(<"$untrusted_daemon_parent_output")"
grep -Fq 'DRIFT docker_network_policy' "$untrusted_daemon_parent_output" || fail "group-writable daemon config parent drift was not reported: $(<"$untrusted_daemon_parent_output")"
cmp -s "$managed_daemon_snapshot" "$daemon_config" || fail 'daemon parent metadata fixture changed daemon.json bytes'
cmp -s "$managed_marker_snapshot" "$policy_marker" || fail 'daemon parent metadata fixture changed the verified policy generation'
[[ ${CI_FLEET_TEST_STOP_AFTER_UNTRUSTED_DAEMON_PARENT:-0} != 1 ]] || { printf 'UNTRUSTED_DAEMON_PARENT_REGRESSION_OK\n'; exit 0; }

rm -f "$daemon_config"
expect_failure 'DRIFT docker_network_policy' "$installer" --check "${base_args[@]}" --ref "$ref_one"
: >"$FAKE_TRANSACTION_LOG"
missing_policy_repair=$(expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one")
grep -Fq 'NETWORK_POLICY_APPLIED' <<<"$missing_policy_repair" || fail 'same-commit missing Docker policy was not repaired by the apply engine'
assert_single_policy_transaction "$FAKE_TRANSACTION_LOG"

printf '{"unrelated-setting":"preserve","default-address-pools":[{"base":"10.64.0.0/24","size":27}]}\n' >"$daemon_config"
expect_failure 'DRIFT docker_network_policy' "$installer" --check "${base_args[@]}" --ref "$ref_one"
: >"$FAKE_TRANSACTION_LOG"
corrupt_policy_repair=$(expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one")
grep -Fq 'NETWORK_POLICY_APPLIED' <<<"$corrupt_policy_repair" || fail 'same-commit corrupt Docker policy was not repaired by the apply engine'
assert_single_policy_transaction "$FAKE_TRANSACTION_LOG"
python3 -c 'import json, sys; assert json.load(open(sys.argv[1], encoding="utf-8"))["unrelated-setting"] == "preserve"' "$daemon_config" || fail 'Docker policy repair did not preserve unrelated daemon config'

without_policy_ref=$(write_config active 1 1 "$engine_ref" false omit)
: >"$FAKE_TRANSACTION_LOG"
policy_removal=$(expect_success "$installer" --upgrade "${base_args[@]}" --ref "$without_policy_ref")
grep -Fq 'NETWORK_POLICY_REMOVED' <<<"$policy_removal" || fail 'omitted managed Docker policy did not enter transactional removal'
assert_single_policy_transaction "$FAKE_TRANSACTION_LOG"
python3 - "$daemon_config" <<'PY' || fail 'transactional policy removal retained the managed key'
import json
import sys

try:
    value = json.load(open(sys.argv[1], encoding="utf-8"))
except FileNotFoundError:
    value = {}
assert "default-address-pools" not in value
PY
cp "$fresh_checkpoint/fresh-image-ids" "$tmp/fresh-original-image-ids"
missing_fresh_id=sha256:8888888888888888888888888888888888888888888888888888888888888888
cp -p "$fresh_checkpoint/.complete" "$tmp/fresh-complete-snapshot"
touch "$fresh_checkpoint/.complete"
export FAKE_COMPOSE_LOG=$tmp/fresh-missing-image-rollback.log
: >"$FAKE_COMPOSE_LOG"
printf 'CI_FLEET_RUNNER_IMAGE_ID=sha256:%s\nCI_FLEET_CONTROLLER_IMAGE_ID=absent\nCI_FLEET_CONTROLLER_LIVE_IMAGE_ID=sha256:%s\n' "$runner_image_digest" "$controller_image_digest" >"$fresh_checkpoint/fresh-image-ids"
expect_failure 'checkpoint restoration failed' "$installer" --rollback
if grep -Eq '^(stop|rm|up|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'malformed fresh checkpoint mapping mutated the installed runtime'; fi
printf 'CI_FLEET_RUNNER_IMAGE_ID=%s\nCI_FLEET_CONTROLLER_IMAGE_ID=absent\n' "$missing_fresh_id" >"$fresh_checkpoint/fresh-image-ids"
expect_failure 'ROLLBACK_IMAGE_REINSTALL_REQUIRED' "$installer" --rollback
if grep -Eq '^(stop|rm|up|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'missing fresh checkpoint image mutated the installed runtime'; fi
[[ -f "$FAKE_DOCKER_STATE" && -f "$root/etc/ci-fleet/ci-fleet.env" && -f "$root/var/lib/ci-fleet/install-state.json" ]] || fail 'missing fresh checkpoint image removed installed state'
[[ $(readlink -f "$root/opt/ci-fleet/current") == "$root/opt/ci-fleet/releases/$engine_ref" && $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == "sha256:$runner_image_digest" && $(<"$FAKE_CONTROLLER_IMAGE_ID_STATE") == "sha256:$controller_image_digest" ]] || fail 'missing fresh checkpoint image changed the installed release or tags'
cp "$tmp/fresh-original-image-ids" "$fresh_checkpoint/fresh-image-ids"
touch -r "$tmp/fresh-complete-snapshot" "$fresh_checkpoint/.complete"
unset FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_FRESH_IMAGE_PREFLIGHT:-0} != 1 ]] || { printf 'FRESH_IMAGE_PREFLIGHT_REGRESSION_OK\n'; exit 0; }

no_policy_rendered=$tmp/no-policy-rendered.env
cp "$root/etc/ci-fleet/ci-fleet.env" "$no_policy_rendered"
export FAKE_COMPOSE_LOG=$tmp/policy-mismatch-rollback-compose.log
: >"$FAKE_COMPOSE_LOG"
: >"$FAKE_TRANSACTION_LOG"
policy_mismatch_rollback_output=$tmp/policy-mismatch-rollback.out
set +e
"$installer" --rollback >"$policy_mismatch_rollback_output" 2>&1
policy_mismatch_rollback_status=$?
set -e
((policy_mismatch_rollback_status != 0)) || fail 'manual rollback accepted a Docker network-policy mismatch'
if grep -Fq 'ROLLBACK_OK' "$policy_mismatch_rollback_output"; then fail 'policy-mismatched rollback reported success'; fi
grep -Fq 'rollback requires Docker network-policy reconciliation' "$policy_mismatch_rollback_output" || fail "policy-mismatched rollback returned the wrong error: $(<"$policy_mismatch_rollback_output")"
cmp -s "$no_policy_rendered" "$root/etc/ci-fleet/ci-fleet.env" || fail 'policy-mismatched rollback changed the installed no-policy configuration'
[[ ! -e "$policy_marker" && ! -L "$policy_marker" ]] || fail 'policy-mismatched rollback recreated the managed policy marker'
python3 - "$daemon_config" <<'PY' || fail 'policy-mismatched rollback restored managed daemon pools'
import json
import os
import sys

value = json.load(open(sys.argv[1], encoding="utf-8")) if os.path.exists(sys.argv[1]) else {}
assert "default-address-pools" not in value
PY
if grep -Eq '^systemctl restart docker(\.service)?$|^docker (compose .* (pause|stop|up|kill|down|rm) .*controller|network (create|rm) |rm )' "$FAKE_TRANSACTION_LOG"; then
  fail 'policy-mismatched rollback caused a Compose, Docker, or controller mutation'
fi
if grep -Eq '^(pause|stop|up|kill|down|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'policy-mismatched rollback invoked Compose'; fi
unset FAKE_COMPOSE_LOG
: >"$FAKE_TRANSACTION_LOG"
no_policy=$(expect_success "$installer" --install "${base_args[@]}" --ref "$without_policy_ref")
grep -Fq 'NO_CHANGE' <<<"$no_policy" || fail 'no-policy host without a managed marker was not a no-op'
if grep -Eq '^systemctl restart docker(\.service)?$|^docker (compose .* (pause|stop|up) .*controller|network (create|rm) )' "$FAKE_TRANSACTION_LOG"; then
  fail 'no-policy host without a managed marker entered a policy transaction'
fi
ref_one=$(write_config active 1 1)
expect_success "$installer" --upgrade "${base_args[@]}" --ref "$ref_one" >/dev/null

pre_adapter_ref=003de44f7e27d7bfe5bb753098efb6eb5f9712f1
pre_adapter_manifest=$tmp/pre-adapter-engine-capabilities.json
git -C "$repo_root" show "$pre_adapter_ref:engine-capabilities.json" >"$pre_adapter_manifest"
python3 - "$pre_adapter_manifest" <<'PY' || fail 'pre-adapter release does not advertise Docker network-policy configuration'
import json
import sys

value = json.load(open(sys.argv[1], encoding="utf-8"))
assert value["capabilities"]["docker_network_policy_config"] is True
PY
if git -C "$repo_root" cat-file -e "$pre_adapter_ref:scripts/docker-network-policy-adapter.sh" 2>/dev/null; then
  fail 'pre-adapter release unexpectedly contains the Docker network-policy adapter'
fi
pre_adapter_checkout=$tmp/pre-adapter-checkout
git clone -q --no-checkout "$repo_root" "$pre_adapter_checkout"
git -C "$pre_adapter_checkout" checkout -q --detach "$pre_adapter_ref"
[[ $(git -C "$pre_adapter_checkout" rev-parse HEAD) == "$pre_adapter_ref" ]] || fail 'pre-adapter checkout did not resolve to the exact historical engine'
pre_adapter_root=$tmp/pre-adapter-host
pre_adapter_pem=$pre_adapter_root/etc/ci-fleet/secrets/github-app.pem
pre_adapter_host_config=$pre_adapter_root/etc/ci-fleet/host.env
pre_adapter_args=(--config-repo "$config_repo" --controller example-ci-01 --host-config "$pre_adapter_host_config")
pre_adapter_env=(
  env
  CI_FLEET_ROOT_PREFIX="$pre_adapter_root"
  CI_FLEET_DOCKER_ROOT="$pre_adapter_root/var/lib/docker"
  FAKE_DOCKER_STATE="$tmp/pre-adapter-controller-running"
  FAKE_CONTROLLER_STATUS_FILE="$tmp/pre-adapter-controller-status"
  FAKE_PAUSED_STATE="$tmp/pre-adapter-controller-paused"
  FAKE_CONTROLLER_PROVENANCE_FILE="$tmp/pre-adapter-controller-provenance"
  FAKE_CONTROLLER_IMAGE_ID_FILE="$tmp/pre-adapter-controller-image-id"
  FAKE_CONTROLLER_ENV_FILE="$tmp/pre-adapter-controller-env"
  FAKE_CONTROLLER_PROTOCOL_FILE="$tmp/pre-adapter-controller-protocol"
  FAKE_RUNNER_IMAGE_STATE="$tmp/pre-adapter-runner-image-present"
  FAKE_CONTROLLER_IMAGE_STATE="$tmp/pre-adapter-controller-image-present"
  FAKE_RUNNER_IMAGE_ID_STATE="$tmp/pre-adapter-runner-image-id"
  FAKE_CONTROLLER_IMAGE_ID_STATE="$tmp/pre-adapter-controller-image-id-state"
  FAKE_AVAILABLE_IMAGE_IDS="$tmp/pre-adapter-available-image-ids"
)
mkdir -p "$pre_adapter_root/etc/ci-fleet/secrets" "$pre_adapter_root/etc/ssl/certs" "$pre_adapter_root/etc/docker" "$pre_adapter_root/var/run" "$pre_adapter_root/var/lib/docker"
printf 'ID=debian\nVERSION_ID="12"\n' >"$pre_adapter_root/etc/os-release"
printf 'fixture CA bundle\n' >"$pre_adapter_root/etc/ssl/certs/ca-certificates.crt"
: >"$pre_adapter_root/var/run/docker.sock"
printf 'fixture only\n' >"$pre_adapter_pem"
chmod 600 "$pre_adapter_pem"
printf '%s\n' \
  'CI_FLEET_GITHUB_APP_CLIENT_ID=Iv1.EXAMPLE' \
  'CI_FLEET_GITHUB_APP_INSTALLATION_ID=123456' \
  "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE=$pre_adapter_pem" \
  'CI_FLEET_RUNNER_TTL=6h' >"$pre_adapter_host_config"
chmod 600 "$pre_adapter_host_config"
head_runner_image=$FAKE_RUNNER_IMAGE
head_controller_image=$FAKE_CONTROLLER_IMAGE
pre_adapter_runner_image=ci-fleet-runner:${pre_adapter_ref:0:12}
pre_adapter_controller_image=ci-fleet-controller:${pre_adapter_ref:0:12}
pre_adapter_config_ref=$(write_config active 1 1 "$pre_adapter_ref" omit omit omit)
FAKE_ENGINE_REF=$pre_adapter_ref
FAKE_RUNNER_IMAGE=$pre_adapter_runner_image
FAKE_CONTROLLER_IMAGE=$pre_adapter_controller_image
pre_adapter_install=$(expect_success "${pre_adapter_env[@]}" "$pre_adapter_checkout/scripts/install-worker-controller.sh" --install "${pre_adapter_args[@]}" --ref "$pre_adapter_config_ref")
[[ $(<"$tmp/pre-adapter-controller-protocol") == '<no value>' ]] || fail 'historical controller gained the current cleanup protocol label'
grep -Fq 'CONVERGED mode=install' <<<"$pre_adapter_install" || fail 'pre-adapter installer did not build an installed historical release'
pre_adapter_runtime=$pre_adapter_root/opt/ci-fleet/releases/$pre_adapter_ref
pre_adapter_manager=$pre_adapter_root/opt/ci-fleet/manager/releases/$pre_adapter_ref
pre_adapter_current=$(readlink "$pre_adapter_root/opt/ci-fleet/current")
pre_adapter_manager_current=$(readlink "$pre_adapter_root/opt/ci-fleet/manager/current")
[[ "$pre_adapter_current" == "$pre_adapter_runtime" ]] || fail 'historical installer did not activate the pre-adapter runtime'
[[ "$pre_adapter_manager_current" == "$pre_adapter_manager" ]] || fail 'historical installer did not activate the pre-adapter manager'
[[ ! -e "$pre_adapter_runtime/scripts/docker-network-policy-adapter.sh" && ! -e "$pre_adapter_manager/scripts/docker-network-policy-adapter.sh" ]] || fail 'historical installer added the adapter to a pre-adapter tree'
pre_adapter_rendered=$tmp/pre-adapter-rendered.env
cp "$pre_adapter_root/etc/ci-fleet/ci-fleet.env" "$pre_adapter_rendered"
FAKE_ENGINE_REF=$engine_ref
FAKE_RUNNER_IMAGE=$head_runner_image
FAKE_CONTROLLER_IMAGE=$head_controller_image
export FAKE_PRIOR_RUNNER_IMAGE=$pre_adapter_runner_image
export FAKE_PRIOR_CONTROLLER_IMAGE=$pre_adapter_controller_image
export FAKE_PRIOR_IMAGE_STATES=$tmp/pre-adapter-retained-tags
mkdir -p "$FAKE_PRIOR_IMAGE_STATES"
cp "$tmp/pre-adapter-runner-image-present" "$FAKE_PRIOR_IMAGE_STATES/runner-state"
cp "$tmp/pre-adapter-runner-image-id" "$FAKE_PRIOR_IMAGE_STATES/runner-id"
cp "$tmp/pre-adapter-controller-image-present" "$FAKE_PRIOR_IMAGE_STATES/controller-state"
cp "$tmp/pre-adapter-controller-image-id-state" "$FAKE_PRIOR_IMAGE_STATES/controller-id"
python3 - "$config_repo/fleet.json" "$engine_ref" <<'PY'
import json
import sys
path, engine = sys.argv[1:]
value = json.load(open(path))
from pathlib import Path
import subprocess
pending = Path(path).parent / "next-engine-rollout-evidence.json"
pending.write_text(json.dumps({"schema_version": 1, "status_reporting_engine_capabilities": {
    "example-ci-01": {"engine_ref": engine, "status_reporting_config": True,
                      "required_status_reporting": True, "docker_network_policy_config": False}}}))
subprocess.run(["git", "-C", str(pending.parent), "add", str(pending)], check=True)
subprocess.run(["git", "-C", str(pending.parent), "commit", "-qm", "fixture pending manager"], check=True)
value["controllers"]["example-ci-01"]["engine_ref"] = engine
with open(path, "w") as output:
    json.dump(value, output)
PY
git -C "$config_repo" add fleet.json
git -C "$config_repo" commit -qm 'fixture manager staging'
pre_adapter_staging_ref=$(git -C "$config_repo" rev-parse HEAD)
pre_adapter_staged=$(expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_staging_ref")
grep -Fq 'MANAGER_STAGED' <<<"$pre_adapter_staged" || fail 'historical upgrade did not stage the current manager'
[[ $(readlink "$pre_adapter_root/opt/ci-fleet/current") == "$pre_adapter_current" ]] || fail 'manager staging changed the historical runtime'
pre_adapter_manager_current=$(readlink "$pre_adapter_root/opt/ci-fleet/manager/current")
python3 - "$config_repo/fleet.json" "$engine_ref" <<'PY'
import json
import sys
path, engine = sys.argv[1:]
value = json.load(open(path))
value["managed_images"] = {engine: {"amd64": {"controller": "sha256:" + "3" * 64, "runner": "sha256:" + "4" * 64}}}
with open(path, "w") as output:
    json.dump(value, output)
PY
git -C "$config_repo" add fleet.json
git -C "$config_repo" commit -qm 'fixture image policy activation'
pre_adapter_upgrade_ref=$(git -C "$config_repo" rev-parse HEAD)
export FAKE_RESTART_AFTER_UP=$tmp/pre-adapter-restart-after-up
: >"$FAKE_RESTART_AFTER_UP"
pre_adapter_upgrade_output=$tmp/pre-adapter-upgrade.out
set +e
CI_FLEET_TRANSACTION_RESULT_FD=7 "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_upgrade_ref" 7>/dev/null >"$pre_adapter_upgrade_output" 2>&1
pre_adapter_upgrade_status=$?
set -e
unset FAKE_RESTART_AFTER_UP
[[ "$pre_adapter_upgrade_status" == 20 ]] || fail "pre-adapter upgrade rollback returned $pre_adapter_upgrade_status instead of 20: $(<"$pre_adapter_upgrade_output")"
[[ $(grep -Fc 'ROLLBACK_RESTORED' "$pre_adapter_upgrade_output" || true) == 1 ]] || fail "pre-adapter upgrade did not emit exactly one restored marker: $(<"$pre_adapter_upgrade_output")"
[[ $(readlink "$pre_adapter_root/opt/ci-fleet/current") == "$pre_adapter_current" ]] || fail 'pre-adapter rollback did not restore the exact runtime pointer'
[[ $(readlink "$pre_adapter_root/opt/ci-fleet/manager/current") == "$pre_adapter_manager_current" ]] || fail 'pre-adapter rollback did not restore the exact manager pointer'
cmp -s "$pre_adapter_rendered" "$pre_adapter_root/etc/ci-fleet/ci-fleet.env" || fail 'pre-adapter rollback changed the prior rendered state'
legacy_checkpoint=$(find "$pre_adapter_root/var/lib/ci-fleet/checkpoints" -name image-env | sort | tail -1)
grep -Fxq "CI_FLEET_CONTROLLER_IMAGE_DIGEST=sha256:$(printf '3%.0s' {1..64})" "$legacy_checkpoint" || fail 'legacy checkpoint did not retain its captured controller ID'
grep -Fxq "CI_FLEET_RUNNER_IMAGE_DIGEST=sha256:$(printf '4%.0s' {1..64})" "$legacy_checkpoint" || fail 'legacy checkpoint did not retain its captured runner ID'
pre_adapter_restage=$(expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_staging_ref")
grep -Fq MANAGER_STAGED <<<"$pre_adapter_restage" || fail 'restored legacy environment prevented manager restaging'
pre_adapter_converged=$(expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_upgrade_ref")
grep -Fq 'CONVERGED mode=upgrade' <<<"$pre_adapter_converged" || fail 'post-rollback upgrade did not converge to the current engine'
[[ $(readlink "$pre_adapter_root/opt/ci-fleet/current") == "$pre_adapter_root/opt/ci-fleet/releases/$engine_ref" ]] || fail 'post-rollback upgrade did not activate the current runtime'
[[ $(readlink "$pre_adapter_root/opt/ci-fleet/manager/current") == "$pre_adapter_root/opt/ci-fleet/manager/releases/$engine_ref" ]] || fail 'post-rollback upgrade did not activate the current manager'
install -d -m 0700 "$pre_adapter_root/var/lib/ci-fleet/last-known-good"
python3 - "$pre_adapter_root/var/lib/ci-fleet/last-known-good/metadata.json" "$config_repo" "$pre_adapter_config_ref" <<'PYTHON'
import json, os, sys
with open(sys.argv[1], "w") as stream:
    json.dump({"config_repository": sys.argv[2], "config_ref": sys.argv[3], "controller": "example-ci-01", "saved_at": 1}, stream)
os.chmod(sys.argv[1], 0o600)
PYTHON
install -d -m 0700 "$pre_adapter_root/var/lib/ci-fleet/capacity"
printf 'retired history\n' >"$pre_adapter_root/var/lib/ci-fleet/capacity/history"
(
  exec 9>"$pre_adapter_root/run/ci-fleet-installer.lock"
  flock -n 9
  bootstrap_current_before=$(readlink "$pre_adapter_root/opt/ci-fleet/current")
  bootstrap_env_before=$(sha256sum "$pre_adapter_root/etc/ci-fleet/ci-fleet.env")
  mkdir "$pre_adapter_root/var/lib/ci-fleet-deployer"
  expect_failure 'deployer host state is present' "${pre_adapter_env[@]}" CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --upgrade --restore-last-known-good "${pre_adapter_args[@]}" --ref "$pre_adapter_config_ref" >/dev/null
  rmdir "$pre_adapter_root/var/lib/ci-fleet-deployer"
  for inventory in FAKE_SYSTEMD_UNIT_FILES FAKE_SYSTEMD_LOADED_UNITS; do
    export "$inventory=ci-fleet-deployer-adapter-transient.service loaded"
    expect_failure 'deployer host state is present' "${pre_adapter_env[@]}" CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --upgrade --restore-last-known-good "${pre_adapter_args[@]}" --ref "$pre_adapter_config_ref" >/dev/null
    unset "$inventory"
  done
  FAKE_SYSTEMD_UNIT_FILES_EXIT=1 expect_failure 'isolated-role systemd unit inventory could not be inspected' "${pre_adapter_env[@]}" CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --upgrade --restore-last-known-good "${pre_adapter_args[@]}" --ref "$pre_adapter_config_ref" >/dev/null
  FAKE_SYSTEMD_LOADED_UNITS_EXIT=1 expect_failure 'isolated-role systemd unit inventory could not be inspected' "${pre_adapter_env[@]}" CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --upgrade --restore-last-known-good "${pre_adapter_args[@]}" --ref "$pre_adapter_config_ref" >/dev/null
  [[ $(readlink "$pre_adapter_root/opt/ci-fleet/current") == "$bootstrap_current_before" && $(sha256sum "$pre_adapter_root/etc/ci-fleet/ci-fleet.env") == "$bootstrap_env_before" ]] || fail 'blocked bootstrap restore changed active runtime state'
  [[ -f "$pre_adapter_root/var/lib/ci-fleet/capacity/history" ]] || fail 'blocked bootstrap restore retired active capacity history'
  expect_success "${pre_adapter_env[@]}" CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --upgrade --restore-last-known-good "${pre_adapter_args[@]}" --ref "$pre_adapter_config_ref" >"$tmp/bootstrap-lkg-restore.out"
)
grep -Fq ROLLBACK_OK "$tmp/bootstrap-lkg-restore.out" || fail 'image-free bootstrap LKG was not restored'
[[ ! -e "$pre_adapter_root/var/lib/ci-fleet/capacity" ]] || fail 'bootstrap LKG restore retained history after removing its sampler'
cmp -s "$pre_adapter_rendered" "$pre_adapter_root/etc/ci-fleet/ci-fleet.env" || fail 'bootstrap LKG restore changed its original environment'
expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_upgrade_ref" >/dev/null
unset FAKE_PRIOR_RUNNER_IMAGE FAKE_PRIOR_CONTROLLER_IMAGE

# Introduce current-runtime capability evidence before enabling the managed policy.
write_config active 1 1 "$engine_ref" omit omit >/dev/null
pre_adapter_current_policy_ref=$(write_config active 1 1 "$engine_ref")
expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_current_policy_ref" >/dev/null

FAKE_ENGINE_REF=$pre_adapter_ref
FAKE_RUNNER_IMAGE=$pre_adapter_runner_image
FAKE_CONTROLLER_IMAGE=$pre_adapter_controller_image
export FAKE_PRIOR_RUNNER_IMAGE=$head_runner_image
export FAKE_PRIOR_CONTROLLER_IMAGE=$head_controller_image
pre_adapter_policy_ref=$(write_config active 1 1 "$pre_adapter_ref")
pre_adapter_snapshot=$tmp/pre-adapter-policy-snapshot
pre_adapter_output=$tmp/pre-adapter-policy.out
export FAKE_COMPOSE_LOG=$tmp/pre-adapter-policy-compose.log
: >"$FAKE_COMPOSE_LOG"
: >"$FAKE_TRANSACTION_LOG"
"$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$pre_adapter_root" >"$pre_adapter_snapshot"
if "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_policy_ref" >"$pre_adapter_output" 2>&1; then
  fail 'adapterless engine accepted a retained managed Docker policy'
fi
"$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$pre_adapter_root" | cmp -s "$pre_adapter_snapshot" - || fail 'adapterless retained-policy rejection changed installed state'
if grep -Eq '^(build|up|stop|pause|unpause|kill|down|rm|container-rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then
  fail 'adapterless retained-policy rejection invoked Compose or mutated Docker state'
fi
if grep -Eq '^systemctl restart docker(\.service)?$|^docker (network (create|rm) |rm |image (tag|rm) )' "$FAKE_TRANSACTION_LOG"; then
  fail 'adapterless retained-policy rejection mutated Docker'
fi
rm -rf "$pre_adapter_snapshot"

FAKE_ENGINE_REF=$engine_ref
FAKE_RUNNER_IMAGE=$head_runner_image
FAKE_CONTROLLER_IMAGE=$head_controller_image
unset FAKE_PRIOR_RUNNER_IMAGE FAKE_PRIOR_CONTROLLER_IMAGE FAKE_PRIOR_IMAGE_STATES
pre_adapter_current_without_policy_ref=$(write_config active 1 1 "$engine_ref" false omit)
: >"$FAKE_TRANSACTION_LOG"
pre_adapter_policy_removal=$(expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_current_without_policy_ref")
grep -Fq 'NETWORK_POLICY_REMOVED' <<<"$pre_adapter_policy_removal" || fail 'current engine did not remove managed policy before selecting the adapterless engine'
assert_single_policy_transaction "$FAKE_TRANSACTION_LOG"
pre_adapter_policy_marker=$pre_adapter_root/var/lib/ci-fleet/docker-network-policy/docker-network-policy.json
[[ ! -e "$pre_adapter_policy_marker" && ! -L "$pre_adapter_policy_marker" ]] || fail 'current engine retained the managed policy marker before selecting the adapterless engine'

FAKE_ENGINE_REF=$pre_adapter_ref
FAKE_RUNNER_IMAGE=$pre_adapter_runner_image
FAKE_CONTROLLER_IMAGE=$pre_adapter_controller_image
export FAKE_PRIOR_RUNNER_IMAGE=$head_runner_image
export FAKE_PRIOR_CONTROLLER_IMAGE=$head_controller_image
export FAKE_PRIOR_IMAGE_STATES=$tmp/pre-adapter-current-tags
mkdir -p "$FAKE_PRIOR_IMAGE_STATES"
cp "$tmp/pre-adapter-runner-image-present" "$FAKE_PRIOR_IMAGE_STATES/runner-state"
cp "$tmp/pre-adapter-runner-image-id" "$FAKE_PRIOR_IMAGE_STATES/runner-id"
cp "$tmp/pre-adapter-controller-image-present" "$FAKE_PRIOR_IMAGE_STATES/controller-state"
cp "$tmp/pre-adapter-controller-image-id-state" "$FAKE_PRIOR_IMAGE_STATES/controller-id"
cp "$tmp/pre-adapter-retained-tags/runner-state" "$tmp/pre-adapter-runner-image-present"
cp "$tmp/pre-adapter-retained-tags/runner-id" "$tmp/pre-adapter-runner-image-id"
cp "$tmp/pre-adapter-retained-tags/controller-state" "$tmp/pre-adapter-controller-image-present"
cp "$tmp/pre-adapter-retained-tags/controller-id" "$tmp/pre-adapter-controller-image-id-state"
pre_adapter_without_policy_ref=$(write_config active 1 1 "$pre_adapter_ref" false omit)
: >"$FAKE_COMPOSE_LOG"
pre_adapter_install=$(expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_without_policy_ref")
grep -Fq 'CONVERGED mode=upgrade' <<<"$pre_adapter_install" || fail 'adapterless engine with omitted policy did not converge'
[[ $(readlink "$pre_adapter_root/opt/ci-fleet/current") == "$pre_adapter_runtime" ]] || fail 'adapterless no-policy upgrade did not activate its runtime'
[[ $(readlink "$pre_adapter_root/opt/ci-fleet/manager/current") == "$pre_adapter_root/opt/ci-fleet/manager/releases/$engine_ref" ]] || fail 'adapterless no-policy upgrade did not retain its forward-capable manager'
[[ ! -e "$pre_adapter_policy_marker" && ! -L "$pre_adapter_policy_marker" ]] || fail 'adapterless no-policy upgrade retained the managed policy marker'
[[ ! -e "$pre_adapter_runtime/scripts/docker-network-policy-adapter.sh" && ! -e "$pre_adapter_manager/scripts/docker-network-policy-adapter.sh" ]] || fail 'installed pre-adapter release gained an adapter'
[[ -x "$pre_adapter_root/opt/ci-fleet/manager/current/scripts/capacity-sample.sh" ]] || fail 'retained manager lost telemetry lifecycle support'

FAKE_ENGINE_REF=$engine_ref
FAKE_RUNNER_IMAGE=$head_runner_image
FAKE_CONTROLLER_IMAGE=$head_controller_image
FAKE_PRIOR_RUNNER_IMAGE=$pre_adapter_runner_image
FAKE_PRIOR_CONTROLLER_IMAGE=$pre_adapter_controller_image
FAKE_PRIOR_IMAGE_STATES=$tmp/pre-adapter-retained-tags
cp "$tmp/pre-adapter-runner-image-present" "$FAKE_PRIOR_IMAGE_STATES/runner-state"
cp "$tmp/pre-adapter-runner-image-id" "$FAKE_PRIOR_IMAGE_STATES/runner-id"
cp "$tmp/pre-adapter-controller-image-present" "$FAKE_PRIOR_IMAGE_STATES/controller-state"
cp "$tmp/pre-adapter-controller-image-id-state" "$FAKE_PRIOR_IMAGE_STATES/controller-id"
cp "$tmp/pre-adapter-current-tags/runner-state" "$tmp/pre-adapter-runner-image-present"
cp "$tmp/pre-adapter-current-tags/runner-id" "$tmp/pre-adapter-runner-image-id"
cp "$tmp/pre-adapter-current-tags/controller-state" "$tmp/pre-adapter-controller-image-present"
cp "$tmp/pre-adapter-current-tags/controller-id" "$tmp/pre-adapter-controller-image-id-state"
# Verify the target runtime without policy before recording its policy capability.
pre_adapter_reactivation_ref=$(write_config active 1 1 "$engine_ref" false omit)
expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$pre_adapter_reactivation_ref" >/dev/null
ref_one=$(write_config active 1 1)
expect_success "${pre_adapter_env[@]}" "$installer" --upgrade "${pre_adapter_args[@]}" --ref "$ref_one" >/dev/null
unset FAKE_PRIOR_RUNNER_IMAGE FAKE_PRIOR_CONTROLLER_IMAGE FAKE_PRIOR_IMAGE_STATES

activate_cross_ref_incumbent() {
  local original_tags=$tmp/cross-ref-original-tags old_tags=$tmp/cross-ref-old-tags old_ref
  mkdir -p "$original_tags" "$old_tags"
  cp "$FAKE_RUNNER_IMAGE_STATE" "$original_tags/runner-state"
  cp "$FAKE_RUNNER_IMAGE_ID_STATE" "$original_tags/runner-id"
  cp "$FAKE_CONTROLLER_IMAGE_STATE" "$original_tags/controller-state"
  cp "$FAKE_CONTROLLER_IMAGE_ID_STATE" "$original_tags/controller-id"
  old_ref=$(write_config active 1 1 "$cross_ref_old")
  local -a old_context=(env
    "FAKE_ENGINE_REF=$cross_ref_old"
    "FAKE_RUNNER_IMAGE=ci-fleet-runner:${cross_ref_old:0:12}"
    "FAKE_CONTROLLER_IMAGE=ci-fleet-controller:${cross_ref_old:0:12}"
    "FAKE_RUNNER_IMAGE_STATE=$old_tags/runner-state"
    "FAKE_RUNNER_IMAGE_ID_STATE=$old_tags/runner-id"
    "FAKE_CONTROLLER_IMAGE_STATE=$old_tags/controller-state"
    "FAKE_CONTROLLER_IMAGE_ID_STATE=$old_tags/controller-id"
    "FAKE_PRIOR_RUNNER_IMAGE=$FAKE_RUNNER_IMAGE"
    "FAKE_PRIOR_CONTROLLER_IMAGE=$FAKE_CONTROLLER_IMAGE"
    "FAKE_PRIOR_IMAGE_STATES=$original_tags")
  expect_success "${old_context[@]}" "$installer" --upgrade "${base_args[@]}" --ref "$old_ref" >/dev/null
  expect_success "${old_context[@]}" "$installer" --check "${base_args[@]}" --ref "$old_ref" >/dev/null
  export FAKE_PRIOR_RUNNER_IMAGE=ci-fleet-runner:${cross_ref_old:0:12}
  export FAKE_PRIOR_CONTROLLER_IMAGE=ci-fleet-controller:${cross_ref_old:0:12}
  export FAKE_PRIOR_IMAGE_STATES=$old_tags
}

authority_active_release=$(readlink -f "$root/opt/ci-fleet/current")
authority_active_manager=$(readlink -f "$root/opt/ci-fleet/manager/current")
cross_ref_tree=$(git -C "$repo_root" rev-parse 'HEAD^{tree}')
cross_ref_old=$(printf 'cross-ref rollback fixture\n' | env \
  GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
  git -C "$repo_root" commit-tree "$cross_ref_tree" -p "$engine_ref")
cross_ref_runtime=$root/opt/ci-fleet/releases/$cross_ref_old
cross_ref_manager=$root/opt/ci-fleet/manager/releases/$cross_ref_old
cp -a "$authority_active_release" "$cross_ref_runtime"
printf '%s\n' "$cross_ref_old" >"$cross_ref_runtime/.ci-fleet-engine-ref"
printf 'invalid\n' >"$cross_ref_runtime/.ci-fleet-tree-sha256"
ln -sfn "$cross_ref_runtime" "$root/opt/ci-fleet/current"
expect_failure 'current release is incomplete; operator recovery or reinstall required' "$installer" --upgrade "${base_args[@]}" --ref "$ref_one"
[[ $(<"$cross_ref_runtime/.ci-fleet-engine-ref") == "$cross_ref_old" ]] || fail 'incomplete current release was replaced instead of failing closed'
rm -f "$cross_ref_runtime/.ci-fleet-engine-ref"
expect_failure 'current release is incomplete; operator recovery or reinstall required' "$installer" --upgrade "${base_args[@]}" --ref "$ref_one"
[[ ! -e "$cross_ref_runtime/.ci-fleet-engine-ref" ]] || fail 'markerless current release was replaced instead of failing closed'
ln -sfn "$authority_active_release" "$root/opt/ci-fleet/current"
cp -a "$authority_active_manager" "$cross_ref_manager"
printf '%s\n' "$cross_ref_old" >"$cross_ref_manager/.ci-fleet-engine-ref"
printf 'invalid\n' >"$cross_ref_manager/.ci-fleet-tree-sha256"
chmod g+w "$cross_ref_manager/scripts" "$cross_ref_manager/scripts/docker-network-policy-adapter.sh"
ln -sfn "$cross_ref_manager" "$root/opt/ci-fleet/manager/current"
expect_failure 'manager current pointer is incomplete; operator recovery or reinstall required' "$installer" --upgrade "${base_args[@]}" --ref "$ref_one"
[[ $(<"$cross_ref_manager/.ci-fleet-engine-ref") == "$cross_ref_old" ]] || fail 'incomplete manager release was replaced instead of failing closed'
ln -sfn "$cross_ref_runtime" "$root/opt/ci-fleet/current"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one"
[[ $(<"$cross_ref_runtime/.ci-fleet-engine-ref") == "$cross_ref_old" ]] || fail 'explicit reinstall did not restore the markerless runtime release'
[[ $(<"$cross_ref_manager/.ci-fleet-tree-sha256") != invalid ]] || fail 'explicit reinstall did not restage the incomplete manager release'
ln -sfn "$authority_active_release" "$root/opt/ci-fleet/current"
ln -sfn "$authority_active_manager" "$root/opt/ci-fleet/manager/current"
# Model the running environment, source and image revision together.
activate_cross_ref_incumbent
rm -rf "$cross_ref_runtime" "$cross_ref_manager"
cp -a "$authority_active_release" "$cross_ref_runtime"
printf '%s\n' "$cross_ref_old" >"$cross_ref_runtime/.ci-fleet-engine-ref"
chmod g+w "$cross_ref_runtime/scripts" "$cross_ref_runtime/scripts/docker-network-policy-adapter.sh"
refresh_release_digest "$cross_ref_runtime"
cp -a "$authority_active_manager" "$cross_ref_manager"
printf '%s\n' "$cross_ref_old" >"$cross_ref_manager/.ci-fleet-engine-ref"
chmod g+w "$cross_ref_manager/scripts" "$cross_ref_manager/scripts/docker-network-policy-adapter.sh"
printf 'outside\n' >"$tmp/outside-manager-cache.pyc"
ln -s "$tmp" "$cross_ref_manager/scripts/__pycache__"
refresh_release_digest "$cross_ref_manager"
ln -sfn "$cross_ref_runtime" "$root/opt/ci-fleet/current"
ln -sfn "$cross_ref_manager" "$root/opt/ci-fleet/manager/current"
cross_ref=$(write_config active 2 2)
export FAKE_FAIL_UP_ONCE=$tmp/cross-ref-fail-up
: >"$FAKE_FAIL_UP_ONCE"
cross_ref_output=$tmp/cross-ref.out
if "$installer" --upgrade "${base_args[@]}" --ref "$cross_ref" >"$cross_ref_output" 2>&1; then
  fail 'cross-ref unsafe authority fixture unexpectedly succeeded'
fi
unset FAKE_FAIL_UP_ONCE
grep -Fq 'ROLLBACK_RESTORED' "$cross_ref_output" || fail "cross-ref unsafe rollback was not restored: $(<"$cross_ref_output")"
cross_ref_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$cross_ref_output")
grep -Fxq "$cross_ref_runtime" "$cross_ref_checkpoint/release-target" || fail 'cross-ref checkpoint did not retain the securely restaged old runtime'
grep -Fxq "$cross_ref_manager" "$cross_ref_checkpoint/manager-target" || fail 'cross-ref checkpoint did not retain the securely restaged old manager'
[[ $(readlink -f "$root/opt/ci-fleet/current") == "$cross_ref_runtime" ]] || fail 'cross-ref rollback did not restore the old runtime ref'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$cross_ref_manager" ]] || fail 'cross-ref rollback did not restore the old manager ref'
[[ -f "$tmp/outside-manager-cache.pyc" ]] || fail 'unsafe manager bytecode repair touched an external file before restaging'
if find "$cross_ref_runtime" "$cross_ref_manager" \( -type d -o -type f \) -perm /022 -print -quit | grep -q .; then
  fail 'cross-ref repair retained group/world-writable release content'
fi
[[ ! -e "$cross_ref_manager/scripts/__pycache__" && ! -L "$cross_ref_manager/scripts/__pycache__" ]] || fail 'cross-ref manager was not securely restaged before bytecode handling'
# Restore the original runtime while the old checkpoint source is still retained.
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
unset FAKE_PRIOR_RUNNER_IMAGE FAKE_PRIOR_CONTROLLER_IMAGE FAKE_PRIOR_IMAGE_STATES
ln -sfn "$authority_active_release" "$root/opt/ci-fleet/current"
ln -sfn "$authority_active_manager" "$root/opt/ci-fleet/manager/current"
rm -rf "$cross_ref_runtime" "$cross_ref_manager"
git -C "$config_repo" reset -q --hard "$ref_one"
[[ ${CI_FLEET_TEST_STOP_AFTER_CROSS_REF_RESTAGE:-0} != 1 ]] || { printf 'CROSS_REF_RESTAGE_REGRESSION_OK\n'; exit 0; }

drift_policy() {
  python3 -c 'import json, pathlib, sys; path = pathlib.Path(sys.argv[1]); value = json.loads(path.read_text()); value["default-address-pools"][0]["size"] = 27; path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")' "$daemon_config"
}

# Equal wrapper and drain deadlines must leave timeout ownership with the
# nested installer, which unpauses before returning its ordinary failure.
timeout_ref=$(write_config active 2 2)
drift_policy
export CI_FLEET_COMMAND_TIMEOUT_SECONDS=1 CI_FLEET_DRAIN_TIMEOUT_SECONDS=1
export FAKE_TIMEOUT_LOG=$tmp/policy-timeout.log
export FAKE_RUNNER_STATE=$tmp/policy-timeout-runner
export FAKE_KEEP_RUNNER_ON_PAUSE=1
export FAKE_RELEASE_RUNNER_AFTER_DRAIN=1
: >"$FAKE_TIMEOUT_LOG"
: >"$FAKE_RUNNER_STATE"
timeout_output=$tmp/policy-timeout.out
set +e
"$installer" --upgrade "${base_args[@]}" --ref "$timeout_ref" >"$timeout_output" 2>&1
timeout_status=$?
set -e
[[ "$timeout_status" != 124 ]] || fail 'outer policy command stole the nested drain timeout status'
grep -Fq 'drain|2' "$FAKE_TIMEOUT_LOG" || fail "nested drain did not return its ordinary failure before the outer deadline: $(<"$FAKE_TIMEOUT_LOG")"
[[ ! -f "$FAKE_PAUSED_STATE" ]] || fail 'nested drain timeout returned with the controller paused'
unset FAKE_KEEP_RUNNER_ON_PAUSE FAKE_RUNNER_STATE FAKE_RELEASE_RUNNER_AFTER_DRAIN CI_FLEET_COMMAND_TIMEOUT_SECONDS
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null

# A failure after resume must still run one bounded rollback-drain.
drift_policy
post_resume_pause=$tmp/post-resume-pause
post_resume_result=$tmp/post-resume-result.json
post_resume_output=$tmp/post-resume.out
: >"$post_resume_pause"
: >"$post_resume_result"
: >"$FAKE_TIMEOUT_LOG"
export FAKE_PAUSE_SYSTEMCTL_ONCE=$post_resume_pause
CI_FLEET_TRANSACTION_RESULT_FD=7 "$installer" --upgrade "${base_args[@]}" --ref "$timeout_ref" 7>"$post_resume_result" >"$post_resume_output" 2>&1 &
post_resume_pid=$!
wait_for_file "$post_resume_pause.entered" 'post-resume rollback regression did not reach candidate activation'
printf 'restarting\n' >"$FAKE_CONTROLLER_STATUS_FILE"
: >"$post_resume_pause.continue"
set +e
wait "$post_resume_pid"
post_resume_status=$?
set -e
[[ "$post_resume_status" == 20 ]] || fail "post-resume failure returned $post_resume_status instead of 20: $(<"$post_resume_output")"
grep -Fxq 'rollback-drain|0' "$FAKE_TIMEOUT_LOG" || fail "post-resume rollback-drain did not complete inside its own deadline: $(<"$FAKE_TIMEOUT_LOG")"
[[ $(<"$post_resume_result") == '{"schema_version":1,"outcome":"rollback_verified"}' ]] || fail 'post-resume failure did not report verified rollback'
unset FAKE_PAUSE_SYSTEMCTL_ONCE CI_FLEET_COMMAND_TIMEOUT_SECONDS FAKE_TIMEOUT_LOG
export CI_FLEET_DRAIN_TIMEOUT_SECONDS=2

# Preserve A's durable recovery if B is hard-stopped after nested activation.
activate_cross_ref_incumbent
# Change B's reviewed policy while preserving A's exact verified rollback baseline.
interrupted_ref=$(write_config active 3 3 "$engine_ref" false present present 27)
interrupted_env=$tmp/interrupted-a.env
interrupted_state=$tmp/interrupted-a-state.json
interrupted_daemon=$tmp/interrupted-a-daemon.json
interrupted_marker=$tmp/interrupted-a-marker.json
cp "$root/etc/ci-fleet/ci-fleet.env" "$interrupted_env"
cp "$root/var/lib/ci-fleet/install-state.json" "$interrupted_state"
cp "$daemon_config" "$interrupted_daemon"
cp "$policy_marker" "$interrupted_marker"
interrupted_current=$(readlink "$root/opt/ci-fleet/current")
interrupted_manager=$(readlink "$root/opt/ci-fleet/manager/current")
interrupted_pause=$tmp/interrupted-policy-pause
: >"$interrupted_pause"
export FAKE_PAUSE_SYSTEMCTL_ONCE=$interrupted_pause
setsid "$installer" --upgrade "${base_args[@]}" --ref "$interrupted_ref" >"$tmp/interrupted-policy.out" 2>&1 &
interrupted_pid=$!
wait_for_file "$interrupted_pause.entered" 'interrupted recovery regression did not reach nested activation'
interrupted_recovery=$(find "$policy_checkpoint_dir" -mindepth 1 -maxdepth 1 -type d -name 'recovery.*')
[[ -n "$interrupted_recovery" && $(find "$policy_checkpoint_dir" -mindepth 1 -maxdepth 1 -type d -name 'recovery.*' | wc -l) == 1 ]] || fail 'interrupted policy apply did not retain one authoritative recovery'
interrupted_recovery_inode=$(stat -c %i "$interrupted_recovery")
mapfile -t interrupted_descendants < <(descendant_pids "$interrupted_pid")
kill -KILL -- "-$interrupted_pid" "${interrupted_descendants[@]}" 2>/dev/null || true
set +e
wait "$interrupted_pid"
set -e
deadline=$((SECONDS + 5))
for child in "${interrupted_descendants[@]}"; do
  while [[ -e "/proc/$child" ]]; do
    child_state=unknown
    if IFS= read -r child_stat <"/proc/$child/stat" 2>/dev/null; then
      child_state=${child_stat##*) }
      child_state=${child_state%% *}
    fi
    [[ "$child_state" == Z ]] && break
    ((SECONDS < deadline)) || fail "interrupted hard stop left child $child running (state $child_state)"
    sleep 0.05
  done
done
: >"$interrupted_pause.continue"
grep -Fxq 'CI_FLEET_MAX_RUNNERS=3' "$root/etc/ci-fleet/ci-fleet.env" || fail 'hard stop did not occur after B controller state was written'
interrupted_checkpoint=$(<"$interrupted_recovery/controller-checkpoint")
stale_checkpoint_release=$root/opt/ci-fleet/releases/$cross_ref_old
stale_checkpoint_manager=$root/opt/ci-fleet/manager/releases/$cross_ref_old
rm -rf "$stale_checkpoint_release" "$stale_checkpoint_manager"
cp -a "$(readlink -f "$root/opt/ci-fleet/current")" "$stale_checkpoint_release"
printf '%s\n' "$cross_ref_old" >"$stale_checkpoint_release/.ci-fleet-engine-ref"
chmod g+w "$stale_checkpoint_release/scripts" "$stale_checkpoint_release/scripts/docker-network-policy-adapter.sh"
refresh_release_digest "$stale_checkpoint_release"
cp -a "$(readlink -f "$root/opt/ci-fleet/manager/current")" "$stale_checkpoint_manager"
printf '%s\n' "$cross_ref_old" >"$stale_checkpoint_manager/.ci-fleet-engine-ref"
chmod g+w "$stale_checkpoint_manager/scripts" "$stale_checkpoint_manager/scripts/docker-network-policy-adapter.sh"
refresh_release_digest "$stale_checkpoint_manager"
ln -s releases "$root/opt/ci-fleet/release-aliases"
printf 'release-aliases/../releases/%s' "$engine_ref" >"$interrupted_checkpoint/current-link"
expect_failure 'pending network-policy controller checkpoint is invalid' "$installer" --upgrade "${base_args[@]}" --ref "$interrupted_ref"
rm "$root/opt/ci-fleet/release-aliases"
printf '../../unavailable-relative-release' >"$interrupted_checkpoint/current-link"
printf '%s\n' "$stale_checkpoint_release" >"$interrupted_checkpoint/release-target"
printf '%s\n' "$stale_checkpoint_manager" >"$interrupted_checkpoint/manager-target"
[[ $(readlink -f "$root/opt/ci-fleet/current") != "$stale_checkpoint_release" ]] || fail 'stale checkpoint release was still live'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") != "$stale_checkpoint_manager" ]] || fail 'stale checkpoint manager was still live'

# The alias refusal already repaired these sources; rearm the restage failure.
for pending_target in "$stale_checkpoint_release" "$stale_checkpoint_manager"; do
  chmod g+w "$pending_target/scripts" "$pending_target/scripts/docker-network-policy-adapter.sh"
  refresh_release_digest "$pending_target"
done
pending_fsync_daemon=$tmp/pending-fsync-daemon.json
pending_fsync_marker=$tmp/pending-fsync-marker.json
cp "$daemon_config" "$pending_fsync_daemon"
cp "$policy_marker" "$pending_fsync_marker"
export FAKE_FAIL_ATOMIC_DIRECTORY_FSYNC_ONCE=$tmp/pending-fsync-failure
: >"$FAKE_FAIL_ATOMIC_DIRECTORY_FSYNC_ONCE"
expect_failure 'pending network-policy controller checkpoint is invalid' "$installer" --upgrade "${base_args[@]}" --ref "$interrupted_ref"
unset FAKE_FAIL_ATOMIC_DIRECTORY_FSYNC_ONCE
cmp -s "$pending_fsync_daemon" "$daemon_config" || fail 'failed pending release restage mutated Docker network policy'
cmp -s "$pending_fsync_marker" "$policy_marker" || fail 'failed pending release restage mutated the policy checkpoint'
chmod g+w "$stale_checkpoint_release/scripts" "$stale_checkpoint_release/scripts/docker-network-policy-adapter.sh"
refresh_release_digest "$stale_checkpoint_release"

retry_pause=$tmp/interrupted-retry-pause
retry_result=$tmp/interrupted-retry-result.json
: >"$retry_pause"
: >"$retry_result"
FAKE_PAUSE_SYSTEMCTL_ONCE=$retry_pause CI_FLEET_TRANSACTION_RESULT_FD=7 "$installer" --upgrade "${base_args[@]}" --ref "$interrupted_ref" 7>"$retry_result" >"$tmp/interrupted-retry.out" 2>&1 &
retry_pid=$!
(wait_for_file "$retry_pause.entered" 'interrupted policy retry did not reach nested activation') || fail "interrupted policy retry did not reach nested activation: $(<"$tmp/interrupted-retry.out")"
for repaired_checkpoint_target in "$stale_checkpoint_release" "$stale_checkpoint_manager"; do
  if find "$repaired_checkpoint_target" \( -type d -o -type f \) -perm /022 -print -quit | grep -q .; then
    fail "pending checkpoint target remained permission-unsafe: $repaired_checkpoint_target"
  fi
done
[[ -f "$interrupted_checkpoint/current-link" && ! -L "$interrupted_checkpoint/current-link" \
  && $(stat -c %a "$interrupted_checkpoint/current-link") == 600 \
  && $(<"$interrupted_checkpoint/current-link") == "$stale_checkpoint_release" ]] || fail 'missing checkpoint current link was not atomically normalized'
[[ -z $(find "$interrupted_checkpoint" -maxdepth 1 -name '.current-link.*' -print -quit) ]] || fail 'checkpoint current-link staging file leaked'
[[ -d "$interrupted_recovery" && $(stat -c %i "$interrupted_recovery") == "$interrupted_recovery_inode" ]] || fail 'interrupted policy retry replaced the original recovery checkpoint'
[[ $(find "$policy_checkpoint_dir" -mindepth 1 -maxdepth 1 -type d -name 'recovery.*' | wc -l) == 1 ]] || fail 'interrupted policy retry created a second recovery checkpoint'
printf 'restarting\n' >"$FAKE_CONTROLLER_STATUS_FILE"
: >"$retry_pause.continue"
set +e
wait "$retry_pid"
retry_status=$?
set -e
[[ "$retry_status" == 20 && $(<"$retry_result") == '{"schema_version":1,"outcome":"rollback_verified"}' ]] || fail "interrupted policy retry did not roll back through the original checkpoint: $(<"$tmp/interrupted-retry.out")"
cmp -s "$interrupted_env" "$root/etc/ci-fleet/ci-fleet.env" || fail 'interrupted policy rollback restored B instead of A environment'
cmp -s "$interrupted_state" "$root/var/lib/ci-fleet/install-state.json" || fail 'interrupted policy rollback restored B instead of A install state'
cmp -s "$interrupted_daemon" "$daemon_config" || fail 'interrupted policy rollback did not restore A daemon.json'
cmp -s "$interrupted_marker" "$policy_marker" || fail 'interrupted policy rollback did not restore A policy marker'
[[ $(readlink "$root/opt/ci-fleet/current") == "$stale_checkpoint_release" && $(readlink "$root/opt/ci-fleet/manager/current") == "$stale_checkpoint_manager" ]] || fail 'interrupted policy rollback did not restore normalized checkpoint pointers'
ln -sfn "$interrupted_current" "$root/opt/ci-fleet/current"
ln -sfn "$interrupted_manager" "$root/opt/ci-fleet/manager/current"
unset FAKE_PAUSE_SYSTEMCTL_ONCE
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
unset FAKE_PRIOR_RUNNER_IMAGE FAKE_PRIOR_CONTROLLER_IMAGE FAKE_PRIOR_IMAGE_STATES
rm -rf "$stale_checkpoint_release" "$stale_checkpoint_manager"
[[ ${CI_FLEET_TEST_STOP_AFTER_PENDING_CHECKPOINT_REPAIR:-0} != 1 ]] || { printf 'PENDING_CHECKPOINT_REPAIR_REGRESSION_OK\n'; exit 0; }

# TERM only the outer installer while its nested resume is paused.
term_ref=$(write_config active 4 4 "$engine_ref" false present present 27)
term_daemon=$tmp/parent-term-daemon.json
term_marker=$tmp/parent-term-marker.json
term_env=$tmp/parent-term.env
term_state=$tmp/parent-term-state.json
cp "$daemon_config" "$term_daemon"
cp "$policy_marker" "$term_marker"
cp "$root/etc/ci-fleet/ci-fleet.env" "$term_env"
cp "$root/var/lib/ci-fleet/install-state.json" "$term_state"
term_current=$(readlink "$root/opt/ci-fleet/current")
term_manager=$(readlink "$root/opt/ci-fleet/manager/current")
parent_term_pause=$tmp/parent-only-term-pause
parent_term_result=$tmp/parent-only-term-result.json
: >"$parent_term_pause"
: >"$parent_term_result"
export FAKE_PAUSE_SYSTEMCTL_ONCE=$parent_term_pause
CI_FLEET_TRANSACTION_RESULT_FD=7 "$installer" --upgrade "${base_args[@]}" --ref "$term_ref" 7>"$parent_term_result" >"$tmp/parent-only-term.out" 2>&1 &
parent_term_pid=$!
wait_for_file "$parent_term_pause.entered" 'parent-only TERM regression did not reach nested activation'
mapfile -t parent_term_descendants < <(descendant_pids "$parent_term_pid")
kill -TERM "$parent_term_pid"
: >"$parent_term_pause.continue"
set +e
wait "$parent_term_pid"
parent_term_status=$?
set -e
[[ "$parent_term_status" == 20 ]] || fail "parent-only TERM returned $parent_term_status instead of 20: $(<"$tmp/parent-only-term.out")"
[[ $(wc -l <"$parent_term_result") == 1 && $(<"$parent_term_result") == '{"schema_version":1,"outcome":"rollback_verified"}' ]] || fail 'parent-only TERM did not emit exactly one rollback_verified result'
cmp -s "$term_daemon" "$daemon_config" || fail 'parent-only TERM did not restore daemon.json byte-for-byte'
cmp -s "$term_marker" "$policy_marker" || fail 'parent-only TERM did not restore the policy marker byte-for-byte'
cmp -s "$term_env" "$root/etc/ci-fleet/ci-fleet.env" || fail 'parent-only TERM did not restore the prior environment'
cmp -s "$term_state" "$root/var/lib/ci-fleet/install-state.json" || fail 'parent-only TERM did not restore the prior controller state'
[[ $(readlink "$root/opt/ci-fleet/current") == "$term_current" && $(readlink "$root/opt/ci-fleet/manager/current") == "$term_manager" ]] || fail 'parent-only TERM did not restore prior pointers'
for child in "${parent_term_descendants[@]}"; do
  [[ ! -e "/proc/$child" ]] || fail "parent-only TERM left child $child running"
done
unset FAKE_PAUSE_SYSTEMCTL_ONCE

# Cleanup failure after the verified generation is committed is not rollback.
post_commit_ref=$(write_config active 5 5)
drift_policy
post_commit_pause=$tmp/post-commit-pause
post_commit_result=$tmp/post-commit-result.json
post_commit_cleanup=$tmp/post-commit-cleanup-failure
: >"$post_commit_pause"
: >"$post_commit_result"
export FAKE_PAUSE_SYSTEMCTL_ONCE=$post_commit_pause
export FAKE_FAIL_RECOVERY_CLEANUP_ONCE=$post_commit_cleanup
export FAKE_POLICY_CHECKPOINT_DIR=$policy_checkpoint_dir
CI_FLEET_TRANSACTION_RESULT_FD=7 "$installer" --upgrade "${base_args[@]}" --ref "$post_commit_ref" 7>"$post_commit_result" >"$tmp/post-commit-cleanup.out" 2>&1 &
post_commit_pid=$!
wait_for_file "$post_commit_pause.entered" 'post-commit cleanup regression did not reach nested activation'
: >"$post_commit_cleanup"
: >"$post_commit_pause.continue"
set +e
wait "$post_commit_pid"
post_commit_status=$?
set -e
[[ "$post_commit_status" == 2 ]] || fail "post-commit cleanup failure returned $post_commit_status instead of original status 2: $(<"$tmp/post-commit-cleanup.out")"
[[ $(wc -l <"$post_commit_result") == 1 && $(<"$post_commit_result") == '{"schema_version":1,"outcome":"applied"}' ]] || fail 'post-commit cleanup failure did not emit exactly one applied result'
grep -Fxq 'CI_FLEET_MAX_RUNNERS=5' "$root/etc/ci-fleet/ci-fleet.env" || fail 'post-commit cleanup failure rolled back the candidate controller'
grep -Fxq 'CI_FLEET_MAX_RUNNERS=5' "$FAKE_CONTROLLER_ENV_FILE" || fail 'post-commit cleanup failure deactivated the candidate controller'
python3 - "$daemon_config" "$policy_marker" <<'PY' || fail 'post-commit cleanup failure left an uncommitted policy generation'
import hashlib, json, pathlib, sys
daemon = pathlib.Path(sys.argv[1]).read_bytes()
marker = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert marker["verified_generation"] == hashlib.sha256(daemon).hexdigest()
PY
unset FAKE_PAUSE_SYSTEMCTL_ONCE FAKE_FAIL_RECOVERY_CLEANUP_ONCE FAKE_POLICY_CHECKPOINT_DIR
expect_success "$installer" --install "${base_args[@]}" --ref "$post_commit_ref" >/dev/null
expect_success "$installer" --upgrade "${base_args[@]}" --ref "$ref_one" >/dev/null
unset FAKE_COMPOSE_LOG FAKE_TRANSACTION_LOG

git -C "$config_repo" commit -q --allow-empty -m 'missing manager upgrade fixture'
missing_manager_ref=$(git -C "$config_repo" rev-parse HEAD)
rm -f "$root/opt/ci-fleet/manager/current"
missing_manager_output=$(expect_success "$installer" --upgrade "${base_args[@]}" --ref "$missing_manager_ref")
grep -Fq 'CONVERGED mode=upgrade' <<<"$missing_manager_output" || fail 'missing manager pointer did not trigger convergence'
[[ -L "$root/opt/ci-fleet/manager/current" && $(readlink -f "$root/opt/ci-fleet/manager/current") == "$root/opt/ci-fleet/manager/releases/$engine_ref" ]] || fail 'upgrade did not recreate the manager current pointer'
ref_one=$missing_manager_ref
[[ ${CI_FLEET_TEST_STOP_AFTER_MISSING_MANAGER_POINTER:-0} != 1 ]] || { printf 'MISSING_MANAGER_POINTER_REGRESSION_OK\n'; exit 0; }
git -C "$config_repo" commit -q --allow-empty -m 'bytecode repair upgrade fixture'
repair_ref=$(git -C "$config_repo" rev-parse HEAD)
manager_cache="$root/opt/ci-fleet/manager/current/scripts/__pycache__"
mkdir "$manager_cache"
printf 'fixture\n' >"$manager_cache/desired_state.cpython-312.pyc"
repair_output=$(expect_success "$installer" --upgrade "${base_args[@]}" --ref "$repair_ref")
grep -Fq 'BYTECODE_REPAIR REPAIRED' <<<"$repair_output" || fail 'bytecode repair did not report recovery'
[[ ! -e "$manager_cache" ]] || fail 'bytecode repair retained the generated cache'
grep -Fq "CI_FLEET_CONFIG_REF=$repair_ref" "$root/etc/ci-fleet/ci-fleet.env" || fail 'bytecode repair upgrade did not advance to the requested configuration ref'
ref_one=$repair_ref
original_manager=$(readlink -f "$root/opt/ci-fleet/manager/current")
alias_manager=$root/opt/ci-fleet/manager/releases/prior-manager
cp -a "$original_manager" "$alias_manager"
ln -sfn "$alias_manager" "$root/opt/ci-fleet/manager/current"
alias_ref=$(<"$alias_manager/.ci-fleet-engine-ref")
alias_output=$(expect_success "$repo_root/scripts/repair-manager-bytecode-drift.py" \
  --lock-file "$root/run/ci-fleet-installer.lock" "$root/opt/ci-fleet/manager/current")
[[ "$alias_output" == "BYTECODE_REPAIR NO_CHANGE manager_ref=$alias_ref" ]] || fail "healthy manager alias returned the wrong result: $alias_output"
ln -sfn "$original_manager" "$root/opt/ci-fleet/manager/current"
rm -rf "$alias_manager"
[[ ${CI_FLEET_TEST_STOP_AFTER_MANAGER_ALIAS:-0} != 1 ]] || { printf 'MANAGER_ALIAS_REGRESSION_OK\n'; exit 0; }
repair_helper=$repo_root/scripts/repair-manager-bytecode-drift.py
bytecode_contract_failures=0
marker_manager=$tmp/bytecode-marker-manager
marker_release=$marker_manager/releases/prior-manager
mkdir -p "$marker_manager/releases"
cp -a "$original_manager" "$marker_release"
ln -s "$marker_release" "$marker_manager/current"
assert_malformed_repair_marker_rejected() {
  local marker_name=$1 position=$2 expected=$3 marker_file value cache_file cache_inode output result=0
  marker_file=$marker_release/$marker_name
  value=$(<"$marker_file")
  if [[ "$position" == leading ]]; then
    printf ' %s\n' "$value" >"$marker_file"
  else
    printf '%s \n' "$value" >"$marker_file"
  fi
  cache_file=$marker_release/scripts/__pycache__/desired_state.cpython-312.pyc
  mkdir -p "$(dirname "$cache_file")"
  printf 'fixture\n' >"$cache_file"
  cache_inode=$(stat -c %i "$cache_file")
  output=$tmp/bytecode-marker-${marker_name#*.}-$position.out
  if "$repair_helper" --lock-file "$root/run/ci-fleet-installer.lock" "$marker_manager/current" >"$output" 2>&1; then
    printf 'FAIL malformed %s %s whitespace was accepted: %s\n' "$marker_name" "$position" "$(<"$output")" >&2
    result=1
  elif ! grep -Fq "$expected" "$output"; then
    printf 'FAIL malformed %s %s whitespace returned the wrong error: %s\n' "$marker_name" "$position" "$(<"$output")" >&2
    result=1
  fi
  if [[ ! -f "$cache_file" || $(stat -c %i "$cache_file") != "$cache_inode" || $(<"$cache_file") != fixture ]]; then
    printf 'FAIL malformed %s %s whitespace mutated bytecode before rejection\n' "$marker_name" "$position" >&2
    result=1
  fi
  rm -rf "$marker_release/scripts/__pycache__"
  printf '%s\n' "$value" >"$marker_file"
  return "$result"
}
for marker_case in \
  '.ci-fleet-engine-ref|manager release marker is invalid' \
  '.ci-fleet-tree-sha256|manager release digest marker is invalid'; do
  IFS='|' read -r marker_name expected <<<"$marker_case"
  for position in leading trailing; do
    if ! assert_malformed_repair_marker_rejected "$marker_name" "$position" "$expected"; then
      bytecode_contract_failures=$((bytecode_contract_failures + 1))
    fi
  done
done
rm -rf "$marker_manager"

external_manager=$tmp/external-bytecode-manager
external_release=$external_manager/releases/prior-manager
aliased_manager=$tmp/aliased-bytecode-manager
mkdir -p "$external_manager/releases" "$aliased_manager"
cp -a "$original_manager" "$external_release"
ln -s "$external_manager/releases" "$aliased_manager/releases"
ln -s "$aliased_manager/releases/prior-manager" "$aliased_manager/current"
external_cache=$external_release/scripts/__pycache__/desired_state.cpython-312.pyc
mkdir -p "$(dirname "$external_cache")"
printf 'fixture\n' >"$external_cache"
external_cache_inode=$(stat -c %i "$external_cache")
external_output=$tmp/symlinked-releases-bytecode.out
external_result=0
if "$repair_helper" --lock-file "$root/run/ci-fleet-installer.lock" "$aliased_manager/current" >"$external_output" 2>&1; then
  printf 'FAIL symlinked manager releases directory was accepted: %s\n' "$(<"$external_output")" >&2
  external_result=1
elif ! grep -Fq 'manager releases directory is invalid' "$external_output"; then
  printf 'FAIL symlinked manager releases directory returned the wrong error: %s\n' "$(<"$external_output")" >&2
  external_result=1
fi
if [[ ! -f "$external_cache" || $(stat -c %i "$external_cache") != "$external_cache_inode" || $(<"$external_cache") != fixture ]]; then
  printf 'FAIL symlinked manager releases directory mutated external bytecode before rejection\n' >&2
  external_result=1
fi
if ((external_result != 0)); then bytecode_contract_failures=$((bytecode_contract_failures + 1)); fi
rm -rf "$aliased_manager" "$external_manager"

lock_manager=$tmp/inside-lock-manager
lock_release=$lock_manager/releases/prior-manager
mkdir -p "$lock_manager/releases"
cp -a "$original_manager" "$lock_release"
ln -s "$lock_release" "$lock_manager/current"
inside_lock=$lock_release/scripts/__pycache__/repair.cpython-312.pyc
mkdir -p "$(dirname "$inside_lock")"
printf 'fixture\n' >"$inside_lock"
inside_lock_inode=$(stat -c %i "$inside_lock")
exec 9<>"$inside_lock"
flock -n 9 || fail 'fixture could not acquire the inside-manager installer lock'
inside_lock_output=$tmp/inside-manager-lock.out
inside_lock_result=0
if CI_FLEET_INSTALLER_LOCK_FD=9 "$repair_helper" --lock-file "$inside_lock" "$lock_manager/current" >"$inside_lock_output" 2>&1; then
  printf 'FAIL lock inside manager release was accepted: %s\n' "$(<"$inside_lock_output")" >&2
  inside_lock_result=1
elif ! grep -Fq 'installer lock must be outside the manager release' "$inside_lock_output"; then
  printf 'FAIL lock inside manager release returned the wrong error: %s\n' "$(<"$inside_lock_output")" >&2
  inside_lock_result=1
fi
if [[ ! -f "$inside_lock" || $(stat -c %i "$inside_lock") != "$inside_lock_inode" || $(<"$inside_lock") != fixture ]]; then
  printf 'FAIL lock inside manager release changed before rejection\n' >&2
  inside_lock_result=1
fi
if [[ ! -e "$inside_lock" ]]; then
  mkdir -p "$(dirname "$inside_lock")"
  : >"$inside_lock"
fi
if (exec 8<>"$inside_lock"; flock -n 8); then
  printf 'FAIL a second process acquired the authoritative lock pathname while fd 9 remained held\n' >&2
  inside_lock_result=1
fi
flock -u 9
exec 9>&-
if ((inside_lock_result != 0)); then bytecode_contract_failures=$((bytecode_contract_failures + 1)); fi

dotdot_lock_parent=$lock_release/nonexistent-dotdot-parent
dotdot_lock=$dotdot_lock_parent/../../installer.lock
[[ ! -e "$dotdot_lock_parent" && ! -L "$dotdot_lock_parent" ]] || fail 'dotdot lock parent fixture already exists'
expect_success env -u CI_FLEET_INSTALLER_LOCK_FD "$repair_helper" --lock-file "$dotdot_lock" "$lock_manager/current" >/dev/null
[[ ! -e "$dotdot_lock_parent" && ! -L "$dotdot_lock_parent" ]] || fail 'normalized external lock created an intermediate directory inside the manager release'

standalone_lock_parent=$lock_release/nonexistent-lock-parent
standalone_lock=$standalone_lock_parent/nested/installer.lock
[[ ! -e "$standalone_lock_parent" && ! -L "$standalone_lock_parent" ]] || fail 'standalone lock parent fixture already exists'
expect_failure 'installer lock must be outside the manager release' \
  env -u CI_FLEET_INSTALLER_LOCK_FD "$repair_helper" --lock-file "$standalone_lock" "$lock_manager/current"
[[ ! -e "$standalone_lock_parent" && ! -L "$standalone_lock_parent" ]] || fail 'rejected standalone lock created its parent inside the manager release'
[[ ! -e "$standalone_lock" && ! -L "$standalone_lock" ]] || fail 'rejected standalone lock created a file inside the manager release'

standalone_lock_alias=$tmp/standalone-lock-alias
aliased_lock_parent=$lock_release/nonexistent-aliased-lock-parent
aliased_lock=$standalone_lock_alias/nonexistent-aliased-lock-parent/nested/installer.lock
ln -s "$lock_release" "$standalone_lock_alias"
[[ ! -e "$aliased_lock_parent" && ! -L "$aliased_lock_parent" ]] || fail 'aliased standalone lock parent fixture already exists'
expect_failure 'installer lock must be outside the manager release' \
  env -u CI_FLEET_INSTALLER_LOCK_FD "$repair_helper" --lock-file "$aliased_lock" "$lock_manager/current"
[[ ! -e "$aliased_lock_parent" && ! -L "$aliased_lock_parent" ]] || fail 'rejected aliased standalone lock created its parent inside the manager release'
[[ ! -e "$aliased_lock" && ! -L "$aliased_lock" ]] || fail 'rejected aliased standalone lock created a file inside the manager release'
rm -f "$standalone_lock_alias"
rm -rf "$lock_manager"

((bytecode_contract_failures == 0)) || fail "$bytecode_contract_failures bytecode repair contract regression(s) failed"

manager_cache="$root/opt/ci-fleet/manager/current/scripts/__pycache__"
mkdir "$manager_cache"
printf 'fixture\n' >"$manager_cache/desired_state.cpython-312.pyc"
printf 'not bytecode\n' >"$manager_cache/unexpected.txt"
expect_failure 'unsafe cache entry' "$repo_root/scripts/repair-manager-bytecode-drift.py" \
  --lock-file "$root/run/ci-fleet-installer.lock" "$root/opt/ci-fleet/manager/current"
[[ -f "$manager_cache/desired_state.cpython-312.pyc" && -f "$manager_cache/unexpected.txt" ]] || fail 'rejected bytecode repair mutated the manager release'
rm -rf "$manager_cache"
manager_health="$root/opt/ci-fleet/manager/current/scripts/healthcheck.sh"
cp -a "$manager_health" "$tmp/manager-healthcheck.sh"
printf '# non-cache drift\n' >>"$manager_health"
mkdir "$manager_cache"
printf 'fixture\n' >"$manager_cache/desired_state.cpython-312.pyc"
expect_failure 'manager release has drift beyond Python bytecode caches' \
  "$repo_root/scripts/repair-manager-bytecode-drift.py" \
  --lock-file "$root/run/ci-fleet-installer.lock" "$root/opt/ci-fleet/manager/current"
[[ -f "$manager_cache/desired_state.cpython-312.pyc" ]] || fail 'mixed-drift repair removed bytecode before rejecting other drift'
grep -Fq '# non-cache drift' "$manager_health" || fail 'mixed-drift repair changed the non-cache drift'
cp -a "$tmp/manager-healthcheck.sh" "$manager_health"
rm -rf "$manager_cache"
[[ ${CI_FLEET_TEST_STOP_AFTER_BYTECODE_REPAIR:-0} != 1 ]] || { printf 'BYTECODE_REPAIR_REGRESSION_OK\n'; exit 0; }
initial_manager=$(readlink -f "$root/opt/ci-fleet/manager/current")
assert_uninstall_manager_rejected_without_mutation() {
  local label=$1 expected=$2 snapshot=$tmp/uninstall-manager-$1-snapshot output=$tmp/uninstall-manager-$1.out
  export FAKE_COMPOSE_LOG=$tmp/uninstall-manager-$1-compose.log
  export FAKE_SYSTEMCTL_LOG=$tmp/uninstall-manager-$1-systemctl.log
  export FAKE_MV_LOG=$tmp/uninstall-manager-$1-mv.log
  : >"$FAKE_COMPOSE_LOG"
  : >"$FAKE_SYSTEMCTL_LOG"
  : >"$FAKE_MV_LOG"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" >"$snapshot"
  if "$installer" --uninstall >"$output" 2>&1; then fail "invalid uninstall manager pointer was accepted: $label"; fi
  grep -Fq "$expected" "$output" || fail "invalid uninstall manager pointer returned the wrong error: $label: $(<"$output")"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" | cmp -s "$snapshot" - || fail "invalid uninstall manager pointer mutated host files: $label"
  if grep -Eq '^(stop|build|up|down|rm|pause|unpause|kill|container-rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail "invalid uninstall manager pointer caused a Compose or Docker mutation: $label"; fi
  if grep -Eq '^(enable|disable|start|stop|daemon-reload)( |$)' "$FAKE_SYSTEMCTL_LOG"; then fail "invalid uninstall manager pointer caused a systemd mutation: $label"; fi
  [[ ! -s "$FAKE_MV_LOG" ]] || fail "invalid uninstall manager pointer replaced a link: $label"
  rm -rf "$snapshot"
  unset FAKE_COMPOSE_LOG FAKE_SYSTEMCTL_LOG FAKE_MV_LOG
}
ln -sfn "$root/opt/ci-fleet/manager/releases/missing" "$root/opt/ci-fleet/manager/current"
assert_uninstall_manager_rejected_without_mutation present-dangling 'a trusted complete canonical manager release is required to uninstall the running controller'
rm -f "$FAKE_DOCKER_STATE"
rm -f "$root/opt/ci-fleet/manager/current"
printf 'not a link\n' >"$root/opt/ci-fleet/manager/current"
assert_uninstall_manager_rejected_without_mutation absent-file 'manager current pointer is invalid'
rm -f "$root/opt/ci-fleet/manager/current"
mkdir "$root/opt/ci-fleet/manager/current"
assert_uninstall_manager_rejected_without_mutation absent-directory 'manager current pointer is invalid'
rmdir "$root/opt/ci-fleet/manager/current"
ln -sfn "$root/opt/ci-fleet/manager/releases/missing" "$root/opt/ci-fleet/manager/current"
export FAKE_ALL_RUNNER_STATE=$tmp/dangling-manager-uninstall-runner
: >"$FAKE_ALL_RUNNER_STATE"
dangling_manager_uninstall_output=$tmp/dangling-manager-uninstall.out
if ! "$installer" --uninstall >"$dangling_manager_uninstall_output" 2>&1; then
  fail "dangling-manager no-controller uninstall failed: $(<"$dangling_manager_uninstall_output")"
fi
grep -Fq 'UNINSTALL_OK' "$dangling_manager_uninstall_output" || fail 'dangling-manager no-controller uninstall did not complete'
[[ ! -f "$FAKE_ALL_RUNNER_STATE" ]] || fail 'dangling-manager no-controller uninstall did not remove inactive runners'
expect_success env BASH_ENV="$missing_recovery_tools_env" "$installer" --rollback >/dev/null
[[ ${CI_FLEET_TEST_STOP_AFTER_ROLLBACK_WITHOUT_GIT_TAR:-0} != 1 ]] || { printf 'ROLLBACK_WITHOUT_GIT_TAR_OK\n'; exit 0; }
ln -sfn "$initial_manager" "$root/opt/ci-fleet/manager/current"
rm -f "$FAKE_DOCKER_STATE"
incomplete_uninstall_manager=$root/opt/ci-fleet/manager/releases/incomplete-uninstall-manager
mkdir "$incomplete_uninstall_manager"
printf '%s\n' "$engine_ref" >"$incomplete_uninstall_manager/.ci-fleet-engine-ref"
ln -sfn "$incomplete_uninstall_manager" "$root/opt/ci-fleet/manager/current"
: >"$FAKE_ALL_RUNNER_STATE"
expect_failure 'a trusted complete canonical manager release is required to uninstall the running controller' "$installer" --uninstall
[[ -f "$FAKE_ALL_RUNNER_STATE" ]] || fail 'incomplete-manager no-controller uninstall removed runners before rejecting manager authority'
ln -sfn "$initial_manager" "$root/opt/ci-fleet/manager/current"
rm -rf "$incomplete_uninstall_manager"
rm -f "$FAKE_DOCKER_STATE"
raw_manager_release=${initial_manager}$'\n'
cp -a "$initial_manager" "$raw_manager_release"
python3 - "$root/opt/ci-fleet/manager/current" "$initial_manager" <<'PY'
import os
import sys

link, target = map(os.fsencode, sys.argv[1:])
os.unlink(link)
os.symlink(target + b"\n", link)
PY
: >"$FAKE_ALL_RUNNER_STATE"
expect_failure 'a trusted complete canonical manager release is required to uninstall the running controller' "$installer" --uninstall
[[ -f "$FAKE_ALL_RUNNER_STATE" ]] || fail 'raw-manager no-controller uninstall removed runners before rejecting manager authority'
ln -sfn "$initial_manager" "$root/opt/ci-fleet/manager/current"
rm -rf "$raw_manager_release"
unset FAKE_ALL_RUNNER_STATE
[[ ${CI_FLEET_TEST_STOP_AFTER_DANGLING_MANAGER_UNINSTALL:-0} != 1 ]] || { printf 'DANGLING_MANAGER_UNINSTALL_REGRESSION_OK\n'; exit 0; }
authority_active_release=$(readlink -f "$root/opt/ci-fleet/current")
authority_ref=$(write_config active 1 1)
export FAKE_COMPOSE_LOG=$tmp/incomplete-current-authority-compose.log
incomplete_current=$root/opt/ci-fleet/releases/incomplete-current
mkdir -p "$incomplete_current"
printf '%s\n' "$engine_ref" >"$incomplete_current/.ci-fleet-engine-ref"
chmod g+w "$incomplete_current"
ln -sfn "$incomplete_current" "$root/opt/ci-fleet/current"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'current pointer is invalid' "$installer" --upgrade "${base_args[@]}" --ref "$authority_ref"
if grep -Eq '^(stop|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'unsafe noncanonical current target caused an operational mutation'; fi
ln -sfn "$authority_active_release" "$root/opt/ci-fleet/current"
dangling_release_entry=$root/opt/ci-fleet/releases/2222222222222222222222222222222222222222
ln -s "$tmp/missing-release-entry" "$dangling_release_entry"
ln -sfn "$dangling_release_entry" "$root/opt/ci-fleet/current"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'current pointer is invalid' "$installer" --upgrade "${base_args[@]}" --ref "$authority_ref"
if grep -Eq '^(stop|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'dangling release-entry symlink caused an operational mutation'; fi
rm "$dangling_release_entry"
ln -sfn "$authority_active_release" "$root/opt/ci-fleet/current"
authority_checkpoint_output=$tmp/authority-checkpoint.out
export FAKE_FAIL_UP_ONCE=$tmp/authority-checkpoint-fail-up
: >"$FAKE_FAIL_UP_ONCE"
if "$installer" --upgrade "${base_args[@]}" --ref "$authority_ref" >"$authority_checkpoint_output" 2>&1; then
  fail 'authority checkpoint fixture unexpectedly succeeded'
fi
unset FAKE_FAIL_UP_ONCE
grep -Fq 'ROLLBACK_RESTORED' "$authority_checkpoint_output" || fail "authority checkpoint fixture did not roll back: $(<"$authority_checkpoint_output")"
authority_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$authority_checkpoint_output")
grep -Fxq "$authority_active_release" "$authority_checkpoint/release-target" || fail 'trusted checkpoint did not capture the active release'
authority_manager=$(<"$authority_checkpoint/manager-target")
for checkpoint_kind in release manager; do
  if [[ "$checkpoint_kind" == release ]]; then unsafe_target=$authority_active_release; else unsafe_target=$authority_manager; fi
  chmod g+w "$unsafe_target/scripts" "$unsafe_target/scripts/docker-network-policy-adapter.sh"
  refresh_release_digest "$unsafe_target"
  : >"$FAKE_COMPOSE_LOG"
  expect_failure "checkpoint $checkpoint_kind target is invalid" "$installer" --rollback
  [[ -f "$FAKE_DOCKER_STATE" ]] || fail "unsafe checkpoint $checkpoint_kind target stopped the controller"
  if grep -Eq '^(stop|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail "unsafe checkpoint $checkpoint_kind target caused an operational mutation"; fi
  chmod g-w "$unsafe_target/scripts" "$unsafe_target/scripts/docker-network-policy-adapter.sh"
  refresh_release_digest "$unsafe_target"
done
escaped_cleanup=$tmp/escaped-cleanup.sh
saved_cleanup=$tmp/saved-cleanup.sh
cp -p "$authority_active_release/scripts/cleanup.sh" "$escaped_cleanup"
cp -p "$authority_active_release/scripts/cleanup.sh" "$saved_cleanup"
rm "$authority_active_release/scripts/cleanup.sh"
ln -s "$escaped_cleanup" "$authority_active_release/scripts/cleanup.sh"
refresh_release_digest "$authority_active_release"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'checkpoint release target is invalid' "$installer" --rollback
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'external release symlink stopped the controller'
if grep -Eq '^(stop|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'external release symlink caused an operational mutation'; fi
rm "$authority_active_release/scripts/cleanup.sh"
mv "$saved_cleanup" "$authority_active_release/scripts/cleanup.sh"
refresh_release_digest "$authority_active_release"
printf '%s' "$incomplete_current" >"$authority_checkpoint/current-link"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'checkpoint current target is invalid' "$installer" --rollback
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'invalid checkpoint current target stopped the controller'
if grep -Eq '^(stop|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'invalid checkpoint current target caused an operational mutation'; fi
python3 - "$authority_checkpoint/current-link" "$authority_active_release" <<'PY'
import os
import sys

with open(os.fsencode(sys.argv[1]), "wb") as output:
    output.write(os.fsencode(sys.argv[2]) + b"\n")
PY
: >"$FAKE_COMPOSE_LOG"
expect_failure 'checkpoint current target is invalid' "$installer" --rollback
if grep -Eq '^(stop|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'newline checkpoint current target caused an operational mutation'; fi
printf 'releases/%s' "${authority_active_release##*/}" >"$authority_checkpoint/current-link"
expect_success "$installer" --rollback >/dev/null
[[ $(readlink "$root/opt/ci-fleet/current") == "$authority_active_release" ]] || fail 'relative checkpoint current target was not normalized to absolute authority'
legacy_checkpoint_manager=$root/opt/ci-fleet/manager/releases/prior-manager
cp -a "$authority_manager" "$legacy_checkpoint_manager"
legacy_checkpoint_manager_ref=$(<"$legacy_checkpoint_manager/.ci-fleet-engine-ref")
rm -rf "$authority_manager"
printf '%s\n' "$legacy_checkpoint_manager" >"$authority_checkpoint/manager-target"
expect_success "$installer" --rollback >/dev/null
[[ $(readlink "$root/opt/ci-fleet/manager/current") == "$root/opt/ci-fleet/manager/releases/$legacy_checkpoint_manager_ref" ]] || fail 'legacy checkpoint manager target was not normalized to canonical authority'
rm -rf "$legacy_checkpoint_manager"
printf '%s\n' "$root/opt/ci-fleet/manager/releases/$legacy_checkpoint_manager_ref" >"$authority_checkpoint/manager-target"
legacy_release_fallback=$root/opt/ci-fleet/manager/releases/prior-runtime-fallback
cp -a "$root/opt/ci-fleet/manager/releases/$legacy_checkpoint_manager_ref" "$legacy_release_fallback"
rm -rf "$authority_active_release"
printf '%s\n' "$legacy_release_fallback" >"$authority_checkpoint/release-target"
printf '%s' "$root/opt/ci-fleet/releases/missing-legacy-runtime" >"$authority_checkpoint/current-link"
installed_manager_installer=$root/opt/ci-fleet/manager/current/scripts/install-worker-controller.sh
normalization_current=$(readlink "$root/opt/ci-fleet/current")
export FAKE_FAIL_VALIDATED_CURRENT_WRITE_ONCE=$tmp/validated-current-write-failure
export FAKE_VALIDATED_CURRENT_VALUE=$root/opt/ci-fleet/releases/$legacy_checkpoint_manager_ref
: >"$FAKE_FAIL_VALIDATED_CURRENT_WRITE_ONCE"
expect_failure 'checkpoint current target normalization failed' env BASH_ENV="$fake_printf_env" "$installed_manager_installer" --rollback
unset FAKE_FAIL_VALIDATED_CURRENT_WRITE_ONCE FAKE_VALIDATED_CURRENT_VALUE
[[ $(readlink "$root/opt/ci-fleet/current") == "$normalization_current" ]] || fail 'failed current target normalization installed a partial rollback pointer'
[[ ${CI_FLEET_TEST_STOP_AFTER_CURRENT_TARGET_NORMALIZATION_FAILURE:-0} != 1 ]] || { printf 'CURRENT_TARGET_NORMALIZATION_FAILURE_REGRESSION_OK\n'; exit 0; }
expect_success "$installed_manager_installer" --rollback >/dev/null
[[ $(readlink "$root/opt/ci-fleet/current") == "$root/opt/ci-fleet/releases/$legacy_checkpoint_manager_ref" ]] || fail 'legacy checkpoint release fallback was not restaged to canonical runtime authority'
rm -rf "$legacy_release_fallback"
printf '%s\n' "$incomplete_current" >"$authority_checkpoint/release-target"
printf '2\n' >"$authority_checkpoint/format-version"
rm -f "$authority_checkpoint/current-link" "$authority_checkpoint/current-absent"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'checkpoint release target is invalid' "$installer" --rollback
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'invalid checkpoint release target stopped the controller'
if grep -Eq '^(stop|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'invalid checkpoint release target caused an operational mutation'; fi
rm -rf "$authority_checkpoint" "$incomplete_current"
unset FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_EXECUTABLE_AUTHORITY:-0} != 1 ]] || { printf 'EXECUTABLE_AUTHORITY_REGRESSION_OK\n'; exit 0; }
pointer_ref=$(write_config active 2 2)
absolute_dangling_target=$root/opt/ci-fleet/releases/absolute-dangling-target
ln -sfn "$absolute_dangling_target" "$root/opt/ci-fleet/current"
export FAKE_FAIL_UP_ONCE=$tmp/absolute-dangling-fail-up
: >"$FAKE_FAIL_UP_ONCE"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$pointer_ref"
unset FAKE_FAIL_UP_ONCE
[[ $(readlink -f "$root/opt/ci-fleet/current") == "$authority_active_release" ]] || fail 'automatic rollback did not normalize the absolute dangling current link to trusted fallback authority'
relative_dangling_target=../../unavailable-relative-release
ln -sfn "$relative_dangling_target" "$root/opt/ci-fleet/current"
relative_pointer_ref=$(write_config active 3 3)
export FAKE_FAIL_UP_ONCE=$tmp/relative-dangling-fail-up
: >"$FAKE_FAIL_UP_ONCE"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$relative_pointer_ref"
unset FAKE_FAIL_UP_ONCE
[[ $(readlink -f "$root/opt/ci-fleet/current") == "$authority_active_release" ]] || fail 'automatic rollback did not normalize the relative dangling current link to trusted fallback authority'
raw_current_target=$tmp/raw-current-target
python3 - "$root/opt/ci-fleet/current" "$raw_current_target" <<'PY'
import os
import sys

link, expected = map(os.fsencode, sys.argv[1:])
target = b"../../unavailable-raw-release\n"
os.unlink(link)
os.symlink(target, link)
with open(expected, "wb") as output:
    output.write(target)
PY
export FAKE_FAIL_UP_ONCE=$tmp/raw-current-fail-up
export FAKE_MV_LOG=$tmp/raw-current-mv.log
: >"$FAKE_FAIL_UP_ONCE"
: >"$FAKE_MV_LOG"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$relative_pointer_ref"
unset FAKE_FAIL_UP_ONCE
[[ $(readlink -f "$root/opt/ci-fleet/current") == "$authority_active_release" ]] || fail 'automatic rollback did not normalize a dangling current pointer to trusted fallback authority'
python3 - "$FAKE_MV_LOG" "$root/opt/ci-fleet/current" <<'PY' || fail 'rollback current replacement was not an atomic same-parent mv -Tf'
import os
import sys

log, current = sys.argv[1:]
for line in open(log, encoding="utf-8"):
    source, destination = line.rstrip("\n").split("|", 1)
    if destination == current and os.path.basename(source).startswith(".current.rollback."):
        raise SystemExit(0 if os.path.dirname(source) == os.path.dirname(destination) else 1)
raise SystemExit(1)
PY
unset FAKE_MV_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_RAW_CURRENT_POINTER:-0} != 1 ]] || { printf 'RAW_CURRENT_POINTER_REGRESSION_OK\n'; exit 0; }
rm -f "$root/opt/ci-fleet/current"
absent_pointer_ref=$(write_config active 4 4)
export FAKE_FAIL_UP_ONCE=$tmp/absent-current-fail-up
: >"$FAKE_FAIL_UP_ONCE"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$absent_pointer_ref"
unset FAKE_FAIL_UP_ONCE
[[ ! -e "$root/opt/ci-fleet/current" && ! -L "$root/opt/ci-fleet/current" ]] || fail 'rollback did not restore absent current state'
pointer_checkpoint=$(find "$root/var/lib/ci-fleet/checkpoints" -mindepth 1 -maxdepth 1 -type d ! -name '.checkpoint.staging.*' -printf '%T@ %p\n' | sort -nr | awk 'NR == 1 {print $2}')
assert_checkpoint_rejected_without_mutation() {
  local label=$1 expected=$2 snapshot=$tmp/checkpoint-$1-snapshot output=$tmp/checkpoint-$1.out
  export FAKE_COMPOSE_LOG=$tmp/current-checkpoint-$1-compose.log
  export FAKE_SYSTEMCTL_LOG=$tmp/current-checkpoint-$1-systemctl.log
  export FAKE_MV_LOG=$tmp/current-checkpoint-$1-mv.log
  : >"$FAKE_COMPOSE_LOG"
  : >"$FAKE_SYSTEMCTL_LOG"
  : >"$FAKE_MV_LOG"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" >"$snapshot"
  if "$installer" --rollback >"$output" 2>&1; then
    fail "invalid checkpoint was accepted: $label"
  fi
  grep -Fq "$expected" "$output" || fail "invalid checkpoint returned the wrong error: $label: $(<"$output")"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" | cmp -s "$snapshot" - || fail "invalid checkpoint mutated host files: $label"
  if grep -Eq '^(stop|build|up|down|rm|pause|unpause|kill|container-rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then
    fail "invalid checkpoint caused a Compose or Docker mutation: $label"
  fi
  if grep -Eq '^(enable|disable|start|stop|daemon-reload)( |$)' "$FAKE_SYSTEMCTL_LOG"; then fail "invalid checkpoint caused a systemd mutation: $label"; fi
  [[ ! -s "$FAKE_MV_LOG" ]] || fail "invalid checkpoint replaced a link: $label"
  rm -rf "$snapshot"
  unset FAKE_COMPOSE_LOG FAKE_SYSTEMCTL_LOG FAKE_MV_LOG
}
rm -f "$pointer_checkpoint/current-absent"
printf '%s' '../../mode-invalid-target' >"$pointer_checkpoint/current-link"
chmod 0644 "$pointer_checkpoint/current-link"
assert_checkpoint_rejected_without_mutation current-mode 'checkpoint current state is invalid'
chmod 0600 "$pointer_checkpoint/current-link"
if [[ $(id -u) == 0 ]]; then
  chown 1 "$pointer_checkpoint/current-link"
  assert_checkpoint_rejected_without_mutation current-owner 'checkpoint current state is invalid'
  chown 0 "$pointer_checkpoint/current-link"
fi
: >"$pointer_checkpoint/current-link"
assert_checkpoint_rejected_without_mutation current-empty 'checkpoint current state is invalid'
python3 - "$pointer_checkpoint/current-link" <<'PY'
import os
import sys

with open(os.fsencode(sys.argv[1]), "wb") as output:
    output.write(b"x" * 4097)
PY
assert_checkpoint_rejected_without_mutation current-excessive 'checkpoint current state is invalid'
rm -f "$pointer_checkpoint/current-link"
mkdir "$pointer_checkpoint/current-link"
assert_checkpoint_rejected_without_mutation current-type 'checkpoint current state is invalid'
rmdir "$pointer_checkpoint/current-link"
: >"$pointer_checkpoint/current-absent"
chmod 0600 "$pointer_checkpoint/current-absent"
printf '%s' '../../both-target' >"$pointer_checkpoint/current-link"
chmod 0600 "$pointer_checkpoint/current-link"
assert_checkpoint_rejected_without_mutation current-both 'checkpoint current state is invalid'
rm -f "$pointer_checkpoint/current-link" "$pointer_checkpoint/current-absent"
assert_checkpoint_rejected_without_mutation current-neither 'checkpoint current state is invalid'
: >"$pointer_checkpoint/current-absent"
chmod 0600 "$pointer_checkpoint/current-absent"
[[ ${CI_FLEET_TEST_STOP_AFTER_MALFORMED_CURRENT_POINTER:-0} != 1 ]] || { printf 'MALFORMED_CURRENT_POINTER_REGRESSIONS_OK\n'; exit 0; }
fallback_checkpoint=$root/var/lib/ci-fleet/checkpoints/format-two-fallback-authority
cp -a "$pointer_checkpoint" "$fallback_checkpoint"
printf '2\n' >"$fallback_checkpoint/format-version"
rm -f "$fallback_checkpoint/current-link" "$fallback_checkpoint/current-absent" "$fallback_checkpoint/release-target"
printf '%s\n' "$authority_active_release" >"$fallback_checkpoint/fallback-release"
chmod 0600 "$fallback_checkpoint/format-version" "$fallback_checkpoint/fallback-release"
touch "$fallback_checkpoint/.complete"
assert_checkpoint_rejected_without_mutation fallback-only 'checkpoint fallback release is unsupported'
printf '%s\n' "$authority_active_release" >"$fallback_checkpoint/release-target"
chmod 0600 "$fallback_checkpoint/release-target"
assert_checkpoint_rejected_without_mutation release-and-fallback 'checkpoint fallback release is unsupported'
rm -f "$fallback_checkpoint/fallback-release"
printf '%s\n%s\n' "$authority_active_release" "$authority_active_release" >"$fallback_checkpoint/release-target"
assert_checkpoint_rejected_without_mutation duplicate-release-target 'checkpoint release target is invalid'
rm -rf "$fallback_checkpoint"
[[ ${CI_FLEET_TEST_STOP_AFTER_FALLBACK_AUTHORITY:-0} != 1 ]] || { printf 'FALLBACK_AUTHORITY_REGRESSIONS_OK\n'; exit 0; }
format_two_baseline=$tmp/format-two-no-target-baseline
cp -a "$root" "$format_two_baseline"
expect_success "$installer" --upgrade "${base_args[@]}" --ref "$without_policy_ref" >/dev/null
format_two_no_target=$root/var/lib/ci-fleet/checkpoints/format-two-no-target
cp -a "$pointer_checkpoint" "$format_two_no_target"
printf '2\n' >"$format_two_no_target/format-version"
chmod 0600 "$format_two_no_target/format-version"
rm -f "$format_two_no_target/current-link" "$format_two_no_target/current-absent" "$format_two_no_target/release-target" \
  "$format_two_no_target/fallback-release" "$format_two_no_target/ci-fleet.env" "$format_two_no_target/image-ids.env" "$format_two_no_target/manager-target"
rm -f "$format_two_no_target/systemd/"*
touch "$format_two_no_target/.complete"
format_two_dangling_target=../../uncheckpointed-format-two-release
ln -sfn "$format_two_dangling_target" "$root/opt/ci-fleet/current"
rm -f "$FAKE_DOCKER_STATE" "$FAKE_CONTROLLER_STATUS_FILE"
export FAKE_COMPOSE_LOG=$tmp/format-two-no-target-compose.log
: >"$FAKE_COMPOSE_LOG"
expect_success "$installer" --rollback >/dev/null
[[ ! -e "$root/opt/ci-fleet/current" && ! -L "$root/opt/ci-fleet/current" ]] || fail 'format-2 checkpoint without release-target retained a dangling live current link'
if grep -Eq '^(build|up|stop|pause|unpause|kill|down|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'format-2 checkpoint without release-target used an uncheckpointed release'; fi
rm -rf "$root"
cp -a "$format_two_baseline" "$root"
: >"$FAKE_DOCKER_STATE"
unset FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_FORMAT_TWO_NO_TARGET:-0} != 1 ]] || { printf 'FORMAT_TWO_NO_TARGET_REGRESSION_OK\n'; exit 0; }
printf 'not a link\n' >"$root/opt/ci-fleet/current"
export FAKE_COMPOSE_LOG=$tmp/non-symlink-current-compose.log
: >"$FAKE_COMPOSE_LOG"
expect_failure 'current pointer must be a symlink or absent' "$installer" --upgrade "${base_args[@]}" --ref "$absent_pointer_ref"
if grep -Eq '^(stop|build|up|down|rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'non-symlink current caused an operational mutation'; fi
rm -f "$root/opt/ci-fleet/current"
unset FAKE_COMPOSE_LOG
if [[ $(id -u) == 0 ]]; then
  live_owner_snapshot=$tmp/live-current-owner-snapshot
  export FAKE_COMPOSE_LOG=$tmp/live-current-owner-compose.log
  export FAKE_SYSTEMCTL_LOG=$tmp/live-current-owner-systemctl.log
  export FAKE_MV_LOG=$tmp/live-current-owner-mv.log
  : >"$FAKE_COMPOSE_LOG"
  : >"$FAKE_SYSTEMCTL_LOG"
  : >"$FAKE_MV_LOG"
  ln -s ../../unavailable-owner-target "$root/opt/ci-fleet/current"
  chown -h 1 "$root/opt/ci-fleet/current"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" >"$live_owner_snapshot"
  expect_failure 'current pointer is invalid' "$installer" --upgrade "${base_args[@]}" --ref "$absent_pointer_ref"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" | cmp -s "$live_owner_snapshot" - || fail 'wrong-owner live current pointer mutated host files'
  if grep -Eq '^(stop|build|up|down|rm|pause|unpause|kill|container-rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'wrong-owner live current pointer caused a Compose or Docker mutation'; fi
  if grep -Eq '^(enable|disable|start|stop|daemon-reload)( |$)' "$FAKE_SYSTEMCTL_LOG"; then fail 'wrong-owner live current pointer caused a systemd mutation'; fi
  [[ ! -s "$FAKE_MV_LOG" ]] || fail 'wrong-owner live current pointer replaced a link'
  chown -h 0 "$root/opt/ci-fleet/current"
  rm -f "$root/opt/ci-fleet/current"
  rm -rf "$live_owner_snapshot"
  unset FAKE_COMPOSE_LOG FAKE_SYSTEMCTL_LOG FAKE_MV_LOG
fi
manager_ref=$(write_config active 5 5)
assert_invalid_live_manager() {
  local label=$1 snapshot=$tmp/manager-$1-snapshot output=$tmp/manager-$1.out
  export FAKE_COMPOSE_LOG=$tmp/manager-$1-compose.log
  export FAKE_SYSTEMCTL_LOG=$tmp/manager-$1-systemctl.log
  export FAKE_MV_LOG=$tmp/manager-$1-mv.log
  : >"$FAKE_COMPOSE_LOG"
  : >"$FAKE_SYSTEMCTL_LOG"
  : >"$FAKE_MV_LOG"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" >"$snapshot"
  if "$installer" --upgrade "${base_args[@]}" --ref "$manager_ref" >"$output" 2>&1; then fail "invalid manager pointer was accepted: $label"; fi
  grep -Fq 'manager current pointer is invalid' "$output" || fail "invalid manager pointer returned the wrong error: $label: $(<"$output")"
  "$REAL_PYTHON3" "$repo_root/scripts/fixture_manifest.py" "$root" | cmp -s "$snapshot" - || fail "invalid manager pointer mutated host files: $label"
  if grep -Eq '^(stop|build|up|down|rm|pause|unpause|kill|container-rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail "invalid manager pointer caused a Compose or Docker mutation: $label"; fi
  if grep -Eq '^(enable|disable|start|stop|daemon-reload)( |$)' "$FAKE_SYSTEMCTL_LOG"; then fail "invalid manager pointer caused a systemd mutation: $label"; fi
  [[ ! -s "$FAKE_MV_LOG" ]] || fail "invalid manager pointer replaced a link: $label"
  rm -rf "$snapshot"
  unset FAKE_COMPOSE_LOG FAKE_SYSTEMCTL_LOG FAKE_MV_LOG
}
manager_dangling_target=$root/opt/ci-fleet/manager/releases/dangling-manager
ln -sfn "$manager_dangling_target" "$root/opt/ci-fleet/manager/current"
assert_invalid_live_manager dangling
manager_incomplete=$root/opt/ci-fleet/manager/releases/incomplete-manager
mkdir -p "$manager_incomplete"
printf '%s\n' "$engine_ref" >"$manager_incomplete/.ci-fleet-engine-ref"
ln -sfn "$manager_incomplete" "$root/opt/ci-fleet/manager/current"
assert_invalid_live_manager incomplete
rm -f "$root/opt/ci-fleet/manager/current"
printf 'not a link\n' >"$root/opt/ci-fleet/manager/current"
assert_invalid_live_manager non-symlink
rm -f "$root/opt/ci-fleet/manager/current"
ln -s "$authority_active_release" "$root/opt/ci-fleet/manager/current"
assert_invalid_live_manager out-of-scope
ln -sfn "$root/opt/ci-fleet/manager/releases/$engine_ref" "$root/opt/ci-fleet/manager/current"
rm -rf "$manager_incomplete"
[[ ${CI_FLEET_TEST_STOP_AFTER_MANAGER_POINTER:-0} != 1 ]] || { printf 'MANAGER_POINTER_REGRESSION_OK\n'; exit 0; }
rm -f "$root/opt/ci-fleet/current" "$root/opt/ci-fleet/manager/current" "$FAKE_DOCKER_STATE" "$FAKE_CONTROLLER_STATUS_FILE"
export FAKE_RUNNER_STATE_ONCE=$tmp/no-release-active-orphan
export FAKE_COMPOSE_LOG=$tmp/no-release-active-orphan-compose.log
: >"$FAKE_RUNNER_STATE_ONCE"
: >"$FAKE_COMPOSE_LOG"
no_release_active_orphan_output=$tmp/no-release-active-orphan.out
if ! "$installer" --uninstall >"$no_release_active_orphan_output" 2>&1; then
  grep -Fq 'container-rm-blocked-running|rm managed-runner' "$FAKE_COMPOSE_LOG" || fail "no-release active-orphan uninstall failed without refusing to remove the running runner: $(<"$no_release_active_orphan_output")"
  fail "no-release uninstall tried to remove an active orphan instead of waiting: $(<"$no_release_active_orphan_output")"
fi
grep -Fq 'DRAIN_OK managed_runners=0' "$no_release_active_orphan_output" || fail 'no-release active-orphan uninstall omitted drain evidence'
grep -Fq 'UNINSTALL_OK' "$no_release_active_orphan_output" || fail 'no-release active-orphan uninstall did not complete'
[[ ! -f "$FAKE_RUNNER_STATE_ONCE" ]] || fail 'no-release uninstall did not wait for the active orphan'
if grep -Fq 'container-rm-blocked-running|' "$FAKE_COMPOSE_LOG"; then fail 'no-release uninstall tried to remove the active orphan'; fi
expect_success "$installer" --rollback >/dev/null
unset FAKE_RUNNER_STATE_ONCE FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_NO_RELEASE_ACTIVE_ORPHAN:-0} != 1 ]] || { printf 'NO_RELEASE_ACTIVE_ORPHAN_REGRESSION_OK\n'; exit 0; }
# Rollback can restart retained active source; restore absence for the next case.
rm -f "$FAKE_DOCKER_STATE" "$FAKE_CONTROLLER_STATUS_FILE"
export FAKE_ALL_RUNNER_STATE=$tmp/no-release-inactive-runner
export FAKE_FAIL_CONTAINER_RM_ONCE=$tmp/no-release-fail-container-rm
: >"$FAKE_ALL_RUNNER_STATE"
: >"$FAKE_FAIL_CONTAINER_RM_ONCE"
no_release_failure_output=$tmp/no-release-uninstall-failure.out
if "$installer" --uninstall >"$no_release_failure_output" 2>&1; then
  fail 'no-release uninstall ignored inactive runner removal failure'
fi
grep -Fq 'CHECKPOINT_CREATED' "$no_release_failure_output" || fail "no-release runner removal failure omitted checkpoint evidence: $(<"$no_release_failure_output")"
grep -Fq 'ROLLBACK_RESTORED' "$no_release_failure_output" || fail "no-release runner removal failure did not roll back: $(<"$no_release_failure_output")"
if grep -Fq 'UNINSTALL_OK' "$no_release_failure_output"; then fail 'no-release runner removal failure reported successful uninstall'; fi
no_release_failure_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$no_release_failure_output")
[[ -f "$no_release_failure_checkpoint/.complete" ]] || fail 'no-release runner removal failure did not preserve its complete checkpoint'
[[ -f "$root/var/lib/ci-fleet/install-state.json" && -f "$root/etc/systemd/system/ci-fleet-health.service" ]] || fail 'no-release runner removal failure deleted managed state before rollback'
rm -f "$FAKE_DOCKER_STATE" "$FAKE_CONTROLLER_STATUS_FILE"
: >"$FAKE_ALL_RUNNER_STATE"
no_release_output=$(expect_success "$installer" --uninstall)
grep -Fq 'UNINSTALL_OK' <<<"$no_release_output" || fail 'no-release uninstall did not complete'
[[ ! -f "$FAKE_ALL_RUNNER_STATE" ]] || fail 'no-release uninstall retained an inactive managed runner'
expect_success "$installer" --rollback >/dev/null
no_release_checkpoint=$(find "$root/var/lib/ci-fleet/checkpoints" -mindepth 1 -maxdepth 1 -type d ! -name '.checkpoint.staging.*' -printf '%T@ %p\n' | sort -nr | awk 'NR == 1 {print $2}')
printf '%s\n' "$authority_active_release" >"$no_release_checkpoint/manager-target"
chmod 600 "$no_release_checkpoint/manager-target"
export FAKE_COMPOSE_LOG=$tmp/invalid-checkpoint-manager-compose.log
: >"$FAKE_COMPOSE_LOG"
assert_checkpoint_rejected_without_mutation checkpoint-manager 'checkpoint manager target is invalid'
rm -f "$no_release_checkpoint/manager-target"
unset FAKE_COMPOSE_LOG
ln -sfn "$authority_active_release" "$root/opt/ci-fleet/current"
ln -sfn "$root/opt/ci-fleet/manager/releases/$engine_ref" "$root/opt/ci-fleet/manager/current"
: >"$FAKE_DOCKER_STATE"
unset FAKE_ALL_RUNNER_STATE FAKE_FAIL_CONTAINER_RM_ONCE
[[ ${CI_FLEET_TEST_STOP_AFTER_NO_RELEASE_UNINSTALL:-0} != 1 ]] || { printf 'NO_RELEASE_UNINSTALL_REGRESSION_OK\n'; exit 0; }
[[ ${CI_FLEET_TEST_STOP_AFTER_CURRENT_POINTER:-0} != 1 ]] || { printf 'CURRENT_POINTER_REGRESSION_OK\n'; exit 0; }
fresh_format_marker=$fresh_checkpoint/format-version
[[ -f "$fresh_format_marker" && ! -L "$fresh_format_marker" && $(stat -c '%u:%a:%s' "$fresh_format_marker") == "$(id -u):600:2" && $(<"$fresh_format_marker") == 3 ]] || fail 'fresh checkpoint lacks the exact root-owned mode-0600 format marker'
[[ -f "$fresh_checkpoint/current-absent" && ! -L "$fresh_checkpoint/current-absent" && $(stat -c '%u:%a:%s' "$fresh_checkpoint/current-absent") == "$(id -u):600:0" && ! -e "$fresh_checkpoint/current-link" && ! -L "$fresh_checkpoint/current-link" ]] || fail 'fresh checkpoint did not record exactly one absent current state'
[[ ! -e "$fresh_checkpoint/ci-fleet.env" && ! -e "$fresh_checkpoint/image-ids.env" ]] || fail 'fresh checkpoint stored prior managed image state'
install_state=$root/var/lib/ci-fleet/install-state.json
chmod 644 "$install_state"
expect_failure 'install state must be owned by root with mode 0600' env CI_FLEET_INSTALL_STATE_FILE="$install_state" CI_FLEET_INSTALLER="$installer" "$repo_root/scripts/check-installed-state.sh"
expect_failure 'DRIFT install_state' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ $(stat -c %a "$install_state") == 600 ]] || fail 'convergence did not repair install-state mode'
rendered_env=$root/etc/ci-fleet/ci-fleet.env
chmod 644 "$rendered_env"
expect_failure 'DRIFT rendered_environment' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_failure 'rendered environment must be owned by root with mode 0600' "$installer" --install "${base_args[@]}" --ref "$ref_one"
[[ $(stat -c %a "$rendered_env") == 644 ]] || fail 'untrusted rendered environment was changed before checkpoint validation'
chmod 600 "$rendered_env"
export FAKE_REQUIRE_LOCAL_DOCKER_ENDPOINT=1
manual_health_result=0
"$repo_root/scripts/healthcheck.sh" >/dev/null || manual_health_result=$?
((manual_health_result < 2)) || fail 'manual healthcheck did not source rendered capacity'
unset FAKE_REQUIRE_LOCAL_DOCKER_ENDPOINT
export FAKE_WRONG_INSTALL_STATE_OWNER=$install_state
expect_failure 'install state must be owned by root with mode 0600' env CI_FLEET_INSTALL_STATE_FILE="$install_state" CI_FLEET_INSTALLER="$installer" "$repo_root/scripts/check-installed-state.sh"
unset FAKE_WRONG_INSTALL_STATE_OWNER
expect_success env CI_FLEET_INSTALL_STATE_FILE="$install_state" CI_FLEET_INSTALLER="$installer" "$repo_root/scripts/check-installed-state.sh" >/dev/null

remote_reconciler=$tmp/fake-remote-reconciler
remote_reconciler_log=$tmp/fake-remote-reconciler.log
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nprintf "%%s\\n%%s\\n" "$*" "$CI_FLEET_REMOTE_STATE_FILE" >"$REMOTE_RECONCILER_LOG"\n' >"$remote_reconciler"
chmod 0755 "$remote_reconciler"
python3 - "$install_state" <<'PY'
import json, sys
path = sys.argv[1]
state = json.load(open(path))
state["config_repository"] = "example/private-config"
with open(path, "w") as output:
    json.dump(state, output)
PY
expect_success env CI_FLEET_INSTALL_STATE_FILE="$install_state" CI_FLEET_INSTALLER="$installer" CI_FLEET_REMOTE_RECONCILER="$remote_reconciler" REMOTE_RECONCILER_LOG="$remote_reconciler_log" "$repo_root/scripts/check-installed-state.sh"
mapfile -t remote_call <"$remote_reconciler_log"
[[ ${remote_call[0]} == "--check-only --installed-ref" && ${remote_call[1]} == "$install_state" ]] || fail 'remote drift check did not delegate the exact installed state to authenticated reconciliation'
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null

export FAKE_DISABLED_TIMER=ci-fleet-cleanup.timer
expect_failure 'DRIFT maintenance_timers' "$installer" --check "${base_args[@]}" --ref "$ref_one"
unset FAKE_DISABLED_TIMER

export FAKE_CONTROLLER_STATUS=restarting
expect_failure 'cannot safely drain controller in non-terminal state: restarting' "$installer" --uninstall
unset FAKE_CONTROLLER_STATUS

mv "$host_config" "$host_config.missing"
expect_failure 'host-local GitHub App configuration is missing' "$installer" --check "${base_args[@]}" --ref "$ref_one"
mv "$host_config.missing" "$host_config"

second=$(expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one")
grep -Fq 'NO_CHANGE' <<<"$second" || fail 'idempotent rerun changed the host'
check=$(FAKE_BUILDX_UNAVAILABLE=1 expect_success "$installer" --check "${base_args[@]}" --ref "$ref_one")
grep -Fq 'HEALTH last=' <<<"$check" || fail 'check output omitted the last redacted health result'
installed_installer=$root/opt/ci-fleet/manager/current/scripts/install-worker-controller.sh
expect_success env FAKE_FAIL_GIT_FETCH=1 "$installed_installer" --check "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ ! -d "$root/opt/ci-fleet/manager/releases/$engine_ref/templates/config-repository/scripts/__pycache__" ]] || fail 'manager validation wrote Python bytecode into the immutable release'
python3 - "$install_state" <<'PY'
import json
import sys
path = sys.argv[1]
value = json.load(open(path, encoding="utf-8"))
value["controller"] = "legacy-ci-01"
with open(path, "w", encoding="utf-8") as handle:
    json.dump(value, handle)
    handle.write("\n")
PY
python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace("CI_FLEET_INSTANCE=example-ci-01", "CI_FLEET_INSTANCE=legacy-ci-01"))' "$rendered_env"
chmod 600 "$install_state" "$rendered_env"
[[ $(stat -c '%u:%a' "$install_state") == "$(id -u):600" ]] || fail 'installed-identity fixture metadata is invalid'
export FAKE_RUNNER_STATE_ONCE=$tmp/repeat-install-managed-runner
: >"$FAKE_RUNNER_STATE_ONCE"
: >"$FAKE_DOCKER_PS_LOG"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
grep -Fq 'label=io.randomdevelopment.ci-fleet.instance=legacy-ci-01' "$FAKE_DOCKER_PS_LOG" || fail 'repeat install did not drain the installed controller identity'
grep -Fq 'CI_FLEET_INSTANCE=example-ci-01' "$rendered_env" || fail 'repeat install did not restore the desired controller identity'
unset FAKE_RUNNER_STATE_ONCE
printf '%040d\n' 0 >"$FAKE_CONTROLLER_PROVENANCE_FILE"
expect_failure 'DRIFT controller_runtime' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ $(<"$FAKE_CONTROLLER_PROVENANCE_FILE") == "$engine_ref" ]] || fail 'controller convergence did not restore running image provenance'
printf 'sha256:%064d\n' 0 >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
expect_failure 'DRIFT controller_runtime' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == "$FAKE_CANDIDATE_CONTROLLER_IMAGE_ID" ]] || fail 'controller convergence did not restore live image identity'
for key in CI_FLEET_MAX_RUNNERS CI_FLEET_DOCKER_NETWORKS_PER_RUNNER CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS; do
  expected=$(awk -F= -v key="$key" '$1 == key {print substr($0, index($0, "=") + 1)}' "$FAKE_CONTROLLER_ENV_FILE")
  [[ $expected =~ ^[0-9]+$ ]] || fail "live environment lacks numeric $key"
  replacement=$((expected + 1))
  python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); key, old, new = sys.argv[2:]; path.write_text(path.read_text().replace(f"{key}={old}\n", f"{key}={new}\n"))' "$FAKE_CONTROLLER_ENV_FILE" "$key" "$expected" "$replacement"
  grep -Fxq "$key=$replacement" "$FAKE_CONTROLLER_ENV_FILE" || fail "$key live-environment fixture did not mutate"
  expect_failure 'DRIFT controller_runtime' "$installer" --check "${base_args[@]}" --ref "$ref_one"
  expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
  grep -Fxq "$key=$expected" "$FAKE_CONTROLLER_ENV_FILE" || fail "controller convergence did not restore $key"
done

rm -f "$FAKE_RUNNER_IMAGE_STATE"
expect_failure 'DRIFT managed_images' "$installer" --check "${base_args[@]}" --ref "$ref_one"
image_repair=$(expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one")
grep -Fq 'CONVERGED mode=install' <<<"$image_repair" || fail 'missing runner image did not trigger convergence'
[[ -f "$FAKE_RUNNER_IMAGE_STATE" && -f "$FAKE_CONTROLLER_IMAGE_STATE" ]] || fail 'candidate build did not restore both managed images'
rm -f "$FAKE_CONTROLLER_IMAGE_STATE"
expect_failure 'DRIFT managed_images' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -f "$FAKE_RUNNER_IMAGE_STATE" && -f "$FAKE_CONTROLLER_IMAGE_STATE" ]] || fail 'candidate build did not restore the controller image'
printf '%064d\n' 3 >"$FAKE_RUNNER_IMAGE_STATE"
expect_failure 'DRIFT managed_images' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == "sha256:$runner_image_digest" && $(<"$FAKE_CONTROLLER_IMAGE_ID_STATE") == "sha256:$controller_image_digest" ]] || fail 'candidate build did not restore reviewed managed image digests'
if docker image inspect unrelated:image >/dev/null 2>&1; then fail 'unrelated image fixture unexpectedly exists'; fi
export FAKE_TRANSACTION_LOG=$tmp/matching-image-maintenance.log
: >"$FAKE_TRANSACTION_LOG"
SOURCE_DATE_EPOCH=1 FAKE_DISABLED_TIMER=ci-fleet-health.timer FAKE_FAIL_BUILD=1 FAKE_BUILDX_UNAVAILABLE=1 expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
if grep -Fq 'docker buildx build' "$FAKE_TRANSACTION_LOG"; then fail 'maintenance-only repair rebuilt matching reviewed images'; fi
unset FAKE_TRANSACTION_LOG
: >"$FAKE_IMAGE_INSPECT_LOG"
expect_success "$installer" --check "${base_args[@]}" --ref "$ref_one" >/dev/null
grep -Fxq "$FAKE_RUNNER_IMAGE" "$FAKE_IMAGE_INSPECT_LOG" || fail 'runner image was not inspected'
grep -Fxq "$FAKE_CONTROLLER_IMAGE" "$FAKE_IMAGE_INSPECT_LOG" || fail 'controller image was not inspected'
if grep -Fvx -e "$FAKE_RUNNER_IMAGE" -e "$FAKE_CONTROLLER_IMAGE" "$FAKE_IMAGE_INSPECT_LOG" >/dev/null; then fail 'an unrelated image was inspected'; fi

active_release=$(readlink -f "$root/opt/ci-fleet/current")
unrelated_release=$root/opt/ci-fleet/releases/unrelated-release
mkdir -p "$unrelated_release"
: >"$unrelated_release/preserve"
mv "$active_release/deploy/compose.yaml" "$active_release/deploy/compose.yaml.missing"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -f "$active_release/deploy/compose.yaml" && -f "$unrelated_release/preserve" ]] || fail 'Compose repair removed unrelated release state'
rm -f "$active_release/scripts/preflight.sh"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -x "$active_release/scripts/preflight.sh" ]] || fail 'required runtime script was not repaired'
rm -f "$active_release/controller/main.go" "$active_release/runner/Dockerfile"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -f "$active_release/controller/main.go" && -f "$active_release/runner/Dockerfile" ]] || fail 'runtime build inputs were not repaired'
rm -f "$active_release/.ci-fleet-engine-ref"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ $(<"$active_release/.ci-fleet-engine-ref") == "$engine_ref" ]] || fail 'missing release marker was not repaired'
if [[ ${engine_ref: -1} == 0 ]]; then bad_marker="${engine_ref%?}1"; else bad_marker="${engine_ref%?}0"; fi
printf '%s\n' "$bad_marker" >"$active_release/.ci-fleet-engine-ref"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ $(<"$active_release/.ci-fleet-engine-ref") == "$engine_ref" ]] || fail 'bad release marker was not repaired'
printf '\n# tampered runtime fixture\n' >>"$active_release/scripts/preflight.sh"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
if grep -Fq 'tampered runtime fixture' "$active_release/scripts/preflight.sh"; then fail 'modified runtime release was reused'; fi
printf '{"schema_version":1,"capabilities":null}\n' >"$active_release/engine-capabilities.json"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
python3 "$repo_root/scripts/desired_state.py" validate-engine-capabilities --manifest "$active_release/engine-capabilities.json" >/dev/null || fail 'engine capability declaration was not repaired'
python3 "$repo_root/scripts/desired_state.py" validate-engine-capabilities --manifest "$active_release/engine-capabilities.json" --require-docker-network-policy-config >/dev/null || fail 'active release does not advertise Docker network policy support'
for required_policy_script in apply-docker-network-policy.sh docker-network-policy-adapter.sh; do
  required_policy_path=$active_release/scripts/$required_policy_script
  rm -f "$required_policy_path"
  expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
  expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
  [[ -f "$required_policy_path" && ! -L "$required_policy_path" && -x "$required_policy_path" ]] || fail "advertised policy capability did not restore trusted executable $required_policy_script"
done
chmod 0644 "$active_release/scripts/docker-network-policy-adapter.sh"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -f "$active_release/scripts/docker-network-policy-adapter.sh" && ! -L "$active_release/scripts/docker-network-policy-adapter.sh" && -x "$active_release/scripts/docker-network-policy-adapter.sh" ]] || fail 'non-executable production policy adapter was not repaired as a trusted path'
external_policy_adapter=$tmp/external-policy-adapter.sh
printf '#!/usr/bin/env bash\nexit 0\n' >"$external_policy_adapter"
chmod 0755 "$external_policy_adapter"
rm -f "$active_release/scripts/docker-network-policy-adapter.sh"
ln -s "$external_policy_adapter" "$active_release/scripts/docker-network-policy-adapter.sh"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -f "$active_release/scripts/docker-network-policy-adapter.sh" && ! -L "$active_release/scripts/docker-network-policy-adapter.sh" && -x "$active_release/scripts/docker-network-policy-adapter.sh" ]] || fail 'symlinked production policy adapter was not repaired as a trusted path'
rm -f "$active_release/deploy/compose.yaml"
export FAKE_FAIL_TAR_ONCE=$tmp/fail-tar-once
: >"$FAKE_FAIL_TAR_ONCE"
expect_command_failure "$installer" --install "${base_args[@]}" --ref "$ref_one"
unset FAKE_FAIL_TAR_ONCE
[[ ! -f "$active_release/deploy/compose.yaml" ]] || fail 'interrupted repair replaced the detectable prior state'
if compgen -G "$root/opt/ci-fleet/releases/.${engine_ref}.staging.*" >/dev/null; then fail 'interrupted release staging was not cleaned'; fi
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
manager_release=$(readlink -f "$root/opt/ci-fleet/manager/current")
rm -f "$root/opt/ci-fleet/manager/current" "$active_release/scripts/docker-network-policy-adapter.sh"
rm -rf "$manager_release"
python3 -c 'import json, pathlib, sys; path = pathlib.Path(sys.argv[1]); value = json.loads(path.read_text()); value["default-address-pools"][0]["size"] = 27; path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")' "$daemon_config"
archive_permissions=$(umask 0002; expect_success env FAKE_GROUP_WRITABLE_ARCHIVE=1 "$installer" --install "${base_args[@]}" --ref "$ref_one")
grep -Fq 'CONVERGED mode=install' <<<"$archive_permissions" || fail 'safe archive extraction did not converge the policy repair'
manager_release=$(readlink -f "$root/opt/ci-fleet/manager/current")
for archive_path in "$active_release" "$active_release/scripts/docker-network-policy-adapter.sh" "$manager_release" "$manager_release/scripts/docker-network-policy-adapter.sh"; do
  archive_mode=$(stat -c %a "$archive_path")
  (( (8#$archive_mode & 8#22) == 0 )) || fail "archive extraction installed an untrusted group/world-writable path: $archive_path"
done

for unsafe_release in "$active_release" "$manager_release"; do
  chmod g+w "$unsafe_release/scripts" "$unsafe_release/scripts/docker-network-policy-adapter.sh"
  refresh_release_digest "$unsafe_release"
done
python3 - "$active_release/engine-capabilities.json" <<'PY'
import json
import sys

path = sys.argv[1]
value = json.load(open(path, encoding="utf-8"))
value["capabilities"]["docker_network_policy_config"] = False
with open(path, "w", encoding="utf-8") as output:
    json.dump(value, output, sort_keys=True)
    output.write("\n")
PY
refresh_release_digest "$active_release"
export FAKE_COMPOSE_LOG=$tmp/unsafe-release-uninstall-compose.log
export FAKE_SYSTEMCTL_LOG=$tmp/unsafe-release-uninstall-systemctl.log
export FAKE_MV_LOG=$tmp/unsafe-release-uninstall-mv.log
: >"$FAKE_COMPOSE_LOG"
: >"$FAKE_SYSTEMCTL_LOG"
: >"$FAKE_MV_LOG"
expect_failure 'a trusted complete canonical runtime release is required to uninstall' "$installer" --uninstall
if grep -Eq '^(stop|build|up|down|rm|pause|unpause|kill|container-rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'unsafe uninstall authority caused a Compose or Docker mutation'; fi
if grep -Eq '^(enable|disable|start|stop|daemon-reload)( |$)' "$FAKE_SYSTEMCTL_LOG"; then fail 'unsafe uninstall authority caused a systemd mutation'; fi
[[ ! -s "$FAKE_MV_LOG" ]] || fail 'unsafe uninstall authority replaced a link'
unset FAKE_COMPOSE_LOG FAKE_SYSTEMCTL_LOG FAKE_MV_LOG
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
python3 "$repo_root/scripts/desired_state.py" validate-engine-capabilities --manifest "$active_release/engine-capabilities.json" --require-docker-network-policy-config >/dev/null || fail 'unsafe local capability manifest was reused instead of the pinned declaration'
for repaired_path in "$active_release/scripts" "$active_release/scripts/docker-network-policy-adapter.sh" "$manager_release/scripts" "$manager_release/scripts/docker-network-policy-adapter.sh"; do
  repaired_mode=$(stat -c %a "$repaired_path")
  (( (8#$repaired_mode & 8#22) == 0 )) || fail "convergence retained an untrusted group/world-writable release path: $repaired_path"
done
chmod g+w "$root/opt/ci-fleet/releases"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
chmod g-w "$root/opt/ci-fleet/releases"
chmod g+w "$root/opt/ci-fleet/manager/releases"
expect_failure 'DRIFT maintenance_timers' "$installer" --check "${base_args[@]}" --ref "$ref_one"
chmod g-w "$root/opt/ci-fleet/manager/releases"
manager_release_backup=$tmp/manager-release-backup
cp -a "$manager_release" "$manager_release_backup"
printf '\n# tampered manager fixture\n' >>"$manager_release/scripts/check-installed-state.sh"
expect_failure 'DRIFT maintenance_timers' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
! grep -Fq 'tampered manager fixture' "$manager_release/scripts/check-installed-state.sh" || fail 'explicit reinstall retained tampered manager content'
rm -rf "$manager_release"
cp -a "$manager_release_backup" "$manager_release"
rm -f "$manager_release/scripts/check-installed-state.sh"
expect_failure 'DRIFT maintenance_timers' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -e "$manager_release/scripts/check-installed-state.sh" ]] || fail 'explicit reinstall did not restore an incomplete manager release'
rm -rf "$manager_release"
cp -a "$manager_release_backup" "$manager_release"
rm -f "$manager_release/scripts/desired_state.py" "$manager_release/templates/config-repository/fleet.schema.json"
expect_failure 'DRIFT maintenance_timers' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -e "$manager_release/scripts/desired_state.py" && -e "$manager_release/templates/config-repository/fleet.schema.json" ]] || fail 'explicit reinstall did not restore manager helper inputs'
rm -rf "$manager_release"
cp -a "$manager_release_backup" "$manager_release"
mv "$active_release" "$active_release.saved"
expect_failure 'DRIFT engine_release' "$installer" --check "${base_args[@]}" --ref "$ref_one"
mv "$active_release.saved" "$active_release"

relative=$(cd "$tmp" && expect_success "$installer" --install --config-repo config-repo --controller example-ci-01 --ref "$ref_one")
grep -Fq 'NO_CHANGE' <<<"$relative" || fail 'relative configuration path was not normalized before drift comparison'
grep -Fq "CI_FLEET_CONFIG_REPOSITORY=$config_repo" "$root/etc/ci-fleet/ci-fleet.env" || fail 'rendered configuration path is not absolute'

remote_args=(--config-repo "$config_repo" --config-identity fixture-org/fleet-config --controller example-ci-01 --ref "$ref_one")
export FAKE_FAIL_TIMER_ENABLE=1
expect_command_failure "$installer" --install "${remote_args[@]}"
unset FAKE_FAIL_TIMER_ENABLE
grep -Fq "CI_FLEET_CONFIG_REPOSITORY=$config_repo" "$root/etc/ci-fleet/ci-fleet.env" || fail 'timer activation failure did not restore the local identity'
expect_success "$installer" --install "${remote_args[@]}" >/dev/null
grep -Fq 'CI_FLEET_CONFIG_REPOSITORY=fixture-org/fleet-config' "$root/etc/ci-fleet/ci-fleet.env" || fail 'local checkout did not retain its durable repository identity'
grep -Fq '"config_repository": "fixture-org/fleet-config"' "$install_state" || fail 'install state did not retain the durable repository identity'
custom_lock=$root/run/custom-installer.lock
exec 9>"$custom_lock"
flock -n 9 || fail 'fixture could not acquire installer lock'
expect_success env CI_FLEET_INSTALLER_LOCK="$custom_lock" CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --check "${remote_args[@]}" >/dev/null
flock -u 9
exec 9>&-
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null

printf '\n' >>"$root/etc/ci-fleet/ci-fleet.env"
printf '\n# drift\n' >>"$root/etc/systemd/system/ci-fleet-health.timer"
expect_failure 'DRIFT rendered_environment' "$installer" --check "${base_args[@]}" --ref "$ref_one"
expect_failure 'DRIFT maintenance_timers' "$installer" --check "${base_args[@]}" --ref "$ref_one"
complete_release_inode=$(stat -c '%i' "$active_release")
expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ $(stat -c '%i' "$active_release") == "$complete_release_inode" ]] || fail 'complete immutable release was replaced instead of reused'

warning_ref=$(write_config active 1 2)
printf '%s\n' \
  'CI_FLEET_HEALTH_DISK_WARN_PERCENT=0' \
  'CI_FLEET_HEALTH_STATUS_URL=https://status.example.invalid/v1/status' >"$root/etc/ci-fleet/monitoring.env"
chmod 600 "$root/etc/ci-fleet/monitoring.env"
warning_output=$tmp/warning-upgrade.out
"$installer" --upgrade "${base_args[@]}" --ref "$warning_ref" >"$warning_output" 2>&1
warning_upgrade=$(<"$warning_output")
if grep -Fq 'ERROR: alternate Docker endpoints are not supported' <<<"$warning_upgrade"; then fail 'healthcheck lost its test root while clearing candidate environment'; fi
grep -Fq 'WARNING disk_root' <<<"$warning_upgrade" || fail 'warning health fixture did not produce a warning result'
if grep -Fq 'WARNING status_delivery' <<<"$warning_upgrade"; then fail 'ad-hoc reconciliation health check submitted duplicate status'; fi
grep -Fq 'CONVERGED mode=upgrade' <<<"$warning_upgrade" || fail 'warning health result did not report convergence'
grep -Fq "CI_FLEET_CONFIG_REF=$warning_ref" "$root/etc/ci-fleet/ci-fleet.env" || fail 'warning health result rolled back an otherwise healthy activation'
rm -f "$root/etc/ci-fleet/monitoring.env"
ref_one=$warning_ref

prior_manager_ref=1111111111111111111111111111111111111111
prior_manager=$root/opt/ci-fleet/manager/releases/$prior_manager_ref
cp -a "$(readlink -f "$root/opt/ci-fleet/manager/current")" "$prior_manager"
printf '%s\n' "$prior_manager_ref" >"$prior_manager/.ci-fleet-engine-ref"
refresh_release_digest "$prior_manager"
ln -sfn "$prior_manager" "$root/opt/ci-fleet/manager/current"
expect_failure 'DRIFT maintenance_timers' "$installer" --check "${base_args[@]}" --ref "$ref_one"

ref_two=$(write_config active 2 2)
prior_runner_image=ci-fleet-runner:prior
prior_controller_image=ci-fleet-controller:prior
export FAKE_PRIOR_RUNNER_IMAGE=$prior_runner_image
export FAKE_PRIOR_CONTROLLER_IMAGE=$prior_controller_image
for environment in "$rendered_env" "$FAKE_CONTROLLER_ENV_FILE"; do
  python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], sys.argv[3]))' "$environment" "$FAKE_RUNNER_IMAGE" "$prior_runner_image"
done
python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], sys.argv[3]))' "$rendered_env" "$FAKE_CONTROLLER_IMAGE" "$prior_controller_image"
prebuild_current_target=$tmp/prebuild-current-target
python3 - "$root/opt/ci-fleet/current" "$prebuild_current_target" <<'PY'
import os
import sys

link, saved = map(os.fsencode, sys.argv[1:])
with open(saved, "wb") as output:
    output.write(os.readlink(link))
PY
rm -f "$root/opt/ci-fleet/current"
printf 'not a link\n' >"$root/opt/ci-fleet/current"
prebuild_current_output=$tmp/prebuild-current-validation.out
prebuild_current_root=$tmp/prebuild-current-validation-root
export FAKE_COMPOSE_LOG=$tmp/prebuild-current-validation-compose.log
export FAKE_SYSTEMCTL_LOG=$tmp/prebuild-current-validation-systemctl.log
export FAKE_MV_LOG=$tmp/prebuild-current-validation-mv.log
: >"$FAKE_COMPOSE_LOG"
: >"$FAKE_SYSTEMCTL_LOG"
: >"$FAKE_MV_LOG"
cp -a "$root" "$prebuild_current_root"
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$prebuild_current_output" 2>&1; then
  fail 'regular-file current pointer unexpectedly succeeded'
fi
grep -Fq 'current pointer must be a symlink or absent' "$prebuild_current_output" || fail "regular-file current pointer returned the wrong error: $(<"$prebuild_current_output")"
if grep -q '^build|' "$FAKE_COMPOSE_LOG"; then fail 'regular-file current pointer triggered a candidate build'; fi
if grep -Eq '^(stop|up|down|rm|pause|unpause|kill|container-rm|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'regular-file current pointer caused another Compose or Docker mutation'; fi
diff --no-dereference -r "$prebuild_current_root" "$root" >/dev/null || fail 'regular-file current pointer changed host state'
if grep -Eq '^(enable|disable|start|stop|daemon-reload)( |$)' "$FAKE_SYSTEMCTL_LOG"; then fail 'regular-file current pointer caused a systemd mutation'; fi
[[ ! -s "$FAKE_MV_LOG" ]] || fail 'regular-file current pointer replaced a link'
rm -f "$root/opt/ci-fleet/current"
python3 - "$prebuild_current_target" "$root/opt/ci-fleet/current" <<'PY'
import os
import sys

saved, link = map(os.fsencode, sys.argv[1:])
with open(saved, "rb") as source:
    target = source.read()
os.symlink(target, link)
raise SystemExit(0 if os.readlink(link) == target else 1)
PY
rm -rf "$prebuild_current_root"
unset FAKE_COMPOSE_LOG FAKE_SYSTEMCTL_LOG FAKE_MV_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_PREBUILD_CURRENT_VALIDATION:-0} != 1 ]] || { printf 'PREBUILD_CURRENT_VALIDATION_REGRESSION_OK\n'; exit 0; }
build_failure_output=$tmp/build-failure.out
build_failure_root=$tmp/build-failure-root
export FAKE_PRIOR_IMAGE_STATES=$tmp/prior-image-states
mkdir "$FAKE_PRIOR_IMAGE_STATES"
cp "$FAKE_RUNNER_IMAGE_STATE" "$FAKE_PRIOR_IMAGE_STATES/runner-state"
cp "$FAKE_RUNNER_IMAGE_ID_STATE" "$FAKE_PRIOR_IMAGE_STATES/runner-id"
cp "$FAKE_CONTROLLER_IMAGE_STATE" "$FAKE_PRIOR_IMAGE_STATES/controller-state"
cp "$FAKE_CONTROLLER_IMAGE_ID_STATE" "$FAKE_PRIOR_IMAGE_STATES/controller-id"
rm -f "$FAKE_RUNNER_IMAGE_STATE" "$FAKE_RUNNER_IMAGE_ID_STATE"
# The build-failure cases require a missing object, not just a missing tag.
python3 - "$FAKE_AVAILABLE_IMAGE_IDS" "sha256:$runner_image_digest" <<'PYTHON'
import sys
from pathlib import Path
path = Path(sys.argv[1])
path.write_text("".join(line + "\n" for line in path.read_text().splitlines() if line != sys.argv[2]))
PYTHON
cp -a "$root" "$build_failure_root"
export FAKE_COMPOSE_LOG=$tmp/stopped-distinct-tag-build-compose.log
: >"$FAKE_COMPOSE_LOG"
printf 'exited\n' >"$FAKE_CONTROLLER_STATUS_FILE"
export FAKE_FAIL_BUILD=1
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$build_failure_output" 2>&1; then
  fail 'candidate build failure unexpectedly succeeded'
fi
unset FAKE_FAIL_BUILD
grep -Fq 'CHECKPOINT_CREATED' "$build_failure_output" || fail 'candidate preparation did not capture the incumbent checkpoint'
if grep -Eq 'DRAIN_READY|DRAIN_OK|ROLLBACK_' "$build_failure_output"; then fail 'candidate build failure mutated the runtime'; fi
grep -q '^build|' "$FAKE_COMPOSE_LOG" || fail 'stopped controller with distinct trusted tags did not prebuild'
if grep -q '^stop|' "$FAKE_COMPOSE_LOG"; then fail 'stopped controller with distinct trusted tags was stopped before prebuild'; fi
prepared_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); print $2; exit}' "$build_failure_output")
[[ -d "$prepared_checkpoint" && ! -e "$build_failure_root/var/lib/ci-fleet/checkpoints/${prepared_checkpoint##*/}" ]] || fail 'candidate preparation changed an existing checkpoint'
cp -a "$prepared_checkpoint" "$build_failure_root/var/lib/ci-fleet/checkpoints/"
diff -r "$build_failure_root" "$root" >/dev/null || fail 'candidate build failure changed host state outside its new checkpoint'
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'candidate build failure stopped the installed controller'
unset FAKE_COMPOSE_LOG
python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], sys.argv[3]))' "$rendered_env" "$prior_controller_image" "$FAKE_CONTROLLER_IMAGE"
same_controller_output=$tmp/same-controller-build.out
export FAKE_COMPOSE_LOG=$tmp/same-controller-build-compose.log
: >"$FAKE_COMPOSE_LOG"
export FAKE_FAIL_BUILD=1
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$same_controller_output" 2>&1; then
  fail 'same-controller-tag build failure unexpectedly succeeded'
fi
unset FAKE_FAIL_BUILD
stop_line=$(grep -n -m1 '^stop|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
build_line=$(grep -n -m1 '^build|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
[[ -z "$stop_line" && -n "$build_line" ]] || fail 'same-tag build failure stopped the incumbent controller'
grep -Fq 'CHECKPOINT_CREATED' "$same_controller_output" || fail 'same controller tag was rebuilt without a checkpoint'
if grep -Eq 'DRAIN_OK|ROLLBACK_' "$same_controller_output"; then fail 'same-tag preparation failure entered runtime recovery'; fi
grep -Fxq "CI_FLEET_RUNNER_IMAGE=$prior_runner_image" "$rendered_env" || fail 'same-controller-tag build failure changed installed runner state'
grep -Fxq "CI_FLEET_CONTROLLER_IMAGE=$FAKE_CONTROLLER_IMAGE" "$rendered_env" || fail 'same-controller-tag build failure changed installed controller state'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$prior_manager" ]] || fail 'same-controller-tag build failure changed the installed manager'
unset FAKE_COMPOSE_LOG
prior_live_runner_image=$(awk -F= '$1 == "CI_FLEET_RUNNER_IMAGE" {print $2}' "$FAKE_CONTROLLER_ENV_FILE")
[[ "$prior_live_runner_image" == "sha256:$runner_image_digest" ]] || fail 'controller did not receive the reviewed runner image ID'
python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], "CI_FLEET_RUNNER_IMAGE="))' "$FAKE_CONTROLLER_ENV_FILE" "CI_FLEET_RUNNER_IMAGE=$prior_live_runner_image"
empty_live_image_output=$tmp/empty-live-image-build.out
export FAKE_COMPOSE_LOG=$tmp/empty-live-image-build-compose.log
: >"$FAKE_COMPOSE_LOG"
export FAKE_FAIL_BUILD=1
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$empty_live_image_output" 2>&1; then
  fail 'empty-live-image candidate build failure unexpectedly succeeded'
fi
unset FAKE_FAIL_BUILD
stop_line=$(grep -n -m1 '^stop|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
build_line=$(grep -n -m1 '^build|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
[[ -z "$stop_line" && -n "$build_line" ]] || fail 'empty-live-image preparation failure stopped the incumbent controller'
if grep -Eq 'DRAIN_OK|ROLLBACK_' "$empty_live_image_output"; then fail 'empty-live-image preparation failure entered runtime recovery'; fi
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'empty live runner image build failure stopped the installed controller'
grep -Fxq "CI_FLEET_RUNNER_IMAGE=$prior_runner_image" "$rendered_env" || fail 'empty live runner image build failure changed installed environment'
grep -Fxq "CI_FLEET_RUNNER_IMAGE=" "$FAKE_CONTROLLER_ENV_FILE" || fail 'preparation failure changed the incumbent runtime environment'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$rendered_env" || fail 'empty live runner image build failure changed installed state'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$prior_manager" ]] || fail 'empty live runner image build failure changed the installed manager'
python3 - "$FAKE_CONTROLLER_ENV_FILE" "$prior_live_runner_image" <<'PYTHON'
from pathlib import Path
import sys
path = Path(sys.argv[1])
path.write_text(path.read_text().replace("CI_FLEET_RUNNER_IMAGE=\n", "CI_FLEET_RUNNER_IMAGE=" + sys.argv[2] + "\n"))
PYTHON
unset FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_EMPTY_LIVE_IMAGE_BUILD:-0} != 1 ]] || { printf 'EMPTY_LIVE_IMAGE_BUILD_REGRESSION_OK\n'; exit 0; }
python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], sys.argv[3]))' "$FAKE_CONTROLLER_ENV_FILE" "$prior_live_runner_image" "$FAKE_RUNNER_IMAGE"
live_drift_build_output=$tmp/live-drift-build.out
export FAKE_COMPOSE_LOG=$tmp/live-drift-build-compose.log
: >"$FAKE_COMPOSE_LOG"
export FAKE_FAIL_BUILD=1
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$live_drift_build_output" 2>&1; then
  fail 'live-drift candidate build failure unexpectedly succeeded'
fi
unset FAKE_FAIL_BUILD
stop_line=$(grep -n -m1 '^stop|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
build_line=$(grep -n -m1 '^build|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
[[ -z "$stop_line" && -n "$build_line" ]] || fail 'live-drift preparation failure stopped the incumbent controller'
if grep -Eq 'DRAIN_OK|ROLLBACK_' "$live_drift_build_output"; then fail 'live-drift preparation failure entered runtime recovery'; fi
unset FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_LIVE_DRIFT_BUILD:-0} != 1 ]] || { printf 'LIVE_DRIFT_BUILD_REGRESSION_OK\n'; exit 0; }
python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], sys.argv[3]))' "$rendered_env" "$FAKE_CONTROLLER_IMAGE" "$prior_controller_image"
postbuild_capacity_output=$tmp/postbuild-capacity.out
export FAKE_DISK_USED_PERCENT_FILE=$tmp/docker-disk-used-percent
export FAKE_DISK_USED_PERCENT_AFTER_BUILD=80
printf '79\n' >"$FAKE_DISK_USED_PERCENT_FILE"
precapacity_runner_tag=$(cat "$FAKE_RUNNER_IMAGE_ID_STATE" 2>/dev/null || printf absent)
precapacity_controller_tag=$(cat "$FAKE_CONTROLLER_IMAGE_ID_STATE" 2>/dev/null || printf absent)
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$postbuild_capacity_output" 2>&1; then
  fail 'post-build Docker capacity failure unexpectedly succeeded'
fi
unset FAKE_DISK_USED_PERCENT_AFTER_BUILD FAKE_DISK_USED_PERCENT_FILE
grep -Fq 'Docker filesystem' "$postbuild_capacity_output" || fail 'post-build Docker capacity failure was not reported'
[[ $(cat "$FAKE_RUNNER_IMAGE_ID_STATE" 2>/dev/null || printf absent) == "$precapacity_runner_tag" ]] || fail 'post-build host-check failure changed the canonical runner tag'
[[ $(cat "$FAKE_CONTROLLER_IMAGE_ID_STATE" 2>/dev/null || printf absent) == "$precapacity_controller_tag" ]] || fail 'post-build host-check failure changed the canonical controller tag'
grep -Fq 'CHECKPOINT_CREATED' "$postbuild_capacity_output" || fail 'post-build capacity fixture lacks an incumbent checkpoint'
if grep -Eq 'DRAIN_READY|DRAIN_OK|ROLLBACK_' "$postbuild_capacity_output"; then fail 'post-build capacity failure mutated the runtime'; fi
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'post-build Docker capacity failure stopped the installed controller'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$rendered_env" || fail 'post-build Docker capacity failure changed installed state'
[[ ${CI_FLEET_TEST_STOP_AFTER_POSTBUILD_CAPACITY:-0} != 1 ]] || { printf 'POSTBUILD_CAPACITY_REGRESSION_OK\n'; exit 0; }
python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], sys.argv[3]))' "$rendered_env" "$prior_controller_image" "$FAKE_CONTROLLER_IMAGE"
for environment in "$rendered_env" "$FAKE_CONTROLLER_ENV_FILE"; do
  python3 -c 'from pathlib import Path; import sys; path = Path(sys.argv[1]); path.write_text(path.read_text().replace(sys.argv[2], sys.argv[3]))' "$environment" "$prior_runner_image" "$FAKE_RUNNER_IMAGE"
done
config_failure_output=$tmp/config-failure.out
export FAKE_FAIL_CONFIG=1
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$config_failure_output" 2>&1; then
  fail 'candidate Compose validation failure unexpectedly succeeded'
fi
unset FAKE_FAIL_CONFIG
if grep -Eq 'CHECKPOINT_CREATED|DRAIN_READY|ROLLBACK_' "$config_failure_output"; then fail "candidate Compose validation failure entered the transaction: $(<"$config_failure_output")"; fi
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'candidate Compose validation failure stopped the installed controller'
invalid_image_output=$tmp/invalid-image-id.out
export FAKE_COMPOSE_LOG=$tmp/invalid-image-id-compose.log
: >"$FAKE_COMPOSE_LOG"
printf '%s\n' "$engine_ref" >"$FAKE_RUNNER_IMAGE_STATE"
printf '%s\n' "sha256:$runner_image_digest" >"$FAKE_RUNNER_IMAGE_ID_STATE"
prior_runner_image_id=$(<"$FAKE_RUNNER_IMAGE_ID_STATE")
printf 'not-a-sha256-image-id\n' >"$FAKE_RUNNER_IMAGE_ID_STATE"
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$invalid_image_output" 2>&1; then
  fail 'invalid installed image ID unexpectedly reached the transaction'
fi
printf '%s\n' "$prior_runner_image_id" >"$FAKE_RUNNER_IMAGE_ID_STATE"
grep -Fq 'installed runner image ID is invalid' "$invalid_image_output" || fail 'invalid installed image ID was not rejected'
if grep -Eq 'CHECKPOINT_CREATED|DRAIN_READY|ROLLBACK_' "$invalid_image_output" || grep -Eq '^(stop|build)\|' "$FAKE_COMPOSE_LOG"; then fail 'invalid installed image ID caused a transaction side effect'; fi
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'invalid installed image ID stopped the installed controller'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$rendered_env" || fail 'invalid installed image ID changed installed state'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$prior_manager" ]] || fail 'invalid installed image ID changed the installed manager'
missing_tag_output=$tmp/missing-tag-build.out
export FAKE_COMPOSE_LOG=$tmp/missing-tag-build-compose.log
: >"$FAKE_COMPOSE_LOG"
prior_runner_image_id=$(<"$FAKE_RUNNER_IMAGE_ID_STATE")
prior_controller_image_id=$(<"$FAKE_CONTROLLER_IMAGE_ID_STATE")
rm -f "$FAKE_RUNNER_IMAGE_STATE" "$FAKE_RUNNER_IMAGE_ID_STATE"
# Model a lost object, not just an absent tag whose ID remains locally recoverable.
python3 - "$FAKE_AVAILABLE_IMAGE_IDS" "$prior_runner_image_id" <<'PYTHON'
import sys
from pathlib import Path
path = Path(sys.argv[1])
path.write_text("".join(line + "\n" for line in path.read_text().splitlines() if line != sys.argv[2]))
PYTHON
export FAKE_PARTIAL_BUILD_FAIL=1
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$missing_tag_output" 2>&1; then
  fail 'missing-tag candidate build failure unexpectedly succeeded'
fi
unset FAKE_PARTIAL_BUILD_FAIL
if grep -Eq 'DRAIN_OK|ROLLBACK_' "$missing_tag_output"; then fail 'lost-image preparation failure drained or recovered the incumbent'; fi
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'lost-image preparation failure stopped the controller'
checkpoint_path=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$missing_tag_output")
grep -Fxq 'CI_FLEET_RUNNER_IMAGE_ID=absent' "$checkpoint_path/image-ids.env" || fail 'checkpoint did not record the missing runner tag'
[[ ! -e "$FAKE_RUNNER_IMAGE_STATE" && ! -e "$FAKE_RUNNER_IMAGE_ID_STATE" ]] || fail 'partial staged build replaced the incumbent runner tag'
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_STATE") == "$prior_controller_image_id" ]] || fail 'missing-tag rollback did not restore the prior controller image ID'
grep -Fxq "CI_FLEET_RUNNER_IMAGE=$FAKE_RUNNER_IMAGE" "$rendered_env" || fail 'missing-tag rollback changed the installed environment'
grep -Fq '"configured_max_runners": 1' "$install_state" || fail 'missing-tag rollback changed installed state'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$prior_manager" ]] || fail 'missing-tag rollback changed the installed manager'
runner_rm_line=$(grep -n -m1 "^image-rm|$FAKE_RUNNER_IMAGE$" "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
controller_tag_line=$(grep -n -m1 "^image-tag|$prior_controller_image_id|$FAKE_CONTROLLER_IMAGE$" "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
rollback_up_line=$(grep -n '^up|' "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
[[ -z "$runner_rm_line" && -z "$controller_tag_line" && -z "$rollback_up_line" ]] || fail 'failed reconstruction preflight mutated rollback tags or restarted the controller'
recovered_missing_tag=$(expect_success "$installer" --rollback)
grep -Fq 'ROLLBACK_RESTORED' <<<"$recovered_missing_tag" || fail 'explicit rollback did not rebuild the missing reviewed runner image'
[[ $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == sha256:4444444444444444444444444444444444444444444444444444444444444444 ]] || fail 'explicit rollback accepted an unreviewed runner image'
rm -f "$FAKE_RUNNER_IMAGE_STATE" "$FAKE_RUNNER_IMAGE_ID_STATE"
daemon_failure_output=$tmp/missing-tag-daemon-failure.out
export FAKE_DOCKER_INFO_FAIL_AFTER_IMAGE_INSPECT=$tmp/docker-info-fail-after-image-inspect
: >"$FAKE_COMPOSE_LOG"
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$daemon_failure_output" 2>&1; then
  fail 'missing-tag daemon failure unexpectedly succeeded'
fi
rm -f "$FAKE_DOCKER_INFO_FAIL_AFTER_IMAGE_INSPECT"
unset FAKE_DOCKER_INFO_FAIL_AFTER_IMAGE_INSPECT
grep -Fq 'Docker daemon is unavailable' "$daemon_failure_output" || fail 'image absence was accepted without confirming Docker availability'
if grep -Eq 'CHECKPOINT_CREATED|DRAIN_READY|ROLLBACK_' "$daemon_failure_output" || grep -Eq '^(stop|build)\|' "$FAKE_COMPOSE_LOG"; then fail 'Docker daemon failure entered the transaction'; fi
export FAKE_BUILDX_UNAVAILABLE=1
uninstall_output=$(expect_success "$installer" --uninstall)
grep -Fq 'UNINSTALL_OK' <<<"$uninstall_output" || fail 'uninstall rejected a missing managed image tag'
unset FAKE_BUILDX_UNAVAILABLE
expect_success "$installer" --rollback >/dev/null
[[ $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == sha256:4444444444444444444444444444444444444444444444444444444444444444 && -f "$FAKE_DOCKER_STATE" ]] || fail 'uninstall rollback did not restore the reviewed runner image'
printf '%s\n' "$engine_ref" >"$FAKE_RUNNER_IMAGE_STATE"
printf '%s\n' "$prior_runner_image_id" >"$FAKE_RUNNER_IMAGE_ID_STATE"
unset FAKE_COMPOSE_LOG
absent_controller_output=$tmp/absent-controller-timer-rollback.out
export FAKE_COMPOSE_LOG=$tmp/absent-controller-timer-rollback-compose.log
export FAKE_STOPPED_CONTROLLER_STATE=$tmp/stopped-controller
export FAKE_REJECT_RUNNING_IMAGE_RM=1
: >"$FAKE_COMPOSE_LOG"
prior_controller_image_id=sha256:3333333333333333333333333333333333333333333333333333333333333333
printf '%s\n' "$prior_controller_image_id" >>"$FAKE_AVAILABLE_IMAGE_IDS"
printf '%s\n' "$prior_controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_STATE"
printf '%s\n' "$prior_controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
rm -f "$FAKE_CONTROLLER_IMAGE_STATE" "$FAKE_CONTROLLER_IMAGE_ID_STATE"
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == "$prior_controller_image_id" ]] || fail 'untagged running controller lost its exact image ID'
export FAKE_FAIL_TIMER_ENABLE=1
if "$installer" --upgrade --config-repo "$config_repo" --config-identity fixture-org/fleet-config --controller example-ci-01 --ref "$ref_two" >"$absent_controller_output" 2>&1; then
  fail 'absent-controller timer activation failure unexpectedly succeeded'
fi
unset FAKE_FAIL_TIMER_ENABLE
grep -Fq 'ROLLBACK_RESTORED' "$absent_controller_output" || fail "absent-controller timer failure did not restore the checkpoint: $(<"$absent_controller_output"); compose log: $(<"$FAKE_COMPOSE_LOG")"
checkpoint_path=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$absent_controller_output")
grep -Fxq 'CI_FLEET_CONTROLLER_IMAGE_ID=absent' "$checkpoint_path/image-ids.env" || fail 'checkpoint did not preserve the absent controller tag'
grep -Fxq "CI_FLEET_CONTROLLER_LIVE_IMAGE_ID=$prior_controller_image_id" "$checkpoint_path/image-ids.env" || fail 'checkpoint omitted the untagged live controller image ID'
[[ ! -e "$FAKE_CONTROLLER_IMAGE_STATE" && ! -e "$FAKE_CONTROLLER_IMAGE_ID_STATE" ]] || fail 'timer-failure rollback retained a controller tag that was previously absent'
[[ -f "$FAKE_DOCKER_STATE" && ! -f "$FAKE_STOPPED_CONTROLLER_STATE" ]] || fail 'timer-failure rollback did not restart the prior controller'
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == "$prior_controller_image_id" ]] || fail 'timer-failure rollback did not recreate the exact prior controller image'
candidate_up_line=$(grep -n -m1 '^up|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
rollback_stop_line=$(grep -n '^stop|' "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
candidate_rm_line=$(grep -n -m1 '^rm|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
controller_tag_line=$(grep -n "^image-tag|$prior_controller_image_id|$FAKE_CONTROLLER_IMAGE$" "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
rollback_up_line=$(grep -n '^up|' "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
controller_rm_line=$(grep -n "^image-rm-force|$FAKE_CONTROLLER_IMAGE$" "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
[[ -n "$candidate_up_line" && -n "$rollback_stop_line" && -n "$candidate_rm_line" && -n "$controller_tag_line" && -n "$rollback_up_line" && -n "$controller_rm_line" \
  && "$candidate_up_line" -lt "$rollback_stop_line" && "$rollback_stop_line" -lt "$candidate_rm_line" && "$candidate_rm_line" -lt "$controller_tag_line" \
  && "$controller_tag_line" -lt "$rollback_up_line" && "$rollback_up_line" -lt "$controller_rm_line" ]] \
  || fail 'timer-failure rollback did not remove the candidate, recreate the prior controller, and remove its temporary tag'
printf '%s\n' "$engine_ref" >"$FAKE_CONTROLLER_IMAGE_STATE"
printf '%s\n' "$prior_controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_STATE"
printf '%s\n' "$prior_controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
printf '%s\n' "$engine_ref" >"$FAKE_CONTROLLER_PROVENANCE_FILE"
unset FAKE_STOPPED_CONTROLLER_STATE FAKE_REJECT_RUNNING_IMAGE_RM FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_ABSENT_CONTROLLER_ROLLBACK:-0} != 1 ]] || { printf 'ABSENT_CONTROLLER_ROLLBACK_REGRESSION_OK\n'; exit 0; }
drifted_controller_output=$tmp/drifted-controller-timer-rollback.out
export FAKE_COMPOSE_LOG=$tmp/drifted-controller-timer-rollback-compose.log
: >"$FAKE_COMPOSE_LOG"
drifted_live_controller_image_id=sha256:5555555555555555555555555555555555555555555555555555555555555555
drifted_tag_controller_image_id=sha256:6666666666666666666666666666666666666666666666666666666666666666
printf '%s\n%s\n' "$drifted_live_controller_image_id" "$drifted_tag_controller_image_id" >>"$FAKE_AVAILABLE_IMAGE_IDS"
printf '%s\n' "$engine_ref" >"$FAKE_CONTROLLER_IMAGE_STATE"
printf '%s\n' "$drifted_tag_controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_STATE"
printf '%s\n' "$drifted_live_controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
export FAKE_FAIL_TIMER_ENABLE=1
if "$installer" --upgrade --config-repo "$config_repo" --config-identity fixture-org/fleet-config --controller example-ci-01 --ref "$ref_two" >"$drifted_controller_output" 2>&1; then
  fail 'drifted-controller timer activation failure unexpectedly succeeded'
fi
unset FAKE_FAIL_TIMER_ENABLE
grep -Fq 'CHECKPOINT_CREATED' "$drifted_controller_output" || fail 'drifted-controller timer failure changed state before checkpointing'
grep -Fq 'DRAIN_OK managed_runners=0' "$drifted_controller_output" || fail 'drifted-controller timer failure did not drain before activation'
grep -Fq 'ROLLBACK_RESTORED' "$drifted_controller_output" || fail "drifted-controller timer failure did not restore the checkpoint: $(<"$drifted_controller_output"); compose log: $(<"$FAKE_COMPOSE_LOG")"
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_STATE") == "$drifted_tag_controller_image_id" ]] || fail 'drifted-controller rollback did not preserve the prior tag mapping'
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == sha256:3333333333333333333333333333333333333333333333333333333333333333 ]] || fail 'drifted-controller rollback restarted an unreviewed controller image'
checkpoint_path=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$drifted_controller_output")
grep -Fxq "CI_FLEET_CONTROLLER_IMAGE_ID=$drifted_tag_controller_image_id" "$checkpoint_path/image-ids.env" || fail 'checkpoint omitted the drifted controller tag image ID'
grep -Fxq "CI_FLEET_CONTROLLER_LIVE_IMAGE_ID=$drifted_live_controller_image_id" "$checkpoint_path/image-ids.env" || fail 'checkpoint omitted the drifted live controller image ID'
unset FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_DRIFTED_CONTROLLER_ROLLBACK:-0} != 1 ]] || { printf 'DRIFTED_CONTROLLER_ROLLBACK_REGRESSION_OK\n'; exit 0; }
printf '%s\n' "$drifted_tag_controller_image_id" >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
stopped_runner_output=$tmp/stopped-runner-timer-rollback.out
export FAKE_COMPOSE_LOG=$tmp/stopped-runner-timer-rollback-compose.log
export FAKE_ALL_RUNNER_STATE=$tmp/stopped-candidate-runner
: >"$FAKE_COMPOSE_LOG"
rm -f "$FAKE_RUNNER_IMAGE_STATE" "$FAKE_RUNNER_IMAGE_ID_STATE" "$FAKE_ALL_RUNNER_STATE"
export FAKE_CREATE_STOPPED_RUNNER_ON_TIMER_FAILURE=1
export FAKE_FAIL_TIMER_ENABLE=1
if "$installer" --upgrade --config-repo "$config_repo" --config-identity fixture-org/fleet-config --controller example-ci-01 --ref "$ref_two" >"$stopped_runner_output" 2>&1; then
  fail 'stopped-runner timer activation failure unexpectedly succeeded'
fi
unset FAKE_CREATE_STOPPED_RUNNER_ON_TIMER_FAILURE FAKE_FAIL_TIMER_ENABLE
grep -Fq 'CHECKPOINT_CREATED' "$stopped_runner_output" || fail 'stopped-runner timer failure changed state before checkpointing'
grep -Fq 'DRAIN_OK managed_runners=0' "$stopped_runner_output" || fail 'stopped-runner timer failure did not drain before activation'
grep -Fq 'ROLLBACK_RESTORED' "$stopped_runner_output" || fail "stopped candidate runner blocked absent-tag rollback: $(<"$stopped_runner_output"); compose log: $(<"$FAKE_COMPOSE_LOG")"
checkpoint_path=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$stopped_runner_output")
grep -Fxq 'CI_FLEET_RUNNER_IMAGE_ID=absent' "$checkpoint_path/image-ids.env" || fail 'stopped-runner checkpoint did not preserve the absent runner tag'
[[ ! -e "$FAKE_ALL_RUNNER_STATE" ]] || fail 'rollback retained the stopped candidate runner'
[[ $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == sha256:4444444444444444444444444444444444444444444444444444444444444444 ]] || fail 'stopped-runner rollback did not rebuild the reviewed runner image'
container_rm_line=$(grep -n -m1 '^container-rm|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
runner_tag_line=$(grep -n "^image-tag|sha256:$runner_image_digest|$FAKE_RUNNER_IMAGE$" "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
rollback_up_line=$(grep -n '^up|' "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
[[ -n "$container_rm_line" && -n "$runner_tag_line" && -n "$rollback_up_line" && "$container_rm_line" -lt "$runner_tag_line" && "$runner_tag_line" -lt "$rollback_up_line" ]] || fail 'rollback did not remove the stopped candidate runner before restoring images and restarting the controller'
printf '%s\n' "$engine_ref" >"$FAKE_RUNNER_IMAGE_STATE"
printf '%s\n' "$prior_runner_image_id" >"$FAKE_RUNNER_IMAGE_ID_STATE"
unset FAKE_ALL_RUNNER_STATE FAKE_COMPOSE_LOG
# The following maintenance-only case starts with both reviewed image IDs.
printf '%s\n' "sha256:3333333333333333333333333333333333333333333333333333333333333333" >"$FAKE_CONTROLLER_IMAGE_ID_STATE"
printf '%s\n' "sha256:3333333333333333333333333333333333333333333333333333333333333333" >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
[[ ${CI_FLEET_TEST_STOP_AFTER_STOPPED_RUNNER_ROLLBACK:-0} != 1 ]] || { printf 'STOPPED_RUNNER_ROLLBACK_REGRESSION_OK\n'; exit 0; }
restartable_tag_build_output=$tmp/restartable-tag-build.out
export FAKE_COMPOSE_LOG=$tmp/restartable-tag-build-compose.log
: >"$FAKE_COMPOSE_LOG"
printf 'exited\n' >"$FAKE_CONTROLLER_STATUS_FILE"
prior_runner_image_id=$(<"$FAKE_RUNNER_IMAGE_ID_STATE")
prior_controller_image_id=$(<"$FAKE_CONTROLLER_IMAGE_ID_STATE")
export FAKE_FAIL_TIMER_ENABLE=1
if "$installer" --upgrade "${base_args[@]}" --config-identity fixture-org/fleet-config --ref "$ref_two" >"$restartable_tag_build_output" 2>&1; then
  fail 'matching-image timer activation failure unexpectedly succeeded'
fi
unset FAKE_FAIL_TIMER_ENABLE
stop_line=$(grep -n -m1 '^stop|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
[[ -n "$stop_line" ]] || fail 'restartable controller did not stop before activation'
if grep -q '^build|' "$FAKE_COMPOSE_LOG"; then fail 'restartable controller rebuilt matching reviewed images'; fi
grep -Fq 'DRAIN_OK managed_runners=0' "$restartable_tag_build_output" || fail 'restartable controller activation did not wait for drain'
grep -Fq 'ROLLBACK_RESTORED' "$restartable_tag_build_output" || fail 'matching-image timer activation failure did not restore the checkpoint'
[[ -f "$FAKE_DOCKER_STATE" && ! -f "$FAKE_CONTROLLER_STATUS_FILE" ]] || fail 'matching-image timer activation failure did not restore the installed controller'
grep -Fxq "CI_FLEET_RUNNER_IMAGE=$FAKE_RUNNER_IMAGE" "$rendered_env" || fail 'matching-image timer activation failure changed installed environment'
grep -Fxq "CI_FLEET_RUNNER_IMAGE=sha256:$runner_image_digest" "$FAKE_CONTROLLER_ENV_FILE" || fail 'matching-image timer activation failure did not restore the installed controller environment'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$rendered_env" || fail 'matching-image timer activation failure changed installed state'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$prior_manager" ]] || fail 'matching-image timer activation failure changed the installed manager'
[[ $(<"$FAKE_RUNNER_IMAGE_ID_STATE") == "$prior_runner_image_id" ]] || fail 'timer rollback changed the reviewed runner image ID'
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_STATE") == "$prior_controller_image_id" ]] || fail 'rollback did not restore the prior controller tag image ID'
checkpoint_path=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$restartable_tag_build_output")
image_ids_file=$checkpoint_path/image-ids.env
format_marker=$checkpoint_path/format-version
[[ -d "$checkpoint_path" && $(stat -c %a "$checkpoint_path") == 700 ]] || fail 'image rollback checkpoint is not a mode-0700 directory'
[[ -f "$format_marker" && ! -L "$format_marker" && $(stat -c '%u:%a:%s' "$format_marker") == "$(id -u):600:2" && $(<"$format_marker") == 3 ]] || fail 'managed checkpoint lacks the exact root-owned mode-0600 format marker'
[[ -f "$image_ids_file" && $(stat -c %a "$image_ids_file") == 600 && $(wc -l <"$image_ids_file") == 2 ]] || fail 'checkpoint image map is not exactly one mode-0600 two-ID file'
grep -Fxq "CI_FLEET_RUNNER_IMAGE_ID=$prior_runner_image_id" "$image_ids_file" || fail 'checkpoint omitted the prior runner image ID'
grep -Fxq "CI_FLEET_CONTROLLER_IMAGE_ID=$prior_controller_image_id" "$image_ids_file" || fail 'checkpoint omitted the prior controller image ID'
awk -F'|' -v runner="$prior_runner_image_id" -v controller="$prior_controller_image_id" \
  -v runner_tag="$FAKE_RUNNER_IMAGE" -v controller_tag="$FAKE_CONTROLLER_IMAGE" '
  $1 == "image-tag" && $3 == runner_tag { runner_ready = ($2 == runner) }
  $1 == "image-tag" && $3 == controller_tag { controller_ready = ($2 == controller) }
  $1 == "up" {
    starts++
    if (starts == 2 && runner_ready && controller_ready) restored = 1
    runner_ready = controller_ready = 0
  }
  END { exit !(starts == 2 && restored) }
' "$FAKE_COMPOSE_LOG" || fail 'rollback did not restore both image tags between candidate and rollback startup'
[[ ${CI_FLEET_TEST_STOP_AFTER_RESTARTABLE_TAG_BUILD:-0} != 1 ]] || { printf 'RESTARTABLE_TAG_BUILD_REGRESSION_OK\n'; exit 0; }
printf 'CI_FLEET_RUNNER_IMAGE_ID=invalid\nCI_FLEET_CONTROLLER_IMAGE_ID=%s\n' "$prior_controller_image_id" >"$image_ids_file"
: >"$FAKE_COMPOSE_LOG"
rm -f "$FAKE_DOCKER_STATE" "$FAKE_CONTROLLER_STATUS_FILE" "$FAKE_CONTROLLER_PROVENANCE_FILE" "$FAKE_CONTROLLER_IMAGE_ID_FILE" "$FAKE_CONTROLLER_ENV_FILE"
expect_failure 'checkpoint image mappings are invalid' "$installer" --rollback
if grep -q '^up|' "$FAKE_COMPOSE_LOG"; then fail 'malformed checkpoint image ID restarted the prior controller'; fi
[[ ! -f "$FAKE_DOCKER_STATE" ]] || fail 'malformed checkpoint image ID restored the prior controller'
printf 'CI_FLEET_RUNNER_IMAGE_ID=%s\nCI_FLEET_CONTROLLER_IMAGE_ID=%s\n' "$prior_runner_image_id" "$prior_controller_image_id" >"$image_ids_file"
expect_success "$installer" --rollback >/dev/null
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'repaired checkpoint did not restore the prior controller'
legacy_checkpoint=$root/var/lib/ci-fleet/checkpoints/legacy-checkpoint
cp -a "$checkpoint_path" "$legacy_checkpoint"
rm -f "$legacy_checkpoint/format-version" "$legacy_checkpoint/image-ids.env"
touch "$legacy_checkpoint/.complete"
: >"$FAKE_COMPOSE_LOG"
legacy_output=$tmp/legacy-checkpoint.out
if ! "$installer" --rollback >"$legacy_output" 2>&1; then
  fail "legacy checkpoint was rejected: $(<"$legacy_output")"
fi
grep -Fq 'ROLLBACK_LEGACY_IMAGE_STATE_UNVERIFIED' "$legacy_output" || fail 'legacy rollback omitted its image-state warning'
if grep -Eq '^image-(tag|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'legacy rollback claimed or changed image identity'; fi
legacy_runner_id=$(<"$FAKE_RUNNER_IMAGE_ID_STATE")
printf 'sha256:%064d\n' 7 >"$FAKE_RUNNER_IMAGE_ID_STATE"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'ROLLBACK_IMAGE_REINSTALL_REQUIRED' "$installer" --rollback
if [[ ! -f "$FAKE_DOCKER_STATE" ]] || grep -Eq '^(stop|up|rm|build|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'legacy image mismatch caused rollback side effects'; fi
printf '%s\n' "$legacy_runner_id" >"$FAKE_RUNNER_IMAGE_ID_STATE"
printf '4\n' >"$legacy_checkpoint/format-version"
chmod 0600 "$legacy_checkpoint/format-version"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'checkpoint format marker is invalid' "$installer" --rollback
if [[ ! -f "$FAKE_DOCKER_STATE" ]] || grep -Eq '^(stop|up|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'unknown checkpoint version caused rollback side effects'; fi
printf '2\n' >"$legacy_checkpoint/format-version"
: >"$FAKE_COMPOSE_LOG"
expect_failure 'checkpoint image mappings are invalid' "$installer" --rollback
if [[ ! -f "$FAKE_DOCKER_STATE" ]] || grep -Eq '^(stop|up|image-(tag|rm))\|' "$FAKE_COMPOSE_LOG"; then fail 'version-2 checkpoint without image state caused rollback side effects'; fi
rm -rf "$legacy_checkpoint"
format_two_checkpoint=$root/var/lib/ci-fleet/checkpoints/format-two-checkpoint
cp -a "$checkpoint_path" "$format_two_checkpoint"
printf '2\n' >"$format_two_checkpoint/format-version"
rm -f "$format_two_checkpoint/current-link" "$format_two_checkpoint/current-absent"
touch "$format_two_checkpoint/.complete"
expect_success "$installer" --rollback >/dev/null
[[ -L "$root/opt/ci-fleet/current" && $(readlink -f "$root/opt/ci-fleet/current") == $(<"$format_two_checkpoint/release-target") ]] || fail 'format-2 checkpoint did not restore its validated release target'
rm -rf "$format_two_checkpoint"
unset FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_CHECKPOINT_COMPAT:-0} != 1 ]] || { printf 'CHECKPOINT_COMPAT_REGRESSIONS_OK\n'; exit 0; }
[[ ${CI_FLEET_TEST_STOP_AFTER_IMAGE_ROLLBACK:-0} != 1 ]] || { printf 'IMAGE_ROLLBACK_REGRESSION_OK\n'; exit 0; }
# Match the other readiness probes while slower hosts verify release trees.
terminate_upgrade() {
  local output=$1 marker=$2 second_term_marker=${3:-} pid status=0 attempt
  export CI_FLEET_TEST_PAUSE_AFTER_DRAIN_FILE=$marker
  if [[ -n "$second_term_marker" ]]; then
    : >"$second_term_marker"
    export FAKE_DELAY_UP_ONCE=$second_term_marker
  fi
  "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$output" 2>&1 &
  pid=$!
  for ((attempt = 0; attempt < 1200; attempt++)); do
    [[ ! -f "$marker" ]] || break
    sleep 0.05
  done
  if [[ ! -f "$marker" ]]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail 'TERM regression did not reach the drained transaction'
  fi
  kill -TERM "$pid"
  if [[ -n "$second_term_marker" ]]; then
    for ((attempt = 0; attempt < 1200; attempt++)); do
      [[ ! -f "${second_term_marker}.entered" ]] || break
      sleep 0.05
    done
    [[ -f "${second_term_marker}.entered" ]] || fail 'TERM regression did not enter checkpoint restoration'
    kill -TERM "$pid"
  fi
  if wait "$pid"; then status=0; else status=$?; fi
  unset CI_FLEET_TEST_PAUSE_AFTER_DRAIN_FILE FAKE_DELAY_UP_ONCE
  [[ "$status" == 143 ]] || fail "TERM regression changed the signal exit status: $status"
}
paused_term_output=$tmp/paused-term-rollback.out
export FAKE_RUNNER_STATE=$tmp/paused-term-managed-runner
export FAKE_KEEP_RUNNER_ON_PAUSE=1
: >"$FAKE_RUNNER_STATE"
rm -f "$FAKE_PAUSED_STATE"
"$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$paused_term_output" 2>&1 &
paused_term_pid=$!
for ((attempt = 0; attempt < 1200; attempt++)); do
  [[ ! -f "$FAKE_PAUSED_STATE" ]] || break
  sleep 0.05
done
if [[ ! -f "$FAKE_PAUSED_STATE" ]]; then
  kill -TERM "$paused_term_pid" 2>/dev/null || true
  wait "$paused_term_pid" 2>/dev/null || true
  fail 'TERM regression did not reach the paused drain phase'
fi
if grep -Fq 'DRAIN_OK managed_runners=0' "$paused_term_output"; then fail 'TERM regression passed the drain phase before signaling'; fi
kill -TERM "$paused_term_pid"
rm -f "$FAKE_RUNNER_STATE"
if wait "$paused_term_pid"; then paused_term_status=0; else paused_term_status=$?; fi
unset FAKE_KEEP_RUNNER_ON_PAUSE FAKE_RUNNER_STATE
[[ "$paused_term_status" == 143 ]] || fail "paused TERM regression changed the signal exit status: $paused_term_status"
grep -Fq 'ROLLBACK_RESTORED' "$paused_term_output" || fail "paused TERM did not report checkpoint restoration: $(<"$paused_term_output")"
[[ ! -f "$FAKE_PAUSED_STATE" && -f "$FAKE_DOCKER_STATE" ]] || fail 'TERM before DRAIN_OK did not restore the active controller'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$rendered_env" || fail 'TERM before DRAIN_OK did not restore installed state'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$prior_manager" ]] || fail 'TERM before DRAIN_OK did not restore the prior manager release'
[[ ${CI_FLEET_TEST_STOP_AFTER_PAUSED_TERM:-0} != 1 ]] || { printf 'PAUSED_TERM_REGRESSION_OK\n'; exit 0; }
term_output=$tmp/term-rollback.out
terminate_upgrade "$term_output" "$tmp/term-pause" "$tmp/term-rollback-up"
grep -Fq 'ROLLBACK_RESTORED' "$term_output" || fail "TERM did not report checkpoint restoration: $(<"$term_output")"
[[ ! -f "$FAKE_PAUSED_STATE" && -f "$FAKE_DOCKER_STATE" ]] || fail 'TERM did not restore the active controller'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$rendered_env" || fail 'TERM did not restore installed state'
term_failure_output=$tmp/term-rollback-failure.out
export FAKE_FAIL_UP_ONCE=$tmp/term-rollback-fail-up
: >"$FAKE_FAIL_UP_ONCE"
terminate_upgrade "$term_failure_output" "$tmp/term-failure-pause"
unset FAKE_FAIL_UP_ONCE
grep -Fq 'ROLLBACK_FAILED' "$term_failure_output" || fail 'TERM rollback failure was not reported'
expect_success "$installer" --rollback >/dev/null
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'explicit rollback did not recover after TERM rollback failure'
[[ ${CI_FLEET_TEST_STOP_AFTER_TERM_ROLLBACK:-0} != 1 ]] || { printf 'TERM_ROLLBACK_REGRESSION_OK\n'; exit 0; }
managed_preflight_output=$tmp/managed-preflight.out
export FAKE_ACTIVE_MANAGED_STATE=$tmp/active-managed-after-drain
export FAKE_ACTIVE_MANAGED_AFTER_STOP=$FAKE_ACTIVE_MANAGED_STATE
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >"$managed_preflight_output" 2>&1; then
  fail 'managed candidate preflight skipped an active managed container after drain'
fi
unset FAKE_ACTIVE_MANAGED_AFTER_STOP FAKE_ACTIVE_MANAGED_STATE
grep -Fq 'DRAIN_OK managed_runners=0' "$managed_preflight_output" || fail 'managed candidate preflight ran before drain completed'
grep -Fq 'managed containers already active for this instance' "$managed_preflight_output" || fail 'managed candidate preflight did not check active managed containers'
grep -Fq 'ROLLBACK_RESTORED' "$managed_preflight_output" || fail 'managed candidate preflight failure did not restore the checkpoint'
rm -f "$tmp/active-managed-after-drain"
[[ ${CI_FLEET_TEST_STOP_AFTER_MANAGED_PREFLIGHT:-0} != 1 ]] || { printf 'MANAGED_PREFLIGHT_REGRESSION_OK\n'; exit 0; }
export FAKE_FAIL_KILL_ONCE=$tmp/fail-kill-once
: >"$FAKE_FAIL_KILL_ONCE"
expect_failure 'failed to signal the paused controller' "$installer" --upgrade "${base_args[@]}" --ref "$ref_two"
unset FAKE_FAIL_KILL_ONCE
[[ ! -f "$FAKE_PAUSED_STATE" && -f "$FAKE_DOCKER_STATE" ]] || fail 'failed drain left the prior controller paused'
export FAKE_RUNNER_STATE_ONCE=$tmp/managed-runner-active FAKE_COMPOSE_LOG=$tmp/active-drain.log
: >"$FAKE_RUNNER_STATE_ONCE"
export FAKE_FAIL_UP_ONCE=$tmp/fail-up-once
: >"$FAKE_FAIL_UP_ONCE"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$ref_two"
awk -F'|' '
  $1 == "pause" { paused = 1 }
  $1 == "runner-draining" && paused { observed = 1 }
  $1 == "kill" || $1 == "up" { exit !observed }
  END { if (!observed) exit 1 }
' "$FAKE_COMPOSE_LOG" || fail 'upgrade did not observe the active runner after pause and before shutdown'
unset FAKE_RUNNER_STATE_ONCE FAKE_COMPOSE_LOG
unset FAKE_FAIL_UP_ONCE
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$root/etc/ci-fleet/ci-fleet.env" || fail 'failed activation did not restore capacity one'
[[ $(readlink -f "$root/opt/ci-fleet/manager/current") == "$prior_manager" ]] || fail 'failed activation did not restore the prior manager release'
[[ -f "$FAKE_DOCKER_STATE" ]] || fail 'failed activation did not restore the prior controller runtime'
export FAKE_RESTART_AFTER_UP=$tmp/restart-after-up
: >"$FAKE_RESTART_AFTER_UP"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$ref_two"
unset FAKE_RESTART_AFTER_UP
[[ ! -f "$FAKE_CONTROLLER_STATUS_FILE" && -f "$FAKE_DOCKER_STATE" ]] || fail 'restarting candidate blocked checkpoint restoration'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$root/etc/ci-fleet/ci-fleet.env" || fail 'restarting candidate rollback did not restore capacity one'
export FAKE_COMPOSE_LOG=$tmp/upgrade-compose.log
: >"$FAKE_COMPOSE_LOG"
expect_success "$installer" --upgrade "${base_args[@]}" --ref "$ref_two" >/dev/null
grep -Eq 'stop\|.*\|example-ci-01\|.* stop --timeout 2 controller$' "$FAKE_COMPOSE_LOG" || fail 'controller stop did not use the explicit graceful-shutdown timeout'
unset FAKE_COMPOSE_LOG
grep -Fq 'CI_FLEET_MAX_RUNNERS=2' "$root/etc/ci-fleet/ci-fleet.env" || fail 'upgrade did not apply capacity two'

mkdir -p "$root/var/lib/ci-fleet/checkpoints/99999999-incomplete"
printf 'restarting\n' >"$FAKE_CONTROLLER_STATUS_FILE"
rm -f "$root/var/lib/ci-fleet/install-state.json" "$root/etc/ci-fleet/ci-fleet.env"
export FAKE_SYSTEMCTL_LOG=$tmp/rollback-systemctl.log
expect_success "$installer" --rollback >/dev/null
grep -Fxq 'start ci-fleet-capacity.timer' "$FAKE_SYSTEMCTL_LOG" || fail 'rollback did not restore the active capacity timer'
unset FAKE_SYSTEMCTL_LOG
[[ ! -f "$FAKE_CONTROLLER_STATUS_FILE" ]] || fail 'explicit rollback did not recover a restarting controller'
grep -Fq 'CI_FLEET_MAX_RUNNERS=1' "$root/etc/ci-fleet/ci-fleet.env" || fail 'rollback did not restore capacity one'

ref_three=$(write_config drained 2 2)
failed_current_output=$tmp/failed-current-rollback.out
export FAKE_COMPOSE_LOG=$tmp/failed-current-rollback-compose.log
export FAKE_STOPPED_CONTROLLER_STATE=$tmp/failed-current-stopped-controller
export FAKE_ACTIVE_MANAGED_STATE=$tmp/failed-current-preflight-blocker
export FAKE_ACTIVE_MANAGED_AFTER_STOP=$FAKE_ACTIVE_MANAGED_STATE
: >"$FAKE_COMPOSE_LOG"
dangling_current_target=$root/opt/ci-fleet/releases/missing/original
ln -sfn "$dangling_current_target" "$root/opt/ci-fleet/current"
if "$installer" --upgrade "${base_args[@]}" --ref "$ref_three" >"$failed_current_output" 2>&1; then
  fail 'failed-current preflight failure unexpectedly succeeded'
fi
unset FAKE_ACTIVE_MANAGED_AFTER_STOP FAKE_ACTIVE_MANAGED_STATE
rm -f "$tmp/failed-current-preflight-blocker"
grep -Fq 'DRAIN_OK managed_runners=0' "$failed_current_output" || fail 'failed-current fixture did not drain the prior controller'
grep -Fq 'managed containers already active for this instance' "$failed_current_output" || fail 'failed-current fixture did not fail in candidate preflight'
grep -Fq 'ROLLBACK_RESTORED' "$failed_current_output" || fail "failed-current rollback did not restore the prior controller: $(<"$failed_current_output")"
checkpoint_path=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$failed_current_output")
grep -Fxq "$root/opt/ci-fleet/releases/$engine_ref" "$checkpoint_path/release-target" || fail 'failed-current checkpoint omitted its validated rollback release'
[[ $(readlink -f "$root/opt/ci-fleet/current") == $(<"$checkpoint_path/release-target") ]] || fail 'failed-current rollback did not normalize the dangling link to validated fallback authority'
[[ -f "$FAKE_DOCKER_STATE" && ! -f "$FAKE_STOPPED_CONTROLLER_STATE" ]] || fail 'failed-current rollback did not recreate the prior running controller'
[[ $(<"$FAKE_CONTROLLER_IMAGE_ID_FILE") == "$prior_controller_image_id" ]] || fail 'failed-current rollback did not restore the prior controller image'
grep -Fxq 'CI_FLEET_MAX_RUNNERS=1' "$FAKE_CONTROLLER_ENV_FILE" || fail 'failed-current rollback did not restore the prior controller identity'
if grep -q '^build|' "$FAKE_COMPOSE_LOG"; then fail 'failed-current fixture built the candidate before proving rollback'; fi
rollback_rm_line=$(grep -n -m1 '^rm|' "$FAKE_COMPOSE_LOG" | cut -d: -f1 || true)
rollback_up_line=$(grep -n '^up|' "$FAKE_COMPOSE_LOG" | tail -n1 | cut -d: -f1 || true)
[[ -n "$rollback_rm_line" && -n "$rollback_up_line" && "$rollback_rm_line" -lt "$rollback_up_line" ]] || fail 'failed-current rollback did not remove stopped state before recreating the prior controller'
unset FAKE_STOPPED_CONTROLLER_STATE FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_FAILED_CURRENT_ROLLBACK:-0} != 1 ]] || { printf 'FAILED_CURRENT_ROLLBACK_REGRESSION_OK\n'; exit 0; }
missing_current_output=$tmp/missing-current-restartable.out
export FAKE_COMPOSE_LOG=$tmp/missing-current-restartable-compose.log
: >"$FAKE_COMPOSE_LOG"
rm -f "$root/opt/ci-fleet/current"
printf 'dead\n' >"$FAKE_CONTROLLER_STATUS_FILE"
if ! "$installer" --upgrade "${base_args[@]}" --ref "$ref_three" >"$missing_current_output" 2>&1; then
  grep -Fq 'cannot stop restartable controller state without its runtime release: dead' "$missing_current_output" || fail "missing-current convergence failed unexpectedly: $(<"$missing_current_output")"
  if grep -Eq '^(stop|build|up|down|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'missing-current convergence mutated the controller before validating a drain release'; fi
  fail "missing-current convergence did not use the validated candidate release: $(<"$missing_current_output")"
fi
unset FAKE_COMPOSE_LOG
[[ ! -f "$FAKE_DOCKER_STATE" && ! -f "$FAKE_CONTROLLER_STATUS_FILE" ]] || fail 'non-active convergence retained a dead controller'
[[ $(readlink -f "$root/opt/ci-fleet/current") == "$root/opt/ci-fleet/releases/$engine_ref" ]] || fail 'missing-current convergence did not repair the current release link'
grep -Fq 'CI_FLEET_CONTROLLER_STATE=drained' "$root/etc/ci-fleet/ci-fleet.env" || fail 'drained state was not rendered'
grep -Fq 'CI_FLEET_MAX_RUNNERS=0' "$root/etc/ci-fleet/ci-fleet.env" || fail 'drained controller retained effective capacity'
[[ ! -f "$FAKE_DOCKER_STATE" ]] || fail 'drained controller remained running'
export FAKE_RUNNER_STATE=$tmp/drained-managed-runner
: >"$FAKE_RUNNER_STATE"
expect_failure 'DRIFT managed_runners' "$installer" --check "${base_args[@]}" --ref "$ref_three"
rm -f "$FAKE_RUNNER_STATE"
unset FAKE_RUNNER_STATE
export FAKE_ALL_RUNNER_STATE=$tmp/drained-exited-managed-runner
: >"$FAKE_ALL_RUNNER_STATE"
: >"$FAKE_DOCKER_PS_LOG"
python3 -c 'import json, pathlib, sys; path = pathlib.Path(sys.argv[1]); value = json.loads(path.read_text()); value["default-address-pools"][0]["size"] = 27; path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")' "$daemon_config"
expect_failure 'DRIFT managed_runners' "$installer" --check "${base_args[@]}" --ref "$ref_three"
policy_runner_cleanup=$(expect_success "$installer" --install "${base_args[@]}" --ref "$ref_three")
grep -Fq 'NETWORK_POLICY_APPLIED' <<<"$policy_runner_cleanup" || fail 'drained policy drift did not use the policy apply path'
[[ ! -f "$FAKE_ALL_RUNNER_STATE" ]] || fail 'policy apply did not remove the stopped managed runner'
grep -Fq 'label=io.randomdevelopment.ci-fleet.instance=example-ci-01' "$FAKE_DOCKER_PS_LOG" || fail 'policy-path runner cleanup was not scoped to the selected instance'
policy_runner_check=$(expect_success "$installer" --check "${base_args[@]}" --ref "$ref_three")
grep -Fq 'CHECK_OK' <<<"$policy_runner_check" || fail "post-policy runner cleanup did not pass check: $policy_runner_check"
if grep -Fq 'DRIFT managed_runners' <<<"$policy_runner_check"; then fail 'post-policy check retained managed-runner drift'; fi
unset FAKE_ALL_RUNNER_STATE

ref_four=$(write_config disabled 2 2)
expect_success "$installer" --upgrade "${base_args[@]}" --ref "$ref_four" >/dev/null
grep -Fq 'CI_FLEET_CONTROLLER_STATE=disabled' "$root/etc/ci-fleet/ci-fleet.env" || fail 'disabled state was not rendered'
export FAKE_RUNNER_STATE=$tmp/disabled-managed-runner
: >"$FAKE_RUNNER_STATE"
expect_failure 'DRIFT managed_runners' "$installer" --check "${base_args[@]}" --ref "$ref_four"
rm -f "$FAKE_RUNNER_STATE"
unset FAKE_RUNNER_STATE

export FAKE_RUNNER_STATE_ONCE=$tmp/orphaned-managed-runner
: >"$FAKE_RUNNER_STATE_ONCE"
export FAKE_ALL_RUNNER_STATE=$tmp/uninstall-stopped-managed-runner
: >"$FAKE_ALL_RUNNER_STATE"
: >"$root/etc/ci-fleet/monitoring.env"
mkdir -p "$root/var/lib/ci-fleet/health"
printf '{"status":"healthy"}\n' >"$root/var/lib/ci-fleet/health/latest.json"
: >"$FAKE_DOCKER_PS_LOG"
uninstall_output=$tmp/dangling-current-uninstall.out
export FAKE_COMPOSE_LOG=$tmp/dangling-current-uninstall-compose.log
: >"$FAKE_COMPOSE_LOG"
export FAKE_STOPPED_CONTROLLER_STATE=$tmp/uninstall-created-controller
: >"$FAKE_STOPPED_CONTROLLER_STATE"
printf 'created\n' >"$FAKE_CONTROLLER_STATUS_FILE"
ln -sfn '../../unavailable-relative-release' "$root/opt/ci-fleet/current"
if ! "$installer" --uninstall >"$uninstall_output" 2>&1; then
  grep -Fq 'cannot stop restartable controller state without its runtime release: created' "$uninstall_output" || fail "dangling-current uninstall failed unexpectedly: $(<"$uninstall_output")"
  if grep -Eq '^(stop|build|up|down|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'dangling-current uninstall mutated the controller before validating a drain release'; fi
  fail "dangling-current uninstall did not use a validated installed release: $(<"$uninstall_output")"
fi
unset FAKE_STOPPED_CONTROLLER_STATE FAKE_COMPOSE_LOG
grep -Fq 'UNINSTALL_OK' "$uninstall_output" || fail 'dangling-current uninstall did not complete'
[[ ! -f "$FAKE_RUNNER_STATE_ONCE" ]] || fail 'uninstall did not wait for an orphaned managed runner'
[[ ! -f "$FAKE_ALL_RUNNER_STATE" ]] || fail 'uninstall retained stopped managed runners'
grep -Fq 'label=io.randomdevelopment.ci-fleet.instance=example-ci-01' "$FAKE_DOCKER_PS_LOG" || fail 'uninstall runner cleanup was not scoped to the installed instance'
if grep -Eq 'label=io.randomdevelopment.ci-fleet.instance=$' "$FAKE_DOCKER_PS_LOG"; then fail 'uninstall runner cleanup used an empty instance filter'; fi
unset FAKE_RUNNER_STATE_ONCE FAKE_ALL_RUNNER_STATE
[[ ! -e "$root/opt/ci-fleet/current" && ! -L "$root/opt/ci-fleet/current" && ! -e "$root/var/lib/ci-fleet/install-state.json" ]] || fail 'uninstall left active installation state'
[[ -f "$host_config" && -f "$pem" ]] || fail 'uninstall removed preserved host credentials'
[[ -f "$root/etc/ci-fleet/monitoring.env" ]] || fail 'uninstall removed host-local monitoring configuration'
[[ ! -e "$root/var/lib/ci-fleet/health" ]] || fail 'uninstall retained fleet-owned health state'
expect_success "$installer" --rollback >/dev/null
dangling_uninstall_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); value=$2} END {print value}' "$uninstall_output")
[[ $(readlink -f "$root/opt/ci-fleet/current") == $(<"$dangling_uninstall_checkpoint/release-target") ]] || fail 'explicit rollback did not normalize a dangling current pointer to trusted release authority'
export FAKE_COMPOSE_LOG=$tmp/damaged-uninstall-compose.log
: >"$FAKE_COMPOSE_LOG"
ln -sfn "$root/opt/ci-fleet/releases/missing/runtime" "$root/opt/ci-fleet/current"
ln -sfn "$root/opt/ci-fleet/manager/releases/missing" "$root/opt/ci-fleet/manager/current"
: >"$FAKE_DOCKER_STATE"
expect_failure 'a trusted complete canonical manager release is required to uninstall the running controller' "$installer" --uninstall
[[ -f "$root/var/lib/ci-fleet/install-state.json" && -f "$root/etc/systemd/system/ci-fleet-health.service" ]] || fail 'untrusted present-controller uninstall removed managed state'
if grep -Eq '^(stop|down|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'untrusted present-controller uninstall invoked Compose'; fi
rm -f "$FAKE_DOCKER_STATE"
# Withhold rendered source identity so the dangling pointers have no authority.
mv "$root/etc/ci-fleet/ci-fleet.env" "$tmp/damaged-uninstall.env"
export FAKE_ALL_RUNNER_STATE=$tmp/damaged-no-controller-inactive-runner
: >"$FAKE_ALL_RUNNER_STATE"
expect_failure 'a trusted complete runtime release is required before controller mutation' "$installer" --uninstall
[[ -f "$FAKE_ALL_RUNNER_STATE" ]] || fail 'damaged no-controller uninstall removed a runner before validating runtime authority'
[[ -f "$root/var/lib/ci-fleet/install-state.json" && -f "$root/etc/systemd/system/ci-fleet-health.service" ]] || fail 'damaged no-controller uninstall removed managed state'
if grep -Eq '^(stop|down|rm)\|' "$FAKE_COMPOSE_LOG"; then fail 'damaged no-controller uninstall invoked Compose'; fi
mv "$tmp/damaged-uninstall.env" "$root/etc/ci-fleet/ci-fleet.env"
unset FAKE_ALL_RUNNER_STATE FAKE_COMPOSE_LOG
[[ ${CI_FLEET_TEST_STOP_AFTER_DAMAGED_UNINSTALL:-0} != 1 ]] || { printf 'DAMAGED_UNINSTALL_REGRESSION_OK\n'; exit 0; }
[[ ${CI_FLEET_TEST_STOP_AFTER_CURRENT_LINK_FALLBACK:-0} != 1 ]] || { printf 'CURRENT_LINK_FALLBACK_REGRESSIONS_OK\n'; exit 0; }

adopt_root=$tmp/adopt-host
export CI_FLEET_ROOT_PREFIX=$adopt_root
export FAKE_DOCKER_STATE=$tmp/adopt-controller-running
export FAKE_CONTROLLER_PROTOCOL_FILE=$tmp/adopt-controller-protocol
printf '<no value>\n' >"$FAKE_CONTROLLER_PROTOCOL_FILE"
mkdir -p "$adopt_root/etc/ci-fleet/secrets" "$adopt_root/etc/ssl/certs" "$adopt_root/etc/docker" "$adopt_root/var/run" "$adopt_root/opt/ci-fleet/deploy" "$adopt_root/opt/ci-fleet/scripts"
printf 'ID=debian\nVERSION_ID="12"\n' >"$adopt_root/etc/os-release"
printf 'fixture CA bundle\n' >"$adopt_root/etc/ssl/certs/ca-certificates.crt"
: >"$adopt_root/var/run/docker.sock"
adopt_pem=$adopt_root/etc/ci-fleet/secrets/github-app.pem
printf 'fixture only\n' >"$adopt_pem"
chmod 600 "$adopt_pem"
cp "$repo_root/deploy/compose.yaml" "$adopt_root/opt/ci-fleet/deploy/compose.yaml"
cp "$repo_root/scripts/healthcheck.sh" "$adopt_root/opt/ci-fleet/scripts/healthcheck.sh"
cp "$repo_root/scripts/health.py" "$adopt_root/opt/ci-fleet/scripts/health.py"
cp "$repo_root/scripts/status_auth.py" "$adopt_root/opt/ci-fleet/scripts/status_auth.py"
cp "$repo_root/scripts/cleanup.sh" "$adopt_root/opt/ci-fleet/scripts/cleanup.sh"
chmod 0755 "$adopt_root/opt/ci-fleet/scripts/healthcheck.sh" "$adopt_root/opt/ci-fleet/scripts/cleanup.sh"
printf '%s\n' \
  'CI_FLEET_GITHUB_APP_CLIENT_ID=Iv1.EXAMPLE' \
  'CI_FLEET_GITHUB_APP_INSTALLATION_ID=123456' \
  "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE=$adopt_pem" \
  'CI_FLEET_RUNNER_TTL=6h' \
  'CI_FLEET_CONTROLLER_STATE=active' \
  "CI_FLEET_RUNNER_IMAGE=$FAKE_RUNNER_IMAGE" \
  "CI_FLEET_CONTROLLER_IMAGE=$FAKE_CONTROLLER_IMAGE" \
  'CI_FLEET_INSTANCE=legacy-ci-01' >"$adopt_root/etc/ci-fleet/ci-fleet.env"
chmod 600 "$adopt_root/etc/ci-fleet/ci-fleet.env"
printf 'CI_FLEET_HEALTH_DISK_WARN_PERCENT=75\n' >"$adopt_root/etc/ci-fleet/monitoring.env"
chmod 600 "$adopt_root/etc/ci-fleet/monitoring.env"
: >"$FAKE_DOCKER_STATE"
printf 'sha256:%s\n' "$controller_image_digest" >"$FAKE_CONTROLLER_IMAGE_ID_FILE"
chmod 644 "$adopt_root/etc/ci-fleet/ci-fleet.env"
expect_failure 'rendered environment must be owned by root with mode 0600' "$installer" --adopt "${base_args[@]}" --ref "$ref_one"
chmod 600 "$adopt_root/etc/ci-fleet/ci-fleet.env"

export FAKE_COMPOSE_LOG=$tmp/adopt-compose.log
: >"$FAKE_COMPOSE_LOG"
: >"$FAKE_DOCKER_PS_LOG"
export FAKE_RESTART_AFTER_UP=$tmp/adopt-restart-after-up
: >"$FAKE_RESTART_AFTER_UP"
cp "$adopt_root/etc/ci-fleet/ci-fleet.env" "$tmp/adopt-incumbent.env"
adopt_failure_output=$tmp/adopt-restart-loop.out
set +e
"$installer" --adopt "${base_args[@]}" --ref "$ref_one" >"$adopt_failure_output" 2>&1
adopt_failure_status=$?
set -e
[[ "$adopt_failure_status" == 20 ]] || fail "adoption restart-loop rollback returned $adopt_failure_status instead of 20: $(<"$adopt_failure_output"); compose log: $(<"$FAKE_COMPOSE_LOG")"
[[ $(grep -Fc 'ROLLBACK_RESTORED checkpoint=' "$adopt_failure_output" || true) == 1 ]] || fail "adoption restart-loop rollback did not emit exactly one restored marker: $(<"$adopt_failure_output"); compose log: $(<"$FAKE_COMPOSE_LOG")"
[[ ! -e "$adopt_root/etc/docker/daemon.json" && ! -L "$adopt_root/etc/docker/daemon.json" ]] || fail 'adoption restart-loop rollback did not restore absent daemon.json'
cmp -s "$tmp/adopt-incumbent.env" "$adopt_root/etc/ci-fleet/ci-fleet.env" || fail 'legacy adoption rollback changed the installed environment'
adopt_checkpoint=$(awk '$1 == "CHECKPOINT_CREATED" {sub(/^path=/, "", $2); print $2; exit}' "$adopt_failure_output")
adopt_checkpoint_images=$adopt_checkpoint/image-env
grep -Fxq "CI_FLEET_ENGINE_REF=$engine_ref" "$adopt_checkpoint_images" || fail 'legacy checkpoint did not retain the installed engine revision'
grep -Fxq "CI_FLEET_CONTROLLER_IMAGE_DIGEST=sha256:$controller_image_digest" "$adopt_checkpoint_images" || fail 'legacy checkpoint did not retain the installed controller image ID'
grep -Fxq "CI_FLEET_RUNNER_IMAGE_DIGEST=sha256:$runner_image_digest" "$adopt_checkpoint_images" || fail 'legacy checkpoint did not retain the installed runner image ID'
grep -Fxq 'CI_FLEET_HEALTH_DISK_WARN_PERCENT=75' "$adopt_root/etc/ci-fleet/monitoring.env" || fail 'rollback changed host-local monitoring configuration'
grep -Eq '^killed\|[a-f0-9]{64}$' "$FAKE_COMPOSE_LOG" || fail 'rollback did not fence the restarting adoption candidate'
grep -Fq 'label=io.randomdevelopment.ci-fleet.instance=example-ci-01' "$FAKE_DOCKER_PS_LOG" || fail 'rollback did not drain runners for the candidate identity'
grep -Fq "rm|$adopt_root/etc/ci-fleet/ci-fleet.env|example-ci-01" "$FAKE_COMPOSE_LOG" || fail 'rollback did not remove the stopped candidate using its rendered environment'
grep -Fq 'CI_FLEET_INSTANCE=legacy-ci-01' "$adopt_root/etc/ci-fleet/ci-fleet.env" || fail 'failed adoption did not restore the installed controller identity'

adopt_result_file=$adopt_root/transaction-result.json
adopt_fd7_output=$tmp/adopt-restart-loop-fd7.out
: >"$adopt_result_file"
chmod 0600 "$adopt_result_file"
: >"$FAKE_COMPOSE_LOG"
: >"$FAKE_RESTART_AFTER_UP"
set +e
CI_FLEET_TRANSACTION_RESULT_FD=7 "$installer" --adopt "${base_args[@]}" --ref "$ref_one" 7>"$adopt_result_file" >"$adopt_fd7_output" 2>&1
adopt_fd7_status=$?
set -e
[[ "$adopt_fd7_status" == 20 ]] || fail "FD7 adoption restart-loop rollback returned $adopt_fd7_status instead of 20: $(<"$adopt_fd7_output"); compose log: $(<"$FAKE_COMPOSE_LOG")"
[[ $(grep -Fc 'ROLLBACK_RESTORED checkpoint=' "$adopt_fd7_output" || true) == 1 ]] || fail "FD7 adoption restart-loop rollback did not emit exactly one restored marker: $(<"$adopt_fd7_output"); compose log: $(<"$FAKE_COMPOSE_LOG")"
[[ $(wc -l <"$adopt_result_file") == 1 ]] || fail 'FD7 adoption restart-loop rollback did not write exactly one result line'
[[ $(<"$adopt_result_file") == '{"schema_version":1,"outcome":"rollback_verified"}' ]] || fail 'FD7 adoption restart-loop rollback wrote an unexpected result'
[[ ! -e "$adopt_root/etc/docker/daemon.json" && ! -L "$adopt_root/etc/docker/daemon.json" ]] || fail 'FD7 adoption restart-loop rollback did not restore absent daemon.json'
unset FAKE_RESTART_AFTER_UP
: >"$FAKE_COMPOSE_LOG"
export FAKE_SYSTEMCTL_LOG=$tmp/reconcile-timer-state-systemctl.log
: >"$FAKE_SYSTEMCTL_LOG"
export FAKE_DISABLED_TIMER=ci-fleet-reconcile.timer
export FAKE_RUNNER_STATE_ONCE=$tmp/adopt-managed-runner
: >"$FAKE_RUNNER_STATE_ONCE"
: >"$FAKE_DOCKER_PS_LOG"
adopt=$(expect_success "$installer" --adopt "${base_args[@]}" --config-identity RandomDevelopment/rd-delivery-config --ref "$ref_one")
grep -Fq 'CONVERGED mode=adopt' <<<"$adopt" || fail 'adoption did not converge'
[[ -f "$adopt_root/etc/ci-fleet/host.env" ]] || fail 'adoption did not separate host-local values'
grep -Fq 'label=io.randomdevelopment.ci-fleet.instance=legacy-ci-01' "$FAKE_DOCKER_PS_LOG" || fail 'adoption did not drain the installed controller instance'
if grep -Fxq 'enable --now ci-fleet-reconcile.timer' "$FAKE_SYSTEMCTL_LOG"; then fail 'adoption enabled a previously disabled reconcile timer'; fi
grep -Fxq 'disable --now ci-fleet-reconcile.timer' "$FAKE_SYSTEMCTL_LOG" || fail 'adoption did not preserve the disabled reconcile timer'
unset FAKE_RUNNER_STATE_ONCE FAKE_COMPOSE_LOG

git -C "$config_repo" commit -q --allow-empty -m 'disabled reconciliation timer upgrade fixture'
disabled_timer_ref=$(git -C "$config_repo" rev-parse HEAD)
: >"$FAKE_SYSTEMCTL_LOG"
expect_success "$installer" --upgrade "${base_args[@]}" --config-identity RandomDevelopment/rd-delivery-config --ref "$disabled_timer_ref" >/dev/null
if grep -Fxq 'enable --now ci-fleet-reconcile.timer' "$FAKE_SYSTEMCTL_LOG"; then fail 'upgrade enabled a previously disabled reconcile timer'; fi
grep -Fxq 'disable --now ci-fleet-reconcile.timer' "$FAKE_SYSTEMCTL_LOG" || fail 'upgrade did not preserve the disabled reconcile timer'
unset FAKE_DISABLED_TIMER

git -C "$config_repo" commit -q --allow-empty -m 'enabled reconciliation timer upgrade fixture'
enabled_timer_ref=$(git -C "$config_repo" rev-parse HEAD)
: >"$FAKE_SYSTEMCTL_LOG"
expect_success "$installer" --upgrade "${base_args[@]}" --config-identity RandomDevelopment/rd-delivery-config --ref "$enabled_timer_ref" >/dev/null
grep -Fxq 'enable --now ci-fleet-reconcile.timer' "$FAKE_SYSTEMCTL_LOG" || fail 'upgrade did not preserve the enabled reconcile timer'
unset FAKE_SYSTEMCTL_LOG
ref_one=$enabled_timer_ref
[[ ${CI_FLEET_TEST_STOP_AFTER_RECONCILE_TIMER_STATE:-0} != 1 ]] || { printf 'RECONCILE_TIMER_STATE_REGRESSION_OK\n'; exit 0; }

# Public pre-health engine fixture; do not depend on a local remote-tracking ref.
legacy_engine_ref=af9c0c13cd12866ce75dd6c43a4cda01915507e1
legacy_disabled_ref=$(write_config active 1 1 "$legacy_engine_ref" false omit)
expect_failure 'selected engine does not support status reporting configuration' "$installer" --upgrade "${base_args[@]}" --ref "$legacy_disabled_ref"
legacy_required_ref=$(write_config active 1 1 "$legacy_engine_ref" true omit)
expect_failure 'selected engine does not advertise required status reporting' "$installer" --upgrade "${base_args[@]}" --ref "$legacy_required_ref"
# Rejected fixture candidates are separate from the verified incumbent's history.
git -C "$config_repo" reset -q --hard "$ref_one"
# Exercise telemetry removal without changing the existing Docker network policy.
legacy_engine_ref=8bd27a2e7451806a1e37f79a15eeb7c677a12c3e
legacy_ref=$(write_config active 1 1 "$legacy_engine_ref" omit)
export FAKE_PRIOR_RUNNER_IMAGE=$FAKE_RUNNER_IMAGE
export FAKE_PRIOR_CONTROLLER_IMAGE=$FAKE_CONTROLLER_IMAGE
export FAKE_PRIOR_IMAGE_STATES=$tmp/telemetry-incumbent-image-states
mkdir -p "$FAKE_PRIOR_IMAGE_STATES"
cp "$FAKE_RUNNER_IMAGE_STATE" "$FAKE_PRIOR_IMAGE_STATES/runner-state"
cp "$FAKE_RUNNER_IMAGE_ID_STATE" "$FAKE_PRIOR_IMAGE_STATES/runner-id"
cp "$FAKE_CONTROLLER_IMAGE_STATE" "$FAKE_PRIOR_IMAGE_STATES/controller-state"
cp "$FAKE_CONTROLLER_IMAGE_ID_STATE" "$FAKE_PRIOR_IMAGE_STATES/controller-id"
export FAKE_ENGINE_REF=$legacy_engine_ref
export FAKE_RUNNER_IMAGE=ci-fleet-runner:${legacy_engine_ref:0:12}
export FAKE_CONTROLLER_IMAGE=ci-fleet-controller:${legacy_engine_ref:0:12}
# Legacy downgrade requires verified retained objects, not mutable reconstruction.
printf '%s\n%s\n' "sha256:$runner_image_digest" "sha256:$controller_image_digest" >>"$FAKE_AVAILABLE_IMAGE_IDS"
printf '%s %s\n%s %s\n' "sha256:$runner_image_digest" "$legacy_engine_ref" "sha256:$controller_image_digest" "$legacy_engine_ref" >>"$FAKE_AVAILABLE_IMAGE_IDS.revisions"
export FAKE_SYSTEMCTL_LOG=$tmp/legacy-systemctl.log
export FAKE_FAIL_CAPACITY_TIMER_ONCE=$tmp/fail-capacity-timer-once
: >"$FAKE_FAIL_CAPACITY_TIMER_ONCE"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$legacy_ref"
[[ -e "$adopt_root/etc/systemd/system/ci-fleet-capacity.timer" ]] || fail 'failed timer stop deleted telemetry units'
unset FAKE_FAIL_CAPACITY_TIMER_ONCE
export FAKE_FAIL_CAPACITY_STOP_ONCE=$tmp/fail-capacity-stop-once
: >"$FAKE_FAIL_CAPACITY_STOP_ONCE"
expect_failure 'ROLLBACK_RESTORED' "$installer" --upgrade "${base_args[@]}" --ref "$legacy_ref"
unset FAKE_FAIL_CAPACITY_STOP_ONCE
: >"$FAKE_SYSTEMCTL_LOG"
expect_success "$installer" --upgrade "${base_args[@]}" --ref "$legacy_ref" >/dev/null
grep -Fxq 'stop ci-fleet-capacity.service' "$FAKE_SYSTEMCTL_LOG" || fail 'legacy upgrade did not stop the in-flight capacity service'
unset FAKE_SYSTEMCTL_LOG
[[ $(readlink -f "$adopt_root/opt/ci-fleet/current") == "$adopt_root/opt/ci-fleet/releases/$legacy_engine_ref" ]] || fail 'upgrade could not restore a pre-telemetry engine'
[[ $(readlink -f "$adopt_root/opt/ci-fleet/manager/current") == "$adopt_root/opt/ci-fleet/manager/releases/$engine_ref" ]] || fail 'legacy downgrade replaced the forward-compatible manager'
[[ ! -e "$adopt_root/etc/systemd/system/ci-fleet-capacity.timer" ]] || fail 'legacy runtime retained capacity units'
retained_installer=$adopt_root/opt/ci-fleet/manager/current/scripts/install-worker-controller.sh
export FAKE_PRIOR_RUNNER_IMAGE=$FAKE_RUNNER_IMAGE
export FAKE_PRIOR_CONTROLLER_IMAGE=$FAKE_CONTROLLER_IMAGE
export FAKE_PRIOR_IMAGE_STATES=$tmp/telemetry-incumbent-image-states
cp "$FAKE_RUNNER_IMAGE_STATE" "$FAKE_PRIOR_IMAGE_STATES/runner-state"
cp "$FAKE_RUNNER_IMAGE_ID_STATE" "$FAKE_PRIOR_IMAGE_STATES/runner-id"
cp "$FAKE_CONTROLLER_IMAGE_STATE" "$FAKE_PRIOR_IMAGE_STATES/controller-state"
cp "$FAKE_CONTROLLER_IMAGE_ID_STATE" "$FAKE_PRIOR_IMAGE_STATES/controller-id"
export FAKE_ENGINE_REF=$engine_ref
export FAKE_RUNNER_IMAGE=ci-fleet-runner:${engine_ref:0:12}
export FAKE_CONTROLLER_IMAGE=ci-fleet-controller:${engine_ref:0:12}
expect_success "$retained_installer" --upgrade "${base_args[@]}" --ref "$ref_one" >/dev/null
[[ -f "$adopt_root/etc/systemd/system/ci-fleet-capacity.timer" ]] || fail 'upgrade back from legacy did not restore capacity units'
grep -Fq 'CI_FLEET_POOL=trusted-ci' "$adopt_root/etc/ci-fleet/ci-fleet.env" || fail 'upgrade back from legacy did not restore the telemetry pool'
# Continue configuration history from the exact commit just verified above.
git -C "$config_repo" reset -q --hard "$ref_one"
test_worker_observer_lifecycle() (
  local access=$adopt_root/etc/ci-fleet/observer store=$adopt_root/var/lib/ci-fleet-observer
  local active_ref enabled_ref disabled_ref output fail_disable=$tmp/fail-observer-disable-up
  local release=$adopt_root/opt/ci-fleet/releases/$engine_ref
  local -a authorize=(python3 -EsB "$release/scripts/install_worker_observer.py" authorize
                      --root "$adopt_root" --release "$release" --controller example-ci-01)
  export FAKE_COMPOSE_LOG=$tmp/observer-compose.log FAKE_SYSTEMCTL_LOG=$tmp/observer-systemctl.log
  : >"$FAKE_COMPOSE_LOG"
  [[ ! -e "$store" ]] || fail 'observer storage was prepared with no policy'
  expect_success "$retained_installer" --check "${base_args[@]}" --ref "$ref_one" >/dev/null
  install -d -m 0700 "$access"
  python3 - "$config_repo" "$access" <<'PY'
import json
import os
from pathlib import Path
import secrets
import sys

config, access = map(Path, sys.argv[1:])
evidence = config / "engine-rollout-evidence.json"
value = json.loads(evidence.read_text())
value["status_reporting_engine_capabilities"]["example-ci-01"]["endpoint_observation_ui"] = True
evidence.write_text(json.dumps(value))
fleet = config / "fleet.json"
value = json.loads(fleet.read_text())
value["controllers"]["example-ci-01"]["state"] = "active"
fleet.write_text(json.dumps(value))
os.umask(0o077)
for name, content in {
    "access.json": json.dumps({"backend_credential_file": "/etc/ci-fleet/observer/backend-bearer",
                               "gateway_evidence_file": "/etc/ci-fleet/observer/gateway.json"}),
    "gateway.json": json.dumps({"operator_access": "authenticated-authorized-https",
                                "upstream": "loopback-backend-bearer",
                                "client_authentication_headers": "stripped"}),
    "backend-bearer": secrets.token_urlsafe(32),
}.items():
    with (access / name).open("x") as stream:
        stream.write(content)
PY
  git -C "$config_repo" commit -qam 'fixture activate controller and review observer capability'
  active_ref=$(git -C "$config_repo" rev-parse HEAD)
  expect_success "$retained_installer" --upgrade "${base_args[@]}" --ref "$active_ref" >/dev/null
  [[ -f "$FAKE_DOCKER_STATE" ]] || fail 'observer lifecycle fixture requires a running incumbent controller'
  : >"$FAKE_COMPOSE_LOG"
  jq '.controllers["example-ci-01"].endpoint_ui = {enabled: true, access_file: "/etc/ci-fleet/observer/access.json"}' \
    "$config_repo/fleet.json" >"$tmp/observer-fleet.json"
  mv "$tmp/observer-fleet.json" "$config_repo/fleet.json"
  git -C "$config_repo" commit -qam 'fixture enable observer separately'
  enabled_ref=$(git -C "$config_repo" rev-parse HEAD)

  chmod 0644 "$access/gateway.json"
  expect_failure 'worker observer preparation failed' "$retained_installer" --upgrade "${base_args[@]}" --ref "$enabled_ref"
  ! grep -Eq '^(up|pause|stop)\|' "$FAKE_COMPOSE_LOG" || fail 'unsafe observer access changed the incumbent controller'
  chmod 0600 "$access/gateway.json"
  output=$(expect_success env FAKE_OBSERVER_FAIL_ENABLE=1 "$retained_installer" --upgrade "${base_args[@]}" --ref "$enabled_ref")
  grep -Fxq 'OBSERVER_RECONCILIATION_PENDING' <<<"$output" || fail 'observer failure was not reported independently'
  [[ -f "$FAKE_DOCKER_STATE" ]] || fail 'observer activation failure stopped the incumbent controller'
  [[ -d "$store/private" ]] || fail 'observer activation failure removed the private history directory'
  grep -Eq '^up\|.*compose.observer.yaml' "$FAKE_COMPOSE_LOG" || fail 'enabled controller lacks its private history mount'
  expect_failure 'DRIFT worker_observer' "$retained_installer" --check "${base_args[@]}" --ref "$enabled_ref"

  : >"$FAKE_COMPOSE_LOG"
  expect_success "$retained_installer" --upgrade "${base_args[@]}" --ref "$enabled_ref" >/dev/null
  expect_success "$retained_installer" --check "${base_args[@]}" --ref "$enabled_ref" >/dev/null
  expect_success "${authorize[@]}" >/dev/null
  expect_success "$retained_installer" --upgrade "${base_args[@]}" --ref "$enabled_ref" >/dev/null
  ! grep -Eq '^(up|pause|stop)\|' "$FAKE_COMPOSE_LOG" || fail 'observer repair or idempotent apply restarted the controller'
  [[ $(grep -c '^enable --now ci-fleet-observer.socket ci-fleet-observer-publish.timer$' "$FAKE_SYSTEMCTL_LOG") == 2 ]] \
    || fail 'observer activation did not retry once and converge'
  grep -Fq "/opt/ci-fleet/releases/$engine_ref/scripts/run_worker_observer.py example-ci-01" \
    "$adopt_root/etc/ci-fleet/observer-units/ci-fleet-observer.service"
  systemd-analyze verify "$adopt_root/etc/ci-fleet/observer-units/"ci-fleet-observer* \
    || fail 'rendered observer units failed systemd verification'

  touch "$store/private/records" "$store/exports/endpoint.json"
  jq 'del(.controllers["example-ci-01"].endpoint_ui)' "$config_repo/fleet.json" >"$tmp/observer-fleet.json"
  mv "$tmp/observer-fleet.json" "$config_repo/fleet.json"
  git -C "$config_repo" commit -qam 'fixture disable observer'
  disabled_ref=$(git -C "$config_repo" rev-parse HEAD)
  : >"$fail_disable"
  expect_failure 'ROLLBACK_RESTORED' env FAKE_FAIL_UP_ONCE="$fail_disable" "$retained_installer" --upgrade "${base_args[@]}" --ref "$disabled_ref"
  [[ -e "$store/private/records" ]] || fail 'failed disablement discarded incumbent history'
  rm -f "$adopt_root/etc/systemd/system/ci-fleet-observer.socket"
  expect_success "$retained_installer" --upgrade "${base_args[@]}" --ref "$disabled_ref" >/dev/null
  expect_success "$retained_installer" --check "${base_args[@]}" --ref "$disabled_ref" >/dev/null
  expect_failure 'worker_observer_policy_inactive' "${authorize[@]}"
  [[ ! -f "$adopt_root/etc/systemd/system/.ci-fleet-observer.socket.active" ]] \
    || fail 'teardown left the already loaded observer listening after loss of its unit link'
  [[ ! -L "$adopt_root/etc/systemd/system/sockets.target.wants/ci-fleet-observer.socket" ]] \
    || fail 'teardown left the linked observer enabled at boot'
  [[ ! -e "$store" && -f "$access/backend-bearer" ]] || fail 'disablement did not remove history and preserve operator credentials'
  mv "$access/gateway.json" "$access/gateway.json.withheld"
  expect_success "$retained_installer" --rollback >/dev/null
  [[ -f "$FAKE_DOCKER_STATE.observer-mount" ]] || fail 'rollback could not restore the history mount without the gateway'
  mv "$access/gateway.json.withheld" "$access/gateway.json"
  expect_success "$retained_installer" --upgrade "${base_args[@]}" --ref "$enabled_ref" >/dev/null
  expect_success "$retained_installer" --check "${base_args[@]}" --ref "$enabled_ref" >/dev/null
  [[ ! -e "$store/private/records" ]] || fail 'rollback resurrected deleted observation history'
  expect_failure 'worker observer removal failed' env FAKE_OBSERVER_FAIL_STOP=ci-fleet-observer.socket "$retained_installer" --uninstall
  [[ -f "$adopt_root/var/lib/ci-fleet/install-state.json" ]] || fail 'uninstall lost the identity needed to retry observer removal'
  expect_success "$retained_installer" --uninstall >/dev/null
  [[ ! -e "$store" && -f "$access/access.json" ]] || fail 'uninstall did not remove observation data and preserve access policy'
  expect_success "$installer" --install "${base_args[@]}" --ref "$ref_one" >/dev/null
  git -C "$config_repo" reset -q --hard "$ref_one"
  printf 'WORKER_OBSERVER_LIFECYCLE_OK\n'
)
test_worker_observer_lifecycle
rollback_stop_ref=$(write_config active 2 2)
export FAKE_FAIL_UP_ONCE=$tmp/rollback-stop-fail-up
export FAKE_FAIL_CAPACITY_STOP_ONCE=$tmp/rollback-stop-failure
: >"$FAKE_FAIL_UP_ONCE"
: >"$FAKE_FAIL_CAPACITY_STOP_ONCE"
expect_failure 'ROLLBACK_FAILED' "$retained_installer" --upgrade "${base_args[@]}" --ref "$rollback_stop_ref"
unset FAKE_FAIL_UP_ONCE FAKE_FAIL_CAPACITY_STOP_ONCE

grep -Fq 'Issue #7' "$repo_root/docs/DESIGN-DECISIONS.md" || fail 'isolated proof approval is not recorded'
if grep -Fq '/etc/ci-fleet/ci-fleet.env.before-max2' "$repo_root/docs/CAPACITY-PROMOTION.md"; then fail 'capacity runbook still edits rendered host state'; fi
grep -Fq -- '--upgrade' "$repo_root/docs/CAPACITY-PROMOTION.md" || fail 'capacity runbook does not apply reviewed desired state through the installer'

printf 'INSTALLER_TESTS_OK\n'
