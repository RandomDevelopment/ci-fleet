#!/usr/bin/env bash
set -Eeuo pipefail
set +x
export PYTHONDONTWRITEBYTECODE=1

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mode=
config_repo=
engine_repository=RandomDevelopment/ci-fleet
config_identity_arg=
config_ref=
controller_id=
host_config_arg=
config_source_checkout=
policy_action=
root_prefix=${CI_FLEET_ROOT_PREFIX:-}
testing=${CI_FLEET_TESTING:-0}
transaction_active=false
# Never reset this after recovery or commit; late failures are not early rejections.
transaction_started=false
retained_installed_ref=false
checkpoint_dir=
staging_paths=()
captured_current_state=
restore_lkg=false

usage() {
  cat >&2 <<'EOF'
usage:
  install-worker-controller.sh --check|--install|--adopt|--upgrade \
    --config-repo OWNER/REPOSITORY|PATH --ref FULL_COMMIT_SHA \
    --controller CONTROLLER_ID [--config-identity OWNER/REPOSITORY]

  install-worker-controller.sh --rollback
  install-worker-controller.sh --uninstall

Modes are mutually exclusive. Remote private repositories use the target host's
preconfigured read-only Git credentials; credentials are never accepted in URLs
or command-line arguments. Managed installs always use /etc/ci-fleet/host.env.
EOF
}

note() { printf '%s\n' "$*"; }
transaction_result_enabled() {
  [[ ${CI_FLEET_TRANSACTION_RESULT_FD:-} == 7 && -e /proc/self/fd/7 ]]
}
write_transaction_result() {
  local outcome=$1
  transaction_result_enabled || return 0
  printf '{"schema_version":1,"outcome":"%s"}\n' "$outcome" >&7
}
die() {
  local result=2 restored=false
  printf 'ERROR: %s\n' "$*" >&2
  trap - ERR
  trap '' TERM
  if [[ ${transaction_active:-false} == true ]] && declare -F restore_checkpoint >/dev/null; then
    if restore_checkpoint; then restored=true; fi
    transaction_active=false
    if transaction_result_enabled; then
      if [[ "$restored" == true ]]; then
        write_transaction_result rollback_verified
        result=20
      else
        write_transaction_result rollback_unverified
        result=21
      fi
    fi
  elif [[ "$transaction_started" == false ]] && transaction_result_enabled; then
    local reason=installer_precondition
    case "$*" in
      'Docker filesystem must remain below 80% utilization') reason=docker_disk_capacity ;;
    esac
    printf '{"schema_version":1,"outcome":"rejected","phase":"pre_transaction","reason":"%s"}\n' "$reason" >&7
  fi
  trap - ERR
  exit "$result"
}

while (($#)); do
  case "$1" in
    --check|--install|--adopt|--upgrade|--rollback|--uninstall)
      [[ -z "$mode" ]] || die 'select exactly one operating mode'
      mode=${1#--}
      shift
      ;;
    --policy-action)
      [[ -z "$mode" && $# -ge 2 ]] || die '--policy-action requires one exclusive action'
      mode=policy-action
      transaction_started=true
      policy_action=$2
      shift 2
      ;;
    --config-repo)
      (($# >= 2)) || die '--config-repo requires a value'
      config_repo=$2
      shift 2
      ;;
    --config-identity)
      (($# >= 2)) || die '--config-identity requires a value'
      config_identity_arg=$2
      shift 2
      ;;
    --ref)
      (($# >= 2)) || die '--ref requires a value'
      config_ref=$2
      shift 2
      ;;
    --controller)
      (($# >= 2)) || die '--controller requires a value'
      controller_id=$2
      shift 2
      ;;
    --host-config)
      (($# >= 2)) || die '--host-config requires a value'
      host_config_arg=$2
      shift 2
      ;;
    --restore-last-known-good)
      restore_lkg=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      die "unknown argument: $1"
      ;;
  esac
done

[[ -n "$mode" ]] || { usage; die 'an explicit operating mode is required'; }
if [[ "$restore_lkg" == true ]]; then
  [[ "$mode" == upgrade && ${CI_FLEET_INSTALLER_LOCK_FD:-} == 9 ]] || die 'last-known-good restoration requires a locked upgrade'
fi
if [[ -n "$root_prefix" && "$testing" != 1 ]]; then
  die 'CI_FLEET_ROOT_PREFIX is test-only and requires CI_FLEET_TESTING=1'
fi
if [[ "$testing" != 1 && ${EUID:-$(id -u)} -ne 0 ]]; then
  die 'run this installer as root'
fi

root_path() { printf '%s%s' "$root_prefix" "$1"; }
is_git_checkout() { git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1; }

install_root=$(root_path /opt/ci-fleet)
releases_dir=$install_root/releases
current_link=$install_root/current
manager_root=$install_root/manager
manager_releases=$manager_root/releases
manager_current=$manager_root/current
etc_dir=$(root_path /etc/ci-fleet)
rendered_env=$etc_dir/ci-fleet.env
default_host_config=$etc_dir/host.env
config_review_policy=$etc_dir/config-review-policy.json
config_review_required=$etc_dir/config-review-required
host_config=${host_config_arg:-$default_host_config}
state_root=$(root_path /var/lib/ci-fleet)
state_file=$state_root/install-state.json
health_report=$state_root/health/latest.json
checkpoints_dir=$state_root/checkpoints
network_policy_checkpoint=$state_root/docker-network-policy
docker_daemon_config=$(root_path /etc/docker/daemon.json)
systemd_dir=$(root_path /etc/systemd/system)
lock_file=${CI_FLEET_INSTALLER_LOCK:-$(root_path /run/ci-fleet-installer.lock)}
controller_container=ci-fleet-controller-1
unit_names=(
  ci-fleet-health.service ci-fleet-health.timer
  ci-fleet-cleanup.service ci-fleet-cleanup.timer
  ci-fleet-drift.service ci-fleet-drift.timer
)
timer_names=(ci-fleet-health.timer ci-fleet-cleanup.timer ci-fleet-drift.timer)
capacity_unit_names=(ci-fleet-capacity.service ci-fleet-capacity.timer)
optional_unit_names=(
  ci-fleet-reconcile.service ci-fleet-reconcile.timer
)

declare -A prepared_image_tags=() pending_image_manifests=()
temporary=$(mktemp -d)
cleanup_temporary() {
  local path image manifest remaining failed=false
  local -a image_command=(timeout --kill-after=5 60 docker image)
  for manifest in "${!pending_image_manifests[@]}"; do
    [[ ! -s $manifest ]] || record_prepared_image_tags "$manifest" || failed=true
  done
  for image in "${!prepared_image_tags[@]}"; do
    if ! remaining=$("${image_command[@]}" ls --quiet --no-trunc "$image" 2>/dev/null); then
      failed=true
    elif [[ -n $remaining && $remaining != "${prepared_image_tags[$image]}" ]]; then
      failed=true
    elif [[ -n $remaining ]]; then
      "${image_command[@]}" rm "$image" >/dev/null 2>&1 || failed=true
      if ! remaining=$("${image_command[@]}" ls --quiet "$image" 2>/dev/null) || [[ -n $remaining ]]; then failed=true; fi
    fi
  done
  rm -rf "$temporary" || failed=true
  for path in "${staging_paths[@]}"; do
    [[ -z "$path" ]] || rm -rf -- "$path" || failed=true
  done
  if $failed; then printf 'WARNING: installer cleanup incomplete\n' >&2; fi
}
trap cleanup_temporary EXIT

require_commands() {
  local command docker_root disk_used os_id os_release os_version socket
  local -a required=(python3 docker install readlink systemctl stat awk grep date flock mktemp timeout)
  if [[ "$mode" != rollback && "$mode" != uninstall ]]; then required+=(git tar cmp); fi
  for command in "${required[@]}"; do
    command -v "$command" >/dev/null || die "$command is required"
  done
  socket=$(root_path /var/run/docker.sock)
  [[ -z ${DOCKER_CONTEXT:-} || ${DOCKER_CONTEXT} == default ]] || die 'alternate Docker contexts are not supported; use the local Docker socket'
  [[ -z ${DOCKER_HOST:-} || ${DOCKER_HOST} == "unix://$socket" ]] || die 'alternate Docker endpoints are not supported; use the local Docker socket'
  DOCKER_HOST=unix://$socket
  export DOCKER_HOST
  unset DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH
  docker info >/dev/null 2>&1 || die 'Docker daemon is unavailable'
  docker compose version >/dev/null 2>&1 || die 'Docker Compose v2 is unavailable'
  [[ "$mode" == rollback || "$mode" == uninstall ]] && return

  for command in curl jq df openssl; do command -v "$command" >/dev/null || die "$command is required"; done
  os_release=$(root_path /etc/os-release)
  [[ -r "$os_release" ]] || die 'supported Linux release metadata is unavailable'
  os_id=$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2}' "$os_release")
  os_version=$(awk -F= '$1 == "VERSION_ID" {gsub(/"/, "", $2); print $2}' "$os_release")
  [[ "$os_id" == debian && "$os_version" =~ ^[0-9]+$ ]] || die 'supported Linux is Debian 12 or newer'
  ((10#$os_version >= 12)) || die 'supported Linux is Debian 12 or newer'
  [[ -r $(root_path /etc/ssl/certs/ca-certificates.crt) ]] || die 'CA certificate bundle is unavailable'
  [[ -S "$socket" && -r "$socket" && -w "$socket" || "$testing" == 1 && -e "$socket" ]] || die 'Docker socket is unavailable or inaccessible'
  docker_root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) || die 'Docker root directory is unavailable'
  [[ "$docker_root" == /* ]] || die 'Docker root directory is invalid'
  disk_used=$(df -P "$docker_root" 2>/dev/null | awk 'NR == 2 {gsub(/%/, "", $5); print $5}')
  [[ "$disk_used" =~ ^[0-9]{1,3}$ ]] || die 'Docker disk capacity could not be determined'
  ((disk_used < 80)) || die 'Docker filesystem must remain below 80% utilization'
}

validate_common_arguments() {
  [[ -n "$config_repo" ]] || die '--config-repo is required for this mode'
  [[ "$config_ref" =~ ^[0-9a-f]{40}$ ]] || die '--ref must be a full lowercase commit SHA'
  [[ "$controller_id" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die '--controller must be a lowercase logical ID'
  [[ -z "$host_config_arg" || "$host_config" == "$default_host_config" ]] || die 'managed installs require the default /etc/ci-fleet/host.env path'
  if [[ "$config_repo" == *://* || "$config_repo" == *@* ]]; then
    die '--config-repo must not contain a URL or embedded credentials; use OWNER/REPOSITORY or a local path'
  fi
  [[ -z "$config_identity_arg" || "$config_identity_arg" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die '--config-identity must be OWNER/REPOSITORY'
}

resolve_config() {
  local resolved checkout
  candidate_config=$temporary/fleet.json
  if is_git_checkout "$config_repo"; then
    config_source_checkout=$(cd "$config_repo" && pwd -P)
    config_identity=${config_identity_arg:-$config_source_checkout}
    resolved=$(git -C "$config_source_checkout" rev-parse "$config_ref^{commit}" 2>/dev/null || true)
    [[ "$resolved" == "$config_ref" ]] || die 'local configuration repository does not contain the requested commit'
    git -C "$config_source_checkout" show "$config_ref:fleet.json" >"$candidate_config" || die 'fleet.json is absent at the requested configuration commit'
    return
  fi
  [[ -z "$config_identity_arg" ]] || die '--config-identity is valid only with a local Git checkout'
  [[ "$config_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die '--config-repo must be OWNER/REPOSITORY or a local Git checkout'
  checkout=$temporary/config-repository
  config_source_checkout=$checkout
  git init -q "$checkout"
  git -C "$checkout" remote add origin "https://github.com/${config_repo}.git"
  if ! GIT_TERMINAL_PROMPT=0 git -C "$checkout" fetch -q --filter=blob:none --depth=2 origin "$config_ref"; then
    die 'configuration fetch failed; configure a read-only credential on this host or use a local pinned checkout'
  fi
  resolved=$(git -C "$checkout" rev-parse 'FETCH_HEAD^{commit}')
  [[ "$resolved" == "$config_ref" ]] || die 'fetched configuration commit does not match --ref'
  git -C "$checkout" show "$config_ref:fleet.json" >"$candidate_config" || die 'fleet.json is absent at the requested configuration commit'
  config_identity=$config_repo
}

find_bootstrap_lkg_checkpoint() {
  python3 - "$repo_root/scripts" "$checkpoints_dir" "${CI_FLEET_LKG_DIR:-$state_root/last-known-good}/metadata.json" "$config_identity" "$config_ref" "$controller_id" "$testing" <<'PYTHON'
import json
import os
from pathlib import Path
import stat
import sys
sys.path.insert(0, sys.argv[1])
from desired_state import parse_env
owner = os.getuid() if sys.argv[7] == "1" else 0

def trusted(path, directory=False):
    info = path.lstat()
    return info.st_uid == owner and stat.S_IMODE(info.st_mode) == (0o700 if directory else 0o600) and (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode))

root, metadata_path = map(Path, sys.argv[2:4])
expected = dict(zip(("config_repository", "config_ref", "controller"), sys.argv[4:7]))
if not trusted(metadata_path) or not trusted(root, True):
    raise SystemExit(1)
metadata = json.loads(metadata_path.read_text())
if any(metadata.get(key) != value for key, value in expected.items()):
    raise SystemExit(1)
for checkpoint in sorted(root.iterdir(), key=lambda path: path.name, reverse=True):
    if checkpoint.name.startswith(".") or not trusted(checkpoint, True):
        continue
    paths = [checkpoint / name for name in (".complete", "install-state.json", "ci-fleet.env")]
    if not all(path.exists() and trusted(path) for path in paths):
        continue
    state = json.loads(paths[1].read_text())
    environment = parse_env(paths[2], allow_unknown=True)
    keys = {"config_repository": "CI_FLEET_CONFIG_REPOSITORY", "config_ref": "CI_FLEET_CONFIG_REF", "controller": "CI_FLEET_INSTANCE"}
    if any(state.get(key) != value or environment.get(keys[key]) != value for key, value in expected.items()):
        continue
    if {"CI_FLEET_CONTROLLER_IMAGE_DIGEST", "CI_FLEET_RUNNER_IMAGE_DIGEST"}.intersection(environment):
        continue
    print(checkpoint)
    raise SystemExit(0)
raise SystemExit(1)
PYTHON
}

validate_candidate_config_commit() {
  retained_installed_ref=false
  local tree_paths=$temporary/config-tree-paths evidence=$temporary/engine-rollout-evidence.json
  local previous=$temporary/staging-previous.json previous_evidence=$temporary/staging-previous-evidence.json
  local parent_ref
  parent_ref=$(git -C "$config_source_checkout" cat-file -p "$config_ref" | awk '$1 == "parent" {print $2; exit}')
  local args=(--config "$candidate_config" --strict --tree-paths "$tree_paths")
  git -C "$config_source_checkout" ls-tree -rz --name-only "$config_ref" >"$tree_paths" || die 'cannot inspect the configuration commit tree'
  if git -C "$config_source_checkout" cat-file -e "$config_ref:engine-rollout-evidence.json" 2>/dev/null; then
    git -C "$config_source_checkout" show "$config_ref:engine-rollout-evidence.json" >"$evidence" || die 'cannot read engine rollout evidence'
    args+=(--rollout-evidence "$evidence")
  fi
  if git -C "$config_source_checkout" cat-file -e "$config_ref:next-engine-rollout-evidence.json" 2>/dev/null; then
    git -C "$config_source_checkout" show "$config_ref:next-engine-rollout-evidence.json" >"$temporary/next-evidence.json" || die 'cannot read pending engine evidence'
    args+=(--next-engine-rollout-evidence "$temporary/next-evidence.json")
  fi
  bootstrap_lkg_checkpoint=''
  if [[ "$restore_lkg" == true ]] && python3 -c 'import json, sys; sys.exit(0 if "managed_images" not in json.load(open(sys.argv[1])) else 1)' "$candidate_config"; then
    bootstrap_lkg_checkpoint=$(find_bootstrap_lkg_checkpoint) || die 'image-free last-known-good requires a matching protected activation checkpoint'
    retained_installed_ref=true
  elif [[ "$mode" == check && -f "$state_file" && -f "$rendered_env" ]] && python3 - "$repo_root/scripts" "$state_file" "$rendered_env" "$config_ref" "$config_identity" "$controller_id" "$testing" <<'PY'
import json
import os
from pathlib import Path
import re
import stat
import sys
sys.path.insert(0, sys.argv[1])
from desired_state import parse_env
try:
    state, environment = map(Path, sys.argv[2:4])
    owner = os.getuid() if sys.argv[7] == "1" else 0
    for path in (state, environment):
        metadata = path.lstat()
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != owner or stat.S_IMODE(metadata.st_mode) != 0o600:
            raise ValueError
    installed = json.loads(state.read_text())
    values = parse_env(environment, allow_unknown=True)
    identities = (("config_ref", sys.argv[4], "CI_FLEET_CONFIG_REF"), ("config_repository", sys.argv[5], "CI_FLEET_CONFIG_REPOSITORY"), ("controller", sys.argv[6], "CI_FLEET_INSTANCE"))
    valid = type(installed.get("schema_version")) is int and installed["schema_version"] == 1
    valid = valid and all(installed.get(name) == expected == values.get(variable) for name, expected, variable in identities)
    valid = valid and re.fullmatch(r"[0-9a-f]{40}", str(installed.get("engine_ref", ""))) and installed["engine_ref"] == values.get("CI_FLEET_ENGINE_REF")
    valid = valid and not {"CI_FLEET_CONTROLLER_IMAGE_DIGEST", "CI_FLEET_RUNNER_IMAGE_DIGEST"}.intersection(values)
except (OSError, ValueError, AttributeError):
    valid = False
raise SystemExit(0 if valid else 1)
PY
  then
    retained_installed_ref=true
  elif [[ "$mode" == install ]] && python3 -c 'import json, sys; sys.exit(0 if "managed_images" not in json.load(open(sys.argv[1])) else 1)' "$candidate_config"; then
    : # Strict initial validation rejects image-free installation without a staging exception.
  elif [[ -n "$parent_ref" ]]; then
    git -C "$config_source_checkout" cat-file -e "$parent_ref^{commit}" 2>/dev/null || die 'previous integrated configuration history is unavailable'
    git -C "$config_source_checkout" show "$config_ref^:fleet.json" >"$previous" || die 'previous integrated configuration is unavailable'
    args+=(--previous-config "$previous")
    if git -C "$config_source_checkout" cat-file -e "$config_ref^:engine-rollout-evidence.json" 2>/dev/null; then
      git -C "$config_source_checkout" show "$config_ref^:engine-rollout-evidence.json" >"$previous_evidence" \
        || die 'cannot read previous manager-staging evidence'
      args+=(--previous-rollout-evidence "$previous_evidence")
    fi
    if git -C "$config_source_checkout" cat-file -e "$config_ref^:next-engine-rollout-evidence.json" 2>/dev/null; then
      git -C "$config_source_checkout" show "$config_ref^:next-engine-rollout-evidence.json" >"$temporary/previous-next-evidence.json" || die 'cannot read previous pending evidence'
      args+=(--previous-next-engine-rollout-evidence "$temporary/previous-next-evidence.json")
    fi
  fi
  if $retained_installed_ref; then
    python3 - "$repo_root/scripts" "${args[@]}" <<'PY' || die 'installed configuration validation failed'
import sys
sys.path.insert(0, sys.argv[1])
from desired_state import load_template_validator
validator = load_template_validator()
sys.argv = sys.argv[:1] + sys.argv[2:]
raise SystemExit(validator.main(retained_configuration=True))
PY
  else
    python3 "$repo_root/templates/config-repository/scripts/validate.py" \
      "${args[@]}" || die 'configuration commit validation failed'
  fi
  python3 "$repo_root/scripts/scan_committed_secrets.py" \
    --repository "$config_source_checkout" --commit "$config_ref" || die 'configuration commit secret scan failed'
}

configuration_approval_required() {
  [[ -e "$config_review_policy" || -L "$config_review_policy" || -e "$config_review_required" || -L "$config_review_required" ||
     -e "$etc_dir/config-review-baselines.json" || -L "$etc_dir/config-review-baselines.json" ]]
}

verify_configuration_approval() {
  configuration_approval_required || return 0
  if [[ "$restore_lkg" == true ]]; then
    python3 "$repo_root/scripts/verify_config_approval.py" --policy "$config_review_policy" \
      --repository "$config_identity" --commit "$config_ref" --tree "$config_tree" --installed-state "$state_file" \
      --recovery-record "${CI_FLEET_LKG_DIR:-$state_root/last-known-good}/metadata.json" --controller "$controller_id" </dev/null \
      || die 'last-known-good approval baseline rejected'
    return
  fi
  local token_env=$default_host_config approval_token=$temporary/approval-token
  [[ -f "$token_env" ]] || token_env=$rendered_env
  effective_host_config=$token_env
  verify_host_files
  : >"$approval_token"
  chmod 0600 "$approval_token"
  "$repo_root/scripts/github-app-token.sh" --env-file "$token_env" >"$approval_token" 2>"$temporary/approval-token.err" \
    || die 'configuration approval authentication unavailable'
  python3 "$repo_root/scripts/verify_config_approval.py" --policy "$config_review_policy" \
    --repository "$config_identity" --commit "$config_ref" --tree "$config_tree" --installed-state "$state_file" <"$approval_token" \
    || die 'configuration approval rejected'
}

require_configuration_approval_capability() {
  configuration_approval_required || return 0
  python3 "$repo_root/scripts/desired_state.py" validate-engine-capabilities --manifest "$1" \
    --require-configuration-approval --configuration-approval-policy "$config_review_policy" >/dev/null
}

prepare_host_config() {
  local expected_owner=0
  effective_host_config=$host_config
  if [[ -f "$host_config" ]]; then
    return
  fi
  if [[ -f "$rendered_env" && "$mode" == adopt ]]; then
    [[ "$testing" != 1 ]] || expected_owner=$(id -u)
    [[ $(stat -c %u "$rendered_env") == "$expected_owner" && $(stat -c %a "$rendered_env") == 600 ]] || die "rendered environment must be owned by root with mode 0600: $rendered_env"
    install -d -m 0700 "$etc_dir"
    python3 "$repo_root/scripts/desired_state.py" extract-host-env \
      --source "$rendered_env" --output "$effective_host_config"
    return
  fi
  die "host-local GitHub App configuration is missing: $host_config"
}

verify_host_files() {
  local mode_bits owner expected_owner key_file
  expected_owner=0
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  mode_bits=$(stat -c '%a' "$effective_host_config")
  owner=$(stat -c '%u' "$effective_host_config")
  [[ "$mode_bits" == 600 ]] || die "host configuration must have mode 0600: $effective_host_config"
  [[ "$owner" == "$expected_owner" ]] || die 'host configuration must be owned by root'
  key_file=$(awk -F= '$1 == "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE" {print substr($0, index($0, "=") + 1)}' "$effective_host_config")
  [[ -n "$key_file" && -f "$key_file" ]] || die 'GitHub App PEM file is missing'
  mode_bits=$(stat -c '%a' "$key_file")
  owner=$(stat -c '%u' "$key_file")
  [[ "$mode_bits" == 600 && "$owner" == "$expected_owner" ]] || die 'GitHub App PEM must be owned by root and have mode 0600'
}

load_installed_controller_identity() {
  local source_state=${1:-$state_file} source_env=${2:-$rendered_env} expected_owner=0
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  if [[ -f "$source_state" && $(stat -c %u "$source_state") == "$expected_owner" && $(stat -c %a "$source_state") == 600 ]]; then
    controller_id=$(python3 - "$source_state" <<'PY'
import json
import sys
try:
    value = json.load(open(sys.argv[1], encoding="utf-8"))["controller"]
except (OSError, KeyError, TypeError, ValueError, json.JSONDecodeError):
    raise SystemExit(2)
print(value)
PY
    ) || die "installed controller identity is invalid: $source_state"
  elif [[ -f "$source_env" ]]; then
    [[ $(stat -c %u "$source_env") == "$expected_owner" && $(stat -c %a "$source_env") == 600 ]] || die "rendered environment must be owned by root with mode 0600: $source_env"
    controller_id=$(awk -F= '$1 == "CI_FLEET_INSTANCE" {count++; value=substr($0, index($0, "=") + 1)} END {if (count != 1) exit 1; print value}' "$source_env") || die "installed controller identity is invalid: $source_env"
  elif [[ -f "$source_state" ]]; then
    die "install state must be owned by root with mode 0600: $source_state"
  else
    die 'installed controller identity is unavailable'
  fi
  [[ "$controller_id" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die 'installed controller identity is invalid'
}

docker_gid() {
  if [[ "$testing" == 1 && -n ${CI_FLEET_DOCKER_GID_OVERRIDE:-} ]]; then
    printf '%s' "$CI_FLEET_DOCKER_GID_OVERRIDE"
    return
  fi
  stat -c '%g' /var/run/docker.sock
}

select_engine() {
  local -a selected
  mapfile -t selected < <(python3 "$repo_root/scripts/desired_state.py" engine \
    --config "$candidate_config" --controller "$controller_id")
  [[ ${#selected[@]} == 2 ]] || die 'selected engine metadata is incomplete'
  engine_ref=${selected[0]}
  engine_repository=${selected[1]}
  [[ "$engine_repository" == RandomDevelopment/ci-fleet ]] || die 'delivery engine repository is not the fixed reviewed public engine'
  release_dir=$releases_dir/$engine_ref
}

prepare_engine_capabilities() {
  local checkout resolved manifest_mode
  engine_capabilities=$temporary/engine-capabilities.json
  if runtime_release_complete "$release_dir" "$engine_ref" && release_tree_permissions_trusted "$release_dir"; then
    if [[ -f "$release_dir/engine-capabilities.json" ]]; then
      cp "$release_dir/engine-capabilities.json" "$engine_capabilities"
    else
      rm -f "$engine_capabilities"
    fi
    return
  fi
  if is_git_checkout "$repo_root" && git -C "$repo_root" cat-file -e "$engine_ref^{commit}" 2>/dev/null; then
    manifest_mode=$(git -C "$repo_root" ls-tree "$engine_ref" -- engine-capabilities.json | awk '{print $1}')
    [[ "$manifest_mode" == 100644 ]] || { rm -f "$engine_capabilities"; return; }
    git -C "$repo_root" show "$engine_ref:engine-capabilities.json" >"$engine_capabilities" 2>/dev/null || rm -f "$engine_capabilities"
    return
  fi
  checkout=$temporary/engine-capabilities-repository
  git init -q "$checkout"
  git -C "$checkout" remote add origin "https://github.com/${engine_repository}.git"
  GIT_TERMINAL_PROMPT=0 git -C "$checkout" fetch -q --depth=1 origin "$engine_ref" || die 'pinned ci-fleet engine commit could not be fetched for capability validation'
  resolved=$(git -C "$checkout" rev-parse 'FETCH_HEAD^{commit}')
  [[ "$resolved" == "$engine_ref" ]] || die 'fetched ci-fleet engine commit does not match desired state'
  manifest_mode=$(git -C "$checkout" ls-tree FETCH_HEAD -- engine-capabilities.json | awk '{print $1}')
  [[ "$manifest_mode" == 100644 ]] || { rm -f "$engine_capabilities"; return; }
  git -C "$checkout" show "FETCH_HEAD:engine-capabilities.json" >"$engine_capabilities" 2>/dev/null || rm -f "$engine_capabilities"
}

render_candidate() {
  local -a metadata_values capability_args=()
  candidate_env=$temporary/ci-fleet.env
  candidate_metadata=$temporary/metadata.json
  [[ ! -f "$engine_capabilities" ]] || capability_args=(--engine-capabilities "$engine_capabilities")
  python3 "$repo_root/scripts/desired_state.py" render \
    --config "$candidate_config" \
    --controller "$controller_id" \
    --host-config "$effective_host_config" \
    --config-repository "$config_identity" \
    --config-ref "$config_ref" \
    --docker-gid "$(docker_gid)" \
    "${capability_args[@]}" \
    --output "$candidate_env" \
    --metadata-output "$candidate_metadata"
  mapfile -t metadata_values < <(python3 - "$candidate_metadata" <<'PY'
import json
import sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
for key in ("controller_state", "engine_ref", "engine_repository"):
    print(value[key])
print(1 if value["status_reporting_required"] else 0)
print(1 if value["status_reporting_configured"] else 0)
PY
  )
  [[ ${#metadata_values[@]} == 5 ]] || die 'rendered controller metadata is incomplete'
  target_state=${metadata_values[0]}
  [[ ${metadata_values[1]} == "$engine_ref" && ${metadata_values[2]} == "$engine_repository" ]] || die 'rendered engine metadata changed during validation'
  status_reporting_required=${metadata_values[3]}
  status_reporting_configured=${metadata_values[4]}
  if configuration_approval_required; then
    python3 - "$candidate_metadata" "$config_tree" "$restore_lkg" <<'PY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
value = json.loads(path.read_text())
value.update(configuration_approval_required=True, config_tree=sys.argv[2], configuration_recovery_required=sys.argv[3] == "true")
path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
PY
  fi
}

compose() {
  local release=$1 env_file=$2 variable observer_store
  local -a clean_environment=(env -i "PATH=$PATH" "HOME=${HOME:-/root}")
  local -a deadline=()
  local -a files=(-f "$release/deploy/compose.yaml")
  shift 2
  if observer_enabled "$env_file"; then
    observer_store=$(root_path /var/lib/ci-fleet-observer)
    if [[ "$1" == config || -d "$observer_store/private" && ! -L "$observer_store/private" && ! -L "$observer_store" ]]; then
      files+=(-f "$release/deploy/compose.observer.yaml")
    fi
  fi
  # Bound the dependency wait during Compose startup, including older Compose v2 releases.
  if [[ "$1" == up ]]; then deadline=(timeout --kill-after=5s 60s); fi
  for variable in DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_CONFIG XDG_RUNTIME_DIR; do
    [[ ! -v $variable ]] || clean_environment+=("$variable=${!variable}")
  done
  if [[ "$testing" == 1 ]]; then
    clean_environment+=("CI_FLEET_ROOT_PREFIX=$root_prefix")
    for variable in ${!FAKE_@}; do clean_environment+=("$variable=${!variable}"); done
  fi
  "${deadline[@]}" "${clean_environment[@]}" docker compose --project-name ci-fleet --env-file "$env_file" "${files[@]}" "$@"
}

observer_enabled() {
  [[ -f "$1" ]] && grep -Fxq 'CI_FLEET_ENDPOINT_UI_ENABLED=1' "$1"
}

observer_action() {
  local action=$1 environment=$2 release=$3 observer_controller
  local -a args=(--root "${root_prefix:-/}")
  if observer_enabled "$environment"; then
    observer_controller=$(awk -F= '$1 == "CI_FLEET_INSTANCE" {print $2}' "$environment") || return 1
    args+=(--release "$release" --controller "$observer_controller")
  else
    case "$action" in
      prepare|prepare-storage) return 0 ;;
      check) action=check-disabled ;;
      enable) action=disable ;;
    esac
  fi
  python3 -EsB "$observer_installer" "$action" "${args[@]}"
}

sync_observer() {
  observer_action enable "$1" "$2" || note 'OBSERVER_RECONCILIATION_PENDING'
}

record_prepared_image_tags() {
  local manifest=$1 environment=${pending_image_manifests[$1]} field=IMAGE_DIGEST
  local runner runner_image_id controller controller_image_id build_id
  local -a tags=() mappings=()
  [[ -f $manifest && ! -L $manifest ]] || return 1
  mapfile -t tags <"$manifest" || return 1
  if grep -Eq '^CI_FLEET_(RUNNER|CONTROLLER)_RUNTIME_IMAGE_ID=' "$environment"; then field=RUNTIME_IMAGE_ID; fi
  mapfile -t mappings < <(managed_image_mappings "$environment" "$field")
  [[ ${#tags[@]} == 2 && ${#mappings[@]} == 2 ]] || return 1
  read -r controller controller_image_id <<<"${mappings[0]}"
  read -r runner runner_image_id <<<"${mappings[1]}"
  build_id=${tags[0]##*-staged-}
  [[ $build_id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ &&
     ${tags[0]} == "$runner-staged-$build_id" && ${tags[1]} == "$controller-staged-$build_id" &&
     $runner_image_id =~ ^sha256:[0-9a-f]{64}$ && $controller_image_id =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  prepared_image_tags["${tags[0]}"]=$runner_image_id
  prepared_image_tags["${tags[1]}"]=$controller_image_id
  unset 'pending_image_manifests[$manifest]'
}

build_managed_images() {
  local release=$1 environment=$2 manifest
  manifest=$(mktemp "$temporary/prepared-image-tags.XXXXXX") || return 1
  # TERM can run after the helper publishes the pair but before Bash resumes here.
  pending_image_manifests["$manifest"]=$environment
  bash "$release/scripts/build-managed-images.sh" "$release" "$environment" "$manifest" "$(image_metadata_path "$environment")" || return 1
  record_prepared_image_tags "$manifest"
}

controller_status() {
  local status ids format='{{.State.Status}}'
  if [[ ${mode:-} == check && ${CI_FLEET_FIRST_LKG:-} == 1 ]]; then format+=' {{.Id}}'; fi
  if status=$(docker inspect --format "$format" "$controller_container" 2>/dev/null); then
    [[ -n "$status" ]] || return 1
    printf '%s' "$status"
    return 0
  elif [[ ${mode:-} == check && ( $? != 1 || -n "$status" ) ]]; then
    return 1
  fi
  ids=$(docker ps -aq --filter "name=^/${controller_container}$") || return 1
  [[ -z "$ids" ]]
}

current_runtime_release() {
  local target='' marker
  if [[ -L "$current_link" ]]; then
    target=$(readlink -f "$current_link" 2>/dev/null || true)
  elif [[ -f "$install_root/deploy/compose.yaml" ]]; then
    target=$install_root
  fi
  [[ -n "$target" && -f "$target/.ci-fleet-engine-ref" ]] || return 0
  marker=$(<"$target/.ci-fleet-engine-ref")
  [[ "$marker" =~ ^[0-9a-f]{40}$ ]] && runtime_release_complete "$target" "$marker" \
    && release_tree_permissions_trusted "$target" || return 0
  printf '%s' "$target"
}

# An incumbent's environment and source must agree before any stop or recovery.
runtime_release_for_environment() {
  local environment=$1 fallback=${2:-} revision='' target current
  if [[ -f "$environment" ]]; then
    revision=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")
  fi
  if [[ -z "$revision" ]]; then
    revision=$(docker inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$controller_container" 2>/dev/null) || return 1
  fi
  [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || return 1
  current=$(current_runtime_release)
  for target in "$current" "$releases_dir/$revision" "$manager_releases/$revision" \
    "$(readlink -f "$manager_current" 2>/dev/null || true)" "$fallback"; do
    [[ -n "$target" && "$target" == "$(realpath -ms -- "$target")" ]] || continue
    if [[ "$target" != "$install_root" && "$target" != "$releases_dir/$revision" \
      && $(dirname "$target") != "$manager_releases" ]]; then continue; fi
    if ! runtime_release_complete "$target" "$revision" || ! release_tree_permissions_trusted "$target"; then continue; fi
    printf '%s' "$target"
    return 0
  done
  return 1
}

managed_runner_count() {
  docker ps "$@" -q \
    --filter label=io.randomdevelopment.ci-fleet.managed=true \
    --filter label=io.randomdevelopment.ci-fleet.kind=runner \
    --filter "label=io.randomdevelopment.ci-fleet.instance=$controller_id" | awk 'END {print NR}'
}

remove_inactive_managed_runners() {
  local -a containers=()
  local ids
  ids=$(docker ps --all -q \
    --filter label=io.randomdevelopment.ci-fleet.managed=true \
    --filter label=io.randomdevelopment.ci-fleet.kind=runner \
    --filter "label=io.randomdevelopment.ci-fleet.instance=$controller_id") || return 1
  [[ -n "$ids" ]] || return 0
  mapfile -t containers <<<"$ids" || return 1
  docker rm "${containers[@]}" >/dev/null
}

controller_environment_matches() {
  local actual expected key live release compose
  # Preserve entry boundaries until the checked values are safe to compare by line.
  live=$(docker inspect --format '{{json .Config.Env}}' "$controller_container" 2>/dev/null |
    jq -ers 'select(length == 1) | .[0] | select(type == "array" and all(.[]; type == "string"))
      | .[] | select(startswith("CI_FLEET_"))
      | if test("[\r\n\u0000]") then error("invalid controller environment") else . end' 2>/dev/null) || return 1
  for key in \
    CI_FLEET_GITHUB_URL CI_FLEET_SCALE_SET_NAME CI_FLEET_LABELS CI_FLEET_RUNNER_GROUP \
    CI_FLEET_RUNNER_IMAGE CI_FLEET_INSTANCE CI_FLEET_CONFIG_REF CI_FLEET_GITHUB_APP_CLIENT_ID \
    CI_FLEET_GITHUB_APP_INSTALLATION_ID CI_FLEET_MIN_RUNNERS CI_FLEET_MAX_RUNNERS \
    CI_FLEET_RUNNER_CPUS CI_FLEET_RUNNER_MEMORY_MIB CI_FLEET_RUNNER_TTL CI_FLEET_DOCKER_GID \
    CI_FLEET_APT_HTTP_PROXY CI_FLEET_NO_PROXY \
    CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR CI_FLEET_DOCKER_NETWORKS_PER_RUNNER CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS; do
    expected=$(awk -F= -v key="$key" '$1 == key {print substr($0, index($0, "=") + 1)}' "$candidate_env")
    if [[ "$key" == CI_FLEET_CONFIG_REF ]] && ! grep -q '^CI_FLEET_CONFIG_REF=' <<<"$live"; then
      # Older Compose releases did not pass the configuration ref to the controller.
      release=$(current_runtime_release) || return 1
      [[ -n "$release" ]] || return 1
      compose=$(<"$release/deploy/compose.yaml") || return 1
      [[ -n "$compose" && "$compose" != *CI_FLEET_CONFIG_REF* ]] || return 1
      continue
    fi
    if [[ "$key" == CI_FLEET_RUNNER_IMAGE ]]; then
      # shellcheck disable=SC2016 # Match the literal Compose interpolation.
      if portable_managed_images "$candidate_env"; then
        expected=$(awk -F= '$1 == "CI_FLEET_RUNNER_RUNTIME_IMAGE_ID" {print $2}' "$candidate_env")
      elif grep -q '^CI_FLEET_RUNNER_IMAGE_DIGEST=' "$candidate_env" \
        && grep -Fq 'CI_FLEET_RUNNER_IMAGE: ${CI_FLEET_RUNNER_IMAGE_DIGEST:' "$(current_runtime_release)/deploy/compose.yaml"; then
        expected=$(awk -F= '$1 == "CI_FLEET_RUNNER_IMAGE_DIGEST" {print $2}' "$candidate_env")
      fi
    fi
    if [[ -z "$expected" && ( "$key" == CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR || "$key" == CI_FLEET_APT_HTTP_PROXY || "$key" == CI_FLEET_NO_PROXY ) ]]; then
      actual=$(awk -F= -v key="$key" '$1 == key {count++; value=substr($0, index($0, "=") + 1)} END {if (count > 1) exit 1; print value}' <<<"$live") || return 1
      [[ -z "$actual" ]] || return 1
      continue
    fi
    if [[ -z "$expected" && ( "$key" == CI_FLEET_DOCKER_NETWORKS_PER_RUNNER || "$key" == CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS ) ]]; then
      actual=$(awk -F= -v key="$key" '$1 == key {count++; value=substr($0, index($0, "=") + 1)} END {if (count > 1) exit 1; print value}' <<<"$live") || return 1
      [[ -z "$actual" || "$actual" == 0 ]] || return 1
      continue
    fi
    [[ -n "$expected" ]] || return 1
    actual=$(awk -F= -v key="$key" '$1 == key {count++; value=substr($0, index($0, "=") + 1)} END {if (count != 1) exit 1; print value}' <<<"$live") || return 1
    [[ "$actual" == "$expected" ]] || return 1
  done
}

runtime_matches() {
  local expected=$1 expected_image expected_image_ref live_image provenance status mount
  status=$(controller_status) || die 'could not verify controller status'
  if [[ ${mode:-} == check && ${CI_FLEET_FIRST_LKG:-} == 1 ]]; then
    [[ $expected == drained && ( -z $status || $status =~ ^(created|exited)\ [0-9a-f]{64}$ ) ]] || return 1
    note "FIRST_LKG_INVENTORY ${status:-missing}"
    return 0
  fi
  if [[ "$expected" == active ]]; then
    [[ "$status" == running ]] || return 1
    expected_image_ref=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_IMAGE" {print substr($0, index($0, "=") + 1)}' "$candidate_env")
    if portable_managed_images "$candidate_env"; then
      expected_image_ref=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID" {print $2}' "$candidate_env")
    fi
    [[ -n "$expected_image_ref" ]] || return 1
    live_image=$(docker inspect --format '{{.Image}}' "$controller_container" 2>/dev/null) || return 1
    expected_image=$(docker image inspect --format '{{.Id}}' "$expected_image_ref" 2>/dev/null) || return 1
    [[ "$live_image" == "$expected_image" ]] || return 1
    provenance=$(docker inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$controller_container" 2>/dev/null) || return 1
    [[ "$provenance" == "$engine_ref" ]] || return 1
    mount=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/var/lib/ci-fleet-observer/private"}}{{println .Type .Source .RW}}{{end}}{{end}}' "$controller_container" 2>/dev/null) || return 1
    if observer_enabled "$candidate_env"; then
      [[ "$mount" == "bind $(root_path /var/lib/ci-fleet-observer/private) true" ]] || return 1
    else
      [[ -z "$mount" ]] || return 1
    fi
    controller_environment_matches
  else
    [[ -z "$status" || "$status" == exited || "$status" == created ]]
  fi
}

state_matches() {
  local expected_owner=0
  [[ -f "$state_file" && ! -L "$state_file" ]] || return 1
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  [[ $(stat -c %u:%a:%h "$state_file") == "$expected_owner:600:1" ]] || return 1
  python3 - "$repo_root/scripts" "$state_file" "$candidate_metadata" "$etc_dir/config-review-baselines.json" <<'PY'
import json
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
from managed_image_identity import MAX_STATE, installation_metadata, json_value

candidate = json_value(Path(sys.argv[3]).read_bytes(), MAX_STATE)
pins = sys.argv[4] if candidate.get("configuration_approval_required") is True else None
try:
    installed = installation_metadata(Path(sys.argv[2]).read_bytes(), pins)
except (OSError, ValueError):
    raise SystemExit(1)
# Python equality would accept a boolean in place of a count or a gate flag.
raise SystemExit(json.dumps(installed, sort_keys=True) != json.dumps(candidate, sort_keys=True))
PY
}

release_tree_digest() {
  python3 - "$1" <<'PY'
import hashlib
import os
import stat
import sys

root = os.path.abspath(sys.argv[1])
excluded = {".ci-fleet-engine-ref", ".ci-fleet-tree-sha256"}
digest = hashlib.sha256()


def add(kind, relative, mode, payload=b""):
    digest.update(kind)
    digest.update(b"\0")
    digest.update(relative.encode("utf-8", "surrogateescape"))
    digest.update(b"\0")
    digest.update(f"{mode:o}".encode("ascii"))
    digest.update(b"\0")
    digest.update(payload)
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
            content = hashlib.sha256()
            with open(entry.path, "rb") as handle:
                for block in iter(lambda: handle.read(1024 * 1024), b""):
                    content.update(block)
            add(b"file", relative, mode, content.digest())
        elif stat.S_ISLNK(metadata.st_mode):
            add(b"symlink", relative, mode, os.readlink(entry.path).encode("utf-8", "surrogateescape"))
        else:
            raise SystemExit(f"unsupported release entry: {relative}")


visit(root)
print(digest.hexdigest())
PY
}

release_tree_permissions_trusted() {
  local path=$1 expected_owner=0 boundary=${root_prefix:-/}
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  python3 - "$path" "$expected_owner" "$boundary" <<'PY'
import os
import stat
import sys

root = os.path.abspath(sys.argv[1])
expected_owner = int(sys.argv[2])
boundary = os.path.abspath(sys.argv[3])


def trusted(path):
    metadata = os.lstat(path)
    if metadata.st_uid != expected_owner:
        return False
    if stat.S_ISLNK(metadata.st_mode):
        return False
    return (
        (stat.S_ISDIR(metadata.st_mode) or stat.S_ISREG(metadata.st_mode))
        and stat.S_IMODE(metadata.st_mode) & 0o022 == 0
    )


try:
    if os.path.commonpath((root, boundary)) != boundary:
        raise ValueError
    anchor = root
    while True:
        metadata = os.lstat(anchor)
        if metadata.st_uid != expected_owner or not stat.S_ISDIR(metadata.st_mode) or stat.S_IMODE(metadata.st_mode) & 0o022:
            raise ValueError
        if anchor == boundary:
            break
        parent = os.path.dirname(anchor)
        if parent == anchor:
            raise ValueError
        anchor = parent
    for directory, directories, files in os.walk(root, followlinks=False):
        if any(not trusted(os.path.join(directory, name)) for name in directories + files):
            raise ValueError
except (OSError, ValueError):
    raise SystemExit(1)
PY
}

runtime_release_complete() {
  local path=$1 expected=$2 require_status=${3:-0} require_schema=${4:-0} marker required stored_digest actual_digest policy_script enabled_capabilities=''
  local -a capability_args=()
  [[ -d "$path" && -f "$path/.ci-fleet-engine-ref" && -f "$path/.ci-fleet-tree-sha256" && -f "$path/deploy/compose.yaml" ]] || return 1
  [[ -x "$path/scripts/preflight.sh" && -x "$path/scripts/healthcheck.sh" && -x "$path/scripts/cleanup.sh" ]] || return 1
  if [[ -e "$path/engine-capabilities.json" || "$require_status" == 1 || "$require_schema" == 1 ]]; then
    [[ ! -L "$path/engine-capabilities.json" && -f "$path/engine-capabilities.json" ]] || return 1
    [[ "$require_schema" != 1 ]] || capability_args+=(--require-status-reporting-config)
    [[ "$require_status" != 1 ]] || capability_args+=(--require-status-reporting)
    python3 "$repo_root/scripts/desired_state.py" validate-engine-capabilities \
      --manifest "$path/engine-capabilities.json" "${capability_args[@]}" >/dev/null || return 1
    enabled_capabilities=$(jq -c '.capabilities | to_entries[] | select(.value == true) | .key' "$path/engine-capabilities.json") || return 1
    for required in docker_network_policy_config:apply-docker-network-policy.sh docker_network_policy_adapter:docker-network-policy-adapter.sh reproducible_managed_images:build-managed-images.sh portable_managed_image_ids:managed_image_identity.py apt_cache:apt_cache.py; do
      policy_script=${required#*:}
      if grep -Fxq -- "\"${required%%:*}\"" <<<"$enabled_capabilities"; then
        [[ -f "$path/scripts/$policy_script" && ! -L "$path/scripts/$policy_script" ]] || return 1
        [[ "$policy_script" == *.py || -x "$path/scripts/$policy_script" ]] || return 1
      fi
    done
  fi
  if grep -Fq 'scripts/health.py' "$path/scripts/healthcheck.sh"; then
    [[ -f "$path/scripts/health.py" ]] || return 1
    if grep -Fq 'build_status_report' "$path/scripts/health.py"; then
      [[ -f "$path/scripts/status_auth.py" && -f "$path/controller/status.go" ]] || return 1
    fi
  fi
  for required in controller/Dockerfile controller/go.mod controller/main.go controller/config.go controller/scaler.go controller/state.go runner/Dockerfile; do
    [[ -f "$path/$required" ]] || return 1
  done
  marker=$(<"$path/.ci-fleet-engine-ref")
  [[ "$marker" == "$expected" ]] || return 1
  stored_digest=$(<"$path/.ci-fleet-tree-sha256")
  [[ "$stored_digest" =~ ^[0-9a-f]{64}$ ]] || return 1
  actual_digest=$(release_tree_digest "$path") || return 1
  [[ "$actual_digest" == "$stored_digest" ]] || return 1
  if [[ ${5:-} == --print-capabilities ]]; then printf '%s\n' "$enabled_capabilities"; fi
}

engine_has_capacity_telemetry() {
  local path=$1
  [[ -f "$path/engine-capabilities.json" ]] && python3 "$repo_root/scripts/desired_state.py" validate-engine-capabilities \
    --manifest "$path/engine-capabilities.json" --require-capacity-telemetry >/dev/null 2>&1
}

manager_release_complete() {
  local path=$1 expected=$2 require_status=${3:-0} require_schema=${4:-0} marker required unit enabled
  enabled=$(runtime_release_complete "$path" "$expected" "$require_status" "$require_schema" --print-capabilities) || return 1
  [[ -x "$path/scripts/install-worker-controller.sh" && -x "$path/scripts/check-installed-state.sh" ]] || return 1
  for required in scripts/desired_state.py scripts/scan_committed_secrets.py templates/config-repository/fleet.schema.json templates/config-repository/scripts/validate.py; do
    [[ -f "$path/$required" ]] || return 1
  done
  [[ -x "$path/templates/config-repository/scripts/validate.sh" ]] || return 1
  # Match complete JSON-quoted keys, including the first and last lines.
  enabled=$'\n'$enabled$'\n'
  if [[ "$enabled" == *$'\n"configuration_approval_gate"\n'* ]]; then
    [[ -f "$path/scripts/verify_config_approval.py" && -x "$path/scripts/github-app-token.sh" ]] || return 1
    if [[ "$enabled" == *$'\n"configuration_local_validation"\n'* ]]; then
      command -v openssl >/dev/null || return 1
    fi
  fi
  for unit in "${unit_names[@]}"; do [[ -f "$path/host/systemd/$unit" ]] || return 1; done
  if [[ "$enabled" == *$'\n"capacity_telemetry"\n'* || -e "$path/scripts/capacity-sample.sh" || -e "$path/host/systemd/ci-fleet-capacity.service" || -e "$path/host/systemd/ci-fleet-capacity.timer" ]]; then
    [[ -x "$path/scripts/capacity-sample.sh" && -f "$path/host/systemd/ci-fleet-capacity.service" && -f "$path/host/systemd/ci-fleet-capacity.timer" ]] || return 1
  fi
  marker=$(<"$path/.ci-fleet-engine-ref")
  [[ "$marker" == "$expected" ]]
}

raw_link_target_path() {
  local target=$1 link=$2
  if [[ "$target" != /* ]]; then
    target=$(dirname "$link")/$target
  fi
  printf '%s' "$target"
}

raw_pointer_target_exists() {
  local link=$1 target
  target=$(readlink -n "$link" 2>/dev/null && printf x) || return 1
  target=${target%x}
  target=$(raw_link_target_path "$target" "$link") || return 1
  [[ -e "$target" || -L "$target" ]]
}

resolve_link_target() {
  local target=$1 link=$2
  if [[ "$target" != /* ]]; then
    [[ "/$target/" != *"/../"* ]] || return 1
    target=$(realpath -ms -- "$(dirname "$link")/$target") || return 1
  fi
  printf '%s' "$target"
}

canonical_release_target() {
  local target=$1 releases=$2 relative
  [[ "$target" == "$releases/"* ]] || return 1
  relative=${target#"$releases/"}
  [[ "$relative" =~ ^[0-9a-f]{40}$ && ! -L "$target" ]] || return 1
  printf '%s' "$target"
}

canonical_release_target_from_raw_pointer() {
  local link=$1 releases=$2 target
  target=$(readlink -n "$link" 2>/dev/null && printf x) || return 1
  target=${target%x}
  canonical_release_target "$target" "$releases"
}

release_target_from_raw_pointer() {
  local link=$1 releases=$2 target relative ref
  target=$(canonical_release_target_from_raw_pointer "$link" "$releases") || return 1
  relative=${target#"$releases/"}
  [[ -f "$target/.ci-fleet-engine-ref" ]] || return 1
  ref=$(<"$target/.ci-fleet-engine-ref")
  [[ "$relative" == "$ref" ]] || return 1
  printf '%s' "$target"
}

manager_release_from_raw_pointer() {
  local target ref
  target=$(release_target_from_raw_pointer "$manager_current" "$manager_releases") || return 1
  ref=$(<"$target/.ci-fleet-engine-ref")
  manager_release_complete "$target" "$ref" && release_tree_permissions_trusted "$target" || return 1
  printf '%s' "$target"
}

release_matches() {
  local target
  runtime_release_complete "$release_dir" "$engine_ref" "$status_reporting_required" "$status_reporting_configured" || return 1
  release_tree_permissions_trusted "$release_dir" || return 1
  target=$(canonical_release_target_from_raw_pointer "$current_link" "$releases_dir") || return 1
  [[ "$target" == "$release_dir" ]]
}

# The selected runtime source owns scalar semantics, including during recovery.
portable_managed_images() {
  local environment=$1 release=${2:-} revision manifest
  revision=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")
  [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ -n "$release" ]] || release=$releases_dir/$revision
  manifest=$release/engine-capabilities.json
  if [[ ! -f "$manifest" && "$environment" == "${candidate_env:-}" && "$revision" == "${engine_ref:-}" ]]; then
    manifest=${engine_capabilities:-$manifest}
  fi
  [[ -f "$manifest" ]] || return 1
  python3 - "$repo_root/scripts" "$manifest" <<'PYTHON'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from desired_state import load_engine_capabilities
raise SystemExit("portable_managed_image_ids" not in load_engine_capabilities(Path(sys.argv[2])))
PYTHON
}

image_metadata_path() {
  local environment=$1
  if [[ "$environment" == "${candidate_env:-}" && -n "${candidate_metadata:-}" ]]; then
    printf '%s' "$candidate_metadata"
  elif [[ "$environment" == "$rendered_env" ]]; then
    printf '%s' "$state_file"
  else
    printf '%s/install-state.json' "$(dirname "$environment")"
  fi
}

prepare_portable_images() {
  local environment=$1 metadata=$2 release=$3 state=${4:-} check_only=${5:-false}
  local -a arguments=(prepare --environment "$environment" --metadata "$metadata" --release "$release")
  [[ -z "$state" || ! -e "$state" ]] || arguments+=(--state "$state")
  [[ "$check_only" != true ]] || arguments+=(--check-only)
  python3 "$repo_root/scripts/managed_image_identity.py" "${arguments[@]}"
}

portable_image_objects_match() {
  local environment=$1 release=${2:-} metadata scratch revision
  revision=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")
  [[ -n "$release" ]] || release=$releases_dir/$revision
  metadata=$(image_metadata_path "$environment")
  [[ -f "$metadata" && -f "$release/engine-capabilities.json" ]] || return 1
  scratch=$(mktemp -d "$temporary/image-check.XXXXXX") || return 1
  install -m 0600 "$environment" "$scratch/environment" || return 1
  install -m 0600 "$metadata" "$scratch/metadata" || return 1
  prepare_portable_images "$scratch/environment" "$scratch/metadata" "$release" "$metadata" true || return 1
  # A check must not silently replace a captured runtime identity.
  python3 - "$environment" "$scratch/environment" <<'PYTHON'
from pathlib import Path
import sys
raise SystemExit(0 if Path(sys.argv[1]).read_bytes() == Path(sys.argv[2]).read_bytes() else 1)
PYTHON
}

hydrate_candidate_images() {
  portable_managed_images "$candidate_env" || return 0
  managed_image_ids_configured || return 0
  [[ -f "$release_dir/engine-capabilities.json" ]] || return 1
  prepare_portable_images "$candidate_env" "$candidate_metadata" "$release_dir" "$state_file" true
}

managed_image_mappings() {
  awk -F= -v field="$2" '
    $1 == "CI_FLEET_CONTROLLER_IMAGE" {controller=$2}
    $1 == "CI_FLEET_CONTROLLER_" field {controller_id=$2}
    $1 == "CI_FLEET_RUNNER_IMAGE" {runner=$2}
    $1 == "CI_FLEET_RUNNER_" field {runner_id=$2}
    END {if (controller && controller_id && runner && runner_id) {print controller " " controller_id; print runner " " runner_id}}
  ' "$1"
}

managed_images_match() {
  local environment=${1:-$candidate_env} release=${2:-} digest expected_engine image provenance
  if portable_managed_images "$environment" "$release"; then
    portable_image_objects_match "$environment" "$release" || return 1
    local role runtime
    for role in CONTROLLER RUNNER; do
      image=$(awk -F= -v key="CI_FLEET_${role}_IMAGE" '$1 == key {print $2}' "$environment")
      runtime=$(awk -F= -v key="CI_FLEET_${role}_RUNTIME_IMAGE_ID" '$1 == key {print $2}' "$environment")
      [[ $(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null) == "$runtime" ]] || return 1
    done
    return 0
  fi
  local -a expected_images=()
  expected_engine=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")
  [[ "$expected_engine" =~ ^[0-9a-f]{40}$ ]] || return 1
  mapfile -t expected_images < <(managed_image_mappings "$environment" IMAGE_DIGEST)
  [[ ${#expected_images[@]} == 2 ]] || return 1
  for expected in "${expected_images[@]}"; do
    read -r image digest <<<"$expected"
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    provenance=$(docker image inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$image" 2>/dev/null) || return 1
    [[ "$provenance" == "$expected_engine" ]] || return 1
    [[ $(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null) == "$digest" ]] || return 1
  done
}

managed_image_ids_configured() {
  grep -Eq '^CI_FLEET_CONTROLLER_IMAGE_DIGEST=sha256:[0-9a-f]{64}$' "$candidate_env" \
    && grep -Eq '^CI_FLEET_RUNNER_IMAGE_DIGEST=sha256:[0-9a-f]{64}$' "$candidate_env"
}

systemd_matches() {
  local expected_manager manager_commit
  expected_manager=$manager_releases/$engine_ref
  local current_manager
  current_manager=$(manager_release_from_raw_pointer || true)
  [[ -n "$current_manager" ]] || return 1
  if [[ ! -x "$release_dir/scripts/capacity-sample.sh" ]] && engine_has_capacity_telemetry "$current_manager"; then
    expected_manager=$current_manager
  fi
  [[ -f "$expected_manager/.ci-fleet-engine-ref" ]] || return 1
  manager_commit=$(<"$expected_manager/.ci-fleet-engine-ref")
  manager_release_complete "$expected_manager" "$manager_commit" "$status_reporting_required" "$status_reporting_configured" || return 1
  release_tree_permissions_trusted "$expected_manager" || return 1
  [[ "$current_manager" == "$expected_manager" ]] || return 1
  mandatory_timers_active "$release_dir"
}

docker_daemon_config_trusted() {
  local expected_owner=0
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  python3 - "$docker_daemon_config" "$expected_owner" "$root_prefix" <<'PY'
import json
import os
import stat
import sys

path, expected_owner, root_prefix = sys.argv[1:]
expected_owner = int(expected_owner)
anchor = os.path.realpath(root_prefix) if root_prefix else "/"
try:
    if (
        not path.startswith("/")
        or os.path.normpath(path) != path
        or os.path.realpath(path) != path
        or os.path.commonpath((anchor, path)) != anchor
    ):
        raise ValueError
    current = os.path.dirname(path)
    while True:
        metadata = os.lstat(current)
        if (
            not stat.S_ISDIR(metadata.st_mode)
            or metadata.st_uid != expected_owner
            or stat.S_IMODE(metadata.st_mode) & 0o022
        ):
            raise ValueError
        if current == anchor:
            break
        current = os.path.dirname(current)
    if not os.path.lexists(path):
        raise SystemExit(0)
    metadata = os.lstat(path)
    if (
        not stat.S_ISREG(metadata.st_mode)
        or stat.S_ISLNK(metadata.st_mode)
        or metadata.st_uid != expected_owner
        or stat.S_IMODE(metadata.st_mode) & 0o022
        or not isinstance(json.load(open(path, encoding="utf-8")), dict)
    ):
        raise ValueError
except (OSError, ValueError, TypeError, json.JSONDecodeError):
    raise SystemExit(1)
PY
}

network_policy_cleanup_pending() {
  local entry
  for entry in "$network_policy_checkpoint"/{recovery.,.recovery.,.docker-network-policy.clear.}*; do
    if [[ -e "$entry" || -L "$entry" ]]; then return 0; fi
  done
  # A completed first-apply rollback may have retired its snapshots already.
  [[ -f "$network_policy_checkpoint/docker-network-policy.json" ]] &&
    ! grep -q '^CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT=' "$candidate_env"
}

docker_network_policy_matches() {
  local expected_owner=0
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  if [[ "$mode" == check ]] && network_policy_cleanup_pending; then return 1; fi
  if [[ ! -e "$network_policy_checkpoint/docker-network-policy.json" && ! -L "$network_policy_checkpoint/docker-network-policy.json" ]] \
    && ! grep -q '^CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT=' "$candidate_env"; then
    return 0
  fi
  docker_daemon_config_trusted || return 1
  python3 - "$candidate_env" "$docker_daemon_config" "$network_policy_checkpoint/docker-network-policy.json" "$repo_root/scripts" "$expected_owner" "$network_policy_checkpoint" "$root_prefix" "${1:-match}" <<'PY'
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

environment, daemon_path, marker_path, scripts_path, expected_owner, checkpoint_dir, root_prefix, purpose = sys.argv[1:]
sys.path.insert(0, scripts_path)
from desired_state import parse_env, render_docker_daemon_config, validate_completed_network_checkpoint

values = parse_env(Path(environment), allow_unknown=True)
managed = "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT" in values
marker_exists = os.path.lexists(marker_path)
if not managed and purpose != "cleanup":
    raise SystemExit(1 if marker_exists else 0)
if not marker_exists or (managed and not os.path.exists(daemon_path)):
    raise SystemExit(1)
try:
    anchor = os.path.realpath(root_prefix) if root_prefix else "/"
    if (
        not checkpoint_dir.startswith("/")
        or os.path.normpath(checkpoint_dir) != checkpoint_dir
        or os.path.realpath(checkpoint_dir) != checkpoint_dir
        or os.path.commonpath((anchor, checkpoint_dir)) != anchor
    ):
        raise ValueError
    checkpoint_meta = os.lstat(checkpoint_dir)
    if (
        not stat.S_ISDIR(checkpoint_meta.st_mode)
        or checkpoint_meta.st_uid != int(expected_owner)
        or stat.S_IMODE(checkpoint_meta.st_mode) != 0o700
    ):
        raise ValueError
    current = os.path.dirname(checkpoint_dir)
    while True:
        ancestor_meta = os.lstat(current)
        if (
            not stat.S_ISDIR(ancestor_meta.st_mode)
            or ancestor_meta.st_uid != int(expected_owner)
            or ancestor_meta.st_mode & 0o022
        ):
            raise ValueError
        if current == anchor:
            break
        current = os.path.dirname(current)
    marker_meta = os.lstat(marker_path)
    if (
        not stat.S_ISREG(marker_meta.st_mode)
        or stat.S_ISLNK(marker_meta.st_mode)
        or marker_meta.st_uid != int(expected_owner)
        or stat.S_IMODE(marker_meta.st_mode) != 0o600
    ):
        raise ValueError
    marker = json.load(open(marker_path, encoding="utf-8"))
    validate_completed_network_checkpoint(marker)
    if not managed:
        raise SystemExit(0 if marker.get("phase") == "rollback-complete" else 1)
    daemon_meta = os.lstat(daemon_path)
    if not stat.S_ISREG(daemon_meta.st_mode) or stat.S_ISLNK(daemon_meta.st_mode):
        raise ValueError
    daemon_bytes = Path(daemon_path).read_bytes()
    daemon = json.loads(daemon_bytes)
    desired = render_docker_daemon_config(values)
    desired_bip = "bip" in desired
    if (
        desired_bip != ("bip_managed" in marker)
        or not isinstance(daemon, dict)
        or daemon.get("default-address-pools") != desired.get("default-address-pools")
        or (desired_bip and daemon.get("bip") != desired["bip"])
        or hashlib.sha256(daemon_bytes).hexdigest() != marker.get("verified_generation")
    ):
        raise ValueError
except (OSError, ValueError, TypeError, json.JSONDecodeError):
    raise SystemExit(1)
PY
}

drift_count() {
  local count=0 expected_owner=0
  hydrate_candidate_images >/dev/null 2>&1 || { note 'DRIFT managed_image_bindings'; count=$((count + 1)); }
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  if [[ ! -f "$rendered_env" ]] \
    || [[ $(stat -c %u "$rendered_env") != "$expected_owner" ]] \
    || [[ $(stat -c %a "$rendered_env") != 600 ]] \
    || ! cmp -s "$candidate_env" "$rendered_env"; then
    note 'DRIFT rendered_environment'
    count=$((count + 1))
  fi
  release_matches || { note 'DRIFT engine_release'; count=$((count + 1)); }
  state_matches || { note 'DRIFT install_state'; count=$((count + 1)); }
  runtime_matches "$target_state" || { note 'DRIFT controller_runtime'; count=$((count + 1)); }
  local runner_total=0
  if [[ "$target_state" != active ]]; then
    runner_total=$(managed_runner_count --all) || die 'could not verify managed runner inventory'
  fi
  if [[ "$runner_total" != 0 ]]; then
    note 'DRIFT managed_runners'
    count=$((count + 1))
  fi
  if managed_image_ids_configured; then
    managed_images_match || { note 'DRIFT managed_images'; count=$((count + 1)); }
  fi
  systemd_matches || { note 'DRIFT maintenance_timers'; count=$((count + 1)); }
  DOCKER_NETWORK_POLICY_DRIFT=false
  docker_network_policy_matches || { note 'DRIFT docker_network_policy'; count=$((count + 1)); DOCKER_NETWORK_POLICY_DRIFT=true; }
  DRIFT_COUNT=$count
}

atomic_replace_directory() {
  local replacement=$1 target=$2
  if [[ ! -e "$target" && ! -L "$target" ]]; then
    mv "$replacement" "$target"
    return
  fi
  python3 - "$replacement" "$target" <<'PY'
import ctypes
import os
import sys

replacement, target = map(os.fsencode, sys.argv[1:])
libc = ctypes.CDLL(None, use_errno=True)
renameat2 = getattr(libc, "renameat2", None)
if renameat2 is None:
    raise OSError("atomic directory exchange is unavailable")
renameat2.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
if renameat2(-100, replacement, -100, target, 2) != 0:  # AT_FDCWD, RENAME_EXCHANGE
    error = ctypes.get_errno()
    raise OSError(error, os.strerror(error), os.fsdecode(target))
parent = os.open(os.path.dirname(target), os.O_RDONLY | os.O_DIRECTORY)
try:
    os.fsync(parent)
finally:
    os.close(parent)
PY
}

install_release() {
  local install_ref=${1:-$engine_ref} install_dir=${2:-$release_dir}
  local require_status=${3:-$status_reporting_required} require_schema=${4:-$status_reporting_configured}
  local archive checkout resolved staged_release
  if runtime_release_complete "$install_dir" "$install_ref" "$require_status" "$require_schema" &&
    release_tree_permissions_trusted "$install_dir"; then
    return
  fi
  command -v git >/dev/null && command -v tar >/dev/null || return 1
  install -d -m 0755 "$releases_dir"
  archive=$temporary/engine-$install_ref.tar
  if is_git_checkout "$repo_root" && git -C "$repo_root" cat-file -e "$install_ref^{commit}" 2>/dev/null; then
    git -C "$repo_root" archive --format=tar --output "$archive" "$install_ref" || return 1
  else
    [[ "$engine_repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die 'delivery engine repository is invalid'
    checkout=$temporary/engine-repository-$install_ref
    git init -q "$checkout"
    git -C "$checkout" remote add origin "https://github.com/${engine_repository}.git"
    GIT_TERMINAL_PROMPT=0 git -C "$checkout" fetch -q --depth=1 origin "$install_ref" || die 'pinned ci-fleet engine commit could not be fetched'
    resolved=$(git -C "$checkout" rev-parse 'FETCH_HEAD^{commit}')
    [[ "$resolved" == "$install_ref" ]] || die 'fetched ci-fleet engine commit does not match desired state'
    git -C "$checkout" archive --format=tar --output "$archive" FETCH_HEAD || return 1
  fi
  staged_release=$(mktemp -d "$releases_dir/.${install_ref}.staging.XXXXXX")
  staging_paths+=("$staged_release")
  chmod 0755 "$staged_release"
  (umask 0022; tar --no-same-permissions -xf "$archive" -C "$staged_release") || return 1
  printf '%s\n' "$install_ref" >"$staged_release/.ci-fleet-engine-ref"
  chmod 0644 "$staged_release/.ci-fleet-engine-ref"
  release_tree_digest "$staged_release" >"$staged_release/.ci-fleet-tree-sha256"
  chmod 0644 "$staged_release/.ci-fleet-tree-sha256"
  if ! runtime_release_complete "$staged_release" "$install_ref" "$require_status" "$require_schema" ||
    ! release_tree_permissions_trusted "$staged_release"; then
    die 'staged engine release is incomplete or untrusted'
  fi
  atomic_replace_directory "$staged_release" "$install_dir" || return 1
}

install_manager() {
  local manager_commit=${1:-$engine_ref} source_release=${2:-$release_dir}
  local manager_release=${3:-$manager_releases/$manager_commit}
  local require_status=${4:-$status_reporting_required} require_schema=${5:-$status_reporting_configured}
  local activate=${6:-true} archive staged_manager
  local current_manager current_manager_commit
  current_manager=$(manager_release_from_raw_pointer || true)
  current_manager_commit=
  [[ -z "$current_manager" || ! -f "$current_manager/.ci-fleet-engine-ref" ]] || current_manager_commit=$(<"$current_manager/.ci-fleet-engine-ref")
  if (($# == 0)) && [[ ! -x "$release_dir/scripts/capacity-sample.sh" && -n "$current_manager_commit" ]] \
    && engine_has_capacity_telemetry "$current_manager" \
    && manager_release_complete "$current_manager" "$current_manager_commit" "$require_status" "$require_schema" \
    && release_tree_permissions_trusted "$current_manager"; then
    return
  fi
  [[ "$manager_commit" =~ ^[0-9a-f]{40}$ ]] || die 'installer manager commit is invalid'
  runtime_release_complete "$source_release" "$manager_commit" "$require_status" "$require_schema" || die 'desired engine release is unavailable for installer manager activation'
  if ! manager_release_complete "$manager_release" "$manager_commit" "$require_status" "$require_schema" ||
    ! release_tree_permissions_trusted "$manager_release"; then
    command -v tar >/dev/null || return 1
    install -d -m 0755 "$manager_releases"
    archive=$temporary/manager-$manager_commit.tar
    tar -cf "$archive" -C "$source_release" . || return 1
    staged_manager=$(mktemp -d "$manager_releases/.${manager_commit}.staging.XXXXXX")
    staging_paths+=("$staged_manager")
    chmod 0755 "$staged_manager"
    (umask 0022; tar --no-same-permissions -xf "$archive" -C "$staged_manager") || return 1
    printf '%s\n' "$manager_commit" >"$staged_manager/.ci-fleet-engine-ref"
    chmod 0644 "$staged_manager/.ci-fleet-engine-ref"
    if ! manager_release_complete "$staged_manager" "$manager_commit" "$require_status" "$require_schema" ||
      ! release_tree_permissions_trusted "$staged_manager"; then
      die 'staged installer manager release is incomplete or untrusted'
    fi
    atomic_replace_directory "$staged_manager" "$manager_release" || return 1
  fi
  [[ "$activate" == true ]] || return 0
  install -d -m 0755 "$manager_root"
  ln -sfn "$manager_release" "$temporary/manager-current"
  mv -Tf "$temporary/manager-current" "$manager_current"
}

run_candidate_preflight() {
  (
    set -a
    # shellcheck disable=SC1090
    . "$candidate_env"
    set +a
    CI_FLEET_TESTING=$testing "$release_dir/scripts/preflight.sh" --managed
  )
}

build_candidate() {
  # Quiescence is enforced after drain, not while preparing validated image inputs.
  if portable_managed_images "$candidate_env" "$release_dir"; then
    local prior_proof=$state_file
    [[ ! -f "$checkpoint_dir/install-state.json" ]] || prior_proof=$checkpoint_dir/install-state.json
    if ! prepare_portable_images "$candidate_env" "$candidate_metadata" "$release_dir" "$prior_proof"; then
      build_managed_images "$release_dir" "$candidate_env" || return 1
    fi
    portable_image_objects_match "$candidate_env" "$release_dir" || return 1
    compose "$release_dir" "$candidate_env" config --quiet
    return
  fi
  compose "$release_dir" "$candidate_env" config --quiet
  if ! managed_images_match "$candidate_env" && ! managed_image_objects_match "$candidate_env"; then
    build_managed_images "$release_dir" "$candidate_env"
  fi
}

prepare_checkpoint_image_binding() {
  local environment=$1 directory=$2 release=${3:-} installed_ref runner_runtime controller_runtime
  # Authenticate the source before copying can confer checkpoint ownership.
  python3 - "$repo_root/scripts" "$state_file" "$directory/install-state.json" "$environment" "$directory/ci-fleet.env" <<'PYTHON' || die 'portable checkpoint metadata is unavailable or untrusted'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from managed_image_identity import protected_read, require
from desired_state import write_private
require(protected_read(Path(sys.argv[4]), private=True) == protected_read(Path(sys.argv[5]), private=True), "checkpoint environment source changed")
write_private(Path(sys.argv[3]), protected_read(Path(sys.argv[2]), private=True).decode("utf-8"))
PYTHON
  if ! portable_image_objects_match "$directory/image-env" "$release"; then
    installed_ref=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")
    runner_runtime=$(awk -F= '$1 == "CI_FLEET_RUNNER_RUNTIME_IMAGE_ID" {print $2}' "$environment")
    controller_runtime=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID" {print $2}' "$environment")
    python3 "$repo_root/scripts/managed_image_identity.py" prepare \
      --environment "$directory/image-env" --metadata "$directory/install-state.json" \
      --release "${release:-$releases_dir/$installed_ref}" \
      --runner-reference "$runner_runtime" --controller-reference "$controller_runtime" \
      || die 'portable checkpoint requires fresh proof of the original runtime IDs'
    python3 - "$directory/ci-fleet.env" "$directory/image-env" <<'PYTHON' || die 'portable checkpoint preparation changed original runtime fields'
from pathlib import Path
import sys
raise SystemExit(0 if Path(sys.argv[1]).read_bytes() == Path(sys.argv[2]).read_bytes() else 1)
PYTHON
  fi
}

capture_legacy_image_ids() {
  local environment=$1 controller_image runner_image controller_digest runner_digest engine_ref
  engine_ref=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")
  controller_digest=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_IMAGE_DIGEST" {print $2}' "$environment")
  runner_digest=$(awk -F= '$1 == "CI_FLEET_RUNNER_IMAGE_DIGEST" {print $2}' "$environment")
  if [[ -z "$engine_ref" ]]; then
    engine_ref=$(docker inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$controller_container" 2>/dev/null) \
      || die 'legacy checkpoint cannot capture the installed engine revision'
    printf 'CI_FLEET_ENGINE_REF=%s\n' "$engine_ref" >>"$environment"
  fi
  if [[ -z "$controller_digest" ]]; then
    controller_image=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_IMAGE" {print $2}' "$environment")
    [[ -n "$controller_image" ]] || die 'legacy checkpoint cannot identify the installed controller image'
    controller_digest=$(docker inspect --format '{{.Image}}' "$controller_container" 2>/dev/null \
      || docker image inspect --format '{{.Id}}' "$controller_image" 2>/dev/null) \
      || die 'legacy checkpoint cannot capture the installed controller image ID'
    printf 'CI_FLEET_CONTROLLER_IMAGE_DIGEST=%s\n' "$controller_digest" >>"$environment"
  fi
  if [[ -z "$runner_digest" ]]; then
    runner_image=$(awk -F= '$1 == "CI_FLEET_RUNNER_IMAGE" {print $2}' "$environment")
    [[ -n "$runner_image" ]] || die 'legacy checkpoint cannot identify the installed runner image'
    runner_digest=$(docker image inspect --format '{{.Id}}' "$runner_image" 2>/dev/null) \
      || die 'legacy checkpoint cannot capture the installed runner image ID'
    printf 'CI_FLEET_RUNNER_IMAGE_DIGEST=%s\n' "$runner_digest" >>"$environment"
  fi
  [[ "$engine_ref" =~ ^[0-9a-f]{40}$ && "$controller_digest" =~ ^sha256:[0-9a-f]{64}$ && "$runner_digest" =~ ^sha256:[0-9a-f]{64}$ ]] \
    || die 'legacy checkpoint contains an invalid engine revision or managed image ID'
}

load_checkpoint_images() {
  local environment=$1 image_ids=${2:-} output
  output=$(python3 - "$environment" "$image_ids" "$repo_root/scripts" <<'PY'
import re
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[3])
from desired_state import parse_env

image_keys = ("CI_FLEET_RUNNER_IMAGE", "CI_FLEET_CONTROLLER_IMAGE")
values = parse_env(Path(sys.argv[1]), allow_unknown=True)
if any(not values.get(key) for key in image_keys):
    raise SystemExit(1)
for key in image_keys:
    print(values[key])

if sys.argv[2]:
    id_keys = tuple(f"{key}_ID" for key in image_keys)
    values = parse_env(Path(sys.argv[2]), allow_unknown=True)
    live_key = "CI_FLEET_CONTROLLER_LIVE_IMAGE_ID"
    if not set(id_keys).issubset(values) or not set(values) <= {*id_keys, live_key} or any(values[key] != "absent" and not re.fullmatch(r"sha256:[0-9a-f]{64}", values[key]) for key in id_keys):
        raise SystemExit(1)
    if live_key in values and (not re.fullmatch(r"sha256:[0-9a-f]{64}", values[live_key]) or values[live_key] == values[id_keys[1]]):
        raise SystemExit(1)
    for key in id_keys:
        print(values[key])
    if live_key in values:
        print(values[live_key])
PY
  ) || return 1
  mapfile -t checkpoint_images <<<"$output"
  [[ ${#checkpoint_images[@]} == 2 || -n "$image_ids" && ( ${#checkpoint_images[@]} == 4 || ${#checkpoint_images[@]} == 5 ) ]]
}

capture_current_pointer() {
  local expected_owner=0
  [[ -z "$captured_current_state" ]] || return 0
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  if [[ -L "$current_link" ]]; then
    if ! python3 - "$current_link" "$temporary/current-link" "$expected_owner" <<'PY'
import os
import stat
import sys

source, destination = map(os.fsencode, sys.argv[1:3])
metadata = os.lstat(source)
if not stat.S_ISLNK(metadata.st_mode) or metadata.st_uid != int(sys.argv[3]) or stat.S_IMODE(metadata.st_mode) != 0o777:
    raise SystemExit(1)
target = os.readlink(source)
if not target or len(target) > 4095:
    raise SystemExit(1)
descriptor = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(descriptor, "wb") as output:
    output.write(target)
PY
    then
      die 'current pointer is invalid'
    fi
    captured_current_state='link'
  elif [[ -e "$current_link" ]]; then
    die 'current pointer must be a symlink or absent'
  else
    captured_current_state=absent
  fi
}

repair_pending_checkpoint_authority() {
  local checkpoint=$1 kind file target ref expected_owner=0 source staged_link release_authority=''
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  for kind in release manager; do
    file=$checkpoint/$kind-target
    [[ -e "$file" || -L "$file" ]] || continue
    [[ -f "$file" && ! -L "$file" && $(stat -c %u "$file") == "$expected_owner" \
      && $(stat -c %a "$file") == 600 && $(stat -c %s "$file") -ge 2 \
      && $(stat -c %s "$file") -le 4096 && $(wc -l <"$file") == 1 ]] || return 1
    target=$(<"$file")
    [[ -f "$target/.ci-fleet-engine-ref" && ! -L "$target" ]] || return 1
    ref=$(<"$target/.ci-fleet-engine-ref")
    [[ "$ref" =~ ^[0-9a-f]{40}$ ]] || return 1
    if [[ "$kind" == release ]]; then
      [[ "$target" == "$releases_dir/$ref" ]] || return 1
      runtime_release_complete "$target" "$ref" || return 1
      if ! release_tree_permissions_trusted "$target"; then
        install_release "$ref" "$target" 0 0 || return 1
      fi
      runtime_release_complete "$target" "$ref" && release_tree_permissions_trusted "$target" || return 1
    else
      [[ "$target" == "$manager_releases/$ref" ]] || return 1
      manager_release_complete "$target" "$ref" || return 1
      if ! release_tree_permissions_trusted "$target"; then
        source=$releases_dir/$ref
        install_release "$ref" "$source" 0 0 || return 1
        release_tree_permissions_trusted "$source" || return 1
        install_manager "$ref" "$source" "$target" 0 0 false || return 1
      fi
      manager_release_complete "$target" "$ref" && release_tree_permissions_trusted "$target" || return 1
    fi
    [[ "$kind" != release ]] || release_authority=$target
  done
  file=$checkpoint/current-link
  [[ -e "$file" || -L "$file" ]] || return 0
  [[ -f "$file" && ! -L "$file" && $(stat -c %u "$file") == "$expected_owner" \
    && $(stat -c %a "$file") == 600 && $(stat -c %s "$file") -ge 1 \
    && $(stat -c %s "$file") -le 4095 ]] || return 1
  if IFS= read -r -d '' target <"$file"; then return 1; fi
  [[ "$target" != *$'\n'* ]] || return 1
  source=$(raw_link_target_path "$target" "$current_link") || return 1
  if [[ ! -e "$source" && ! -L "$source" ]]; then
    [[ -n "$release_authority" ]] || return 1
    staged_link=$(mktemp "$checkpoint/.current-link.XXXXXX") || return 1
    if ! chmod 600 "$staged_link" || ! printf '%s' "$release_authority" >"$staged_link" \
      || [[ ! -f "$staged_link" || -L "$staged_link" || $(stat -c %u "$staged_link") != "$expected_owner" \
        || $(stat -c %a "$staged_link") != 600 || $(<"$staged_link") != "$release_authority" ]] \
      || ! mv -f -- "$staged_link" "$file"; then
      rm -f -- "$staged_link"
      return 1
    fi
    [[ -f "$file" && ! -L "$file" && $(stat -c %u "$file") == "$expected_owner" \
      && $(stat -c %a "$file") == 600 && $(<"$file") == "$release_authority" ]] || return 1
    return 0
  fi
  target=$(resolve_link_target "$target" "$current_link") || return 1
  target=$(canonical_release_target "$target" "$releases_dir") || return 1
  ref=${target##*/}
  runtime_release_complete "$target" "$ref" || return 1
  if ! release_tree_permissions_trusted "$target"; then
    install_release "$ref" "$target" 0 0 || return 1
  fi
  runtime_release_complete "$target" "$ref" && release_tree_permissions_trusted "$target" || return 1
}

pending_policy_checkpoint() {
  local expected_owner=0 status=0
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  python3 - "$network_policy_checkpoint" "$checkpoints_dir" "$expected_owner" "$repo_root/scripts" <<'PY' || status=$?
import json
import os
import stat
import sys

sys.path.insert(0, sys.argv[4])
from desired_state import validate_completed_network_checkpoint

policy_dir, checkpoints_dir, expected_owner = sys.argv[1], sys.argv[2], int(sys.argv[3])
marker_path = os.path.join(policy_dir, "docker-network-policy.json")
try:
    marker_meta = os.lstat(marker_path)
except FileNotFoundError:
    raise SystemExit(3)
except OSError:
    raise SystemExit(2)
if (
    not stat.S_ISREG(marker_meta.st_mode)
    or stat.S_ISLNK(marker_meta.st_mode)
    or marker_meta.st_uid != expected_owner
    or stat.S_IMODE(marker_meta.st_mode) != 0o600
):
    raise SystemExit(2)
try:
    with open(marker_path, encoding="utf-8") as handle:
        marker = json.load(handle)
except (OSError, ValueError, RecursionError):
    raise SystemExit(2)
if not isinstance(marker, dict):
    raise SystemExit(2)
if "phase" not in marker or marker["phase"] == "rollback-complete":
    try:
        validate_completed_network_checkpoint(marker)
    except (TypeError, ValueError):
        raise SystemExit(2)
    raise SystemExit(3)
if marker["phase"] not in ("first-apply-pending", "reapply-pending", "removal-pending"):
    raise SystemExit(2)
try:
    recoveries = [entry for entry in os.scandir(policy_dir) if entry.name.startswith("recovery.")]
    if len(recoveries) != 1:
        raise ValueError
    recovery = recoveries[0]
    recovery_meta = recovery.stat(follow_symlinks=False)
    metadata_path = os.path.join(recovery.path, "controller-checkpoint")
    metadata = os.lstat(metadata_path)
    if (
        not stat.S_ISDIR(recovery_meta.st_mode)
        or recovery_meta.st_uid != expected_owner
        or stat.S_IMODE(recovery_meta.st_mode) != 0o700
        or not stat.S_ISREG(metadata.st_mode)
        or stat.S_ISLNK(metadata.st_mode)
        or metadata.st_uid != expected_owner
        or stat.S_IMODE(metadata.st_mode) != 0o600
        or metadata.st_size < 2
        or metadata.st_size > 4096
    ):
        raise ValueError
    raw_target = open(metadata_path, "rb").read()
    if raw_target.count(b"\n") != 1 or not raw_target.endswith(b"\n") or b"\0" in raw_target:
        raise ValueError
    target = os.fsdecode(raw_target[:-1])
    if (
        not target.startswith("/")
        or os.path.normpath(target) != target
        or os.path.realpath(target) != target
        or os.path.dirname(target) != checkpoints_dir
    ):
        raise ValueError
    checkpoints_meta = os.lstat(checkpoints_dir)
    target_meta = os.lstat(target)
    complete_meta = os.lstat(os.path.join(target, ".complete"))
    if (
        not stat.S_ISDIR(checkpoints_meta.st_mode)
        or checkpoints_meta.st_uid != expected_owner
        or stat.S_IMODE(checkpoints_meta.st_mode) != 0o700
        or not stat.S_ISDIR(target_meta.st_mode)
        or target_meta.st_uid != expected_owner
        or stat.S_IMODE(target_meta.st_mode) != 0o700
        or not stat.S_ISREG(complete_meta.st_mode)
        or complete_meta.st_uid != expected_owner
        or stat.S_IMODE(complete_meta.st_mode) != 0o600
        or complete_meta.st_size != 0
    ):
        raise ValueError
except (OSError, ValueError):
    raise SystemExit(2)
print(target)
PY
  # Only a known absent or completed checkpoint permits a new build.
  case $status in
    0) return 0 ;;
    3) return 1 ;;
    *) return 2 ;;
  esac
}

timer_activation_state() {
  local enabled active
  enabled=$(systemctl show --property=UnitFileState --value "$1") || return 1
  active=$(systemctl show --property=ActiveState --value "$1") || return 1
  [[ "$enabled" == enabled || "$enabled" == disabled ]] || return 1
  [[ "$active" == active || "$active" == inactive ]] || return 1
  printf '%s:%s\n' "$enabled" "$active"
}

make_checkpoint() {
  local timestamp target unit timer final_checkpoint staged_checkpoint expected_owner=0 runner_id controller_id controller_live_id='' fallback_release=${1:-} fallback_ref fallback_candidate status manager_target='' manager_ref
  capture_current_pointer
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  status=$(controller_status) || die 'could not verify controller status'
  if [[ -L "$manager_current" ]]; then
    if [[ "$mode" == uninstall && -z "$status" ]]; then
      manager_target=$(manager_release_from_raw_pointer || true)
    else
      manager_target=$(readlink -f "$manager_current" 2>/dev/null || true)
      [[ "$manager_target" == "$manager_releases/"* && -f "$manager_target/.ci-fleet-engine-ref" ]] || die 'manager current pointer is invalid'
      manager_ref=$(<"$manager_target/.ci-fleet-engine-ref")
      if [[ ! "$manager_ref" =~ ^[0-9a-f]{40}$ ]] || ! manager_release_complete "$manager_target" "$manager_ref" ||
        ! release_tree_permissions_trusted "$manager_target"; then
        die 'manager current pointer is invalid'
      fi
    fi
  elif [[ -e "$manager_current" ]]; then
    die 'manager current pointer is invalid'
  fi
  if [[ -f "$rendered_env" || -n "$status" ]]; then
    target=$(runtime_release_for_environment "$rendered_env" "$fallback_release") \
      || die 'incumbent recovery requires a trusted complete source matching its engine revision before drain'
  else
    target=$(current_runtime_release)
    if [[ -z "$target" && -n "$fallback_release" ]]; then
      fallback_candidate=$(canonical_release_target "$fallback_release" "$releases_dir" || true)
      if [[ -n "$fallback_candidate" && -f "$fallback_candidate/.ci-fleet-engine-ref" ]]; then
        fallback_ref=$(<"$fallback_candidate/.ci-fleet-engine-ref")
        if [[ "$fallback_ref" =~ ^[0-9a-f]{40}$ ]] && runtime_release_complete "$fallback_candidate" "$fallback_ref" \
          && release_tree_permissions_trusted "$fallback_candidate"; then target=$fallback_candidate; fi
      fi
    fi
  fi
  [[ -n "$target" || ( -z "$status" && "$captured_current_state" != link ) ]] || die 'a trusted complete runtime release is required before controller mutation'
  timestamp=$(date -u +%Y%m%dT%H%M%SZ)
  final_checkpoint=$checkpoints_dir/${timestamp}-$$
  install -d -m 0700 "$checkpoints_dir"
  staged_checkpoint=$(mktemp -d "$checkpoints_dir/.checkpoint.staging.XXXXXX")
  staging_paths+=("$staged_checkpoint")
  checkpoint_dir=$staged_checkpoint
  install -d -m 0700 "$checkpoint_dir/systemd"
  printf '3\n' >"$checkpoint_dir/format-version"
  chmod 0600 "$checkpoint_dir/format-version"
  if [[ "$captured_current_state" == link ]]; then
    install -m 0600 "$temporary/current-link" "$checkpoint_dir/current-link"
  else
    : >"$checkpoint_dir/current-absent"
    chmod 0600 "$checkpoint_dir/current-absent"
  fi
  if [[ -f "$rendered_env" ]]; then
    [[ $(stat -c %u "$rendered_env") == "$expected_owner" && $(stat -c %a "$rendered_env") == 600 ]] || die "rendered environment must be owned by root with mode 0600: $rendered_env"
    install -m 0600 "$rendered_env" "$checkpoint_dir/ci-fleet.env"
    install -m 0600 "$rendered_env" "$checkpoint_dir/image-env"
    capture_legacy_image_ids "$checkpoint_dir/image-env"
    if portable_managed_images "$rendered_env" "$target"; then
      prepare_checkpoint_image_binding "$rendered_env" "$checkpoint_dir" "$target"
    fi
    load_checkpoint_images "$checkpoint_dir/ci-fleet.env" || die 'installed image tags are invalid'
    if ! runner_id=$(docker image inspect --format '{{.Id}}' "${checkpoint_images[0]}" 2>/dev/null); then
      docker info >/dev/null 2>&1 || die 'Docker daemon is unavailable'
      runner_id=absent
    fi
    if ! controller_id=$(docker image inspect --format '{{.Id}}' "${checkpoint_images[1]}" 2>/dev/null); then
      docker info >/dev/null 2>&1 || die 'Docker daemon is unavailable'
      controller_id=absent
    fi
    if controller_live_id=$(docker inspect --format '{{.Image}}' "$controller_container" 2>/dev/null); then
      [[ "$controller_live_id" != "$controller_id" ]] || controller_live_id=
    else
      docker info >/dev/null 2>&1 || die 'Docker daemon is unavailable'
      controller_live_id=
    fi
    [[ "$runner_id" == absent || "$runner_id" =~ ^sha256:[0-9a-f]{64}$ ]] || die 'installed runner image ID is invalid'
    [[ "$controller_id" == absent || "$controller_id" =~ ^sha256:[0-9a-f]{64}$ ]] || die 'installed controller image ID is invalid'
    [[ -z "$controller_live_id" || "$controller_live_id" =~ ^sha256:[0-9a-f]{64}$ ]] || die 'live controller image ID is invalid'
    printf 'CI_FLEET_RUNNER_IMAGE_ID=%s\nCI_FLEET_CONTROLLER_IMAGE_ID=%s\n' "$runner_id" "$controller_id" >"$checkpoint_dir/image-ids.env"
    [[ -z "$controller_live_id" ]] || printf 'CI_FLEET_CONTROLLER_LIVE_IMAGE_ID=%s\n' "$controller_live_id" >>"$checkpoint_dir/image-ids.env"
    chmod 0600 "$checkpoint_dir/image-ids.env"
  fi
  if [[ ! -f "$rendered_env" && -f "${candidate_env:-}" ]]; then
    install -m 0600 "$candidate_env" "$checkpoint_dir/fresh-image-env"
    load_checkpoint_images "$candidate_env" || die 'candidate image tags are invalid'
    if ! runner_id=$(docker image inspect --format '{{.Id}}' "${checkpoint_images[0]}" 2>/dev/null); then
      docker info >/dev/null 2>&1 || die 'Docker daemon is unavailable'
      runner_id=absent
    fi
    if ! controller_id=$(docker image inspect --format '{{.Id}}' "${checkpoint_images[1]}" 2>/dev/null); then
      docker info >/dev/null 2>&1 || die 'Docker daemon is unavailable'
      controller_id=absent
    fi
    [[ "$runner_id" == absent || "$runner_id" =~ ^sha256:[0-9a-f]{64}$ ]] || die 'candidate runner tag ID is invalid'
    [[ "$controller_id" == absent || "$controller_id" =~ ^sha256:[0-9a-f]{64}$ ]] || die 'candidate controller tag ID is invalid'
    printf 'CI_FLEET_RUNNER_IMAGE_ID=%s\nCI_FLEET_CONTROLLER_IMAGE_ID=%s\n' "$runner_id" "$controller_id" >"$checkpoint_dir/fresh-image-ids"
    chmod 0600 "$checkpoint_dir/fresh-image-ids"
  fi
  [[ ! -f "$state_file" || -f "$checkpoint_dir/install-state.json" ]] || install -m 0600 "$state_file" "$checkpoint_dir/install-state.json"
  if [[ -n "$target" ]]; then
    printf '%s\n' "$target" >"$checkpoint_dir/release-target"
    chmod 0600 "$checkpoint_dir/release-target"
  fi
  if [[ -n "$manager_target" ]]; then
    printf '%s\n' "$manager_target" >"$checkpoint_dir/manager-target"
    chmod 0600 "$checkpoint_dir/manager-target"
  fi
  for unit in "${unit_names[@]}" "${capacity_unit_names[@]}" "${optional_unit_names[@]}"; do
    [[ ! -f "$systemd_dir/$unit" ]] || install -m 0644 "$systemd_dir/$unit" "$checkpoint_dir/systemd/$unit"
  done
  : >"$checkpoint_dir/enabled-timers"
  : >"$checkpoint_dir/active-timers"
  local timer_state
  for timer in "${timer_names[@]}" ci-fleet-capacity.timer "${optional_unit_names[@]}"; do
    [[ "$timer" == *.timer && -f "$checkpoint_dir/systemd/$timer" ]] || continue
    timer_state=$(timer_activation_state "$timer") || die "could not capture timer state for $timer"
    if [[ "$timer_state" == enabled:* ]]; then printf '%s\n' "$timer" >>"$checkpoint_dir/enabled-timers"; fi
    if [[ "$timer_state" == *:active ]]; then printf '%s\n' "$timer" >>"$checkpoint_dir/active-timers"; fi
  done
  chmod 0600 "$checkpoint_dir/enabled-timers" "$checkpoint_dir/active-timers"
  : >"$checkpoint_dir/.complete"
  chmod 0600 "$checkpoint_dir/.complete"
  mv "$checkpoint_dir" "$final_checkpoint"
  checkpoint_dir=$final_checkpoint
  note "CHECKPOINT_CREATED path=$checkpoint_dir"
}

try_drain_current() {
  local deadline remaining count old_release='' status identity container_id stopped paused=false pause_retried=false stop_retried=false force_nonterminal=${1:-false}
  local drain_env=${2:-$rendered_env} fallback_release=${3:-} shutdown_timeout=${CI_FLEET_DRAIN_TIMEOUT_SECONDS:-300}
  drain_error=
  status=$(controller_status) || { drain_error='could not verify controller status'; return 1; }
  if [[ -n "$status" ]]; then
    old_release=$(runtime_release_for_environment "$drain_env" "$fallback_release") || {
      drain_error='cannot drain without a trusted complete source matching the incumbent engine revision'
      return 1
    }
  fi
  if [[ "$status" == paused && "$force_nonterminal" == true ]]; then status=running; fi
  while [[ "$status" == running ]]; do
    if [[ ! -f "$drain_env" ]]; then drain_error='cannot safely drain a running controller without its rendered environment'; return 1; fi
    if [[ -z "$old_release" || ! -f "$old_release/deploy/compose.yaml" ]]; then drain_error='cannot locate the running controller Compose release for safe adoption'; return 1; fi
    if [[ $(docker inspect --format '{{.State.Paused}}' "$controller_container" 2>/dev/null || true) == true ]] \
      || compose "$old_release" "$drain_env" pause controller >/dev/null; then
      paused=true
      break
    fi
    if [[ "$force_nonterminal" == true ]]; then
      case "$(controller_status)" in
        restarting) status=restarting; break ;;
        running|paused)
          if [[ "$pause_retried" == false ]]; then pause_retried=true; continue; fi
          ;;
      esac
    fi
    drain_error='could not pause the controller for drain'
    return 1
  done
  case "$status" in
    running|'') ;;
    exited|created|dead)
      [[ -f "$drain_env" ]] || { drain_error="cannot stop restartable controller state without its rendered environment: $status"; return 1; }
      [[ -n "$old_release" ]] || { drain_error="cannot stop restartable controller state without its runtime release: $status"; return 1; }
      compose "$old_release" "$drain_env" stop --timeout "$shutdown_timeout" controller >/dev/null 2>&1 || { drain_error="failed to stop restartable controller state: $status"; return 1; }
      status=
      ;;
    restarting)
      if [[ "$force_nonterminal" != true ]]; then
        drain_error="cannot safely drain controller in non-terminal state: $status"
        return 1
      fi
      [[ -f "$drain_env" ]] || { drain_error='cannot stop a non-terminal candidate without its rendered environment'; return 1; }
      identity=$(docker inspect --format '{{.Id}} {{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}}' "$controller_container" 2>/dev/null) || {
        drain_error='could not identify the restarting controller'
        return 1
      }
      container_id=${identity%% *}
      if [[ ! "$container_id" =~ ^[0-9a-f]{64}$ || "$identity" != "$container_id ci-fleet controller" ]] \
        || ! docker update --restart=no "$container_id" >/dev/null; then
        drain_error='could not disable restart for the restarting controller'
        return 1
      fi
      # The process could resume during recovery. SIGTERM would force-remove its runners.
      deadline=$((SECONDS + shutdown_timeout))
      while remaining=$((deadline - SECONDS)); ((remaining > 0)); do
        timeout --kill-after=1 "$remaining" docker kill "$container_id" >/dev/null 2>&1 || true
        remaining=$((deadline - SECONDS))
        ((remaining > 0)) || break
        stopped=$(timeout --kill-after=1 "$remaining" docker inspect --format '{{.State.Status}} {{.HostConfig.RestartPolicy.Name}}' "$container_id" 2>/dev/null) || break
        case "$stopped" in
          'created no'|'exited no'|'dead no') status=; break ;;
          'running no'|'restarting no')
            if [[ "$stop_retried" == true ]]; then sleep 1; fi
            stop_retried=true
            ;;
          *) break ;;
        esac
      done
      [[ -z "$status" ]] || { drain_error='could not verify the restarting controller stopped'; return 1; }
      ;;
    *)
      drain_error="cannot safely drain controller in non-terminal state: $status"
      return 1
      ;;
  esac
  deadline=$((SECONDS + ${CI_FLEET_DRAIN_TIMEOUT_SECONDS:-300}))
  while :; do
    if ! count=$(managed_runner_count); then
      if [[ "$paused" == true ]]; then compose "$old_release" "$drain_env" unpause controller >/dev/null || true; fi
      drain_error='could not verify the managed runner count'
      return 1
    fi
    if [[ "$count" == 0 ]]; then break; fi
    if ((SECONDS >= deadline)); then
      if [[ "$paused" == true ]]; then compose "$old_release" "$drain_env" unpause controller >/dev/null || true; fi
      drain_error="drain timed out with $count managed runner(s) still present"
      return 1
    fi
    sleep 2
  done
  note 'DRAIN_READY managed_runners=0'
  if [[ "$status" == running ]]; then
    compose "$old_release" "$drain_env" kill --signal SIGTERM controller >/dev/null || {
      compose "$old_release" "$drain_env" unpause controller >/dev/null 2>&1 || true
      drain_error='failed to signal the paused controller for graceful scale-set cleanup'
      return 1
    }
    if [[ $(docker inspect --format '{{.State.Paused}}' "$controller_container" 2>/dev/null || true) == true ]]; then
      compose "$old_release" "$drain_env" unpause controller >/dev/null || {
        drain_error='failed to unpause the signaled controller for graceful shutdown'
        return 1
      }
    fi
    compose "$old_release" "$drain_env" stop --timeout "$shutdown_timeout" controller >/dev/null || {
      drain_error='could not stop the drained controller'
      return 1
    }
  fi
  if [[ "$force_nonterminal" == true && -n "$old_release" ]]; then
    compose "$old_release" "$drain_env" rm -f controller >/dev/null || {
      drain_error='could not remove the stopped candidate controller'
      return 1
    }
  fi
  note 'DRAIN_OK managed_runners=0'
}

drain_current() {
  try_drain_current "$@" || die "$drain_error"
}

stop_capacity_units() {
  local unit load_state active_state
  for unit in ci-fleet-capacity.timer ci-fleet-capacity.service; do
    load_state=$(systemctl show --property=LoadState --value "$unit") || return 1
    if [[ "$load_state" == not-found && ! -e "$systemd_dir/$unit" && ! -L "$systemd_dir/$unit" ]]; then
      active_state=$(systemctl show --property=ActiveState --value "$unit") || return 1
      [[ "$active_state" == inactive ]] || return 1
      continue
    fi
    [[ "$load_state" == loaded ]] || return 1
    case "$unit" in
      *.timer) systemctl disable --now "$unit" >/dev/null || return 1 ;;
      *.service) systemctl stop "$unit" || return 1 ;;
    esac
  done
}

install_systemd_units() {
  local source=${1:-$repo_root}
  install -d -m 0755 "$systemd_dir"
  install -m 0644 "$source/host/systemd/ci-fleet-health.service" "$systemd_dir/"
  install -m 0644 "$source/host/systemd/ci-fleet-health.timer" "$systemd_dir/"
  if [[ -x "$source/scripts/capacity-sample.sh" ]]; then
    install -m 0644 "$source/host/systemd/ci-fleet-capacity.service" "$systemd_dir/"
    install -m 0644 "$source/host/systemd/ci-fleet-capacity.timer" "$systemd_dir/"
  else
    stop_capacity_units || return 1
    rm -f "$systemd_dir/ci-fleet-capacity.service" "$systemd_dir/ci-fleet-capacity.timer"
  fi
  install -m 0644 "$source/host/systemd/ci-fleet-cleanup.service" "$systemd_dir/"
  install -m 0644 "$source/host/systemd/ci-fleet-cleanup.timer" "$systemd_dir/"
  install -m 0644 "$source/host/systemd/ci-fleet-drift.service" "$systemd_dir/"
  install -m 0644 "$source/host/systemd/ci-fleet-drift.timer" "$systemd_dir/"
  local unit
  for unit in "${optional_unit_names[@]}"; do
    [[ -f "$source/host/systemd/$unit" ]] && install -m 0644 "$source/host/systemd/$unit" "$systemd_dir/"
  done
  systemctl daemon-reload
}

remove_systemd_units() {
  rm -f "$systemd_dir/.ci-fleet-reconcile-unit-restore"
  systemctl disable --now "${timer_names[@]}" >/dev/null 2>&1 || true
  stop_capacity_units || return 1
  local unit
  for unit in "${optional_unit_names[@]}"; do
    case "$unit" in *.timer) systemctl disable --now "$unit" >/dev/null 2>&1 || true ;; esac
  done
  for unit in "${unit_names[@]}" "${capacity_unit_names[@]}" "${optional_unit_names[@]}"; do rm -f "$systemd_dir/$unit"; done
  systemctl daemon-reload
}

run_health_check() {
  local release=$1 environment=$2 bootstrap=${3:-false} result=0
  (
    trap - ERR
    local testing_value=${CI_FLEET_TESTING:-} root_value=${CI_FLEET_ROOT_PREFIX:-} variable
    while IFS= read -r variable; do unset "$variable"; done < <(compgen -A variable CI_FLEET_)
    [[ -z "$testing_value" ]] || export CI_FLEET_TESTING=$testing_value
    [[ -z "$root_value" ]] || export CI_FLEET_ROOT_PREFIX=$root_value
    set -a
    # shellcheck disable=SC1090
    . "$environment"
    set +a
    [[ "$bootstrap" != true ]] || export CI_FLEET_HEALTH_BOOTSTRAP=1
    export CI_FLEET_HEALTH_SUPPRESS_DELIVERY=1
    "$release/scripts/healthcheck.sh"
  ) || result=$?
  ((result < 2))
}

display_last_health() {
  if [[ ! -f "$health_report" ]]; then
    note 'HEALTH last=missing'
    return
  fi
  python3 - "$health_report" <<'PY'
import json
import sys
try:
    report = json.load(open(sys.argv[1], encoding="utf-8"))
    status = report["status"]
    timestamp = int(report["timestamp"])
    if status not in {"healthy", "warning", "unhealthy", "maintenance"}:
        raise ValueError
except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError):
    print("HEALTH last=invalid")
else:
    print(f"HEALTH last={status} timestamp={timestamp}")
PY
}

prepare_disk_admission_export() {
  local source=$1
  if [[ -f "$source/scripts/disk_admission_sample.py" ]]; then
    python3 "$source/scripts/disk_admission_sample.py" --prepare --output "$state_root/disk-admission"
  fi
}

remove_disk_admission_export() {
  # This manager's helper removes only its protected, allowlisted export. Never
  # delete capacity history merely because an engine predates disk admission.
  if [[ -f "$repo_root/scripts/disk_admission_sample.py" ]]; then
    python3 "$repo_root/scripts/disk_admission_sample.py" --remove --output "$state_root/disk-admission"
  fi
}

activate_candidate() {
  local check_health=${1:-true} staged_state
  restore_reviewed_image_tags "$candidate_env" || die 'verified candidate image publication failed'
  managed_images_match "$candidate_env" || die 'managed image digest does not match reviewed desired state'
  rm -f "$systemd_dir/.ci-fleet-reconcile-unit-restore"
  [[ "$target_state" == active ]] || remove_inactive_managed_runners
  install -d -m 0700 "$etc_dir" "$state_root" "$checkpoints_dir"
  install -m 0600 "$candidate_env" "$rendered_env"
  ln -sfn "$release_dir" "$temporary/current"
  mv -Tf "$temporary/current" "$current_link"
  install_manager
  install_systemd_units "$release_dir"
  staged_state=$(mktemp "$state_root/.install-state.XXXXXX")
  staging_paths+=("$staged_state")
  python3 - "$candidate_metadata" "$staged_state" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import json
import sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
# Recovery authorizes only this transaction. Keep it on the resume input,
# but require ordinary forward approval for every subsequent check.
if value.get("configuration_recovery_required") is True:
    value["configuration_recovery_required"] = False
value["installed_at"] = sys.argv[3]
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    json.dump(value, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
  chmod 0600 "$staged_state"
  mv -f "$staged_state" "$state_file"
  if [[ "$target_state" == active ]]; then
    prepare_disk_admission_export "$release_dir" || die 'disk admission export preparation failed'
    compose "$release_dir" "$rendered_env" up -d --no-build --pull never --remove-orphans controller
    sleep "${CI_FLEET_STARTUP_WAIT_SECONDS:-2}"
    runtime_matches active || die 'controller did not remain running after activation'
  else
    compose "$release_dir" "$rendered_env" stop controller >/dev/null 2>&1 || true
    if ! runtime_matches "$target_state"; then
      compose "$release_dir" "$rendered_env" down --remove-orphans >/dev/null
      runtime_matches "$target_state" || die 'controller did not reach the requested non-active state'
    fi
  fi
  if [[ "$check_health" == true ]] && ! run_health_check "$release_dir" "$rendered_env" true; then
    die 'post-activation health check failed'
  fi
  systemctl enable --now "${timer_names[@]}" >/dev/null
  if [[ -f "$systemd_dir/ci-fleet-capacity.timer" ]]; then systemctl enable --now ci-fleet-capacity.timer >/dev/null; fi
  local opt_timer
  for opt_timer in "${optional_unit_names[@]}"; do
    case "$opt_timer" in *.timer)
      # Only enable remote reconciliation timers when config is
      # identified as an OWNER/REPO (not a local checkout path)
      if [[ "$config_identity" == *"/"* && "$config_identity" != "/"* ]]; then
        if [[ "$mode" == install && ! -f "$checkpoint_dir/install-state.json" && ! -f "$checkpoint_dir/ci-fleet.env" ]] || grep -Fxq "$opt_timer" "$checkpoint_dir/enabled-timers"; then
          systemctl enable --now "$opt_timer" >/dev/null
        elif [[ -f "$systemd_dir/$opt_timer" ]]; then systemctl disable --now "$opt_timer" >/dev/null; fi
      elif [[ -f "$systemd_dir/$opt_timer" ]]; then
        systemctl disable --now "$opt_timer" >/dev/null
      fi
    ;; esac
  done
}

restore_systemd_snapshot() {
  local unit timer staged_units reconcile_state restore_unit executing=false failed=0
  local enabled active observed
  [[ -f "$checkpoint_dir/enabled-timers" && -f "$checkpoint_dir/active-timers" ]] || return 1
  install -d -m 0755 "$systemd_dir" || return 1
  staged_units=$(mktemp -d "$systemd_dir/.ci-fleet-restore.XXXXXX") || return 1
  staging_paths+=("$staged_units")
  if [[ -f "$systemd_dir/ci-fleet-reconcile.service" ]]; then
    reconcile_state=$(systemctl show --property=ActiveState --value ci-fleet-reconcile.service) || return 1
    case "$reconcile_state" in
      active|activating|reloading|deactivating) executing=true ;;
      inactive|failed) ;;
      *) return 1 ;;
    esac
  fi
  for unit in "${unit_names[@]}" "${capacity_unit_names[@]}" "${optional_unit_names[@]}"; do
    [[ ! -f "$checkpoint_dir/systemd/$unit" ]] || install -m 0644 "$checkpoint_dir/systemd/$unit" "$staged_units/$unit" || return 1
  done
  stop_capacity_units || return 1
  if [[ "$executing" == true ]]; then
    install -m 0644 "$systemd_dir/ci-fleet-reconcile.service" "$staged_units/current.service" || return 1
    install -m 0700 "$repo_root/scripts/restore-reconcile-unit.sh" "$staged_units/restore-reconcile-unit.sh" || return 1
    [[ ! -f "$state_file" ]] || install -m 0600 "$state_file" "$staged_units/install-state.json" || return 1
    if [[ -L "$manager_current" ]]; then readlink "$manager_current" >"$staged_units/manager-current" || return 1; fi
    restore_unit=ci-fleet-reconcile-restore-${staged_units##*.}
    systemd-run --quiet --no-block --collect --unit="$restore_unit" \
      --property=Before=ci-fleet-reconcile.service --property=Type=oneshot --property=TimeoutStartSec=15min \
      /bin/bash "$staged_units/restore-reconcile-unit.sh" "$staged_units" "$systemd_dir" "$state_file" "$manager_current" "$lock_file" || return 1
    ln -s "$staged_units" "$staged_units/pending" || return 1
    mv -Tf "$staged_units/pending" "$systemd_dir/.ci-fleet-reconcile-unit-restore" || return 1
    # The ordered transient service owns cleanup after the reconcile process exits.
    unset 'staging_paths[-1]'
  fi
  for unit in "${unit_names[@]}" "${capacity_unit_names[@]}" "${optional_unit_names[@]}"; do
    if [[ "$unit" == ci-fleet-reconcile.service && "$executing" == true ]]; then
      continue
    elif [[ -f "$staged_units/$unit" ]]; then
      mv -Tf "$staged_units/$unit" "$systemd_dir/$unit" || return 1
    else
      if [[ "$unit" == *.timer && "$unit" != ci-fleet-capacity.timer && -f "$systemd_dir/$unit" ]]; then
        systemctl disable --no-reload "$unit" >/dev/null || return 1
        systemctl stop "$unit" || return 1
      fi
      rm -f "$systemd_dir/$unit" || return 1
    fi
  done
  # Reload only the complete restored set, with the executing service still present.
  systemctl daemon-reload || return 1
  for timer in "${timer_names[@]}" ci-fleet-capacity.timer "${optional_unit_names[@]}"; do
    [[ "$timer" == *.timer ]] || continue
    enabled=disabled active=inactive
    if grep -Fxq "$timer" "$checkpoint_dir/enabled-timers"; then
      enabled=enabled
    elif [[ $? != 1 ]]; then return 1; fi
    if grep -Fxq "$timer" "$checkpoint_dir/active-timers"; then
      active=active
    elif [[ $? != 1 ]]; then return 1; fi
    if [[ ! -f "$checkpoint_dir/systemd/$timer" ]]; then
      [[ "$enabled" == disabled && "$active" == inactive ]] || failed=1
      observed=$(systemctl show --property=LoadState --value "$timer") || failed=1
      [[ "$observed" == not-found ]] || failed=1
      observed=$(systemctl show --property=ActiveState --value "$timer") || failed=1
      [[ "$observed" == inactive ]] || failed=1
    else
      if [[ "$enabled" == enabled ]]; then
        systemctl enable "$timer" >/dev/null || failed=1
      else
        systemctl disable "$timer" >/dev/null || failed=1
      fi
      if [[ "$active" == active ]]; then
        systemctl start "$timer" || failed=1
      else
        systemctl stop "$timer" || failed=1
      fi
      observed=$(timer_activation_state "$timer") || failed=1
      [[ "$observed" == "$enabled:$active" ]] || failed=1
    fi
  done
  return "$failed"
}

checkpoint_images_reproducible() {
  python3 - "$repo_root/scripts" "$1/engine-capabilities.json" <<'PYTHON'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from desired_state import DesiredStateError, load_engine_capabilities
try:
    supported = "reproducible_managed_images" in load_engine_capabilities(Path(sys.argv[2]))
except DesiredStateError:
    supported = False
raise SystemExit(0 if supported else 1)
PYTHON
}

managed_image_objects_match() {
  local environment=$1 release=${2:-} engine identifier expression
  if portable_managed_images "$environment" "$release"; then
    portable_image_objects_match "$environment" "$release"
    return
  fi
  local -a identifiers=()
  engine=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")
  [[ "$engine" =~ ^[0-9a-f]{40}$ ]] || return 1
  mapfile -t identifiers < <(awk -F= '$1 == "CI_FLEET_CONTROLLER_IMAGE_DIGEST" || $1 == "CI_FLEET_RUNNER_IMAGE_DIGEST" {print $2}' "$environment")
  [[ ${#identifiers[@]} == 2 ]] || return 1
  printf -v expression '{{eq (index .Config.Labels "org.opencontainers.image.revision") "%s"}}' "$engine"
  for identifier in "${identifiers[@]}"; do
    [[ "$identifier" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    [[ $(docker image inspect --format '{{.Id}}' "$identifier" 2>/dev/null) == "$identifier" ]] || return 1
    [[ $(docker image inspect --format "$expression" "$identifier" 2>/dev/null) == true ]] || return 1
  done
}

restore_reviewed_image_tags() {
  local environment=$1 release=${2:-} image identifier mapping
  managed_image_objects_match "$environment" "$release" || return 1
  local -a mappings=()
  local field=IMAGE_DIGEST
  if portable_managed_images "$environment" "$release"; then field=RUNTIME_IMAGE_ID; fi
  mapfile -t mappings < <(managed_image_mappings "$environment" "$field")
  [[ ${#mappings[@]} == 2 ]] || return 1
  for mapping in "${mappings[@]}"; do
    read -r image identifier <<<"$mapping"
    docker image tag "$identifier" "$image" || return 1
  done
}

preflight_checkpoint_images() {
  local release=$1 environment=$2 identifier error reproducible=false rebuilt=false
  local -a identifiers=()
  [[ -f "$release/.ci-fleet-engine-ref" && $(<"$release/.ci-fleet-engine-ref") == "$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$environment")" ]] || {
    note 'ROLLBACK_IMAGE_REINSTALL_REQUIRED reason=checkpoint source does not match its captured engine revision'
    return 1
  }
  if portable_managed_images "$environment" "$release"; then
    portable_image_objects_match "$environment" "$release" || {
      note 'ROLLBACK_IMAGE_REINSTALL_REQUIRED reason=portable checkpoint requires its protected binding and retained runtime objects'
      return 1
    }
    mapfile -t identifiers < <(awk -F= '$1 == "CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID" || $1 == "CI_FLEET_RUNNER_RUNTIME_IMAGE_ID" {print $2}' "$environment")
  else
    checkpoint_images_reproducible "$release" && reproducible=true
    mapfile -t identifiers < <(awk -F= '$1 == "CI_FLEET_CONTROLLER_IMAGE_DIGEST" || $1 == "CI_FLEET_RUNNER_IMAGE_DIGEST" {print $2}' "$environment")
  fi
  [[ ${#identifiers[@]} == 2 ]] || return 1
  identifiers+=("${checkpoint_images[@]:2}")
  for identifier in "${identifiers[@]}"; do
    [[ "$identifier" != absent ]] || continue
    [[ "$identifier" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    if error=$(docker image inspect --format '{{.Id}}' "$identifier" 2>&1); then
      [[ "$error" == "$identifier" ]] || return 1
    else
      [[ "$error" == *"No such image: $identifier"* ]] && docker info >/dev/null 2>&1 || return 1
      if [[ "$reproducible" != true || "$rebuilt" == true ]]; then
        note 'ROLLBACK_IMAGE_REINSTALL_REQUIRED reason=checkpoint image object requires verified offline import or reinstall'
        return 1
      fi
      rebuild_checkpoint_images "$release" "$environment" || return 1
      rebuilt=true
      [[ $(docker image inspect --format '{{.Id}}' "$identifier" 2>/dev/null) == "$identifier" ]] || return 1
    fi
  done
  managed_image_objects_match "$environment" "$release"
}

rebuild_checkpoint_images() {
  local release=$1 environment=$2
  if ! checkpoint_images_reproducible "$release"; then
    note 'ROLLBACK_IMAGE_REINSTALL_REQUIRED reason=legacy images require retained objects or verified offline import'
    return 1
  fi
  build_managed_images "$release" "$environment" || return 1
  managed_image_objects_match "$environment" "$release"
}

retag_checkpoint_image() {
  local identifier=$1 tag=$2 error
  if docker image tag "$identifier" "$tag"; then
    [[ $(docker image inspect --format '{{.Id}}' "$tag" 2>/dev/null) == "$identifier" ]] || return 1
    return 0
  fi
  error=$(docker image inspect --format '{{.Id}}' "$identifier" 2>&1) && return 1
  [[ "$error" == *"No such image: $identifier"* ]] || return 1
  docker info >/dev/null 2>&1 || return 1
  return 2
}

restore_checkpoint() {
  local target restored_state actual count index runtime_target expected_owner=0 failed=0 checkpoint_release='' drain_env=$rendered_env drain_release='' restore_images=false new_format=false checkpoint_format='' current_temporary='' validated_current_target='' validated_manager_target=''
  local restore_controller_tag_after_start=false fresh_path identifier image_environment=$checkpoint_dir/ci-fleet.env
  local -a fresh_checkpoint_images=()
  local format_marker=$checkpoint_dir/format-version image_ids=$checkpoint_dir/image-ids.env
  [[ -n "$checkpoint_dir" && -d "$checkpoint_dir" ]] || return 1
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  if configuration_approval_required; then
    if [[ ! -f "$checkpoint_dir/manager-target" || -L "$checkpoint_dir/manager-target" \
      || $(stat -c %u "$checkpoint_dir/manager-target") != "$expected_owner" \
      || $(stat -c %a "$checkpoint_dir/manager-target") != 600 ]]; then
      note 'ROLLBACK_FAILED reason=checkpoint lacks an approval-capable manager'
      return 1
    fi
    target=$(<"$checkpoint_dir/manager-target")
    if [[ "$target" != "$manager_releases/"* ]] || ! require_configuration_approval_capability "$target/engine-capabilities.json"; then
      note 'ROLLBACK_FAILED reason=checkpoint manager would remove configuration approval enforcement'
      return 1
    fi
    if ! python3 - "$repo_root/scripts" "$checkpoint_dir" "$etc_dir/config-review-baselines.json" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from desired_state import parse_env_lines
from managed_image_identity import installation_metadata, protected_read

checkpoint = Path(sys.argv[2])
try:
    state = installation_metadata(protected_read(checkpoint / "install-state.json", single_private=True), sys.argv[3])
    raw = protected_read(checkpoint / "ci-fleet.env", single_private=True)
    env = parse_env_lines(raw.decode().splitlines(), "checkpoint", allow_unknown=True)
    for key, name in (("controller", "INSTANCE"), ("controller_state", "CONTROLLER_STATE"), ("engine_ref", "ENGINE_REF"),
                      ("config_repository", "CONFIG_REPOSITORY"), ("config_ref", "CONFIG_REF")):
        if state[key] != env["CI_FLEET_" + name]:
            raise SystemExit(1)
except (OSError, ValueError, KeyError):
    raise SystemExit(1)
PY
    then
      note 'ROLLBACK_FAILED reason=checkpoint approval baseline is unverified'
      return 1
    fi
  fi
  if [[ -e "$format_marker" || -L "$format_marker" ]]; then
    if [[ -L "$format_marker" || ! -f "$format_marker" || $(stat -c %u "$format_marker") != "$expected_owner" \
      || $(stat -c %a "$format_marker") != 600 || $(stat -c %s "$format_marker") != 2 ]]; then
      note 'ROLLBACK_FAILED reason=checkpoint format marker is invalid'
      return 1
    fi
    checkpoint_format=$(<"$format_marker")
    if [[ "$checkpoint_format" != 2 && "$checkpoint_format" != 3 ]]; then
      note 'ROLLBACK_FAILED reason=checkpoint format marker is invalid'
      return 1
    fi
    new_format=true
  elif [[ -e "$image_ids" || -L "$image_ids" ]]; then
    note 'ROLLBACK_FAILED reason=checkpoint image mappings are invalid'
    return 1
  elif [[ -f "$checkpoint_dir/ci-fleet.env" ]]; then
    note 'ROLLBACK_LEGACY_IMAGE_STATE_UNVERIFIED'
  fi
  if [[ -e "$checkpoint_dir/fallback-release" || -L "$checkpoint_dir/fallback-release" ]]; then
    note 'ROLLBACK_FAILED reason=checkpoint fallback release is unsupported'
    return 1
  fi
  if [[ "$checkpoint_format" == 3 ]]; then
    if [[ -f "$checkpoint_dir/current-link" && ! -L "$checkpoint_dir/current-link" && ! -e "$checkpoint_dir/current-absent" && ! -L "$checkpoint_dir/current-absent" ]]; then
      validated_current_target=$temporary/validated-current-link
      if ! python3 - "$checkpoint_dir/current-link" "$validated_current_target" "$expected_owner" <<'PY'
import os
import stat
import sys

source, destination = map(os.fsencode, sys.argv[1:3])
metadata = os.lstat(source)
if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != int(sys.argv[3]) or stat.S_IMODE(metadata.st_mode) != 0o600:
    raise SystemExit(1)
with open(source, "rb") as checkpoint:
    target = checkpoint.read(4096)
if not target or len(target) > 4095 or b"\0" in target:
    raise SystemExit(1)
descriptor = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(descriptor, "wb") as output:
    output.write(target)
PY
      then
        note 'ROLLBACK_FAILED reason=checkpoint current state is invalid'
        return 1
      fi
    elif [[ ! -e "$checkpoint_dir/current-link" && ! -L "$checkpoint_dir/current-link" \
      && -f "$checkpoint_dir/current-absent" && ! -L "$checkpoint_dir/current-absent" \
      && $(stat -c %u "$checkpoint_dir/current-absent") == "$expected_owner" \
      && $(stat -c %a "$checkpoint_dir/current-absent") == 600 && $(stat -c %s "$checkpoint_dir/current-absent") == 0 ]]; then
      :
    else
      note 'ROLLBACK_FAILED reason=checkpoint current state is invalid'
      return 1
    fi
  fi
  if [[ -e "$checkpoint_dir/release-target" || -L "$checkpoint_dir/release-target" ]]; then
    if [[ -L "$checkpoint_dir/release-target" || ! -f "$checkpoint_dir/release-target" \
      || $(stat -c %u "$checkpoint_dir/release-target") != "$expected_owner" || $(stat -c %a "$checkpoint_dir/release-target") != 600 \
      || $(stat -c %s "$checkpoint_dir/release-target") -lt 2 || $(stat -c %s "$checkpoint_dir/release-target") -gt 4096 \
      || $(wc -l <"$checkpoint_dir/release-target") != 1 ]]; then
      note 'ROLLBACK_FAILED reason=checkpoint release target is invalid'
      return 1
    fi
    checkpoint_release=$(<"$checkpoint_dir/release-target")
    if [[ ! -f "$checkpoint_release/.ci-fleet-engine-ref" ]]; then
      note 'ROLLBACK_FAILED reason=checkpoint release target is invalid'
      return 1
    fi
    target=$(<"$checkpoint_release/.ci-fleet-engine-ref")
    if [[ ! "$target" =~ ^[0-9a-f]{40}$ ]] || ! runtime_release_complete "$checkpoint_release" "$target" ||
      ! release_tree_permissions_trusted "$checkpoint_release"; then
      note 'ROLLBACK_FAILED reason=checkpoint release target is invalid'
      return 1
    fi
    runtime_target=$(canonical_release_target "$checkpoint_release" "$releases_dir" || true)
    if [[ -z "$runtime_target" ]]; then
      if [[ ( $(dirname "$checkpoint_release") != "$manager_releases" && "$checkpoint_release" != "$install_root" ) || -L "$checkpoint_release" ]]; then
        note 'ROLLBACK_FAILED reason=checkpoint release target is invalid'
        return 1
      fi
      runtime_target=$releases_dir/$target
      if ! install_release "$target" "$runtime_target" 0 0; then
        note 'ROLLBACK_FAILED reason=checkpoint release target normalization failed'
        return 1
      fi
    fi
    checkpoint_release=$runtime_target
  fi

  if [[ -e "$checkpoint_dir/manager-target" || -L "$checkpoint_dir/manager-target" ]]; then
    if [[ -L "$checkpoint_dir/manager-target" || ! -f "$checkpoint_dir/manager-target" \
      || $(stat -c %u "$checkpoint_dir/manager-target") != "$expected_owner" || $(stat -c %a "$checkpoint_dir/manager-target") != 600 \
      || $(stat -c %s "$checkpoint_dir/manager-target") -gt 4096 ]]; then
      note 'ROLLBACK_FAILED reason=checkpoint manager target is invalid'
      return 1
    fi
    target=$(<"$checkpoint_dir/manager-target")
    if [[ "$target" != "$manager_releases/"* || ! -f "$target/.ci-fleet-engine-ref" ]]; then
      note 'ROLLBACK_FAILED reason=checkpoint manager target is invalid'
      return 1
    fi
    restored_state=$(<"$target/.ci-fleet-engine-ref")
    if [[ ! "$restored_state" =~ ^[0-9a-f]{40}$ ]] || ! manager_release_complete "$target" "$restored_state" ||
      ! release_tree_permissions_trusted "$target"; then
      note 'ROLLBACK_FAILED reason=checkpoint manager target is invalid'
      return 1
    fi
    validated_manager_target=$manager_releases/$restored_state
    if [[ "$target" != "$validated_manager_target" ]]; then
      if ! install_manager "$restored_state" "$target" "$validated_manager_target" 0 0 false; then
        note 'ROLLBACK_FAILED reason=checkpoint manager target normalization failed'
        return 1
      fi
    fi
  fi
  if [[ -n "$validated_current_target" ]]; then
    if IFS= read -r -d '' restored_state <"$validated_current_target"; then
      note 'ROLLBACK_FAILED reason=checkpoint current target is invalid'
      return 1
    fi
    source=$(raw_link_target_path "$restored_state" "$current_link") || {
      note 'ROLLBACK_FAILED reason=checkpoint current target is invalid'
      return 1
    }
    if [[ ! -e "$source" && ! -L "$source" && -n "$checkpoint_release" ]]; then
      if ! printf '%s' "$checkpoint_release" >"$validated_current_target" \
        || [[ ! -f "$validated_current_target" || -L "$validated_current_target" \
          || $(stat -c %u "$validated_current_target") != "$expected_owner" \
          || $(stat -c %a "$validated_current_target") != 600 \
          || $(stat -c %s "$validated_current_target") != "${#checkpoint_release}" \
          || $(<"$validated_current_target") != "$checkpoint_release" ]]; then
        note 'ROLLBACK_FAILED reason=checkpoint current target normalization failed'
        return 1
      fi
    else
      if [[ "$restored_state" == *$'\n'* ]]; then
        note 'ROLLBACK_FAILED reason=checkpoint current target is invalid'
        return 1
      fi
      restored_state=$(resolve_link_target "$restored_state" "$current_link") || {
        note 'ROLLBACK_FAILED reason=checkpoint current target is invalid'
        return 1
      }
      target=$(canonical_release_target "$restored_state" "$releases_dir") || {
        note 'ROLLBACK_FAILED reason=checkpoint current target is invalid'
        return 1
      }
      restored_state=${target##*/}
      if ! runtime_release_complete "$target" "$restored_state" || ! release_tree_permissions_trusted "$target"; then
        note 'ROLLBACK_FAILED reason=checkpoint current target is invalid'
        return 1
      fi
      printf '%s' "$target" >"$validated_current_target" || {
        note 'ROLLBACK_FAILED reason=checkpoint current target normalization failed'
        return 1
      }
      [[ $(<"$validated_current_target") == "$target" ]] || {
        note 'ROLLBACK_FAILED reason=checkpoint current target normalization failed'
        return 1
      }
    fi
  fi
  if $new_format && [[ -f "$checkpoint_dir/ci-fleet.env" ]]; then
    if [[ ! -f "$image_ids" || -L "$image_ids" || $(stat -c %u "$image_ids") != "$expected_owner" || $(stat -c %a "$image_ids") != 600 ]] \
      || ! load_checkpoint_images "$checkpoint_dir/ci-fleet.env" "$image_ids"; then
      note 'ROLLBACK_FAILED reason=checkpoint image mappings are invalid'
      return 1
    fi
    if [[ -e "$checkpoint_dir/image-env" || -L "$checkpoint_dir/image-env" ]]; then
      image_environment=$checkpoint_dir/image-env
      [[ -f "$image_environment" && ! -L "$image_environment" && $(stat -c %u "$image_environment") == "$expected_owner" && $(stat -c %a "$image_environment") == 600 ]] || return 1
      python3 - "$repo_root/scripts" "$checkpoint_dir/ci-fleet.env" "$image_environment" <<'PYTHON' || return 1
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from desired_state import parse_env
original, captured = (parse_env(Path(path), allow_unknown=True) for path in sys.argv[2:])
allowed = {"CI_FLEET_ENGINE_REF", "CI_FLEET_CONTROLLER_IMAGE_DIGEST", "CI_FLEET_RUNNER_IMAGE_DIGEST"}
if any(captured.get(key) != value for key, value in original.items()) or set(captured) - set(original) - allowed:
    raise SystemExit(1)
PYTHON
    fi
    preflight_checkpoint_images "$checkpoint_release" "$image_environment" || return 1
    restore_images=true
  elif $new_format && [[ -e "$image_ids" || -L "$image_ids" ]]; then
    note 'ROLLBACK_FAILED reason=checkpoint image mappings are invalid'
    return 1
  elif ! $new_format && [[ -f "$checkpoint_dir/ci-fleet.env" ]]; then
    if [[ ! -f "$checkpoint_release/.ci-fleet-engine-ref" \
      || $(<"$checkpoint_release/.ci-fleet-engine-ref") != "$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$checkpoint_dir/ci-fleet.env")" ]] \
      || ! managed_images_match "$checkpoint_dir/ci-fleet.env" "$checkpoint_release"; then
      note 'ROLLBACK_IMAGE_REINSTALL_REQUIRED reason=legacy checkpoint requires matching reviewed image tags'
      return 1
    fi
  fi
  if [[ -e "$checkpoint_dir/fresh-image-env" || -L "$checkpoint_dir/fresh-image-env" || -e "$checkpoint_dir/fresh-image-ids" || -L "$checkpoint_dir/fresh-image-ids" ]]; then
    [[ ! -e "$checkpoint_dir/ci-fleet.env" && ! -L "$checkpoint_dir/ci-fleet.env" ]] || return 1
    for fresh_path in "$checkpoint_dir/fresh-image-env" "$checkpoint_dir/fresh-image-ids"; do
      [[ -f "$fresh_path" && ! -L "$fresh_path" && $(stat -c %u "$fresh_path") == "$expected_owner" && $(stat -c %a "$fresh_path") == 600 ]] || return 1
    done
    load_checkpoint_images "$checkpoint_dir/fresh-image-env" "$checkpoint_dir/fresh-image-ids" || return 1
    [[ ${#checkpoint_images[@]} == 4 ]] || return 1
    fresh_checkpoint_images=("${checkpoint_images[@]}")
    for identifier in "${fresh_checkpoint_images[@]:2}"; do
      [[ "$identifier" != absent ]] || continue
      if [[ $(docker image inspect --format '{{.Id}}' "$identifier" 2>/dev/null) != "$identifier" ]]; then
        note 'ROLLBACK_IMAGE_REINSTALL_REQUIRED reason=fresh checkpoint image object requires verified offline import'
        return 1
      fi
    done
  fi
  drain_release=$(current_runtime_release)
  [[ -n "$drain_release" ]] || drain_release=$checkpoint_release
  if [[ -f "$rendered_env" ]]; then
    load_installed_controller_identity "$temporary/no-install-state" "$rendered_env"
  elif [[ -f "$checkpoint_dir/install-state.json" || -f "$checkpoint_dir/ci-fleet.env" ]]; then
    load_installed_controller_identity "$checkpoint_dir/install-state.json" "$checkpoint_dir/ci-fleet.env"
    drain_env=$checkpoint_dir/ci-fleet.env
  fi
  if ! try_drain_current true "$drain_env" "$drain_release"; then
    note "ROLLBACK_FAILED reason=$drain_error"
    return 1
  fi
  if ! remove_inactive_managed_runners; then
    note 'ROLLBACK_FAILED reason=could not remove inactive managed runners'
    return 1
  fi
  if [[ ! -f "$checkpoint_dir/ci-fleet.env" && ! -f "$checkpoint_dir/install-state.json" && -f "$drain_env" && -n "$drain_release" ]]; then
    compose "$drain_release" "$drain_env" down --remove-orphans || {
      note 'ROLLBACK_FAILED reason=could not remove the fresh candidate Compose project'
      return 1
    }
  fi
  if [[ -f "$checkpoint_dir/install-state.json" || -f "$checkpoint_dir/ci-fleet.env" ]]; then
    load_installed_controller_identity "$checkpoint_dir/install-state.json" "$checkpoint_dir/ci-fleet.env"
  fi
  trap - ERR
  set +e
  rm -f "$systemd_dir/.ci-fleet-reconcile-unit-restore" || failed=1
  if [[ -f "$checkpoint_dir/ci-fleet.env" ]]; then
    install -m 0600 "$checkpoint_dir/ci-fleet.env" "$rendered_env" || failed=1
  else
    rm -f "$rendered_env" || failed=1
  fi
  if [[ -f "$checkpoint_dir/install-state.json" ]]; then
    install -m 0600 "$checkpoint_dir/install-state.json" "$state_file" || failed=1
  else
    rm -f "$state_file" || failed=1
  fi
  release_dir=$checkpoint_release
  if [[ "$checkpoint_format" == 3 && -n "$validated_current_target" ]]; then
    current_temporary=$install_root/.current.rollback.$$
    staging_paths+=("$current_temporary")
    python3 - "$validated_current_target" "$current_temporary" <<'PY' && mv -Tf "$current_temporary" "$current_link" || failed=1
import os
import sys

source, destination = map(os.fsencode, sys.argv[1:])
with open(source, "rb") as checkpoint:
    target = checkpoint.read()
os.symlink(target, destination)
PY
  elif [[ "$checkpoint_format" == 3 ]]; then
    rm -f "$current_link" || failed=1
  elif [[ -n "$checkpoint_release" ]]; then
    ln -sfn "$checkpoint_release" "$temporary/rollback-current" && mv -Tf "$temporary/rollback-current" "$current_link" || failed=1
  elif [[ "$checkpoint_format" == 2 ]]; then
    rm -f "$current_link" || failed=1
  else
    if [[ ! -L "$current_link" || -e "$current_link" ]]; then rm -f "$current_link" || failed=1; fi
  fi
  if [[ -n "$validated_manager_target" ]]; then
    ln -sfn "$validated_manager_target" "$temporary/rollback-manager" && mv -Tf "$temporary/rollback-manager" "$manager_current" || failed=1
  else
    rm -f "$manager_current" || failed=1
  fi
  if $restore_images; then
    for index in 0 1; do
      if [[ "$index" == 1 && ${#checkpoint_images[@]} == 5 ]]; then
        retag_checkpoint_image "${checkpoint_images[4]}" "${checkpoint_images[index]}" || failed=1
        restore_controller_tag_after_start=true
      elif [[ ${checkpoint_images[index + 2]} == absent ]]; then
        # Keep preflight's verified image tag available through controller restoration.
        :
      else
        retag_checkpoint_image "${checkpoint_images[index + 2]}" "${checkpoint_images[index]}" || failed=1
      fi
    done
  fi
  for index in 0 1; do
    [[ ${#fresh_checkpoint_images[@]} == 4 ]] || break
    if [[ ${fresh_checkpoint_images[index + 2]} == absent ]]; then
      if docker image inspect --format '{{.Id}}' "${fresh_checkpoint_images[index]}" >/dev/null 2>&1; then
        docker image rm --force "${fresh_checkpoint_images[index]}" >/dev/null || failed=1
      else
        docker info >/dev/null 2>&1 || failed=1
      fi
      if docker image inspect --format '{{.Id}}' "${fresh_checkpoint_images[index]}" >/dev/null 2>&1; then failed=1; else docker info >/dev/null 2>&1 || failed=1; fi
    else
      retag_checkpoint_image "${fresh_checkpoint_images[index + 2]}" "${fresh_checkpoint_images[index]}" || failed=1
    fi
  done
  restore_systemd_snapshot || failed=1
  if [[ -n "$release_dir" && -f "$rendered_env" ]]; then
    restored_state=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_STATE" {print $2}' "$rendered_env") || failed=1
    [[ "$restored_state" == active || "$restored_state" == drained || "$restored_state" == disabled ]] || failed=1
    if ((failed == 0)) && grep -Eq '^CI_FLEET_(CONTROLLER|RUNNER)_IMAGE_DIGEST=sha256:[0-9a-f]{64}$' "$image_environment"; then
      if $new_format; then restore_reviewed_image_tags "$image_environment" "$checkpoint_release" || failed=1; fi
      if ((failed == 0)); then managed_images_match "$image_environment" "$checkpoint_release" || failed=1; fi
    else
      note 'ROLLBACK_IMAGE_DIGEST_UNAVAILABLE legacy_checkpoint=true'
      failed=1
    fi
    if [[ "$restored_state" == active && "$failed" == 0 ]]; then
      if ! count=$(managed_runner_count) || [[ "$count" != 0 ]]; then
        failed=1
      else
        prepare_disk_admission_export "$release_dir" || failed=1
        observer_action prepare-storage "$rendered_env" "$release_dir" || note 'OBSERVER_PREPARATION_PENDING'
        if ((failed == 0)); then compose "$release_dir" "$rendered_env" up -d --no-build --pull never --remove-orphans controller || failed=1; fi
        if ((failed == 0)); then run_health_check "$release_dir" "$rendered_env" true || failed=1; fi
      fi
    fi
  fi
  if $restore_controller_tag_after_start && ((failed == 0)); then
    if [[ ${checkpoint_images[3]} == absent ]]; then
      docker image rm --force "${checkpoint_images[1]}" >/dev/null || failed=1
      if docker image inspect --format '{{.Id}}' "${checkpoint_images[1]}" >/dev/null 2>&1; then
        failed=1
      else
        docker info >/dev/null 2>&1 || failed=1
      fi
    else
      docker image tag "${checkpoint_images[3]}" "${checkpoint_images[1]}" || failed=1
      actual=$(docker image inspect --format '{{.Id}}' "${checkpoint_images[1]}" 2>/dev/null) || failed=1
      [[ "$actual" == "${checkpoint_images[3]}" ]] || failed=1
    fi
  fi
  set -e
  trap on_error ERR
  if ((failed != 0)); then
    note "ROLLBACK_FAILED checkpoint=$checkpoint_dir"
    return 1
  fi
  if [[ ${restored_state:-} != active ]]; then
    observer_action prepare-storage "$rendered_env" "$release_dir" || note 'OBSERVER_PREPARATION_PENDING'
  fi
  sync_observer "$rendered_env" "$release_dir"
  note "ROLLBACK_RESTORED checkpoint=$checkpoint_dir"
}

load_policy_action_context() {
  local path expected_owner=0
  [[ ${CI_FLEET_INSTALLER_LOCK_FD:-} == 9 ]] || die 'policy actions require the inherited installer lock'
  [[ "$policy_action" =~ ^(drain|rollback-drain|resume|restore|health)$ ]] || die 'unknown policy adapter action'
  [[ "$testing" != 1 ]] || expected_owner=$(id -u)
  release_dir=${CI_FLEET_POLICY_RELEASE:-}
  candidate_metadata=${CI_FLEET_POLICY_METADATA:-}
  checkpoint_dir=${CI_FLEET_POLICY_CHECKPOINT:-}
  candidate_env=${CI_FLEET_POLICY_ENV:-}
  config_identity=${CI_FLEET_POLICY_CONFIG_IDENTITY:-}
  engine_ref=${CI_FLEET_POLICY_ENGINE_REF:-}
  status_reporting_required=${CI_FLEET_POLICY_STATUS_REQUIRED:-0}
  status_reporting_configured=${CI_FLEET_POLICY_STATUS_CONFIGURED:-0}
  build_before_drain=${CI_FLEET_POLICY_PREBUILT:-false}
  for path in "$candidate_env" "$candidate_metadata"; do
    [[ "$path" == /* && -f "$path" && ! -L "$path" && $(stat -c %u "$path") == "$expected_owner" ]] || die 'policy action context is invalid'
  done
  [[ "$checkpoint_dir" == /* && -d "$checkpoint_dir" && ! -L "$checkpoint_dir" && $(stat -c %u "$checkpoint_dir") == "$expected_owner" && $(stat -c %a "$checkpoint_dir") == 700 ]] || die 'policy action checkpoint is invalid'
  [[ "$engine_ref" =~ ^[0-9a-f]{40}$ ]] || die 'policy action engine ref is invalid'
  runtime_release_complete "$release_dir" "$engine_ref" "$status_reporting_required" "$status_reporting_configured" || die 'policy action release is invalid'
  controller_id=$(awk -F= '$1 == "CI_FLEET_INSTANCE" {count++; value=substr($0, index($0, "=") + 1)} END {if (count != 1) exit 1; print value}' "$candidate_env") || die 'policy action controller identity is invalid'
  target_state=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_STATE" {count++; value=substr($0, index($0, "=") + 1)} END {if (count != 1) exit 1; print value}' "$candidate_env") || die 'policy action controller state is invalid'
  [[ "$controller_id" =~ ^[a-z0-9][a-z0-9-]{0,62}$ && "$target_state" =~ ^(active|drained|disabled)$ ]] || die 'policy action candidate is invalid'
}

perform_policy_action() {
  local health_release
  load_policy_action_context
  case "$policy_action" in
    drain)
      if [[ -f "$state_file" || -f "$rendered_env" ]]; then load_installed_controller_identity; fi
      drain_current false "$rendered_env" "$release_dir"
      ;;
    rollback-drain)
      if [[ -f "$state_file" || -f "$rendered_env" ]]; then load_installed_controller_identity; fi
      drain_current true "$rendered_env" "$release_dir"
      ;;
    resume)
      if configuration_approval_required; then
        local -a approval_context
        mapfile -t approval_context < <(python3 - "$candidate_metadata" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
for field in ("config_repository", "config_ref", "config_tree"):
    print(value[field])
recovery = value.get("configuration_recovery_required", False)
if type(recovery) is not bool:
    raise ValueError("invalid configuration recovery context")
print("true" if recovery else "false")
PY
        )
        [[ ${#approval_context[@]} == 4 && ${approval_context[0]} == "$config_identity" ]] || die 'policy action approval context is invalid'
        config_ref=${approval_context[1]}
        config_tree=${approval_context[2]}
        restore_lkg=${approval_context[3]}
        verify_configuration_approval
        require_configuration_approval_capability "$release_dir/engine-capabilities.json" || die 'policy action engine would remove configuration approval enforcement'
      fi
      run_candidate_preflight
      if [[ "$build_before_drain" != true ]]; then build_candidate; fi
      mode=${CI_FLEET_POLICY_MODE:-upgrade}
      activate_candidate false
      ;;
    restore)
      restore_checkpoint || die 'checkpoint restoration failed'
      ;;
    health)
      health_release=$(current_runtime_release)
      [[ -n "$health_release" ]] || health_release=$release_dir
      run_health_check "$health_release" "$candidate_env" true || die 'policy action health check failed'
      ;;
  esac
}

rollback_and_exit() {
  local status=$1 restored=false
  trap - ERR
  trap '' TERM
  if $transaction_active; then
    if restore_checkpoint; then restored=true; fi
    transaction_active=false
    if transaction_result_enabled; then
      if [[ "$restored" == true ]]; then
        write_transaction_result rollback_verified
        status=20
      else
        write_transaction_result rollback_unverified
        status=21
      fi
    fi
  fi
  trap - ERR
  exit "$status"
}
on_error() {
  local status=$?
  rollback_and_exit "$status"
}
on_term() { rollback_and_exit 143; }
on_policy_term() {
  policy_wait_interrupted=true
  policy_term_pending=true
  [[ -z ${policy_pid:-} ]] || kill -TERM "$policy_pid" 2>/dev/null || true
}
trap on_error ERR
trap on_term TERM

mandatory_timers_active() {
  local timer unit retained
  retained=${1:-$(current_runtime_release)}
  [[ -n "$retained" ]] || return 1
  for unit in "${unit_names[@]}"; do
    [[ -f "$systemd_dir/$unit" ]] && cmp -s "$retained/host/systemd/$unit" "$systemd_dir/$unit" || return 1
  done
  for timer in "${timer_names[@]}"; do
    systemctl is-enabled --quiet "$timer" && systemctl is-active --quiet "$timer" || return 1
  done
  if [[ -x "$retained/scripts/capacity-sample.sh" ]]; then
    for unit in "${capacity_unit_names[@]}"; do
      [[ -f "$systemd_dir/$unit" ]] && cmp -s "$retained/host/systemd/$unit" "$systemd_dir/$unit" || return 1
    done
    systemctl is-enabled --quiet ci-fleet-capacity.timer && systemctl is-active --quiet ci-fleet-capacity.timer || return 1
  else
    for unit in "${capacity_unit_names[@]}"; do [[ ! -e "$systemd_dir/$unit" ]] || return 1; done
  fi
}

stage_manager_only() {
  local installed_engine
  [[ "$mode" == upgrade && -f "$state_file" && -f "$rendered_env" ]] \
    || die 'managed_images may be omitted only for an existing managed engine upgrade'
  ! grep -Eq '^CI_FLEET_(CONTROLLER|RUNNER)_IMAGE_DIGEST=sha256:[0-9a-f]{64}$' "$rendered_env" \
    || die 'managed_images cannot be removed after image enforcement'
  installed_engine=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$rendered_env")
  [[ "$installed_engine" =~ ^[0-9a-f]{40}$ ]] \
    || die 'manager-only staging requires a valid installed engine revision'
  staged_runtime_matches || die 'manager-only staging requires a healthy installed runtime'
  transaction_started=true
  install_release
  install_manager "$engine_ref" "$release_dir"
  install_systemd_units "$(current_runtime_release)"
  systemctl enable --now "${timer_names[@]}" >/dev/null
  [[ ! -f "$systemd_dir/ci-fleet-capacity.timer" ]] || systemctl enable --now ci-fleet-capacity.timer >/dev/null
  staged_runtime_matches || die 'manager-only staging changed the installed runtime'
  mandatory_timers_active || die 'manager-only staging has inactive mandatory maintenance timers'
  note "MANAGER_STAGED engine_ref=$engine_ref runtime_ref=$installed_engine"
}

staged_runtime_matches() {
  local installed_ref installed_state installed_release
  local candidate_env=$rendered_env engine_ref controller_id=$controller_id controller_container=$controller_container
  load_installed_controller_identity
  installed_ref=$(awk -F= '$1 == "CI_FLEET_ENGINE_REF" {print $2}' "$rendered_env")
  installed_state=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_STATE" {print $2}' "$rendered_env")
  [[ "$installed_ref" =~ ^[0-9a-f]{40}$ && "$installed_state" =~ ^(active|drained|disabled)$ ]] || return 1
  installed_release=$releases_dir/$installed_ref
  [[ $(canonical_release_target_from_raw_pointer "$current_link" "$releases_dir" || true) == "$installed_release" ]] || return 1
  runtime_release_complete "$installed_release" "$installed_ref" || return 1
  release_tree_permissions_trusted "$installed_release" || return 1
  engine_ref=$installed_ref
  runtime_matches "$installed_state"
}

perform_check() {
  local count
  reject_isolated_host
  display_last_health
  if ! managed_image_ids_configured; then
    if $retained_installed_ref; then
      [[ -n $(manager_release_from_raw_pointer || true) ]] || die 'retained installation has no trusted manager'
    else
      [[ $(manager_release_from_raw_pointer || true) == "$manager_releases/$engine_ref" ]] \
        || die 'manager-only staging is incomplete'
    fi
    staged_runtime_matches || die 'manager-only staging changed the installed runtime'
    mandatory_timers_active || die 'manager-only staging has inactive mandatory maintenance timers'
    if $retained_installed_ref; then
      note "CHECK_RETAINED config_ref=$config_ref runtime_ref=$engine_ref"
    else
      note "CHECK_STAGED manager_ref=$engine_ref runtime_unchanged=true"
    fi
    return
  fi
  drift_count
  count=$DRIFT_COUNT
  if ! observer_action check "$candidate_env" "$release_dir"; then
    note 'DRIFT worker_observer'
    count=$((count + 1))
  fi
  if ((count > 0)); then
    note "CHECK_FAILED drift=$count"
    exit 3
  fi
  note "CHECK_OK controller=$controller_id config_ref=$config_ref engine_ref=$engine_ref state=$target_state"
}

reject_isolated_host() {
  local inventory_kind inventory_status inventory unit
  # Isolated application hosts must not run controller checks or mutations.
  if compgen -G "$root_prefix/etc/systemd/system/ci-fleet-tester*" >/dev/null || [[ -e "$root_prefix/opt/ci-fleet-tester" || -L "$root_prefix/opt/ci-fleet-tester" || -e "$root_prefix/var/lib/ci-fleet-tester" || -L "$root_prefix/var/lib/ci-fleet-tester" || -e "$root_prefix/etc/ci-fleet-tester" || -L "$root_prefix/etc/ci-fleet-tester" ||
       -e "$root_prefix/opt/ci-fleet-tester/current" || -L "$root_prefix/opt/ci-fleet-tester/current" ||
       -e "$root_prefix/opt/ci-fleet-tester/tester-runtime" || -L "$root_prefix/opt/ci-fleet-tester/tester-runtime" ]]; then
    die 'tester host state is present; controller and tester roles are separate hosts'
  fi
  if compgen -G "$root_prefix/etc/systemd/system/ci-fleet-deployer*" >/dev/null || [[ -e "$root_prefix/opt/ci-fleet-deployer" || -L "$root_prefix/opt/ci-fleet-deployer" || -e "$root_prefix/var/lib/ci-fleet-deployer" || -L "$root_prefix/var/lib/ci-fleet-deployer" || -e "$root_prefix/var/lib/ci-fleet-deployer-container-credentials" || -L "$root_prefix/var/lib/ci-fleet-deployer-container-credentials" || -e "$root_prefix/etc/ci-fleet-deployer" || -L "$root_prefix/etc/ci-fleet-deployer" ]]; then
    die 'deployer host state is present; controller and deployer roles are separate hosts'
  fi
  for inventory_kind in list-unit-files list-units; do
    inventory_status=0
    inventory=$(SYSTEMD_COLORS=0 systemctl "$inventory_kind" --all --full --plain --no-legend --no-pager 2>&1) || inventory_status=$?
    # list-unit-files returns status 1 for an empty inventory without diagnostics.
    if ((inventory_status != 0)); then
      [[ $inventory_kind == list-unit-files && $inventory_status == 1 && -z $inventory ]] || die 'isolated-role systemd unit inventory could not be inspected'
    fi
    while read -r unit _; do
      case $unit in
        ci-fleet-tester*) die 'tester host state is present' ;;
        ci-fleet-deployer*) die 'deployer host state is present' ;;
      esac
    done <<<"$inventory"
  done
}

perform_converge() {
  local count existing_status installed_engine candidate_runner_image candidate_controller_image current_target current_ref manager_target manager_ref manager_source policy_status policy_env policy_metadata pending_checkpoint pending_checkpoint_status policy_pid='' policy_wait_interrupted policy_term_pending=false
  local desired_controller_id=$controller_id build_before_drain=false
  reject_isolated_host
  if [[ "$mode" == upgrade && ! -f "$state_file" ]]; then
    die '--upgrade requires an existing managed installation; use --install or --adopt'
  fi
  if ! docker_network_policy_matches && ! docker_daemon_config_trusted; then
    die 'failed to stage Docker network policy'
  fi
  existing_status=$(controller_status) || die 'could not verify controller status'
  if [[ "$mode" == adopt && ! -f "$rendered_env" && ! -f "$state_file" && -z "$existing_status" ]]; then
    die '--adopt requires an existing controller or configuration; use --install for a fresh host'
  fi
  if [[ "$mode" == install && -f "$rendered_env" && ! -f "$state_file" ]]; then
    die 'an unmanaged controller configuration exists; use --adopt'
  fi
  if configuration_approval_required && [[ -L "$manager_current" ]]; then
    require_configuration_approval_capability "$manager_current/engine-capabilities.json" \
      || die 'enable approval only after the installed manager supports it'
  fi
  # Preparation can repair shared runtime, manager, or recovery state before drain.
  transaction_started=true
  if [[ -L "$current_link" ]]; then
    current_target=$(canonical_release_target_from_raw_pointer "$current_link" "$releases_dir" || true)
    if [[ -n "$current_target" ]]; then
      current_ref=${current_target##*/}
      if ! runtime_release_complete "$current_target" "$current_ref"; then
        [[ "$mode" == install ]] || die 'current release is incomplete; operator recovery or reinstall required'
        install_release "$current_ref" "$current_target" 0 0
      elif ! release_tree_permissions_trusted "$current_target"; then
        install_release "$current_ref" "$current_target" 0 0
      fi
    elif raw_pointer_target_exists "$current_link"; then
      die 'current pointer is invalid'
    fi
  fi
  if [[ -L "$manager_current" ]]; then
    manager_target=$(canonical_release_target_from_raw_pointer "$manager_current" "$manager_releases" || true)
    [[ -n "$manager_target" ]] || die 'manager current pointer is invalid'
    manager_ref=${manager_target##*/}
    if [[ "$mode" == upgrade ]] && release_tree_permissions_trusted "$manager_target"; then
      CI_FLEET_INSTALLER_LOCK_FD=9 "$repo_root/scripts/repair-manager-bytecode-drift.py" --lock-file "$lock_file" "$manager_current" \
        || die 'manager current pointer is invalid'
    elif ! manager_release_complete "$manager_target" "$manager_ref"; then
      [[ "$mode" == install ]] || die 'manager current pointer is incomplete; operator recovery or reinstall required'
      manager_source=$releases_dir/$manager_ref
      install_release "$manager_ref" "$manager_source" 0 0
      install_manager "$manager_ref" "$manager_source" "$manager_target" 0 0 false
    elif ! release_tree_permissions_trusted "$manager_target"; then
      manager_source=$releases_dir/$manager_ref
      install_release "$manager_ref" "$manager_source" 0 0
      install_manager "$manager_ref" "$manager_source" "$manager_target" 0 0 false
    fi
    if ! manager_release_complete "$manager_target" "$manager_ref" || ! release_tree_permissions_trusted "$manager_target"; then
      die 'manager current pointer is invalid'
    fi
  elif [[ -e "$manager_current" ]]; then
    die 'manager current pointer is invalid'
  fi
  if ! managed_image_ids_configured; then
    stage_manager_only
    return
  fi
  if [[ -f "$rendered_env" ]] && ! observer_enabled "$candidate_env" \
      && ! grep -Fxq "CI_FLEET_ENGINE_REF=$engine_ref" "$rendered_env"; then
    observer_action check "$candidate_env" "$release_dir" || die 'apply observer disablement before changing the engine'
  fi
  if [[ -d "${network_policy_checkpoint:-}" ]] && network_policy_cleanup_pending && docker_network_policy_matches cleanup; then
    # Retire completed transactions before counting drift so other changes still reach activation.
    policy_env=$(mktemp "$state_root/.policy-candidate-env.XXXXXX")
    staging_paths+=("$policy_env")
    install -m 0600 "$candidate_env" "$policy_env"
    CI_FLEET_DOCKER_DAEMON_CONFIG=$docker_daemon_config CI_FLEET_INSTALLER_LOCK=$lock_file \
      "$repo_root/scripts/apply-docker-network-policy.sh" --cleanup-only --env "$policy_env" \
        --checkpoint "$network_policy_checkpoint" || die 'failed to clean up completed network-policy transaction'
  fi
  drift_count
  count=$DRIFT_COUNT
  if ((count == 0)); then
    observer_action prepare "$candidate_env" "$release_dir" || die 'worker observer preparation failed'
    sync_observer "$candidate_env" "$release_dir"
    note "NO_CHANGE controller=$controller_id config_ref=$config_ref engine_ref=$engine_ref state=$target_state"
    return
  fi
  capture_current_pointer
  # Canonical release installation would invalidate a historical in-place tree.
  current_target=$(current_runtime_release)
  if [[ "$current_target" == "$install_root" ]]; then
    current_ref=$(<"$current_target/.ci-fleet-engine-ref")
    install_release "$current_ref" "$releases_dir/$current_ref" 0 0
  fi
  install_release
  observer_action prepare "$candidate_env" "$release_dir" || die 'worker observer preparation failed'
  if ! portable_managed_images "$candidate_env" "$release_dir"; then
    compose "$release_dir" "$candidate_env" config --quiet
  fi
  candidate_runner_image=$(awk -F= '$1 == "CI_FLEET_RUNNER_IMAGE" {count++; value=substr($0, index($0, "=") + 1)} END {if (count != 1) exit 1; print value}' "$candidate_env") || die 'rendered candidate runner image is invalid'
  candidate_controller_image=$(awk -F= '$1 == "CI_FLEET_CONTROLLER_IMAGE" {count++; value=substr($0, index($0, "=") + 1)} END {if (count != 1) exit 1; print value}' "$candidate_env") || die 'rendered candidate controller image is invalid'
  [[ -n "$candidate_runner_image" && -n "$candidate_controller_image" ]] || die 'rendered candidate image name is missing'
  pending_checkpoint_status=0
  pending_checkpoint=$(pending_policy_checkpoint) || pending_checkpoint_status=$?
  case "$pending_checkpoint_status" in
    0)
      repair_pending_checkpoint_authority "$pending_checkpoint" || die 'pending network-policy controller checkpoint is invalid'
      checkpoint_dir=$pending_checkpoint
      ;;
    1) make_checkpoint "$release_dir" ;;
    *) die 'pending network-policy controller checkpoint is invalid' ;;
  esac
  build_candidate
  build_before_drain=true
  require_commands
  transaction_active=true
  if [[ "$DOCKER_NETWORK_POLICY_DRIFT" == true ]]; then
    policy_env=$(mktemp "$state_root/.policy-candidate-env.XXXXXX")
    policy_metadata=$(mktemp "$state_root/.policy-candidate-metadata.XXXXXX")
    staging_paths+=("$policy_env" "$policy_metadata")
    install -m 0600 "$candidate_env" "$policy_env"
    install -m 0600 "$candidate_metadata" "$policy_metadata"
    export CI_FLEET_DOCKER_DAEMON_CONFIG=$docker_daemon_config
    export CI_FLEET_DOCKER_NETWORK_POLICY_ADAPTER=$release_dir/scripts/docker-network-policy-adapter.sh
    export CI_FLEET_INSTALLER_LOCK=$lock_file
    export CI_FLEET_POLICY_INSTALLER=$release_dir/scripts/install-worker-controller.sh
    export CI_FLEET_POLICY_RELEASE=$release_dir
    export CI_FLEET_POLICY_ENV=$policy_env
    export CI_FLEET_POLICY_METADATA=$policy_metadata
    export CI_FLEET_POLICY_CHECKPOINT=$checkpoint_dir
    export CI_FLEET_POLICY_CONFIG_IDENTITY=$config_identity
    export CI_FLEET_POLICY_ENGINE_REF=$engine_ref
    export CI_FLEET_POLICY_STATUS_REQUIRED=$status_reporting_required
    export CI_FLEET_POLICY_STATUS_CONFIGURED=$status_reporting_configured
    export CI_FLEET_POLICY_PREBUILT=$build_before_drain
    export CI_FLEET_POLICY_MODE=$mode
    trap on_policy_term TERM
    if transaction_result_enabled; then
      "$release_dir/scripts/apply-docker-network-policy.sh" --env "$policy_env" --checkpoint "$network_policy_checkpoint" &
    else
      CI_FLEET_TRANSACTION_RESULT_FD=7 \
        "$release_dir/scripts/apply-docker-network-policy.sh" --env "$policy_env" --checkpoint "$network_policy_checkpoint" \
        7>/dev/null &
    fi
    policy_pid=$!
    if $policy_term_pending; then kill -TERM "$policy_pid" 2>/dev/null || true; fi
    while :; do
      policy_wait_interrupted=false
      if wait "$policy_pid"; then policy_status=0; else policy_status=$?; fi
      if [[ "$policy_wait_interrupted" != true ]]; then
        break
      fi
      kill -0 "$policy_pid" 2>/dev/null || break
    done
    transaction_active=false
    trap on_term TERM
    if ((policy_status == 0)); then
      sync_observer "$rendered_env" "$release_dir"
      if [[ ! -f "$release_dir/scripts/disk_admission_sample.py" ]]; then remove_disk_admission_export; fi
      note "CONVERGED mode=$mode controller=$controller_id config_ref=$config_ref engine_ref=$engine_ref state=$target_state"
      return
    fi
    if ((policy_status == 20)); then
      note "ROLLBACK_RESTORED checkpoint=$checkpoint_dir"
      return 20
    fi
    if ((policy_status == 21)); then return 21; fi
    if docker_network_policy_matches; then
      write_transaction_result applied
      return "$policy_status"
    fi
    return 21
  fi
  if [[ -f "$state_file" || -f "$rendered_env" ]]; then
    load_installed_controller_identity
  elif [[ "$mode" == adopt ]]; then
    die '--adopt requires a trusted installed controller identity'
  fi
  drain_current false "$rendered_env" "$release_dir"
  if [[ "$testing" == 1 && -n ${CI_FLEET_TEST_PAUSE_AFTER_DRAIN_FILE:-} ]]; then
    : >"$CI_FLEET_TEST_PAUSE_AFTER_DRAIN_FILE"
    while [[ ! -f "$CI_FLEET_TEST_PAUSE_AFTER_DRAIN_FILE.continue" ]]; do sleep 0.05; done
  fi
  controller_id=$desired_controller_id
  run_candidate_preflight
  activate_candidate
  transaction_active=false
  sync_observer "$rendered_env" "$release_dir"
  if [[ ! -x "$release_dir/scripts/capacity-sample.sh" ]]; then remove_capacity_history; fi
  if [[ ! -f "$release_dir/scripts/disk_admission_sample.py" ]]; then remove_disk_admission_export; fi
  note "CONVERGED mode=$mode controller=$controller_id config_ref=$config_ref engine_ref=$engine_ref state=$target_state"
}

latest_checkpoint() {
  [[ -d "$checkpoints_dir" ]] || return 0
  { find "$checkpoints_dir" -mindepth 2 -maxdepth 2 -type f -name .complete ! -path "$checkpoints_dir/.checkpoint.staging.*/*" -printf '%T@ %h\n' 2>/dev/null || true; } | sort -nr | awk 'NR == 1 {print $2}'
}

perform_rollback() {
  local checkpoint_env
  reject_isolated_host
  checkpoint_dir=$(latest_checkpoint)
  [[ -n "$checkpoint_dir" ]] || die 'no controller checkpoint is available'
  if [[ -f "$checkpoint_dir/ci-fleet.env" ]]; then
    checkpoint_env=$checkpoint_dir/ci-fleet.env
  else
    checkpoint_env=$temporary/rollback-empty.env
    install -m 0600 /dev/null "$checkpoint_env"
  fi
  candidate_env=$checkpoint_env
  docker_network_policy_matches || die 'rollback requires Docker network-policy reconciliation through --upgrade'
  restore_checkpoint || die 'checkpoint restoration failed'
  if [[ ! -x "$release_dir/scripts/capacity-sample.sh" ]]; then remove_capacity_history; fi
  if [[ ! -f "$release_dir/scripts/disk_admission_sample.py" ]]; then remove_disk_admission_export; fi
  note "ROLLBACK_OK checkpoint=$checkpoint_dir"
}

remove_capacity_history() {
  python3 - "$state_root/capacity" <<'PYTHON'
from pathlib import Path
import shutil
import sys
path = Path(sys.argv[1])
if any(entry.is_symlink() for entry in (path, *path.parents)):
    raise SystemExit("capacity history ancestry must not contain symlinks")
if path.exists():
    shutil.rmtree(path)
PYTHON
}

perform_uninstall() {
  local candidate current_candidate='' manager_candidate='' old_release='' old_ref='' status
  load_installed_controller_identity
  status=$(controller_status) || die 'could not verify controller status'
  if [[ -L "$current_link" ]] && raw_pointer_target_exists "$current_link"; then
    current_candidate=$(canonical_release_target_from_raw_pointer "$current_link" "$releases_dir" || true)
    [[ -n "$current_candidate" ]] || die 'current pointer is invalid; operator recovery or reinstall required'
    if ! runtime_release_complete "$current_candidate" "${current_candidate##*/}" || ! release_tree_permissions_trusted "$current_candidate"; then
      die 'a trusted complete canonical runtime release is required to uninstall'
    fi
  fi
  manager_candidate=$(manager_release_from_raw_pointer || true)
  if [[ -z "$manager_candidate" && ( -n "$status" || ( -L "$manager_current" && -e "$manager_current" ) ) ]]; then
    die 'a trusted complete canonical manager release is required to uninstall the running controller'
  fi
  for candidate in "$(current_runtime_release)" "$releases_dir/${manager_candidate##*/}"; do
    candidate=$(canonical_release_target "$candidate" "$releases_dir" || true)
    [[ -n "$candidate" && -f "$candidate/.ci-fleet-engine-ref" ]] || continue
    old_ref=$(<"$candidate/.ci-fleet-engine-ref")
    if [[ "$old_ref" =~ ^[0-9a-f]{40}$ ]] && runtime_release_complete "$candidate" "$old_ref" \
      && release_tree_permissions_trusted "$candidate"; then old_release=$candidate; break; fi
  done
  [[ -n "$old_release" || -z "$status" ]] || die 'a trusted complete release is required to uninstall the controller'
  make_checkpoint "$old_release"
  transaction_started=true
  transaction_active=true
  drain_current false "$rendered_env" "$old_release"
  remove_inactive_managed_runners
  if [[ -n "$old_release" && -f "$rendered_env" ]]; then
    compose "$old_release" "$rendered_env" down --remove-orphans || true
    (
      set -a
      # shellcheck disable=SC1090
      . "$rendered_env"
      set +a
      "$old_release/scripts/cleanup.sh" --apply --instance "${CI_FLEET_INSTANCE:-}" || true
    )
  fi
  remove_systemd_units
  if ! observer_action check "" "" >/dev/null 2>&1; then
    # Keep installed identity available for a retry after core shutdown.
    transaction_active=false
    observer_action enable "" "" || die 'worker observer removal failed; rerun --uninstall after correcting the reported problem'
  fi
  rm -f "$current_link" "$rendered_env" "$state_file"
  rm -rf -- "$state_root/health"
  rm -f "$manager_current"
  transaction_active=false
  remove_capacity_history
  remove_disk_admission_export
  note "UNINSTALL_OK host_config_preserved=$host_config secrets_preserved=$etc_dir/secrets"
}

if [[ "$mode" == policy-action ]]; then
  [[ -n ${CI_FLEET_INSTALLER_LOCK_FD:-} ]] || die 'policy actions require the inherited installer lock'
else
  require_commands
fi
# Rollback and uninstall can change the manager pointer during this invocation.
observer_installer=$(readlink -f "$repo_root/scripts/install_worker_observer.py")
# Later paths can write lock, adoption, runtime, manager, or recovery state.
transaction_started=true
if [[ -n ${CI_FLEET_INSTALLER_LOCK_FD:-} ]]; then
  [[ "$CI_FLEET_INSTALLER_LOCK_FD" == 9 ]] || die 'inherited installer lock must use file descriptor 9'
  [[ $(readlink -f /proc/self/fd/9 2>/dev/null || true) == $(readlink -m "$lock_file") ]] || die 'inherited installer lock does not match the configured lock file'
  flock -n 9 || die 'inherited installer lock is unavailable'
else
  install -d -m 0755 "$(dirname "$lock_file")"
  exec 9>"$lock_file"
  flock -n 9 || die 'another ci-fleet installer or drift check is already running'
fi
# Role admission is serialized across the controller and deployer installers:
# both flock this shared path for their whole mutating run. Descriptor 8 is
# reserved for the network-policy checkpoint, and 7 carries transaction results.
role_lock=$(root_path /run/ci-fleet-role-admission.lock)
install -d -m 0755 "$(dirname "$role_lock")"
if [[ ${CI_FLEET_ROLE_ADMISSION_LOCK_FD:-} == 6 && -e /proc/$$/fd/6 && $(readlink -f /proc/$$/fd/6) == "$role_lock" ]]; then
  flock -n 6 || die 'another ci-fleet role installation is already running'
else
  exec 6>"$role_lock"
  flock -n 6 || die 'another ci-fleet role installation is already running'
fi
export CI_FLEET_ROLE_ADMISSION_LOCK_FD=6
export CI_FLEET_INSTALLER_LOCK_FD=9
if [[ "$mode" == policy-action || "$mode" == rollback || "$mode" == uninstall ]]; then
  reject_isolated_host
  private_temporary=$(mktemp -d /run/ci-fleet-prepare.XXXXXX)
  rmdir "$temporary"
  temporary=$private_temporary
fi
if [[ "$mode" == policy-action ]]; then
  perform_policy_action
  exit 0
fi
case "$mode" in
  check|install|adopt|upgrade)
    reject_isolated_host
    validate_common_arguments
    private_temporary=$(mktemp -d /run/ci-fleet-prepare.XXXXXX)
    rmdir "$temporary"
    temporary=$private_temporary
    resolve_config
    validate_candidate_config_commit
    config_tree=$(git -C "$config_source_checkout" rev-parse "$config_ref^{tree}") || die 'configuration tree is unavailable'
    verify_configuration_approval
    if [[ -n "$bootstrap_lkg_checkpoint" ]]; then
      reject_isolated_host
      checkpoint_dir=$bootstrap_lkg_checkpoint
      candidate_env=$checkpoint_dir/ci-fleet.env
      docker_network_policy_matches || die 'last-known-good checkpoint requires Docker network-policy reconciliation'
      restore_checkpoint || die 'last-known-good checkpoint restoration failed'
      if [[ ! -x "$release_dir/scripts/capacity-sample.sh" ]]; then remove_capacity_history; fi
      if [[ ! -f "$release_dir/scripts/disk_admission_sample.py" ]]; then remove_disk_admission_export; fi
      note "ROLLBACK_OK checkpoint=$checkpoint_dir"
      write_transaction_result applied
      exit 0
    fi
    prepare_host_config
    verify_host_files
    select_engine
    prepare_engine_capabilities
    require_configuration_approval_capability "$engine_capabilities" || die 'selected engine would remove configuration approval enforcement'
    render_candidate
    if [[ "$mode" == check ]]; then
      perform_check
    else
      perform_converge
      write_transaction_result applied
    fi
    ;;
  rollback)
    perform_rollback
    ;;
  uninstall)
    perform_uninstall
    ;;
esac
