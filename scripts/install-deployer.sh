#!/usr/bin/env bash
set -Eeuo pipefail
set +x
export PYTHONDONTWRITEBYTECODE=1

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mode=
config=
observer_ref=
observer_changed=no
validated_config=
error_reported=0
root=${CI_FLEET_DEPLOYER_ROOT:-}
testing=${CI_FLEET_DEPLOYER_TESTING:-0}
effective_uid=${EUID:-$(id -u)}
action=unknown
environment=unknown
target=unknown
core_ref=unknown
artifact=unknown
health=unknown
staging_path=
checkout_snapshot=
transaction_dir=
transaction_preparing=0
transaction_committed=0
transaction_kind=convergence
rollback_commit_file=
recovered_rollback=0
resume_rollback=0
active_adapter_unit=
force_stop_timeout=0
failure_next=
recovered_stop_escalation=none
recovered_stop_elapsed_s=0.000
source_commit=unknown
backup_transaction() {
  local path relative
  rollback_transaction_backup=
  shopt -s nullglob
  for path in "$transaction_dir"/* "$transaction_dir"/units/* "$transaction_dir"/state/* "$transaction_dir"/deployed/* "$transaction_dir"/retained/* "$transaction_dir"/log/* "$transaction_dir"/log/consumed-requests/*; do
    [[ -f "$path" && ! -L "$path" ]] || continue
    relative=${path#"$transaction_dir"/}
    rollback_transaction_backup+="$relative|$(base64 -w0 "$path")"$'\n'
  done
  shopt -u nullglob
}
restore_transaction_backup() {
  local relative encoded destination
  install -d -m 0700 "$transaction_dir" "$transaction_dir/units" "$transaction_dir/state" "$transaction_dir/deployed" "$transaction_dir/retained" "$transaction_dir/log" "$transaction_dir/log/consumed-requests" "$transaction_dir/commit" || return
  while IFS='|' read -r relative encoded; do
    [[ -n "$relative" ]] || continue
    [[ "$relative" =~ ^(units|state|deployed|retained|log)/[A-Za-z0-9._-]+$ || "$relative" =~ ^log/consumed-requests/(approval-)?[0-9a-f]{64}$ || "$relative" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    destination=$transaction_dir/$relative
    printf '%s' "$encoded" | base64 -d >"$destination" || return
    chmod 0600 "$destination" || return
  done <<<"$rollback_transaction_backup"
}
rollback_commit_marker_safe() {
  local marker=$1
  [[ ! -e "$marker.pending" && ! -L "$marker.pending" && ! -L "$marker" && -f "$marker" && $(stat -c '%u:%a' "$marker" 2>/dev/null) == "$expected_uid:600" ]]
}
rollback_commit_marker_uncommitted() {
  local marker=$1
  [[ $transaction_kind == rollback ]] || return 0
  [[ ! -e "$marker" && ! -L "$marker" ]] || { [[ ! -L "$marker" && -f "$marker" ]] && ! rollback_commit_marker_safe "$marker"; }
}
exclusive_stop_unresolved() {
  local tx=$1
  [[ -n $tx && ( -e "$tx/exclusive-stop.json" || -L "$tx/exclusive-stop.json" ) ]] || return 1
  python3 "$repo_root/scripts/deployer_adapter.py" stop-status --journal "$tx/exclusive-stop.json" >/dev/null 2>&1
}
sync_transaction_audit() {
  local tx=$1
  [[ -n $tx && -d "$tx/log" && ! -L "$tx/log" ]] || return 0
  if [[ -f "$log_root/audit.log" && ! -L "$log_root/audit.log" && $(stat -c '%u:%a' "$log_root/audit.log" 2>/dev/null) == "$expected_uid:600" ]]; then
    install -T -m 0600 "$log_root/audit.log" "$tx/log/audit.log" || return
    sync -f "$tx/log/audit.log" "$tx/log" 2>/dev/null || true
  fi
}
append_rollback_audit() {
  secure_directory "$log_root" 700 1 || return
  python3 "$repo_root/scripts/deployer_adapter.py" append-audit --audit-log "$log_root/audit.log" "$@"
}
on_exit() {
  local status=$? recovery_status=0 stop_unresolved=0
  if [[ -n ${active_adapter_unit:-} ]] && ! { stop_adapter_unit "$active_adapter_unit" && retire_adapter_guard "$active_adapter_unit"; }; then
    recovery_status=1
    status=1
    printf 'ERROR: adapter termination could not be verified; retain the journal before recovery\n' >&2
  fi
  if [[ -n ${transaction_dir:-} && ${transaction_committed:-0} != 1 ]] && exclusive_stop_unresolved "$transaction_dir"; then
    stop_unresolved=1
    failure_next=reconcile-exclusive-stop
    recovery_status=1
    status=1
    printf 'ERROR: exclusive service stop is unverified; retained %s for reconciliation (rerun --rollback after exit or with --force-stop-timeout)\n' "$transaction_dir" >&2
  fi
  if [[ -n $transaction_dir && $transaction_committed != 1 && $transaction_kind == rollback ]] &&
    rollback_commit_marker_uncommitted "$rollback_commit_file" &&
    { python3 "$repo_root/scripts/deployer_adapter.py" stop-status --journal "$transaction_dir/exclusive-stop.json" 2>/dev/null || true; } |
      python3 -c 'import json,sys; sys.exit(not json.load(sys.stdin).get("replacement_pending"))' 2>/dev/null; then
    stop_unresolved=1
    failure_next=reconcile-exclusive-stop
  fi
  if ((recovery_status == 0 && stop_unresolved == 0)) && [[ -n ${rollback_transaction_backup:-} && -n ${transaction_dir:-} && ${transaction_committed:-0} != 1 ]] && rollback_commit_marker_uncommitted "$rollback_commit_file"; then
    if restore_state_directory "$state_root"; then
      if ! { rm -rf -- "$transaction_dir" && restore_transaction_backup; }; then recovery_status=1; fi
    else
      recovery_status=1
    fi
  fi
  if ((recovery_status == 0 && stop_unresolved == 0)) && [[ -n ${transaction_dir:-} && ${transaction_preparing:-0} == 1 ]]; then
    rm -rf -- "$transaction_dir"
    transaction_dir=
  elif ((stop_unresolved == 0)) && [[ -n ${transaction_dir:-} && ${transaction_committed:-0} != 1 ]]; then
    set +e
    if ((recovery_status == 0)); then
      if rollback_commit_marker_uncommitted "$rollback_commit_file"; then restore_transaction; recovery_status=$?; else finalize_committed_rollback; recovery_status=$?; fi
    fi
    set -e
    if ((recovery_status != 0)); then
      status=$recovery_status
      printf 'ERROR: transaction recovery failed; retained %s for the next installer recovery\n' "$transaction_dir" >&2
    fi
  fi
  [[ -z ${staging_path:-} ]] || rm -rf -- "$staging_path"
  [[ -z ${checkout_snapshot:-} ]] || rm -rf -- "$checkout_snapshot"
  [[ -z ${validated_config:-} ]] || rm -f -- "$validated_config"
  [[ -z ${policy_check_snapshot:-} ]] || rm -f -- "$policy_check_snapshot"

  if ((status != 0 && error_reported == 0)); then report FAILED no "${failure_next:-inspect-and-retry}" "$(rollback_available)" >&2; fi
  return "$status"
}
trap on_exit EXIT

usage() {
  cat >&2 <<'EOF'
usage: install-deployer.sh --check|--install|--upgrade|--repair|--rollback|--drain|--resume|--uninstall [--force-stop-timeout] --config /etc/ci-fleet-deployer/deployer.conf
       install-deployer.sh --enable-observer --ref COMMIT | --disable-observer

Modes are explicit and mutually exclusive. --force-stop-timeout is only permitted
with --rollback. Configuration and credential references are host-local; secret
values are never accepted as arguments.
EOF
}
report() {
  local result=$1 changed=$2 next=$3 rollback=${4:-no}
  if [[ $mode == enable-observer && $observer_changed == yes && ( $result == FAILED || $result == BLOCKED ) ]]; then
    changed=yes
    next=retry-or-disable-observer
  fi
  printf 'REPORT action=%s result=%s environment=%s target=%s version=%s digest=%s health=%s changed=%s rollback_available=%s next=%s\n' \
    "$action" "$result" "$environment" "$target" "$core_ref" "${artifact#*@}" "$health" "$changed" "$rollback" "$next"
}
rollback_available() {
  if [[ $mode == enable-observer || $mode == disable-observer ]]; then printf no; return; fi
  [[ ${validating_rollback_marker:-0} != 1 ]] || { printf no; return; }
  [[ -n ${previous_state:-} && -f ${previous_state:-/nonexistent} && ! -L ${previous_state:-/nonexistent} && -n ${previous_policy:-} && -f ${previous_policy:-/nonexistent} && ! -L ${previous_policy:-/nonexistent} ]] || { printf no; return; }
  [[ $(stat -c '%u:%a' "$previous_state" 2>/dev/null) == "$expected_uid:600" && $(stat -c '%u:%a' "$previous_policy" 2>/dev/null) == "$expected_uid:600" ]] || { printf no; return; }
  python3 - "$previous_state" "$previous_policy" "$repo_root/scripts" <<'PY' >/dev/null 2>&1 || { printf no; return; }
import json, sys
allowed = {"SCHEMA_VERSION","CORE_REF","ENVIRONMENT","TARGET_ID","DEPLOYER_IDENTITY","DOCKER_SOCKET","ADAPTER_PATH","ADAPTER_SHA256","CREDENTIAL_PROVIDER","CREDENTIAL_REF","CREDENTIAL_SCOPE","APPROVAL_PROVIDER","APPROVAL_EVIDENCE_PATH","APPROVAL_CAPABILITY_EVIDENCE_PATH","PRODUCTION_AUTHORIZATION_EVIDENCE_PATH","CHECKPOINT_EVIDENCE_PATH","SOURCE_COMMIT","ARTIFACT_IMAGE","NETWORK_HOST","MIN_DISK_GIB","REQUIRE_COMPOSE","ROLLBACK_EXCLUSIVE_SERVICES","ROLLBACK_STOP_TIMEOUT_SECONDS","ROLLBACK_STOP_SIGNAL"}
try:
    state = json.load(open(sys.argv[1], encoding='utf-8'))
except (OSError, ValueError):
    raise SystemExit(1)
policy = {}
try:
    for line in open(sys.argv[2], encoding='utf-8'):
        line = line.rstrip('\n')
        if not line or line.startswith('#'):
            continue
        key, sep, value = line.partition('=')
        if not sep or key not in allowed or key in policy or not value:
            raise SystemExit(1)
        policy[key] = value
except OSError:
    raise SystemExit(1)
sys.path.insert(0, sys.argv[3])
try:
    from deployer_adapter import parse_rollback_stop_policy
    parse_rollback_stop_policy(policy)
except Exception:
    raise SystemExit(1)
import re
sha = re.compile(r'^[0-9a-f]{40}$')
pairs = (('core_ref','CORE_REF'), ('environment','ENVIRONMENT'), ('target','TARGET_ID'), ('source_commit','SOURCE_COMMIT'), ('artifact','ARTIFACT_IMAGE'), ('deployer_identity','DEPLOYER_IDENTITY'))
ok = (all(state.get(k) and state.get(k) == policy.get(p) for k, p in pairs)
      and bool(sha.match(state['core_ref'])) and bool(sha.match(state['source_commit']))
      and bool(re.search(r'@sha256:[0-9a-f]{64}$', state['artifact']))
      and policy.get('SCHEMA_VERSION') == '1')
raise SystemExit(0 if ok else 1)
PY
  local rollback_adapter_path rollback_adapter_sha rollback_credential_provider rollback_credential_ref
  rollback_adapter_path=$(awk '$0 ~ /^ADAPTER_PATH=/ {sub(/^ADAPTER_PATH=/, ""); print}' "$previous_policy")
  rollback_adapter_sha=$(awk '$0 ~ /^ADAPTER_SHA256=/ {sub(/^ADAPTER_SHA256=/, ""); print}' "$previous_policy")
  [[ $rollback_adapter_path == "$etc_root/adapters/"* ]] || { printf no; return; }
  [[ ! -L "$rollback_adapter_path" && -f "$rollback_adapter_path" && $(stat -c '%u:%a' "$rollback_adapter_path" 2>/dev/null) == "$expected_uid:700" ]] || { printf no; return; }
  [[ $(sha256sum "$rollback_adapter_path" 2>/dev/null | cut -d' ' -f1) == "$rollback_adapter_sha" ]] || { printf no; return; }
  rollback_credential_provider=$(awk '$0 ~ /^CREDENTIAL_PROVIDER=/ {sub(/^CREDENTIAL_PROVIDER=/, ""); print}' "$previous_policy")
  rollback_credential_ref=$(awk '$0 ~ /^CREDENTIAL_REF=/ {sub(/^CREDENTIAL_REF=/, ""); print}' "$previous_policy")
  if [[ $rollback_credential_provider == file ]]; then
    [[ $rollback_credential_ref == "$etc_root/credentials/"* ]] || { printf no; return; }
    [[ ! -L "$rollback_credential_ref" && -f "$rollback_credential_ref" && $(stat -c '%u:%a' "$rollback_credential_ref" 2>/dev/null) == "$expected_uid:600" ]] || { printf no; return; }
  elif [[ $rollback_credential_provider == external ]]; then
    [[ $rollback_credential_ref =~ ^external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}$ ]] || { printf no; return; }
  else
    printf no; return
  fi
  local rollback_scope rollback_environment rollback_target rollback_release
  rollback_scope=$(awk '$0 ~ /^CREDENTIAL_SCOPE=/ {sub(/^CREDENTIAL_SCOPE=/, ""); print}' "$previous_policy")
  rollback_environment=$(awk '$0 ~ /^ENVIRONMENT=/ {sub(/^ENVIRONMENT=/, ""); print}' "$previous_policy")
  rollback_target=$(awk '$0 ~ /^TARGET_ID=/ {sub(/^TARGET_ID=/, ""); print}' "$previous_policy")
  [[ $rollback_scope == "$rollback_environment" ]] || { printf no; return; }
  rollback_release=$(awk '$0 ~ /^CORE_REF=/ {sub(/^CORE_REF=/, ""); print}' "$previous_policy")
  [[ $rollback_release =~ ^[0-9a-f]{40}$ ]] || { printf no; return; }
  release_complete "$releases/$rollback_release" 2>/dev/null || { printf no; return; }
  # Rollback requires a completed deployment; mirror the perform_rollback gate.
  (validating_rollback_marker=1; validate_completed_request "$state_root/last-request.conf" "$rollback_environment" "$rollback_target") >/dev/null 2>&1 || { printf no; return; }
  printf yes
}
die() { error_reported=1; printf 'ERROR: %s\n' "$*" >&2; report FAILED no "${failure_next:-inspect-and-retry}" "$(rollback_available)" >&2; exit 2; }
block() { error_reported=1; printf 'BLOCKED: %s\n' "$*" >&2; report BLOCKED no "${failure_next:-resolve-precondition}" "$(rollback_available)" >&2; exit 3; }

while (($#)); do
  case "$1" in
    --check|--install|--upgrade|--repair|--rollback|--drain|--resume|--uninstall|--enable-observer|--disable-observer)
      [[ -z "$mode" ]] || die 'select exactly one operating mode'
      mode=${1#--}; action=$mode; shift ;;
    --force-stop-timeout) force_stop_timeout=1; shift ;;
    --config) (($# >= 2)) || die '--config requires a value'; config=$2; shift 2 ;;
    --ref) (($# >= 2)) || die '--ref requires a value'; observer_ref=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[[ -n "$mode" ]] || { usage; die 'an explicit operating mode is required'; }
[[ $force_stop_timeout == 0 || $mode == rollback ]] || die '--force-stop-timeout is only permitted with --rollback'
case "$mode" in
  enable-observer) [[ -z $config && $observer_ref =~ ^[0-9a-f]{40}$ ]] || die 'enable observation with an exact --ref' ;;
  disable-observer) [[ -z $config && -z $observer_ref ]] || die 'disable observation takes no configuration or revision' ;;
  *) [[ -n $config ]] || die '--config is required'
     [[ -z $observer_ref ]] || die '--ref is only for observer enablement' ;;
esac
[[ -z "$root" || "$testing" == 1 ]] || die 'CI_FLEET_DEPLOYER_ROOT is test-only'
if [[ "$testing" == 1 ]]; then
  [[ -n "$root" ]] || die 'test mode requires an alternate root'
  effective_uid=${CI_FLEET_DEPLOYER_EUID_OVERRIDE:-$effective_uid}
else
  [[ -z "$root" ]] || die 'alternate root is forbidden'
  [[ -z ${CI_FLEET_DEPLOYER_EUID_OVERRIDE:-} ]] || die 'effective UID override is test-only'
  [[ -z ${CI_FLEET_DEPLOYER_TEST_DOCKER_SOCKET:-} ]] || die 'test Docker socket override is test-only'
fi
if [[ "$effective_uid" != 0 ]]; then die 'run this mode as root'; fi

root_path() { printf '%s%s' "$root" "$1"; }
etc_root=$(root_path /etc/ci-fleet-deployer)
install_root=$(root_path /opt/ci-fleet-deployer)
transaction_root=$install_root/.installer-transactions
releases=$install_root/releases
current=$install_root/current
state_root=$(root_path /var/lib/ci-fleet-deployer)
state_file=$state_root/install-state.json
active_policy=$state_root/active-policy.conf
previous_state=$state_root/last-known-good.json
previous_policy=$state_root/last-known-good-policy.conf
deployed_root=$state_root/deployed
deployed_current=$deployed_root/current
drained=$state_root/drained
active_operation=$state_root/active-operation
lock_root=$(root_path /var/lock/ci-fleet-deployer)
adapter_guard=$lock_root/adapter-unit
log_root=$(root_path /var/log/ci-fleet-deployer)
systemd_root=$(root_path /etc/systemd/system)
observer=$install_root/observer
observer_store=$(root_path /var/lib/ci-fleet-deployer-observer)
observer_stage=$install_root/.observer-staging
observer_socket=ci-fleet-deployer-observer.socket
observer_timer=ci-fleet-deployer-observer-publish.timer
observer_units=("$observer_socket" "$observer_timer" ci-fleet-deployer-observer.service ci-fleet-deployer-observer-publish.service)
unit_source=$repo_root/deploy/deployer
unit_names=(
  ci-fleet-deployer.service
  ci-fleet-deployer-health.service ci-fleet-deployer-health.timer
  ci-fleet-deployer-cleanup.service ci-fleet-deployer-cleanup.timer
  ci-fleet-deployer-drain.service
)
timer_names=(ci-fleet-deployer-health.timer ci-fleet-deployer-cleanup.timer)
config_keys='SCHEMA_VERSION CORE_REF ENVIRONMENT TARGET_ID DEPLOYER_IDENTITY DOCKER_SOCKET ADAPTER_PATH ADAPTER_SHA256 CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE APPROVAL_PROVIDER APPROVAL_EVIDENCE_PATH APPROVAL_CAPABILITY_EVIDENCE_PATH PRODUCTION_AUTHORIZATION_EVIDENCE_PATH CHECKPOINT_EVIDENCE_PATH SOURCE_COMMIT ARTIFACT_IMAGE NETWORK_HOST MIN_DISK_GIB REQUIRE_COMPOSE ROLLBACK_EXCLUSIVE_SERVICES ROLLBACK_STOP_TIMEOUT_SECONDS ROLLBACK_STOP_SIGNAL'
request_keys='SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID APPROVED_AT'

expected_uid=0
[[ "$testing" != 1 ]] || expected_uid=$(id -u)
inside() {
  local path=$1 base=$2 normalized normalized_base
  normalized=$(realpath -m -- "$path")
  normalized_base=$(realpath -m -- "$base")
  [[ "$normalized" == "$normalized_base/"* ]]
}
valid_utc() {
  local value=$1
  [[ "$value" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] && [[ $(date -u -d "$value" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) == "$value" ]]
}
credential_reference_safe() {
  local provider=$1 reference=$2 description=$3
  [[ $testing == 1 || $provider == file ]] || die 'contained adapters require a materialized file credential'
  case $provider in
    file)
      inside "$reference" "$etc_root/credentials" || die "$description credential reference is outside the approved credential directory"
      [[ ! -L $reference && -f $reference ]] || die "$description credential reference must be a regular file, not a symlink"
      [[ $reference == "$(realpath -m -- "$reference")" && $(realpath -e -- "$reference") == "$reference" ]] || die "$description credential reference contains a symlink or non-canonical component"
      [[ $(stat -c '%u:%a' "$reference") == "$expected_uid:600" ]] || die "$description credential file must be owner-only mode 0600"
      ;;
    external)
      [[ $reference =~ ^external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}$ ]] || die "$description has an invalid external secret-manager adapter reference"
      ;;
    *) die "$description CREDENTIAL_PROVIDER must be file or external" ;;
  esac
}

secure_file() {
  local path=$1 description=$2 mode=${3:-600}
  [[ ! -L "$path" && -f "$path" ]] || block "$description must be a regular file, not a symlink"
  [[ "$path" == "$(realpath -m -- "$path")" ]] || block "$description path contains a symlink or non-canonical component"
  [[ $(realpath -e -- "$path") == $(realpath -m -- "$path") ]] || block "$description path contains a symlink"
  [[ $(stat -c '%u:%a' "$path") == "$expected_uid:$mode" ]] || block "$description must be owned by root with mode 0$mode"
}
secure_directory() {
  local path=$1 mode=$2 create=${3:-0}
  [[ ! -L "$path" ]] || die "unsafe symlinked managed directory: $path"
  if [[ ! -e "$path" ]]; then
    [[ "$create" == 1 ]] || return 1
    install -d -m "$mode" "$path"
  fi
  if [[ "$create" == 1 && -d "$path" && $(stat -c %u "$path") == "$expected_uid" ]]; then chmod "$mode" "$path"; fi
  [[ -d "$path" && $(stat -c '%u:%a' "$path") == "$expected_uid:$mode" ]] || die "unsafe managed directory: $path"
}

parse_file() {
  local path=$1 prefix=$2 kind=$3 allowed=$4 line key value
  declare -gA "$prefix=()"
  local -n output=$prefix
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" && ${line:0:1} != '#' ]] || continue
    [[ "$line" == *=* ]] || block "malformed $kind line"
    key=${line%%=*}; value=${line#*=}
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ && -n "$value" && "$value" != *$'\r'* && "$value" != *$'\n'* ]] || block "malformed $kind line"
    [[ ! -v "output[$key]" ]] || block "duplicate $kind key: $key"
    [[ " $allowed " == *" $key "* ]] || block "unknown $kind key: $key"
    # key indexes a nameref to an associative array.
    # shellcheck disable=SC2004
    output[$key]=$value
  done <"$path"
}

validate_completed_request() {
  local path=$1 expected_environment=$2 expected_target=$3 key
  local -A completed=()
  secure_file "$path" 'completed deployment request'
  parse_file "$path" completed 'completed deployment request' "$request_keys"
  for key in $request_keys; do [[ -v "completed[$key]" ]] || block "completed deployment request is missing $key"; done
  [[ ${completed[SCHEMA_VERSION]} == 1 ]] || block 'completed deployment request has an unsupported schema version'
  [[ ${completed[ENVIRONMENT]} =~ ^[a-z][a-z0-9-]{0,31}$ && ${completed[TARGET_ID]} =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || block 'completed deployment request has an invalid target identity'
  [[ ${completed[ENVIRONMENT]} == "$expected_environment" && ${completed[TARGET_ID]} == "$expected_target" ]] || block 'completed deployment request does not match the rollback target'
  [[ ${completed[SOURCE_COMMIT]} =~ ^[0-9a-f]{40}$ && ${completed[ARTIFACT_IMAGE]} =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]{1,5})?/[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$ ]] || block 'completed deployment request is not immutable and qualified'
  for key in APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID; do [[ ${completed[$key]} =~ ^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$ ]] || block "completed deployment request has an unsafe $key"; done
  valid_utc "${completed[APPROVED_AT]}" || block 'completed deployment request has an invalid approval time'
}

validate_config() {
  inside "$config" "$etc_root" || block "configuration path must be inside $etc_root"
  if [[ "$mode" == rollback || "$mode" == uninstall ]]; then
    # Rollback and uninstall must work even when the operator-owned candidate
    # configuration or its directory is missing or malformed.
    declare -gA cfg=()
    if [[ ! -e "$etc_root" ]]; then return; fi
    secure_directory "$etc_root" 700 0 || block 'configuration directory has an unsafe owner, mode, or type'
    if [[ -f "$config" && ! -L "$config" && $(stat -c '%u:%a' "$config" 2>/dev/null) == "$expected_uid:600" ]]; then
      validated_config=$(mktemp)
      install -m 0600 "$config" "$validated_config"
      config=$validated_config
      cfg_dump=$(parse_file "$config" cfg configuration "$config_keys" && declare -p cfg) 2>/dev/null || cfg_dump=
      if [[ -n "$cfg_dump" ]]; then eval "$cfg_dump"; else cfg=(); fi
      if [[ ${cfg[SCHEMA_VERSION]:-} == 1 && ${cfg[ENVIRONMENT]:-} =~ ^[a-z][a-z0-9-]{0,31}$ && ${cfg[TARGET_ID]:-} =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]]; then
        environment=${cfg[ENVIRONMENT]}; target=${cfg[TARGET_ID]}
      fi
    fi
    return
  fi
  secure_directory "$etc_root" 700 0 || block 'configuration directory is missing'
  secure_file "$config" 'configuration file'
  validated_config=$(mktemp)
  install -m 0600 "$config" "$validated_config"
  config=$validated_config
  parse_file "$config" cfg configuration "$config_keys"
  local key candidate_environment candidate_target candidate_core candidate_artifact
  for key in SCHEMA_VERSION ENVIRONMENT TARGET_ID; do
    [[ -v "cfg[$key]" ]] || block "configuration is missing required key: $key"
  done
  [[ ${cfg[SCHEMA_VERSION]} == 1 ]] || block 'unsupported configuration schema'
  candidate_environment=${cfg[ENVIRONMENT]}; candidate_target=${cfg[TARGET_ID]}
  [[ "$candidate_environment" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || block 'invalid explicit environment'
  [[ "$candidate_target" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || block 'invalid explicit target identity'
  environment=$candidate_environment; target=$candidate_target
  if [[ "$mode" == drain || "$mode" == uninstall || "$mode" == rollback ]]; then return; fi
  secure_directory "$etc_root/adapters" 700 0 || block 'adapter directory is missing'
  secure_directory "$etc_root/credentials" 700 0 || block 'credential directory is missing'
  secure_directory "$etc_root/evidence" 700 0 || block 'evidence directory is missing'
  for key in SCHEMA_VERSION CORE_REF ENVIRONMENT TARGET_ID DEPLOYER_IDENTITY DOCKER_SOCKET ADAPTER_PATH ADAPTER_SHA256 CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE APPROVAL_PROVIDER APPROVAL_EVIDENCE_PATH CHECKPOINT_EVIDENCE_PATH SOURCE_COMMIT ARTIFACT_IMAGE NETWORK_HOST MIN_DISK_GIB REQUIRE_COMPOSE; do
    [[ -v "cfg[$key]" ]] || block "configuration is missing required key: $key"
  done
  [[ ${cfg[DEPLOYER_IDENTITY]} =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || block 'invalid deployer identity'
  [[ $testing == 1 || ${cfg[CREDENTIAL_PROVIDER]} == file ]] || block 'contained adapters require a materialized file credential'
  [[ ${cfg[CREDENTIAL_SCOPE]} == "$environment" ]] || block 'credential scope must exactly match the explicit environment'
  candidate_core=${cfg[CORE_REF]}; candidate_artifact=${cfg[ARTIFACT_IMAGE]}
  [[ "$candidate_core" =~ ^[0-9a-f]{40}$ && ${cfg[SOURCE_COMMIT]} =~ ^[0-9a-f]{40}$ ]] || block 'core and source revisions must be full lowercase commit SHAs'
  [[ "$candidate_artifact" =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]{1,5})?/[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$ ]] || block 'artifact image must be an immutable qualified digest reference'
  core_ref=$candidate_core; artifact=$candidate_artifact
  [[ ${cfg[ADAPTER_SHA256]} =~ ^[0-9a-f]{64}$ ]] || block 'adapter digest must be lowercase SHA-256'
  [[ ${cfg[NETWORK_HOST]} =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$ ]] || block 'invalid network prerequisite host'
  [[ ${cfg[MIN_DISK_GIB]} =~ ^[1-9][0-9]{0,3}$ ]] || block 'MIN_DISK_GIB must be a positive integer'
  [[ ${cfg[REQUIRE_COMPOSE]} == 0 || ${cfg[REQUIRE_COMPOSE]} == 1 ]] || block 'REQUIRE_COMPOSE must be 0 or 1'
  inside "${cfg[ADAPTER_PATH]}" "$etc_root/adapters" || block 'adapter path is outside the approved adapter directory'
  secure_file "${cfg[ADAPTER_PATH]}" 'adapter file' 700
  [[ $(sha256sum "${cfg[ADAPTER_PATH]}" | cut -d' ' -f1) == "${cfg[ADAPTER_SHA256]}" ]] || block 'adapter digest does not match the protected regular file'
  case ${cfg[CREDENTIAL_PROVIDER]} in
    file)
      inside "${cfg[CREDENTIAL_REF]}" "$etc_root/credentials" || block 'credential reference is outside the approved credential directory'
      [[ ! -L ${cfg[CREDENTIAL_REF]} && -f ${cfg[CREDENTIAL_REF]} ]] || block 'credential reference must be a regular file, not a symlink'
      [[ ${cfg[CREDENTIAL_REF]} == "$(realpath -m -- "${cfg[CREDENTIAL_REF]}")" && $(realpath -e -- "${cfg[CREDENTIAL_REF]}") == "${cfg[CREDENTIAL_REF]}" ]] || block 'credential reference contains a symlink or non-canonical component'
      [[ $(stat -c '%u:%a' "${cfg[CREDENTIAL_REF]}") == "$expected_uid:600" ]] || block 'credential file must be owner-only mode 0600'
      ;;
    external)
      [[ ${cfg[CREDENTIAL_REF]} =~ ^external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}$ ]] || block 'invalid external secret-manager adapter reference'
      ;;
    *) block 'CREDENTIAL_PROVIDER must be file or external' ;;
  esac
  validate_evidence
  validate_production_gate
  local stop_err
  stop_err=$(python3 "$repo_root/scripts/deployer_adapter.py" validate-stop-policy --policy "$config" 2>&1 >/dev/null) || block "${stop_err#ERROR: }"
}

validate_production_gate() {
  local key
  if [[ "$environment" != production ]]; then
    [[ ! -v 'cfg[PRODUCTION_AUTHORIZATION_EVIDENCE_PATH]' ]] || block 'production authorization evidence is forbidden outside production'
    return
  fi
  [[ -v 'cfg[PRODUCTION_AUTHORIZATION_EVIDENCE_PATH]' ]] || block 'production requires separate authorization evidence'
  inside "${cfg[PRODUCTION_AUTHORIZATION_EVIDENCE_PATH]}" "$etc_root/evidence" || block 'production authorization evidence is outside the approved evidence directory'
  secure_file "${cfg[PRODUCTION_AUTHORIZATION_EVIDENCE_PATH]}" 'production authorization evidence'
  parse_file "${cfg[PRODUCTION_AUTHORIZATION_EVIDENCE_PATH]}" production_gate 'production authorization evidence' 'SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE AUTHORIZED_BY GATE_ID AUTHORIZED_AT'
  for key in SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE AUTHORIZED_BY GATE_ID AUTHORIZED_AT; do
    [[ -v "production_gate[$key]" ]] || block "production authorization evidence is missing $key"
  done
  [[ ${production_gate[SCHEMA_VERSION]} == 1 && ${production_gate[ENVIRONMENT]} == production ]] || block 'production authorization evidence has the wrong scope'
  for key in TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE; do [[ ${production_gate[$key]} == "${cfg[$key]}" ]] || block "production authorization evidence does not match exact $key"; done
  [[ ${production_gate[AUTHORIZED_BY]} =~ ^[A-Za-z0-9._:@/-]{1,128}$ && ${production_gate[GATE_ID]} =~ ^[A-Za-z0-9._:@/-]{1,128}$ ]] || block 'production authorization identity is malformed'
  valid_utc "${production_gate[AUTHORIZED_AT]}" || block 'production authorization timestamp must be UTC RFC3339'
}

validate_evidence() {
  local allowed='SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID APPROVED_AT'
  inside "${cfg[APPROVAL_EVIDENCE_PATH]}" "$etc_root/evidence" || block 'approval evidence is outside the approved evidence directory'
  secure_file "${cfg[APPROVAL_EVIDENCE_PATH]}" 'approval evidence'
  parse_file "${cfg[APPROVAL_EVIDENCE_PATH]}" approval 'approval evidence' "$allowed"
  local key
  for key in SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID APPROVED_AT; do
    [[ -v "approval[$key]" ]] || block "approval evidence is missing $key"
  done
  [[ ${approval[SCHEMA_VERSION]} == 1 ]] || block 'unsupported approval evidence schema'
  for key in ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE; do
    [[ ${approval[$key]} == "${cfg[$key]}" ]] || block "approval evidence does not match exact $key"
  done
  [[ ${approval[APPROVAL_IDENTITY]} =~ ^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$ && ${approval[POLICY_IDENTITY]} =~ ^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$ && ${approval[APPROVAL_ID]} =~ ^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$ ]] || block 'approval identity is malformed'
  valid_utc "${approval[APPROVED_AT]}" || block 'approval timestamp must be UTC RFC3339'
  case ${cfg[APPROVAL_PROVIDER]} in
    manual-exact-head|external-exact-head) ;;
    github-environment)
      [[ -v 'cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]' ]] || block 'GitHub Environment approval requires capability evidence'
      inside "${cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]}" "$etc_root/evidence" || block 'capability evidence is outside the approved evidence directory'
      secure_file "${cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]}" 'GitHub capability evidence'
      parse_file "${cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]}" capability 'capability evidence' 'SCHEMA_VERSION ENVIRONMENT TARGET_ID ENVIRONMENT_PROTECTION EXACT_HEAD CAPABILITY_ID CHECKED_AT'
      [[ ${capability[ENVIRONMENT]:-} == "${cfg[ENVIRONMENT]}" && ${capability[TARGET_ID]:-} == "${cfg[TARGET_ID]}" ]] || block 'GitHub Environment capability evidence does not match this installation'
      [[ ${capability[SCHEMA_VERSION]:-} == 1 && ${capability[ENVIRONMENT_PROTECTION]:-} == verified && ${capability[EXACT_HEAD]:-} == "${cfg[SOURCE_COMMIT]}" ]] || block 'GitHub Environment capability evidence is not exact-head verified'
      if [[ ! ${capability[CAPABILITY_ID]:-} =~ ^[A-Za-z0-9._:@/-]{1,128}$ ]] || ! valid_utc "${capability[CHECKED_AT]:-}"; then block 'GitHub Environment capability evidence is missing identity or UTC time'; fi
      ;;
    *) block 'unsupported approval provider' ;;
  esac
  inside "${cfg[CHECKPOINT_EVIDENCE_PATH]}" "$etc_root/evidence" || block 'checkpoint evidence is outside the approved evidence directory'
  secure_file "${cfg[CHECKPOINT_EVIDENCE_PATH]}" 'checkpoint evidence'
  parse_file "${cfg[CHECKPOINT_EVIDENCE_PATH]}" checkpoint 'checkpoint evidence' 'SCHEMA_VERSION ENVIRONMENT TARGET_ID CHECKPOINT_ID RECORDED_AT'
  [[ ${checkpoint[SCHEMA_VERSION]:-} == 1 && ${checkpoint[ENVIRONMENT]:-} == "$environment" && ${checkpoint[TARGET_ID]:-} == "$target" ]] || block 'checkpoint evidence does not match the explicit environment and target'
  if [[ ! ${checkpoint[CHECKPOINT_ID]:-} =~ ^[A-Za-z0-9._:@/-]{1,128}$ ]] || ! valid_utc "${checkpoint[RECORDED_AT]:-}"; then block 'checkpoint evidence is malformed'; fi
}

require_host() {
  local command os_id os_version available required systemd_state disk_path canonical
  # Docker checks must target the host's local daemon, not an operator shell's
  # remote DOCKER_HOST or selected context.
  DOCKER_HOST=unix://${cfg[DOCKER_SOCKET]:-$(root_path /run/docker.sock)}
  export DOCKER_HOST
  unset DOCKER_CONTEXT
  for command in bash awk base64 cut sort stat sha256sum readlink realpath install cmp mv cp rm mkdir mktemp chmod chown ln flock kill timeout env git python3 docker systemctl systemd-run systemd-analyze systemd-inhibit timedatectl curl df date; do
    command -v "$command" >/dev/null || block "$command is required"
  done
  [[ "$testing" == 1 ]] || python3 "$repo_root/scripts/deployer_adapter.py" check "${cfg[DOCKER_SOCKET]}" || block 'a dedicated rootless Docker daemon is required'
  local os_release
  os_release=$(root_path /etc/os-release)
  if [[ -L "$os_release" ]]; then
    canonical=$(readlink -f -- "$os_release")
    [[ "$canonical" == "$(root_path /usr/lib/os-release)" ]] || block 'supported Linux os-release metadata is missing'
    os_release=$canonical
  fi
  [[ -f "$os_release" && ! -L "$os_release" ]] || block 'supported Linux os-release metadata is missing'
  os_id=$(awk -F= '$1=="ID" {gsub(/"/,"",$2); print $2}' "$os_release")
  os_version=$(awk -F= '$1=="VERSION_ID" {gsub(/"/,"",$2); print $2}' "$os_release")
  [[ "$os_id" == debian && "$os_version" =~ ^(12|13)(\.|$) || "$os_id" == ubuntu && "$os_version" =~ ^(22\.04|24\.04)$ ]] || block 'unsupported Linux distribution or release'
  [[ -d $(root_path /run/systemd/system) ]] || block 'systemd is not the active init system'
  systemd_state=$(systemctl is-system-running 2>/dev/null || true)
  [[ "$systemd_state" == running || "$systemd_state" == degraded ]] || block 'systemd is unavailable'
  docker info >/dev/null 2>&1 || block 'Docker Engine is unavailable'
  [[ ${cfg[REQUIRE_COMPOSE]} != 1 ]] || docker compose version >/dev/null 2>&1 || block 'Docker Compose v2 is required but unavailable'
  [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]] || block 'host time is not synchronized'
  disk_path=$state_root
  while [[ ! -e "$disk_path" ]]; do disk_path=$(dirname "$disk_path"); done
  available=$(df -Pk "$disk_path" | awk 'NR==2 {print $4}')
  required=$((cfg[MIN_DISK_GIB] * 1024 * 1024))
  ((available >= required)) || block 'insufficient deployer disk capacity'
  if [[ "$testing" != 1 || ${CI_FLEET_DEPLOYER_TEST_NETWORK:-} != ok ]]; then
    printf '%s\n' "${cfg[NETWORK_HOST]}" | python3 -c 'import socket,sys; socket.getaddrinfo(sys.stdin.readline().strip(), 443)' >/dev/null 2>&1 || block 'network prerequisite DNS lookup failed'
  fi
  printf 'url = "https://%s/"\nconnect-timeout = 5\nmax-time = 10\nhead\nsilent\n' "${cfg[NETWORK_HOST]}" | curl --config - >/dev/null 2>&1 || block 'network prerequisite HTTPS check failed'
  reject_mixed_role
}

require_maintenance_host() {
  # Docker checks must target the host's local daemon, not an operator shell's
  # remote DOCKER_HOST or selected context.
  DOCKER_HOST=unix://${cfg[DOCKER_SOCKET]:-$(root_path /run/docker.sock)}
  export DOCKER_HOST
  unset DOCKER_CONTEXT
  local command
  for command in bash awk cut stat sha256sum readlink realpath install cp rm mkdir mktemp chmod chown ln mv flock kill timeout env python3 systemctl systemd-run systemd-analyze date; do
    command -v "$command" >/dev/null || block "$command is required for maintenance"
  done
  [[ -d "$systemd_root" && ! -L "$systemd_root" ]] || block 'systemd unit directory is unavailable'
}

reject_other_role_state() {
  local unit path runner_unit output loaded_unit inventory_status
  local -a controller_units=(ci-fleet-health.service ci-fleet-health.timer ci-fleet-reconcile.service ci-fleet-reconcile.timer ci-fleet-cleanup.service ci-fleet-cleanup.timer ci-fleet-drift.service ci-fleet-drift.timer ci-fleet-capacity.service ci-fleet-capacity.timer actions.runner.service)
  for path in "$(root_path /opt/ci-fleet-tester)" "$(root_path /etc/ci-fleet-tester)" "$(root_path /var/lib/ci-fleet-tester)" "$systemd_root"/ci-fleet-tester*; do
    [[ ! -e "$path" && ! -L "$path" ]] || block 'tester host state is present'
  done
  for path in "$systemd_root/ci-fleet-status-receiver.service" "$(root_path /etc/ci-fleet-status)" "$(root_path /var/lib/ci-fleet-status)" "$(root_path /opt/ci-fleet-status)" "$(root_path /var/lib/ci-fleet-status-installer)"; do
    [[ ! -e "$path" && ! -L "$path" ]] || block 'status receiver state is present'
  done
  for unit in "${controller_units[@]}"; do
    [[ ! -e "$systemd_root/$unit" && ! -L "$systemd_root/$unit" && ! -L "$systemd_root/multi-user.target.wants/$unit" && ! -L "$systemd_root/timers.target.wants/$unit" ]] || block 'ordinary CI controller or runner state is present'
  done
  shopt -s nullglob
  for runner_unit in "$systemd_root"/actions.runner.*.service "$systemd_root"/multi-user.target.wants/actions.runner.*.service; do
    shopt -u nullglob
    [[ -n "$runner_unit" ]] && block 'ordinary GitHub Actions runner service is present'
  done
  shopt -u nullglob
  for path in "$(root_path /etc/ci-fleet/ci-fleet.env)" "$(root_path /etc/ci-fleet/host.env)" "$(root_path /etc/ci-fleet/secrets)" "$(root_path /opt/ci-fleet/current)" "$(root_path /var/lib/ci-fleet/install-state.json)" "$(root_path /var/lib/ci-fleet-observer)" "$systemd_root"/ci-fleet-observer*; do
    [[ ! -e "$path" && ! -L "$path" ]] || block 'ordinary CI controller or runner state is present'
  done
  inventory_status=0
  output=$(SYSTEMD_COLORS=0 systemctl list-unit-files --all --full --plain --no-legend --no-pager 2>&1) || inventory_status=$?
  # list-unit-files returns status 1 for an empty inventory without diagnostics.
  if ((inventory_status != 0)); then
    [[ $inventory_status == 1 && -z $output ]] || block 'systemd unit-file inventory failed'
  fi
  output+=$'\n'
  output+=$(SYSTEMD_COLORS=0 systemctl list-units --all --full --plain --no-legend --no-pager 2>&1) || block 'systemd loaded-unit inventory failed'
  while read -r loaded_unit _; do
    case "$loaded_unit" in
      ci-fleet-tester*) block 'tester host state is present' ;;
      ci-fleet-status-receiver.service) block 'status receiver state is present' ;;
      actions.runner.service|actions.runner.*.service|ci-fleet-observer*) block 'ordinary CI runner or observer service is present' ;;
    esac
    for unit in "${controller_units[@]}"; do
      [[ "$loaded_unit" != "$unit" ]] || block 'ordinary CI controller or runner state is present'
    done
  done <<<"$output"
}

reject_mixed_role() {
  local line output expected="deployer|${cfg[DEPLOYER_IDENTITY]}|${cfg[ENVIRONMENT]}|${cfg[TARGET_ID]}"
  reject_other_role_state
  output=$(docker ps -a --format '{{.ID}}|{{.Label "io.randomdevelopment.ci-fleet.role"}}|{{.Label "io.randomdevelopment.ci-fleet.identity"}}|{{.Label "io.randomdevelopment.ci-fleet.environment"}}|{{.Label "io.randomdevelopment.ci-fleet.target"}}') || block 'Docker workload inventory failed'
  while IFS= read -r line; do [[ -z "$line" || ${line#*|} == "$expected" ]] || block 'unrelated Docker workload is present'; done <<<"$output"
  output=$(docker network ls --filter type=custom --format '{{.ID}}|{{.Label "io.randomdevelopment.ci-fleet.role"}}|{{.Label "io.randomdevelopment.ci-fleet.identity"}}|{{.Label "io.randomdevelopment.ci-fleet.environment"}}|{{.Label "io.randomdevelopment.ci-fleet.target"}}') || block 'Docker network inventory failed'
  while IFS= read -r line; do [[ -z "$line" || ${line#*|} == "$expected" ]] || block 'incompatible custom Docker network is present'; done <<<"$output"
  output=$(docker volume ls --format '{{.Name}}|{{.Label "io.randomdevelopment.ci-fleet.role"}}|{{.Label "io.randomdevelopment.ci-fleet.identity"}}|{{.Label "io.randomdevelopment.ci-fleet.environment"}}|{{.Label "io.randomdevelopment.ci-fleet.target"}}') || block 'Docker volume inventory failed'
  while IFS= read -r line; do [[ -z "$line" || ${line#*|} == "$expected" ]] || block 'incompatible Docker volume is present'; done <<<"$output"
}

validate_checkout() {
  local head
  git_checkout() { git -c core.fsmonitor= -c core.hooksPath=/dev/null -C "$repo_root" "$@"; }
  head=$(git_checkout --no-replace-objects rev-parse 'HEAD^{commit}') || block 'installer checkout is not Git-authored'
  [[ "$head" == "$core_ref" ]] || block 'CORE_REF must equal the exact reviewed checkout HEAD'
  if [[ "$testing" != 1 ]]; then
    git_checkout diff --quiet HEAD -- scripts/install-deployer.sh scripts/deployer-runtime.sh scripts/deployer_adapter.py deploy/deployer || block 'reviewed deployer inputs differ from HEAD'
  fi
  # Pin the reviewed inputs before any privileged copy: copy the worktree
  # bytes once into a root-controlled snapshot outside managed state, then
  # require each copied file's Git blob identity to equal the pinned commit's
  # tree entry. The commit SHA is content-addressed, so no mutation of the
  # worktree, refs, or loose objects can substitute bytes under $head.
  local path blob tree_listing
  checkout_snapshot=$(mktemp -d)
  chmod 0700 "$checkout_snapshot"
  install -d -m 0700 "$checkout_snapshot/scripts" "$checkout_snapshot/deploy/deployer"
  install -m 0755 "$repo_root/scripts/install-deployer.sh" "$repo_root/scripts/deployer-runtime.sh" "$repo_root/scripts/deployer_adapter.py" "$checkout_snapshot/scripts/"
  local entry
  for entry in "$repo_root"/deploy/deployer/*; do
    [[ -f "$entry" && ! -L "$entry" ]] || block 'deployer unit source contains an unsafe or untracked entry'
    install -m 0644 "$entry" "$checkout_snapshot/deploy/deployer/"
  done
  tree_listing=$(git_checkout --no-replace-objects ls-tree -r "$head" -- scripts/install-deployer.sh scripts/deployer-runtime.sh scripts/deployer_adapter.py deploy/deployer) || block 'reviewed commit tree is unreadable'
  [[ -n $tree_listing ]] || block 'reviewed commit tree is unreadable'
  while read -r _ _ blob path; do
    [[ $blob == "$(git hash-object "$checkout_snapshot/$path")" ]] || block "checkout input $path differs from the reviewed commit"
  done <<<"$tree_listing"
  # The snapshot must contain exactly the reviewed entries: any extra copied
  # path (for example an untracked symlink target) is unreviewed content.
  local snapshot_listing
  snapshot_listing=$(cd "$checkout_snapshot" && find scripts deploy -type f | sort)
  [[ $snapshot_listing == "$(awk '{print $4}' <<<"$tree_listing" | sort)" ]] || block 'checkout snapshot contains unreviewed entries'
  repo_root=$checkout_snapshot
  unit_source=$repo_root/deploy/deployer
}

active_deployment() {
  local pid started now boot_id start_time live_start
  [[ -f "$active_operation" && ! -L "$active_operation" ]] || return 1
  pid=$(awk -F= '$1=="pid" {print $2}' "$active_operation")
  started=$(awk -F= '$1=="started_at" {print $2}' "$active_operation")
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$started" =~ ^[0-9]+$ ]] || return 0
  if kill -0 "$pid" 2>/dev/null; then
    if [[ "$testing" == 1 ]]; then
      [[ -n ${CI_FLEET_DEPLOYER_TEST_LIVE_PID:-} && $pid == "$CI_FLEET_DEPLOYER_TEST_LIVE_PID" ]] && return 0
      return 1
    fi
    boot_id=$(awk -F= '$1=="boot_id" {print $2}' "$active_operation")
    start_time=$(awk -F= '$1=="start_time" {print $2}' "$active_operation")
    if [[ -n $boot_id && -n $start_time ]]; then
      [[ $boot_id == "$(</proc/sys/kernel/random/boot_id)" ]] || return 1
      live_start=$(awk '{print $22}' /proc/"$pid"/stat 2>/dev/null)
      [[ -n $live_start ]] || return 0
      [[ $live_start == "$start_time" ]] || return 1
    fi
    return 0
  fi
  now=$(date +%s)
  ((started <= now)) || return 0
  ((now - started <= 3600)) || return 1
  return 0
}

release_complete() {
  local release=$1 stored actual unit entry dir
  [[ -d "$release" && ! -L "$release" && $(stat -c '%u:%a' "$release") == "$expected_uid:755" && -x "$release/scripts/install-deployer.sh" && -x "$release/scripts/deployer-runtime.sh" ]] || return 1
  for dir in "$release/scripts" "$release/deploy" "$release/deploy/deployer"; do [[ -d "$dir" && ! -L "$dir" && $(stat -c '%u:%a' "$dir") == "$expected_uid:755" ]] || return 1; done
  for entry in "$release/scripts/install-deployer.sh" "$release/scripts/deployer-runtime.sh" "$release/scripts/deployer_adapter.py"; do [[ ! -L "$entry" && $(stat -c '%u:%a' "$entry") == "$expected_uid:755" ]] || return 1; done
  [[ -f "$release/.ci-fleet-tree-sha256" ]] || return 1
  stored=$(<"$release/.ci-fleet-tree-sha256")
  actual=$(cd "$release" && sha256sum scripts/install-deployer.sh scripts/deployer-runtime.sh scripts/deployer_adapter.py deploy/deployer/* | sha256sum | cut -d' ' -f1)
  [[ "$stored" == "$actual" ]] || return 1
  for unit in "${unit_names[@]}"; do [[ -f "$release/deploy/deployer/$unit" && ! -L "$release/deploy/deployer/$unit" && $(stat -c '%u:%a' "$release/deploy/deployer/$unit") == "$expected_uid:644" ]] || return 1; done
}

state_matches() {
  [[ -f "$state_file" && ! -L "$state_file" && $(stat -c '%u:%a' "$state_file") == "$expected_uid:600" ]] || return 1
  [[ -f "$active_policy" && ! -L "$active_policy" && $(stat -c '%u:%a' "$active_policy") == "$expected_uid:600" && $(cmp -s "$config" "$active_policy"; echo $?) == 0 ]] || return 1
  printf '%s\n' "$core_ref" "$environment" "$target" "${cfg[DEPLOYER_IDENTITY]}" "${cfg[SOURCE_COMMIT]}" "$artifact" "${approval[APPROVAL_ID]}" "${approval[APPROVAL_IDENTITY]}" "${approval[POLICY_IDENTITY]}" "${cfg[APPROVAL_PROVIDER]}" "${checkpoint[CHECKPOINT_ID]}" | python3 -c '
import json, sys
try: value=json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError): raise SystemExit(1)
keys=("core_ref","environment","target","deployer_identity","source_commit","artifact","approval_id","approval_identity","policy_identity","approval_provider","checkpoint_id")
expected=[line.rstrip("\n") for line in sys.stdin]
raise SystemExit(0 if all(value.get(k)==v for k,v in zip(keys,expected)) else 1)
' "$state_file"
}

units_match() {
  local unit
  for unit in "${unit_names[@]}"; do
    [[ -f "$systemd_root/$unit" && ! -L "$systemd_root/$unit" && $(stat -c '%u:%a' "$systemd_root/$unit") == "$expected_uid:644" ]] || return 1
    cmp -s "$unit_source/$unit" "$systemd_root/$unit" || return 1
    [[ ! -e "$systemd_root/$unit.d" && ! -L "$systemd_root/$unit.d" ]] || return 1
  done
  for unit in "${timer_names[@]}"; do [[ $(systemctl is-enabled "$unit" 2>/dev/null) == enabled ]] && systemctl is-active "$unit" >/dev/null 2>&1 || return 1; done
}

current_matches() {
  local target_path=$releases/$core_ref
  [[ -L "$current" && $(readlink "$current") == "releases/$core_ref" ]] || return 1
  release_complete "$target_path"
}

managed_boundaries_match() {
  local path mode
  for path in "$install_root:755" "$releases:755" "$state_root:700" "$lock_root:700" "$log_root:700"; do
    mode=${path##*:}; path=${path%:*}
    [[ -d "$path" && ! -L "$path" && $(stat -c '%u:%a' "$path") == "$expected_uid:$mode" ]] || return 1
  done
  [[ -d "$systemd_root" && ! -L "$systemd_root" && $(stat -c %u "$systemd_root") == "$expected_uid" ]] || return 1
  mode=$(stat -c %a "$systemd_root")
  (((8#$mode & 8#022) == 0))
}

converged() {
  [[ -e "$deployed_current" || -L "$deployed_current" ]] || return 1
  (load_deployed_snapshot) >/dev/null 2>&1 || return 1
  managed_boundaries_match && current_matches && state_matches && units_match
}

acquire_role_lock() {
  [[ ! -L "$state_root" && ( ! -e "$state_root" || -d "$state_root" ) ]] || block 'managed state boundary is unsafe'
  exec 9<"$lock_root"
  flock -n 9 || block 'another deployer installer operation is running'
  # Role admission is serialized across the controller and deployer installers:
  # both flock this shared path for their whole mutating run.
  install -d -m 0755 "$(root_path /run)"
  exec 8>"$(root_path /run/ci-fleet-role-admission.lock)"
  flock -n 8 || block 'another ci-fleet role installation is already running'
  reject_other_role_state
}

acquire_lock() {
  local path
  if [[ $mode == drain && ( ! -d $state_root || ! -f $state_file || ! -L $current ) ]]; then
    block 'drain requires an installed deployer'
  fi
  secure_directory "$lock_root" 700 1
  acquire_role_lock
  if [[ $mode == uninstall ]]; then
    for path in "$observer" "$observer_stage" "$observer_store" "${observer_units[@]/#/$systemd_root/}"; do
      [[ ! -e $path && ! -L $path ]] || block 'disable the deployer observer before uninstalling'
    done
  fi
  if [[ -e $log_root/pending-consumption.json || -L $log_root/pending-consumption.json ]]; then
    python3 "$repo_root/scripts/deployer_adapter.py" consumption --store "$log_root" || block 'approval consumption recovery failed'
  fi
  [[ ! -e "$state_root/.adapter-recovery/pending-unit" && ! -L "$state_root/.adapter-recovery/pending-unit" ]] || block 'interrupted runtime adapter requires operator recovery'
  [[ ! -L "$active_operation" ]] || block 'active operation marker is an unsafe symlink'
  if [[ -e "$active_operation" && ! -f "$active_operation" ]]; then block 'active operation marker has an unsafe type'; fi
  if [[ -e "$active_operation" ]] && ! active_deployment; then
    [[ ! -L "$active_operation" && -f "$active_operation" && $(stat -c '%u:%a' "$active_operation") == "$expected_uid:600" ]] || block 'stale operation state is unsafe'
    rm -f "$active_operation"
  fi
  if [[ -d "$releases" ]]; then
    secure_directory "$install_root" 755 0
    secure_directory "$releases" 755 0
    shopt -s nullglob
    for path in "$releases"/."$core_ref".staging.*; do
      [[ ! -L "$path" && -d "$path" && $(stat -c '%u:%a' "$path") == "$expected_uid:755" ]] || block 'interrupted release staging state is unsafe'
      rm -rf -- "$path"
    done
    shopt -u nullglob
  fi
  if [[ -e "$transaction_root" || -L "$transaction_root" ]]; then
    secure_directory "$install_root" 755 0 || return
    secure_directory "$transaction_root" 700 0 || return
  fi
  shopt -s nullglob
  for path in "$state_root"/.transaction-preparing.* "$transaction_root"/.transaction-preparing.*; do
    [[ ! -L "$path" && -d "$path" && $(stat -c '%u:%a' "$path") == "$expected_uid:700" ]] || block 'incomplete transaction preparation is unsafe'
    rm -rf -- "$path"
  done
  shopt -u nullglob
  recover_interrupted_transaction
  recover_adapter_guard
  if [[ -e "$state_root" ]]; then secure_directory "$state_root" 700 0 || block 'managed state boundary is unsafe'; fi
}

acquire_check_lock() {
  [[ -d "$lock_root" && ! -L "$lock_root" && $(stat -c '%u:%a' "$lock_root") == "$expected_uid:700" ]] || block 'installed deployer lock boundary is absent or unsafe'
  if [[ -e "$active_operation" || -L "$active_operation" ]]; then
    [[ -f "$active_operation" && ! -L "$active_operation" ]] || block 'active operation marker has an unsafe type'
  fi
  exec 9<"$lock_root"
  flock -n 9 || block 'another deployer operation is running'
  [[ ! -e $adapter_guard && ! -L $adapter_guard ]] || block 'interrupted installer adapter requires mutating recovery'
  [[ ! -e "$state_root/.adapter-recovery/pending-unit" && ! -L "$state_root/.adapter-recovery/pending-unit" ]] || block 'interrupted runtime adapter requires operator recovery'
}

begin_transaction() {
  local name path current_target transaction_name transaction_ready deployed_target enabled_state systemd_mode
  [[ -d "$systemd_root" && ! -L "$systemd_root" && $(stat -c %u "$systemd_root") == "$expected_uid" ]] || block 'systemd unit directory has an unsafe owner or type'
  systemd_mode=$(stat -c %a "$systemd_root")
  (((8#$systemd_mode & 8#022) == 0)) || block 'systemd unit directory is group- or world-writable'
  [[ -d "$install_root" && ! -L "$install_root" && $(stat -c '%u:%a' "$install_root") == "$expected_uid:755" ]] || block 'managed install boundary has an unsafe owner, mode, or type'
  for name in install-state.json active-policy.conf last-known-good.json last-known-good-policy.conf; do
    path=$state_root/$name
    [[ ! -e "$path" && ! -L "$path" ]] || [[ -f "$path" && ! -L "$path" && $(stat -c '%u:%a' "$path") == "$expected_uid:600" ]] || block 'managed transaction state has an unsafe type, owner, or mode'
  done
  if [[ -L "$current" ]]; then
    current_target=$(readlink "$current")
    [[ "$current_target" =~ ^releases/[0-9a-f]{40}$ ]] || block 'current release pointer is unsafe'
  elif [[ -e "$current" ]]; then block 'current release pointer has an unsafe type'
  fi
  for name in "${unit_names[@]}"; do
    path=$systemd_root/$name
    [[ ! -e "$path" && ! -L "$path" ]] || [[ -f "$path" && ! -L "$path" && $(stat -c '%u:%a' "$path") == "$expected_uid:644" ]] || block 'managed systemd unit has an unsafe owner, mode, or type'
  done
  secure_directory "$transaction_root" 700 1
  transaction_dir=$(mktemp -d "$transaction_root/.transaction-preparing.XXXXXX")
  transaction_preparing=1
  chmod 0700 "$transaction_dir"
  transaction_kind=convergence
  [[ $mode != rollback ]] || transaction_kind=rollback
  printf '%s\n' "$transaction_kind" >"$transaction_dir/kind"
  chmod 0600 "$transaction_dir/kind"
  install -d -m 0700 "$transaction_dir/units" "$transaction_dir/state"
  for name in install-state.json active-policy.conf last-known-good.json last-known-good-policy.conf; do
    path=$state_root/$name
    if [[ -f "$path" ]]; then
      install -m 0600 "$path" "$transaction_dir/state/$name"
      printf '%s\n' "$name" >>"$transaction_dir/state-present"
    fi
  done
  [[ -z ${current_target:-} ]] || printf '%s\n' "$current_target" >"$transaction_dir/current-target"
  for name in "${unit_names[@]}"; do
    path=$systemd_root/$name
    if [[ -f "$path" ]]; then
      install -m 0644 "$path" "$transaction_dir/units/$name"
      printf '%s\n' "$name" >>"$transaction_dir/units-present"
    fi
  done
  for name in "${timer_names[@]}"; do
    enabled_state=$(systemctl is-enabled "$name" 2>/dev/null) || enabled_state=
    if [[ $enabled_state == enabled ]]; then printf '%s\n' "$name" >>"$transaction_dir/timers-enabled"; fi
    if [[ $enabled_state == enabled-runtime ]]; then printf '%s\n' "$name" >>"$transaction_dir/timers-enabled-runtime"; fi
    if systemctl is-active "$name" >/dev/null 2>&1; then printf '%s\n' "$name" >>"$transaction_dir/timers-active"; fi
  done
  if [[ -L "$deployed_current" ]]; then
    deployed_target=$(readlink "$deployed_current")
    [[ "$deployed_target" =~ ^\.snapshot\.[A-Za-z0-9._-]+$ ]] || block 'deployed snapshot pointer is unsafe'
    printf '%s\n' "$deployed_target" >"$transaction_dir/deployed-target"
  elif [[ -e "$deployed_current" ]]; then block 'deployed snapshot pointer has an unsafe type'
  else printf 'absent\n' >"$transaction_dir/deployed-target"
  fi
  install -d -m 0700 "$transaction_dir/deployed" "$transaction_dir/retained"
  if [[ -n ${deployed_target:-} ]]; then
    secure_directory "$deployed_root/$deployed_target" 700 0 || block 'deployed snapshot is missing'
    for name in policy.conf state.json; do
      secure_file "$deployed_root/$deployed_target/$name" 'deployed snapshot backup'
      install -m 0600 "$deployed_root/$deployed_target/$name" "$transaction_dir/deployed/$name"
    done
  fi
  for name in request.conf last-request.conf drained; do
    path=$state_root/$name
    if [[ -e "$path" || -L "$path" ]]; then
      secure_file "$path" 'retained deployer state'
      install -m 0600 "$path" "$transaction_dir/retained/$name"
    fi
  done
  install -d -m 0700 "$transaction_dir/log" "$transaction_dir/log/consumed-requests"
  if [[ -e "$log_root/audit.log" || -L "$log_root/audit.log" ]]; then
    secure_file "$log_root/audit.log" 'audit log'
    install -m 0600 "$log_root/audit.log" "$transaction_dir/log/audit.log"
  fi
  if [[ -e "$log_root/consumed-requests" || -L "$log_root/consumed-requests" ]]; then
    secure_directory "$log_root/consumed-requests" 700 0 || block 'consumed request ledger is unsafe'
    for path in "$log_root/consumed-requests"/*; do
      [[ -e "$path" || -L "$path" ]] || continue
      [[ ${path##*/} =~ ^(approval-)?[0-9a-f]{64}$ ]] || block 'consumed request identity is unsafe'
      secure_file "$path" 'consumed request marker'
      [[ ! -s "$path" ]] || block 'consumed request marker must be empty'
      install -m 0600 "$path" "$transaction_dir/log/consumed-requests/${path##*/}"
    done
  fi
  transaction_name=${transaction_dir##*/}
  transaction_ready=$transaction_root/.transaction.${transaction_name#.transaction-preparing.}
  sync -f "$transaction_dir" 2>/dev/null || sync "$transaction_dir" 2>/dev/null || block 'prepared recovery journal is not durable'
  mv "$transaction_dir" "$transaction_ready"
  transaction_dir=$transaction_ready
  sync -f "$transaction_root" 2>/dev/null || sync "$transaction_root" 2>/dev/null || block 'published recovery journal is not durable'
  transaction_preparing=0
  install -d -m 0700 "$transaction_dir/commit"
  rollback_commit_file=$transaction_dir/commit/application-rollback-committed
  sync -f "$transaction_dir" 2>/dev/null || block 'rollback commit boundary is not durable'
}

restore_state_directory() {
  local path=$1
  [[ ! -L "$path" && $(realpath -m -- "$path") == "$path" ]] || return 1
  if [[ ! -e "$path" ]]; then install -d -m 0700 "$path" || return; fi
  [[ -d "$path" && $(realpath -e -- "$path") == "$path" ]] || return 1
  chown "$expected_uid" "$path" || return
  chmod 0700 "$path"
}

restore_adapter_state() {
  local name target_value path
  restore_state_directory "$state_root" || block 'state restore directory is unsafe'
  if [[ -f "$transaction_dir/deployed-target" ]]; then
    target_value=$(<"$transaction_dir/deployed-target")
    if [[ "$target_value" == absent ]]; then
      rm -f -- "$deployed_current" || return
    else
      if [[ -d "$transaction_dir/deployed" ]]; then
        restore_state_directory "$deployed_root" || block 'deployed restore directory is unsafe'
        restore_state_directory "$deployed_root/$target_value" || block 'snapshot restore directory is unsafe'
        for name in policy.conf state.json; do
          secure_file "$transaction_dir/deployed/$name" 'transaction deployed snapshot backup' || return
          [[ ! -L "$deployed_root/$target_value/$name" && ( ! -e "$deployed_root/$target_value/$name" || -f "$deployed_root/$target_value/$name" ) ]] || block 'deployed snapshot restore target is unsafe'
          install -T -m 0600 "$transaction_dir/deployed/$name" "$deployed_root/$target_value/$name" || return
        done
      fi
      rm -f -- "$deployed_current" || return
      ln -s "$target_value" "$deployed_current" || return
    fi
  fi
  if [[ -f "$transaction_dir/deployed-created" ]]; then
    target_value=$(<"$transaction_dir/deployed-created")
    [[ $target_value =~ ^\.snapshot\.[A-Za-z0-9._-]+$ ]] || block 'transaction created snapshot name is unsafe'
    if [[ ! -e $deployed_current && ! -L $deployed_current ]] || [[ $(readlink "$deployed_current" 2>/dev/null) != "$target_value" ]]; then
      [[ ! -d "$deployed_root/$target_value" || -L "$deployed_root/$target_value" ]] || rm -rf -- "${deployed_root:?}/$target_value"
    fi
  fi
  if [[ -d "$transaction_dir/retained" ]]; then
    for name in request.conf last-request.conf drained; do
      [[ ! -L "$state_root/$name" && ( ! -e "$state_root/$name" || -f "$state_root/$name" ) ]] || block 'retained state restore target is unsafe'
      if [[ -f "$transaction_dir/retained/$name" ]]; then
        install -T -m 0600 "$transaction_dir/retained/$name" "$state_root/$name" || return
      else
        rm -f -- "$state_root/$name" || return
      fi
    done
  fi
  if [[ -d "$transaction_dir/log" ]]; then
    restore_state_directory "$log_root" || block 'log restore directory is unsafe'
    restore_state_directory "$log_root/consumed-requests" || block 'ledger restore directory is unsafe'
    shopt -s dotglob nullglob
    for path in "$log_root/consumed-requests"/*; do
      if [[ -d "$path" && ! -L "$path" ]]; then
        shopt -u dotglob nullglob
        block 'consumed request restore target is unsafe'
      fi
      rm -f -- "$path" || return
    done
    shopt -u dotglob nullglob
    for path in "$transaction_dir/log/consumed-requests"/*; do
      [[ -e "$path" ]] || continue
      name=${path##*/}
      [[ ! -L "$log_root/consumed-requests/$name" && ( ! -e "$log_root/consumed-requests/$name" || -f "$log_root/consumed-requests/$name" ) ]] || block 'consumed request restore target is unsafe'
      install -T -m 0600 "$path" "$log_root/consumed-requests/$name" || return
    done
    [[ ! -L "$log_root/audit.log" && ( ! -e "$log_root/audit.log" || -f "$log_root/audit.log" ) ]] || block 'audit restore target is unsafe'
    if [[ -f "$transaction_dir/log/audit.log" ]]; then
      install -T -m 0600 "$transaction_dir/log/audit.log" "$log_root/audit.log" || return
    else
      rm -f -- "$log_root/audit.log" || return
    fi
    sync -f "$log_root" 2>/dev/null || return
  fi
}

restore_transaction() {
  local name target_value backed_up systemd_restore_mode journal_root=${transaction_dir%/*}
  [[ -n ${transaction_dir:-} && -d $transaction_dir ]] || return 1
  transaction_committed=1
  for name in kind units-present state-present timers-enabled timers-enabled-runtime timers-active current-target deployed-target deployed-created exclusive-stop.json; do
    [[ ! -e "$transaction_dir/$name" && ! -L "$transaction_dir/$name" ]] || [[ ! -L "$transaction_dir/$name" && -f "$transaction_dir/$name" ]] || block "transaction manifest $name has an unsafe type"
  done
  if [[ -f "$transaction_dir/units-present" ]]; then
    while IFS= read -r name; do
      [[ " ${unit_names[*]} " == *" $name "* && -f "$transaction_dir/units/$name" && ! -L "$transaction_dir/units/$name" ]] || block 'transaction unit manifest is unsafe'
    done <"$transaction_dir/units-present"
  fi
  if [[ -f "$transaction_dir/state-present" ]]; then
    while IFS= read -r name; do
      [[ " install-state.json active-policy.conf last-known-good.json last-known-good-policy.conf " == *" $name "* && -f "$transaction_dir/state/$name" && ! -L "$transaction_dir/state/$name" ]] || block 'transaction state manifest is unsafe'
    done <"$transaction_dir/state-present"
  fi
  for name in timers-enabled timers-enabled-runtime timers-active; do
    if [[ -f "$transaction_dir/$name" ]]; then
      while IFS= read -r target_value; do
        [[ " ${timer_names[*]} " == *" $target_value "* ]] || block 'transaction timer manifest is unsafe'
      done <"$transaction_dir/$name"
    fi
  done
  if [[ -f "$transaction_dir/current-target" ]]; then
    [[ $(<"$transaction_dir/current-target") =~ ^releases/[0-9a-f]{40}$ ]] || block 'transaction current pointer is unsafe'
  fi
  if [[ -f "$transaction_dir/deployed-target" ]]; then
    target_value=$(<"$transaction_dir/deployed-target")
    [[ "$target_value" == absent || "$target_value" =~ ^\.snapshot\.[A-Za-z0-9._-]+$ ]] || block 'transaction deployed pointer is unsafe'
  fi
  for name in units state; do
    [[ -d "$transaction_dir/$name" && ! -L "$transaction_dir/$name" ]] || block "transaction $name backup directory is unsafe"
    backed_up=$(cd "$transaction_dir/$name" && shopt -s nullglob; printf '%s\n' * | sort)
    if [[ -f "$transaction_dir/$name-present" ]]; then
      [[ $backed_up == "$(sort "$transaction_dir/$name-present")" ]] || block "transaction $name manifest does not match its backup directory"
    else
      [[ -z $backed_up ]] || block "transaction $name manifest is missing but backups remain"
    fi
  done
  # Older journals can lack these backups; new journals retain adapter-writable state.
  for name in deployed retained; do
    if [[ -e "$transaction_dir/$name" || -L "$transaction_dir/$name" ]]; then
      secure_directory "$transaction_dir/$name" 700 0 || return 1
      for backed_up in "$transaction_dir/$name"/*; do
        [[ -e "$backed_up" || -L "$backed_up" ]] || continue
        case "$name/${backed_up##*/}" in
          deployed/policy.conf|deployed/state.json|retained/request.conf|retained/last-request.conf|retained/drained) ;;
          *) block 'transaction retained state backup is unsafe' ;;
        esac
        secure_file "$backed_up" 'transaction retained state backup' || return
      done
    fi
  done
  if [[ -e "$transaction_dir/log" || -L "$transaction_dir/log" ]]; then
    secure_directory "$transaction_dir/log" 700 0 || return
    secure_directory "$transaction_dir/log/consumed-requests" 700 0 || return
    if [[ -e "$transaction_dir/log/audit.log" || -L "$transaction_dir/log/audit.log" ]]; then secure_file "$transaction_dir/log/audit.log" 'transaction audit backup' || return; fi
    for backed_up in "$transaction_dir/log/consumed-requests"/*; do
      [[ -e "$backed_up" || -L "$backed_up" ]] || continue
      [[ ${backed_up##*/} =~ ^(approval-)?[0-9a-f]{64}$ ]] || block 'transaction consumed request identity is unsafe'
      secure_file "$backed_up" 'transaction consumed request backup' || return
      [[ ! -s "$backed_up" ]] || block 'transaction consumed request backup must be empty'
    done
  fi
  # Validate the deployed-state boundary before any pointer mutation follows it.
  if [[ -e "$deployed_root" || -L "$deployed_root" ]]; then
    [[ -d "$deployed_root" && ! -L "$deployed_root" && $(stat -c '%u:%a' "$deployed_root") == "$expected_uid:700" ]] || block 'deployed snapshot directory is unsafe'
  fi
  [[ -d "$systemd_root" && ! -L "$systemd_root" && $(stat -c %u "$systemd_root") == "$expected_uid" ]] || block 'systemd unit directory has an unsafe owner or type'
  systemd_restore_mode=$(stat -c %a "$systemd_root")
  (((8#$systemd_restore_mode & 8#022) == 0)) || block 'systemd unit directory is group- or world-writable'
  [[ -d "$install_root" && ! -L "$install_root" && $(stat -c '%u:%a' "$install_root") == "$expected_uid:755" ]] || block 'managed install boundary has an unsafe owner, mode, or type'
  restore_state_directory "$state_root" || block 'state restore directory is unsafe'
  for name in "${timer_names[@]}"; do
    if [[ -e "$systemd_root/$name" || -L "$systemd_root/$name" ]] || systemctl is-enabled "$name" >/dev/null 2>&1 || systemctl is-active "$name" >/dev/null 2>&1; then
      systemctl disable --now "$name" >/dev/null 2>&1 || return
    fi
  done
  for name in "${unit_names[@]}"; do rm -f -- "$systemd_root/$name" || return; done
  if [[ -f "$transaction_dir/units-present" ]]; then
    while IFS= read -r name; do
      install -m 0644 "$transaction_dir/units/$name" "$systemd_root/$name" || return
    done <"$transaction_dir/units-present"
  fi
  for name in install-state.json active-policy.conf last-known-good.json last-known-good-policy.conf; do rm -f -- "$state_root/$name" || return; done
  if [[ -f "$transaction_dir/state-present" ]]; then
    while IFS= read -r name; do
      install -m 0600 "$transaction_dir/state/$name" "$state_root/$name" || return
    done <"$transaction_dir/state-present"
  fi
  rm -f -- "$current" "$install_root/.current.new" "$state_root/.install-state.new" "$active_policy.new" "$state_file.new" || return
  if [[ -f "$transaction_dir/current-target" ]]; then
    target_value=$(<"$transaction_dir/current-target")
    ln -s "$target_value" "$current" || return
  fi
  restore_adapter_state || return
  systemctl daemon-reload >/dev/null 2>&1 || return
  if [[ -f "$transaction_dir/timers-enabled" ]]; then
    while IFS= read -r name; do
      systemctl enable "$name" >/dev/null 2>&1 || return
    done <"$transaction_dir/timers-enabled"
  fi
  if [[ -f "$transaction_dir/timers-enabled-runtime" ]]; then
    while IFS= read -r name; do
      systemctl enable --runtime "$name" >/dev/null 2>&1 || return
    done <"$transaction_dir/timers-enabled-runtime"
  fi
  if [[ -f "$transaction_dir/timers-active" ]]; then
    while IFS= read -r name; do
      systemctl start "$name" >/dev/null 2>&1 || return
    done <"$transaction_dir/timers-active"
  fi
  # Restored state, pointer, and units may live on separate filesystems; make
  # them durable before the only recovery journal is deleted, then persist the
  # journal retirement itself.
  sync -f "$state_root" 2>/dev/null || block 'restored host state is not durable'
  sync -f "$install_root" 2>/dev/null || block 'restored install root is not durable'
  sync -f "$systemd_root" 2>/dev/null || block 'restored systemd boundary is not durable'
  [[ ${1:-} != keep ]] || return 0
  rm -rf -- "$transaction_dir" || return
  transaction_dir=
  sync -f "$journal_root" 2>/dev/null || block 'retired recovery journal is not durable'
}

recover_interrupted_transaction() {
  local candidates=() candidate pending_unit='' replacement_pending=0
  shopt -s nullglob
  candidates=("$state_root"/.transaction.* "$transaction_root"/.transaction.*)
  shopt -u nullglob
  ((${#candidates[@]} <= 1)) || block 'multiple interrupted installer transactions require operator recovery'
  ((${#candidates[@]} == 1)) || return 0
  candidate=${candidates[0]}
  [[ ! -L "$candidate" && -d "$candidate" && $(stat -c '%u:%a' "$candidate") == "$expected_uid:700" ]] || block 'interrupted installer transaction is unsafe'
  transaction_kind=convergence
  if [[ -e "$candidate/kind" || -L "$candidate/kind" ]]; then
    secure_file "$candidate/kind" 'transaction kind'
    transaction_kind=$(<"$candidate/kind")
    [[ $transaction_kind == convergence || $transaction_kind == rollback ]] || block 'transaction kind is unsafe'
  elif [[ $candidate == "$transaction_root/"* ]]; then
    block 'transaction kind is missing'
  elif [[ -e "$candidate/application-rollback-committed" || -L "$candidate/application-rollback-committed" ]]; then
    block 'legacy rollback marker requires operator recovery'
  fi
  if [[ $transaction_kind == rollback && ( -e "$candidate/exclusive-stop.json" || -L "$candidate/exclusive-stop.json" ) ]]; then
    secure_file "$candidate/exclusive-stop.json" 'rollback stop journal'
    sync_transaction_audit "$candidate"
    local stop_status_json stop_unresolved=0
    stop_status_json=$(python3 "$repo_root/scripts/deployer_adapter.py" stop-status --journal "$candidate/exclusive-stop.json" 2>/dev/null) || stop_unresolved=$?
    if [[ $mode != rollback ]] && python3 -c 'import json,sys; sys.exit(not json.load(sys.stdin).get("replacement_pending"))' <<<"$stop_status_json"; then
      local recovery_marker=$candidate/application-rollback-committed
      [[ ! -d $candidate/commit ]] || recovery_marker=$candidate/commit/application-rollback-committed
      if rollback_commit_marker_uncommitted "$recovery_marker"; then
        failure_next=reconcile-exclusive-stop
        block 'exclusive service exited and replacement is pending; rerun --rollback'
      fi
    fi
    if ((stop_unresolved == 0)); then
      if [[ -e "$candidate/adapter-unit" || -L "$candidate/adapter-unit" ]]; then
        failure_next=reconcile-exclusive-stop
        block 'rollback transaction has both an unresolved exclusive-service stop journal and an adapter unit guard; requires operator recovery'
      fi
      local r_env r_tgt r_svc r_cid r_reason
      IFS=$'\t' read -r r_env r_tgt r_svc r_cid r_reason < <(python3 -c 'import json,sys
try: d=json.loads(sys.stdin.read())
except Exception: d={}
print(d.get("environment","unknown"), d.get("target","unknown"), d.get("service","none"), d.get("container_id","none"), d.get("reason","unknown"), sep="\t")' <<<"$stop_status_json")
      if [[ $mode != rollback ]]; then
        failure_next=reconcile-exclusive-stop
        block "rollback exclusive-service stop requires reconciliation (environment=$r_env target=$r_tgt service=$r_svc container=$r_cid reason=$r_reason); rerun --rollback after the workload exits or with --force-stop-timeout"
      fi
      [[ -f "$candidate/state/last-known-good-policy.conf" ]] || block 'rollback transaction is missing retained policy for stop reconciliation'
      secure_file "$candidate/state/last-known-good-policy.conf" 'retained rollback policy'
      local -A rec_lkg=()
      parse_file "$candidate/state/last-known-good-policy.conf" rec_lkg 'retained rollback policy' "$config_keys"
      [[ -n ${rec_lkg[ENVIRONMENT]:-} && -n ${rec_lkg[TARGET_ID]:-} && -n ${rec_lkg[DEPLOYER_IDENTITY]:-} ]] || block 'retained rollback policy is missing target identity'
      [[ ${rec_lkg[ENVIRONMENT]} != production ]] || block 'production rollback is not authorized by the current accepted scope'
      cfg[ENVIRONMENT]=${rec_lkg[ENVIRONMENT]}
      cfg[TARGET_ID]=${rec_lkg[TARGET_ID]}
      cfg[DEPLOYER_IDENTITY]=${rec_lkg[DEPLOYER_IDENTITY]}
      [[ $testing == 1 || -v 'rec_lkg[DOCKER_SOCKET]' ]] || block 'retained rollback policy requires its dedicated Docker socket'
      DOCKER_HOST=unix://${rec_lkg[DOCKER_SOCKET]:-$(root_path /run/docker.sock)}
      export DOCKER_HOST
      unset DOCKER_CONTEXT
      reject_mixed_role
      check_unit_boundary
      local retained_units=$releases/${rec_lkg[CORE_REF]:-}/deploy/deployer
      if [[ ! ${rec_lkg[CORE_REF]:-} =~ ^[0-9a-f]{40}$ ]] || ! release_complete "$releases/${rec_lkg[CORE_REF]}"; then
        block 'retained rollback release is incomplete'
      fi
      systemd-analyze verify "${unit_names[@]/#/$retained_units/}" >/dev/null || die 'systemd unit verification failed before stop reconciliation'
      policy_adapter_operation "$candidate/state/last-known-good-policy.conf" validate 'retained rollback policy' || block 'last-known-good adapter validation failed before stop reconciliation'
      local -a rec_cmd=(python3 "$repo_root/scripts/deployer_adapter.py" stop-exclusive --reconcile --policy "$candidate/state/last-known-good-policy.conf" --journal "$candidate/exclusive-stop.json" --audit-log "$log_root/audit.log")
      if [[ -e "$candidate/state/active-policy.conf" || -L "$candidate/state/active-policy.conf" ]]; then
        secure_file "$candidate/state/active-policy.conf" 'retained active policy'
        rec_cmd+=(--incumbent-policy "$candidate/state/active-policy.conf")
      fi
      if ((force_stop_timeout == 1)); then
        rec_cmd+=(--force-stop-timeout)
      fi
      if [[ $testing != 1 ]]; then
        rec_cmd=(systemd-inhibit --what=shutdown:sleep --mode=block --who=ci-fleet-deployer --why='transactional rollback stop reconciliation is active' -- "${rec_cmd[@]}")
      fi
      local rec_rc=0
      secure_directory "$log_root" 700 1
      timeout --kill-after=5s 2850s "${rec_cmd[@]}" || rec_rc=$?
      sync_transaction_audit "$candidate"
      if ((rec_rc != 0)); then
        stop_status_json=$(python3 "$repo_root/scripts/deployer_adapter.py" stop-status --journal "$candidate/exclusive-stop.json" 2>/dev/null || true)
        IFS=$'\t' read -r r_env r_tgt r_svc r_cid r_reason < <(python3 -c 'import json,sys
try: d=json.loads(sys.stdin.read())
except Exception: d={}
print(d.get("environment","unknown"), d.get("target","unknown"), d.get("service","none"), d.get("container_id","none"), d.get("reason","unknown"), sep="\t")' <<<"$stop_status_json")
        failure_next=reconcile-exclusive-stop
        block "rollback exclusive-service stop still unresolved (environment=$r_env target=$r_tgt service=$r_svc container=$r_cid reason=$r_reason); resolve or pass --force-stop-timeout"
      fi
    fi
    stop_status_json=$(python3 "$repo_root/scripts/deployer_adapter.py" stop-status --journal "$candidate/exclusive-stop.json" 2>/dev/null || true)
    IFS=$'\t' read -r recovered_stop_escalation recovered_stop_elapsed_s < <(python3 -c 'import json,sys
try: d=json.loads(sys.stdin.read())
except Exception: d={}
val=float(d.get("total_elapsed_seconds",0.0))
print(d.get("escalation","none"), f"{val:.3f}", sep="\t")' <<<"$stop_status_json")
    if python3 -c 'import json,sys; sys.exit(not json.load(sys.stdin).get("replacement_pending"))' <<<"$stop_status_json"; then
      replacement_pending=1
    fi
  fi
  local candidate_marker=$candidate/application-rollback-committed
  if [[ -e "$candidate/commit" || -L "$candidate/commit" ]]; then
    secure_directory "$candidate/commit" 700 0 || block 'rollback commit directory is unsafe'
    candidate_marker=$candidate/commit/application-rollback-committed
  fi
  local health_guard=$candidate/rollback-health-unit
  if [[ -e $health_guard || -L $health_guard ]]; then
    rollback_commit_marker_safe "$candidate_marker" || block 'rollback health guard requires a committed rollback'
    secure_file "$health_guard" 'rollback health unit guard'
    local health_unit
    health_unit=$(<"$health_guard")
    adapter_unit_inactive "$health_unit" || block 'rollback health probe is still active or its status is unknown'
    retire_adapter_guard "$health_unit" "$candidate" health || block 'inactive rollback health probe could not be retired'
    rm -f -- "$health_guard" || return
    sync -f "$candidate" 2>/dev/null || return
  fi
  if [[ -e "$candidate/adapter-unit" || -L "$candidate/adapter-unit" ]]; then
    secure_file "$candidate/adapter-unit" 'adapter unit guard'
    pending_unit=$(<"$candidate/adapter-unit")
    [[ $pending_unit =~ ^ci-fleet-deployer-adapter-[0-9]+-[0-9]+\.service$ ]] || block 'adapter unit guard is unsafe'
    adapter_unit_inactive "$pending_unit" || block 'adapter service is still active or its status is unknown; retain the journal until it stops'
    if [[ $transaction_kind == rollback ]]; then
      local recovery_store=$state_root/.adapter-recovery
      if ! python3 "$repo_root/scripts/deployer_adapter.py" journal-complete --store "$recovery_store" "$pending_unit"; then
        [[ -f $recovery_store/$pending_unit/rollback-ready.json ]] || block 'rollback adapter journal completion is unverified; retain the transaction for operator recovery'
        [[ -f $recovery_store/$pending_unit/rollback-drained ]] || block 'rollback broker drain is unverified; retain the transaction for operator recovery'
        timeout --kill-after=5s 50s python3 "$repo_root/scripts/deployer_adapter.py" rollback-readiness --store "$recovery_store" "$pending_unit" ||
          block 'rollback adapter readiness is unverified; retain the transaction and retry --rollback after checking Docker health'
      fi
    fi
  fi
  if [[ -n $pending_unit ]]; then
    retire_adapter_guard "$pending_unit" "$candidate" || block 'completed adapter guard could not be retired; retain the transaction for operator recovery'
  fi
  transaction_dir=$candidate
  rollback_commit_file=$candidate_marker
  if ! rollback_commit_marker_uncommitted "$rollback_commit_file"; then
    finalize_committed_rollback || block 'could not finalize committed rollback'
    recovered_rollback=1
    transaction_committed=0
    return
  fi
  # Restoration does not consume deployed-snapshot dependencies; requiring
  # them here would wedge recovery behind unrelated deployed drift.
  if ((replacement_pending)); then
    restore_transaction keep || block 'could not restore rollback staging while retaining the replacement guard'
    resume_rollback=1
  else
    restore_transaction || block 'could not restore interrupted installer state'
  fi
  transaction_committed=0
}

finalize_committed_rollback() {
  local marker=$rollback_commit_file retired journal_root=${transaction_dir%/*}
  local final_adapter_path final_adapter_sha final_credential_provider final_credential_ref
  rollback_commit_marker_safe "$marker" || block 'application rollback commit marker is unsafe'
  secure_file "$active_policy" 'active policy' || return
  secure_file "$state_file" 'deployer install state' || return
  final_adapter_path=$(awk '$0 ~ /^ADAPTER_PATH=/ {sub(/^ADAPTER_PATH=/, ""); print}' "$active_policy")
  final_adapter_sha=$(awk '$0 ~ /^ADAPTER_SHA256=/ {sub(/^ADAPTER_SHA256=/, ""); print}' "$active_policy")
  inside "$final_adapter_path" "$etc_root/adapters" || return
  [[ ! -L "$final_adapter_path" && -f "$final_adapter_path" && $(stat -c '%u:%a' "$final_adapter_path") == "$expected_uid:700" ]] || return
  [[ $(sha256sum "$final_adapter_path" | cut -d' ' -f1) == "$final_adapter_sha" ]] || return
  final_credential_provider=$(awk '$0 ~ /^CREDENTIAL_PROVIDER=/ {sub(/^CREDENTIAL_PROVIDER=/, ""); print}' "$active_policy")
  final_credential_ref=$(awk '$0 ~ /^CREDENTIAL_REF=/ {sub(/^CREDENTIAL_REF=/, ""); print}' "$active_policy")
  credential_reference_safe "$final_credential_provider" "$final_credential_ref" 'committed rollback policy' || return
  python3 - "$state_file" "$active_policy" "$etc_root/adapters" "$etc_root/credentials" "$repo_root/scripts" <<'PY' >/dev/null 2>&1 || return
import json, re, sys
try:
    state = json.load(open(sys.argv[1], encoding='utf-8'))
except (OSError, ValueError):
    raise SystemExit(1)
policy = {}
allowed = {"SCHEMA_VERSION","CORE_REF","ENVIRONMENT","TARGET_ID","DEPLOYER_IDENTITY","DOCKER_SOCKET","ADAPTER_PATH","ADAPTER_SHA256","CREDENTIAL_PROVIDER","CREDENTIAL_REF","CREDENTIAL_SCOPE","APPROVAL_PROVIDER","APPROVAL_EVIDENCE_PATH","APPROVAL_CAPABILITY_EVIDENCE_PATH","PRODUCTION_AUTHORIZATION_EVIDENCE_PATH","CHECKPOINT_EVIDENCE_PATH","SOURCE_COMMIT","ARTIFACT_IMAGE","NETWORK_HOST","MIN_DISK_GIB","REQUIRE_COMPOSE","ROLLBACK_EXCLUSIVE_SERVICES","ROLLBACK_STOP_TIMEOUT_SECONDS","ROLLBACK_STOP_SIGNAL"}
try:
    for line in open(sys.argv[2], encoding='utf-8'):
        line = line.rstrip('\n')
        if not line or line.startswith('#'):
            continue
        key, sep, value = line.partition('=')
        if not sep or key in policy or key not in allowed:
            raise SystemExit(1)
        policy[key] = value
except OSError:
    raise SystemExit(1)
sys.path.insert(0, sys.argv[5])
try:
    from deployer_adapter import parse_rollback_stop_policy
    parse_rollback_stop_policy(policy)
except Exception:
    raise SystemExit(1)
sha = re.compile(r'^[0-9a-f]{40}$')
pairs = (('core_ref','CORE_REF'), ('environment','ENVIRONMENT'), ('target','TARGET_ID'), ('source_commit','SOURCE_COMMIT'), ('artifact','ARTIFACT_IMAGE'), ('deployer_identity','DEPLOYER_IDENTITY'))
ok = (policy.get('SCHEMA_VERSION') == '1'
      and all(state.get(k) and state.get(k) == policy.get(p) for k, p in pairs)
      and bool(sha.match(state['core_ref'])) and bool(sha.match(state['source_commit']))
      and bool(re.search(r'@sha256:[0-9a-f]{64}$', state['artifact'])))
ok = ok and all(policy.get(k) for k in ('ADAPTER_PATH','ADAPTER_SHA256','CREDENTIAL_PROVIDER','CREDENTIAL_REF','CREDENTIAL_SCOPE'))
ok = ok and bool(re.fullmatch(r'[0-9a-f]{64}', policy.get('ADAPTER_SHA256','')))
ok = ok and policy.get('ADAPTER_PATH','').startswith(sys.argv[3] + '/')
ok = ok and policy.get('CREDENTIAL_PROVIDER') in ('file','external')
ok = ok and policy.get('CREDENTIAL_SCOPE') == policy.get('ENVIRONMENT')
if policy.get('CREDENTIAL_PROVIDER') == 'file':
    ok = ok and policy.get('CREDENTIAL_REF','').startswith(sys.argv[4] + '/')
else:
    ok = ok and bool(re.fullmatch(r'external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}', policy.get('CREDENTIAL_REF','')))
raise SystemExit(0 if ok else 1)
PY
  local -A final_policy=()
  parse_file "$active_policy" final_policy 'committed rollback policy' "$config_keys"
  core_ref=${final_policy[CORE_REF]}
  environment=${final_policy[ENVIRONMENT]}
  target=${final_policy[TARGET_ID]}
  artifact=${final_policy[ARTIFACT_IMAGE]}
  source_commit=${final_policy[SOURCE_COMMIT]}
  cfg[ENVIRONMENT]=$environment
  cfg[TARGET_ID]=$target
  cfg[DEPLOYER_IDENTITY]=${final_policy[DEPLOYER_IDENTITY]}
  DOCKER_HOST=unix://${final_policy[DOCKER_SOCKET]:-$(root_path /run/docker.sock)}
  export DOCKER_HOST
  unset DOCKER_CONTEXT
  [[ $core_ref =~ ^[0-9a-f]{40}$ ]] || return 1
  unit_source=$releases/$core_ref/deploy/deployer
  release_complete "$releases/$core_ref" || return 1
  # A committed application rollback must retain its matching core, even if
  # the adapter changed the activation pointer or unit fragments.
  if ! current_matches || ! units_match; then
    ln -sfn "releases/$core_ref" "$install_root/.current.new" || return
    mv -Tf "$install_root/.current.new" "$current" || return
    install_units || return
    current_matches && units_match || return 1
  fi
  sync -f "$install_root" "$systemd_root" 2>/dev/null || return
  local stop_services stop_escalation stop_elapsed_s result=success
  read -r stop_services stop_escalation stop_elapsed_s < <(python3 - "$transaction_dir/exclusive-stop.json" <<'PY_STOP'
import json
import sys
from pathlib import Path
journal = Path(sys.argv[1])
data = json.loads(journal.read_text()) if journal.exists() else {}
print(",".join(data.get("exclusive_services", [])) or "none",
      data.get("escalation", "none"), f"{data.get('total_elapsed_seconds', 0.0):.3f}")
PY_STOP
  ) || return
  health=healthy
  if ! policy_adapter_operation "$active_policy" health 'rolled-back policy' '' 0; then
    health=unhealthy
    result=unhealthy
  fi
  [[ $health != healthy ]] || publish_deployed_snapshot "$active_policy" "$state_file" || return
  local -a audit_options=()
  [[ $result != success ]] || audit_options+=(--once)
  append_rollback_audit "${audit_options[@]}" "transaction=${transaction_dir##*/}" "time=$(date -u +%Y-%m-%dT%H:%M:%SZ)" "action=rollback" "environment=$environment" "target=$target" "source=$source_commit" "artifact=${artifact#*@}" "core=$core_ref" "exclusive_services=$stop_services" "stop_escalation=$stop_escalation" "stop_elapsed_s=$stop_elapsed_s" "health=$health" "result=$result" || return
  if [[ $health == unhealthy ]]; then
    transaction_committed=1
    return
  fi
  rm -f "$previous_state" "$previous_policy" || return
  retired=$journal_root/.retired.$$.transaction
  mv -Tf "$transaction_dir" "$retired" || return
  transaction_dir=
  transaction_committed=1
  rm -rf -- "$retired"
  # The journal rename and deletion must persist with the finalization, or a
  # reboot can resurrect the committed-rollback transaction and repeat it.
  sync -f "$journal_root" 2>/dev/null || block 'retired recovery journal is not durable'
}

report_committed_rollback() {
  if [[ $health == unhealthy ]]; then
    error_reported=1
    printf 'ERROR: rolled-back deployment health check failed\n' >&2
    report FAILED yes inspect-and-retry "$(rollback_available)" >&2
    exit 2
  fi
  report CHANGED yes restore-host-policy-evidence-then-check no
}

commit_transaction() {
  local retired journal_root=${transaction_dir%/*}
  sync -f "$state_file" "$active_policy" 2>/dev/null || block 'committed host state is not durable'
  sync -f "$state_root" 2>/dev/null || block 'committed host state is not durable'
  sync -f "$install_root" 2>/dev/null || block 'committed install root is not durable'
  sync -f "$systemd_root" 2>/dev/null || block 'committed systemd boundary is not durable'
  retired=$journal_root/.retired.$$.transaction
  mv -Tf "$transaction_dir" "$retired" || return
  transaction_dir=
  transaction_committed=1
  rm -rf -- "$retired"
  # The journal rename and deletion must persist with the commit, or a reboot
  # can resurrect the pre-operation transaction and restore stale state.
  sync -f "$journal_root" 2>/dev/null || block 'retired recovery journal is not durable'
}

atomic_replace_directory() {
  local replacement=$1 target_path=$2
  if [[ ! -e "$target_path" && ! -L "$target_path" ]]; then mv "$replacement" "$target_path"; return; fi
  [[ ! -L "$target_path" && -d "$target_path" ]] || block 'managed release target has an unsafe type'
  python3 - "$replacement" "$target_path" <<'PY'
import ctypes, os, sys
source, target = map(os.fsencode, sys.argv[1:])
libc = ctypes.CDLL(None, use_errno=True)
renameat2 = getattr(libc, 'renameat2', None)
if renameat2 is None:
    raise OSError('atomic directory exchange is unavailable')
renameat2.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
if renameat2(-100, source, -100, target, 2) != 0:
    error = ctypes.get_errno(); raise OSError(error, os.strerror(error))
fd = os.open(os.path.dirname(target), os.O_RDONLY | os.O_DIRECTORY)
try: os.fsync(fd)
finally: os.close(fd)
PY
}

install_release() {
  local release=$releases/$core_ref staging
  secure_directory "$install_root" 755 1
  secure_directory "$releases" 755 1
  if release_complete "$release"; then return; fi
  staging=$(mktemp -d "$releases/.${core_ref}.staging.XXXXXX")
  chmod 0755 "$staging"
  staging_path=$staging
  install -d -m 0755 "$staging/scripts" "$staging/deploy/deployer"
  install -m 0755 "$repo_root/scripts/install-deployer.sh" "$repo_root/scripts/deployer-runtime.sh" "$repo_root/scripts/deployer_adapter.py" "$staging/scripts/"
  install -m 0644 "$unit_source"/* "$staging/deploy/deployer/"
  (cd "$staging" && sha256sum scripts/install-deployer.sh scripts/deployer-runtime.sh scripts/deployer_adapter.py deploy/deployer/* | sha256sum | cut -d' ' -f1) >"$staging/.ci-fleet-tree-sha256"
  chmod 0644 "$staging/.ci-fleet-tree-sha256"
  release_complete "$staging" || die 'staged deployer release is incomplete'
  atomic_replace_directory "$staging" "$release"
  [[ ! -e "$staging" ]] || rm -rf -- "$staging"
  staging_path=
}

write_state() {
  local destination=$1 temporary
  temporary=$(mktemp "$state_root/.state.XXXXXX")
  printf '%s\n' "$core_ref" "$environment" "$target" "${cfg[DEPLOYER_IDENTITY]}" "${cfg[SOURCE_COMMIT]}" "$artifact" "${approval[APPROVAL_ID]}" "${approval[APPROVAL_IDENTITY]}" "${approval[POLICY_IDENTITY]}" "${cfg[APPROVAL_PROVIDER]}" "${checkpoint[CHECKPOINT_ID]}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | python3 -c '
import json,sys
keys=("core_ref","environment","target","deployer_identity","source_commit","artifact","approval_id","approval_identity","policy_identity","approval_provider","checkpoint_id","installed_at")
values=[line.rstrip("\n") for line in sys.stdin]
with open(sys.argv[1],"w",encoding="utf-8") as f: json.dump(dict(zip(keys,values)),f,indent=2,sort_keys=True); f.write("\n")
' "$temporary"
  chmod 0600 "$temporary"
  mv -Tf "$temporary" "$destination"
}

load_deployed_snapshot() {
  local snapshot deployed_adapter_path deployed_adapter_sha deployed_core_ref
  local deployed_credential_provider deployed_credential_ref deployed_credential_scope deployed_environment
  secure_directory "$deployed_root" 700 0 || block 'deployed snapshot directory is missing'
  [[ -L "$deployed_current" ]] || block 'deployed snapshot pointer is absent or unsafe'
  [[ $(readlink "$deployed_current") =~ ^\.snapshot\.[A-Za-z0-9._-]+$ ]] || block 'deployed snapshot pointer target is not canonical'
  snapshot=$(readlink -f "$deployed_current")
  inside "$snapshot" "$deployed_root" || block 'deployed snapshot pointer escapes managed state'
  secure_directory "$snapshot" 700 0 || block 'deployed snapshot is unsafe'
  secure_file "$snapshot/policy.conf" 'deployed rollback policy'
  secure_file "$snapshot/state.json" 'deployed rollback state'
  deployed_snapshot_policy=$snapshot/policy.conf
  deployed_snapshot_state=$snapshot/state.json
  deployed_adapter_path=$(awk '$0 ~ /^ADAPTER_PATH=/ {sub(/^ADAPTER_PATH=/, ""); print}' "$deployed_snapshot_policy")
  deployed_adapter_sha=$(awk '$0 ~ /^ADAPTER_SHA256=/ {sub(/^ADAPTER_SHA256=/, ""); print}' "$deployed_snapshot_policy")
  inside "$deployed_adapter_path" "$etc_root/adapters" || block 'deployed rollback adapter is outside the protected adapter directory'
  [[ ! -L "$deployed_adapter_path" && -f "$deployed_adapter_path" && $(stat -c '%u:%a' "$deployed_adapter_path") == "$expected_uid:700" ]] || block 'deployed rollback adapter is missing or unsafe'
  [[ $(sha256sum "$deployed_adapter_path" | cut -d' ' -f1) == "$deployed_adapter_sha" ]] || block 'deployed rollback adapter digest does not match its snapshot policy'
  deployed_credential_provider=$(awk '$0 ~ /^CREDENTIAL_PROVIDER=/ {sub(/^CREDENTIAL_PROVIDER=/, ""); print}' "$deployed_snapshot_policy")
  deployed_credential_ref=$(awk '$0 ~ /^CREDENTIAL_REF=/ {sub(/^CREDENTIAL_REF=/, ""); print}' "$deployed_snapshot_policy")
  credential_reference_safe "$deployed_credential_provider" "$deployed_credential_ref" 'deployed rollback policy'
  deployed_credential_scope=$(awk '$0 ~ /^CREDENTIAL_SCOPE=/ {sub(/^CREDENTIAL_SCOPE=/, ""); print}' "$deployed_snapshot_policy")
  deployed_environment=$(awk '$0 ~ /^ENVIRONMENT=/ {sub(/^ENVIRONMENT=/, ""); print}' "$deployed_snapshot_policy")
  [[ $deployed_credential_scope == "$deployed_environment" ]] || block 'deployed rollback credential scope does not match its environment'
  python3 - "$deployed_snapshot_state" "$deployed_snapshot_policy" "$etc_root/adapters" "$etc_root/credentials" "$repo_root/scripts" <<'PY' >/dev/null 2>&1 || block 'deployed rollback snapshot state and policy do not cross-validate'
import json, re, sys
try:
    state = json.load(open(sys.argv[1], encoding='utf-8'))
except (OSError, ValueError):
    raise SystemExit(1)
policy = {}
allowed = {"SCHEMA_VERSION","CORE_REF","ENVIRONMENT","TARGET_ID","DEPLOYER_IDENTITY","DOCKER_SOCKET","ADAPTER_PATH","ADAPTER_SHA256","CREDENTIAL_PROVIDER","CREDENTIAL_REF","CREDENTIAL_SCOPE","APPROVAL_PROVIDER","APPROVAL_EVIDENCE_PATH","APPROVAL_CAPABILITY_EVIDENCE_PATH","PRODUCTION_AUTHORIZATION_EVIDENCE_PATH","CHECKPOINT_EVIDENCE_PATH","SOURCE_COMMIT","ARTIFACT_IMAGE","NETWORK_HOST","MIN_DISK_GIB","REQUIRE_COMPOSE","ROLLBACK_EXCLUSIVE_SERVICES","ROLLBACK_STOP_TIMEOUT_SECONDS","ROLLBACK_STOP_SIGNAL"}
try:
    for line in open(sys.argv[2], encoding='utf-8'):
        line = line.rstrip('\n')
        if not line or line.startswith('#'):
            continue
        key, sep, value = line.partition('=')
        if not sep or key in policy or key not in allowed:
            raise SystemExit(1)
        policy[key] = value
except OSError:
    raise SystemExit(1)
sys.path.insert(0, sys.argv[5])
try:
    from deployer_adapter import parse_rollback_stop_policy
    parse_rollback_stop_policy(policy)
except Exception:
    raise SystemExit(1)
sha = re.compile(r'^[0-9a-f]{40}$')
pairs = (('core_ref','CORE_REF'), ('environment','ENVIRONMENT'), ('target','TARGET_ID'), ('source_commit','SOURCE_COMMIT'), ('artifact','ARTIFACT_IMAGE'), ('deployer_identity','DEPLOYER_IDENTITY'))
ok = (policy.get('SCHEMA_VERSION') == '1'
      and all(state.get(k) and state.get(k) == policy.get(p) for k, p in pairs)
      and bool(sha.match(state['core_ref'])) and bool(sha.match(state['source_commit']))
      and bool(re.search(r'@sha256:[0-9a-f]{64}$', state['artifact'])))
ok = ok and all(policy.get(k) for k in ('ADAPTER_PATH','ADAPTER_SHA256','CREDENTIAL_PROVIDER','CREDENTIAL_REF','CREDENTIAL_SCOPE'))
ok = ok and bool(re.fullmatch(r'[0-9a-f]{64}', policy.get('ADAPTER_SHA256','')))
ok = ok and policy.get('ADAPTER_PATH','').startswith(sys.argv[3] + '/')
ok = ok and policy.get('CREDENTIAL_PROVIDER') in ('file','external')
ok = ok and policy.get('CREDENTIAL_SCOPE') == policy.get('ENVIRONMENT')
if policy.get('CREDENTIAL_PROVIDER') == 'file':
    ok = ok and policy.get('CREDENTIAL_REF','').startswith(sys.argv[4] + '/')
else:
    ok = ok and bool(re.fullmatch(r'external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}', policy.get('CREDENTIAL_REF','')))
raise SystemExit(0 if ok else 1)
PY
  deployed_core_ref=$(awk '$0 ~ /^CORE_REF=/ {sub(/^CORE_REF=/, ""); print}' "$deployed_snapshot_policy")
  release_complete "$releases/$deployed_core_ref" || {
    [[ ${1:-} == repair && $deployed_core_ref == "$core_ref" ]] || block 'deployed rollback core release is incomplete'
  }
}

publish_deployed_snapshot() {
  local policy=$1 state=$2 created_record=${3:-} snapshot pointer retired incumbent record_temporary
  secure_directory "$deployed_root" 700 1 || return
  if [[ -e "$deployed_current" || -L "$deployed_current" ]]; then
    # An unusable incumbent snapshot must not block publication of a freshly
    # validated rollback pair; only identical bytes short-circuit.
    if [[ -L "$deployed_current" ]]; then
      incumbent=$(readlink -f "$deployed_current")
      if [[ $incumbent == "$deployed_root"/.snapshot.* && ! -L "$incumbent" && -d "$incumbent" && $(stat -c '%u:%a' "$incumbent") == "$expected_uid:700" && -f "$incumbent/policy.conf" && ! -L "$incumbent/policy.conf" && $(stat -c '%u:%a' "$incumbent/policy.conf") == "$expected_uid:600" && -f "$incumbent/state.json" && ! -L "$incumbent/state.json" && $(stat -c '%u:%a' "$incumbent/state.json") == "$expected_uid:600" ]] && cmp -s "$incumbent/policy.conf" "$policy" && cmp -s "$incumbent/state.json" "$state"; then
        sync -f "$deployed_root" 2>/dev/null || block 'deployed snapshot pointer is not durable'
        return
      fi
    fi
    retired=$(readlink "$deployed_current")
    [[ "$retired" =~ ^\.snapshot\.[A-Za-z0-9._-]+$ ]] || block 'current deployed snapshot pointer is unsafe'
  fi
  if [[ -n $created_record ]]; then
    snapshot=$(mktemp -u "$deployed_root/.snapshot.XXXXXX") || return
    record_temporary=$(mktemp "$(dirname "$created_record")/.deployed-created.XXXXXX") || return
    printf '%s\n' "${snapshot##*/}" >"$record_temporary" || return
    sync -f "$record_temporary" 2>/dev/null || block 'created snapshot recovery record is not durable'
    mv -Tf "$record_temporary" "$created_record" || return
    sync -f "$(dirname "$created_record")" 2>/dev/null || block 'created snapshot recovery record publication is not durable'
    mkdir -m 0700 "$snapshot" || return
  else
    snapshot=$(mktemp -d "$deployed_root/.snapshot.XXXXXX") || return
    chmod 0700 "$snapshot" || return
  fi
  if ! install -m 0600 "$policy" "$snapshot/policy.conf" || ! install -m 0600 "$state" "$snapshot/state.json"; then
    rm -rf -- "$snapshot"
    return 1
  fi
  pointer=$(mktemp -u "$deployed_root/.current.XXXXXX") || return
  ln -s "${snapshot##*/}" "$pointer" || return
  sync -f "$snapshot/policy.conf" "$snapshot/state.json" 2>/dev/null || block 'replacement deployed snapshot is not durable'
  sync -f "$snapshot" 2>/dev/null || block 'replacement deployed snapshot is not durable'
  mv -Tf "$pointer" "$deployed_current" || return
  sync -f "$deployed_root" 2>/dev/null || block 'deployed snapshot pointer is not durable'
  if [[ -n ${retired:-} && -d "$deployed_root/$retired" && ! -L "$deployed_root/$retired" ]]; then rm -rf -- "${deployed_root:?}/$retired"; fi
}

check_unit_boundary() {
  local unit systemd_mode
  [[ -d "$systemd_root" && ! -L "$systemd_root" && $(stat -c %u "$systemd_root") == "$expected_uid" ]] || block 'systemd unit directory has an unsafe owner or type'
  systemd_mode=$(stat -c %a "$systemd_root")
  (((8#$systemd_mode & 8#022) == 0)) || block 'systemd unit directory is group- or world-writable'
  for unit in "${unit_names[@]}"; do
    [[ ! -e "$systemd_root/$unit.d" && ! -L "$systemd_root/$unit.d" ]] || block "managed unit $unit has an unreviewed drop-in override"
    if [[ -e "$systemd_root/$unit" || -L "$systemd_root/$unit" ]]; then
      [[ ! -L "$systemd_root/$unit" && -f "$systemd_root/$unit" && $(stat -c %u "$systemd_root/$unit") == "$expected_uid" ]] || block 'managed systemd unit has an unsafe owner or type'
    fi
  done
}

install_units() {
  [[ ! -L "$state_root/.adapter-recovery" ]] || block 'adapter recovery directory is unsafe'
  install -d -m 0700 "$state_root/.adapter-recovery"
  install -d -m 0711 "$(root_path /var/lib/ci-fleet-deployer-container-credentials)"
  check_unit_boundary
  local unit
  for unit in "${unit_names[@]}"; do
    install -m 0644 "$unit_source/$unit" "$systemd_root/$unit"
  done
  systemd-analyze verify "${unit_names[@]/#/$systemd_root/}" >/dev/null || die 'systemd unit verification failed'
  systemctl daemon-reload
  systemctl enable --now "${timer_names[@]}" >/dev/null
}

adapter_deadline() {
  local operation_name=$1 seconds=120
  [[ "$operation_name" != rollback ]] || seconds=2700
  if [[ "$testing" == 1 && -n ${CI_FLEET_DEPLOYER_TEST_TIMEOUT_SECONDS:-} ]]; then
    [[ ${CI_FLEET_DEPLOYER_TEST_TIMEOUT_SECONDS} =~ ^[1-9][0-9]?$ ]] || die 'invalid test-only adapter timeout'
    seconds=$CI_FLEET_DEPLOYER_TEST_TIMEOUT_SECONDS
  fi
  printf '%s' "$seconds"
}

adapter_unit_inactive() {
  local unit=$1 state query_status=0 key value load='' active=''
  [[ $unit =~ ^ci-fleet-deployer-adapter-[0-9]+-[0-9]+\.service$ ]] || return 1
  state=$(timeout --signal=TERM --kill-after=5s 10s systemctl show "$unit" --property=LoadState --property=ActiveState 2>/dev/null) || query_status=$?
  while IFS='=' read -r key value; do
    case "$key" in
      LoadState) [[ -z $load ]] || return 1; load=$value ;;
      ActiveState) [[ -z $active ]] || return 1; active=$value ;;
      *) return 1 ;;
    esac
  done <<<"$state"
  [[ $load == loaded || $load == not-found ]] || return 1
  [[ $active == inactive || $active == failed ]] || return 1
  # Collected units return 1 with explicit manager-supplied absence evidence.
  ((query_status == 0)) || { ((query_status == 1)) && [[ $load == not-found && $active == inactive ]]; }
}

retire_adapter_guard() {
  local unit=$1 guard guard_transaction=${2:-${transaction_dir:-}} operation_name=${3:-}
  if [[ $testing != 1 && $operation_name == health ]]; then
    python3 "$repo_root/scripts/deployer_adapter.py" journal-retire --inactive-health --store "$state_root/.adapter-recovery" "$unit" || return 1
  elif [[ $testing != 1 ]]; then
    python3 "$repo_root/scripts/deployer_adapter.py" journal-complete --store "$state_root/.adapter-recovery" "$unit" || return 1
  fi
  # Persist the readiness pending-file removal before dropping the unit reference.
  [[ -z $guard_transaction ]] || sync -f "$guard_transaction" 2>/dev/null || return 1
  local -a guards=("$adapter_guard")
  [[ -z $guard_transaction ]] || guards+=("$guard_transaction/adapter-unit")
  for guard in "${guards[@]}"; do
    [[ -e $guard || -L $guard ]] || continue
    [[ ! -L $guard && -f $guard && $(stat -c '%u:%a' "$guard") == "$expected_uid:600" && $(<"$guard") == "$unit" ]] || return 1
    rm -f -- "$guard" || return
    sync -f "${guard%/*}" 2>/dev/null || return
  done
  if [[ $testing != 1 && $operation_name != health ]]; then
    python3 "$repo_root/scripts/deployer_adapter.py" journal-retire --store "$state_root/.adapter-recovery" "$unit" || return 1
  fi
}

recover_adapter_guard() {
  local unit
  [[ -e $adapter_guard || -L $adapter_guard ]] || return 0
  secure_file "$adapter_guard" 'outstanding adapter guard'
  unit=$(<"$adapter_guard")
  adapter_unit_inactive "$unit" || block 'adapter service is still active or its status is unknown; retain its guard until it stops'
  retire_adapter_guard "$unit" || block 'outstanding adapter guard could not be retired'
}

stop_adapter_unit() {
  local unit=$1
  [[ $unit =~ ^ci-fleet-deployer-adapter-[0-9]+-[0-9]+\.service$ ]] || return 1
  timeout --signal=TERM --kill-after=5s 15s systemctl stop "$unit" >/dev/null 2>&1 || true
  adapter_unit_inactive "$unit"
}

run_adapter() {
  local policy=$1 adapter_path=$2 operation_name=$3 marker=${4:-} incumbent_policy=${5:-} seconds status unit
  local writable_paths=/run/docker.sock readonly_paths="$etc_root -$install_root -$state_root -$log_root -$lock_root $policy"
  local -a adapter_env=(CI_FLEET_DEPLOYER_CONFIG="$policy") sandbox=() inhibitor=() guard=()
  seconds=$(adapter_deadline "$operation_name")
  if [[ $testing != 1 ]]; then
    unit=ci-fleet-deployer-adapter-$$-$RANDOM.service
    active_adapter_unit=$unit
    [[ ! -e $adapter_guard && ! -L $adapter_guard ]] || block 'outstanding adapter guard prevents dispatch'
    if [[ $operation_name == health && -n $transaction_dir ]] && rollback_commit_marker_safe "$rollback_commit_file"; then
      (umask 077; printf '%s\n' "$unit" >"$transaction_dir/rollback-health-unit")
      sync -f "$transaction_dir" 2>/dev/null || die 'rollback health guard is not durable'
    fi
    (umask 077; printf '%s\n' "$unit" >"$adapter_guard")
    sync -f "$lock_root" 2>/dev/null || die 'adapter unit guard is not durable'
    if [[ -n ${transaction_dir:-} ]]; then
      printf '%s\n' "$unit" >"$transaction_dir/adapter-unit"
      chmod 0600 "$transaction_dir/adapter-unit"
      sync -f "$transaction_dir" 2>/dev/null || die 'adapter unit guard is not durable'
    fi
    local recovery=$state_root/.adapter-recovery runtime
    runtime=$(root_path /run/ci-fleet-deployer-adapters)
    [[ ! -L $recovery && ! -L $runtime ]] || block 'adapter directories must not be symlinks'
    install -d -m 0700 "$recovery"
    install -d -m 0711 "$runtime"
    local credential_store
    credential_store=$(root_path /var/lib/ci-fleet-deployer-container-credentials)
    [[ ! -L $credential_store ]] || block 'container credential store is unsafe'
    install -d -m 0711 "$credential_store"
    local -a confined=(python3 "$repo_root/scripts/deployer_adapter.py" run --policy "$policy" --adapter "/proc/$$/fd/7" --store "$recovery" --runtime "$runtime" --credential-store "$credential_store" --unit "$unit" --seconds "$seconds")
    [[ -z "$incumbent_policy" ]] || confined+=(--incumbent-policy "$incumbent_policy")
    [[ -z "$marker" ]] || confined+=(--marker "$marker")
    [[ $operation_name != rollback ]] || inhibitor=(systemd-inhibit --what=shutdown:sleep --mode=block --who=ci-fleet-deployer --why='transactional rollback is active' --)
    status=0
    timeout --signal=TERM --kill-after=10s "$((seconds + 30))s" "${inhibitor[@]}" "${confined[@]}" "$operation_name" 8>&- 9<&- || status=$?
    { stop_adapter_unit "$unit" && retire_adapter_guard "$unit"; } || block 'adapter termination could not be verified; retain its guard until it stops'
    active_adapter_unit=
    return "$status"
  fi
  if [[ -n "$marker" ]]; then
    adapter_env+=(CI_FLEET_DEPLOYER_ROLLBACK_COMMIT="$marker")
    writable_paths+=" ${marker%/*}"
  fi
  if [[ $testing != 1 || ${CI_FLEET_DEPLOYER_TEST_SANDBOX:-0} == 1 ]]; then
    unit=ci-fleet-deployer-adapter-$$-$RANDOM.service
    active_adapter_unit=$unit
    [[ ! -e $adapter_guard && ! -L $adapter_guard ]] || block 'outstanding adapter guard prevents dispatch'
    (umask 077; printf '%s\n' "$unit" >"$adapter_guard")
    sync -f "$lock_root" 2>/dev/null || die 'adapter unit guard is not durable'
    # The service checks the persistent guard even when no transaction exists.
    # shellcheck disable=SC2016
    guard=(bash -c 'manifest=$1; unit=$2; shift 2; [[ -f "$manifest" && $(<"$manifest") == "$unit" ]] || exit 2; exec "$@"' -- "$adapter_guard" "$unit")
    if [[ -n ${transaction_dir:-} ]]; then
      printf '%s\n' "$unit" >"$transaction_dir/adapter-unit"
      chmod 0600 "$transaction_dir/adapter-unit"
      sync -f "$transaction_dir" 2>/dev/null || die 'adapter unit guard is not durable'
    fi
    sandbox=(systemd-run --quiet --wait --pipe --collect --service-type=exec --unit="$unit"
      --property=NoNewPrivileges=yes --property=ProtectSystem=strict
      --property='CapabilityBoundingSet=~CAP_SYS_ADMIN CAP_SYS_PTRACE'
      --property="ReadOnlyPaths=$readonly_paths"
      --property="ReadWritePaths=$writable_paths"
      --property="BindReadOnlyPaths=/proc/$$/fd/7:$adapter_path"
      --property="RuntimeMaxSec=${seconds}s" --property=TimeoutStopSec=10s --property=KillMode=control-group)
    if [[ -n "$marker" ]]; then
      inhibitor=(systemd-inhibit --what=shutdown:sleep --mode=block --who=ci-fleet-deployer --why='transactional rollback is active' --)
    fi
    seconds=$((seconds + 20))
  fi
  if timeout --signal=TERM --kill-after=10s "${seconds}s" "${inhibitor[@]}" "${sandbox[@]}" "${guard[@]}" env "${adapter_env[@]}" "$adapter_path" "$operation_name" 8>&- 9<&-; then
    [[ -z ${unit:-} ]] || retire_adapter_guard "$unit" || die 'completed adapter guard could not be retired'
    active_adapter_unit=
    return 0
  else
    status=$?
  fi
  if [[ -n ${unit:-} ]]; then
    { stop_adapter_unit "$unit" && retire_adapter_guard "$unit"; } || block 'adapter termination could not be verified; retain its guard until it stops'
    active_adapter_unit=
  fi
  return "$status"
}

run_verified_adapter() {
  local policy=$1 path=$2 digest=$3 operation_name=$4 marker=${5:-} incumbent_policy=${6:-}
  secure_file "$path" "$operation_name adapter" 700
  exec 7<"$path"
  [[ $(sha256sum /proc/$$/fd/7 | cut -d' ' -f1) == "$digest" ]] || die "$operation_name adapter digest mismatch"
  if [[ $testing == 1 && ${CI_FLEET_DEPLOYER_TEST_SANDBOX:-0} != 1 ]]; then
    path=/proc/$$/fd/7
  fi
  run_adapter "$policy" "$path" "$operation_name" "$marker" "$incumbent_policy"
}

policy_adapter_operation() {
  local policy=$1 operation_name=$2 description=$3 marker=${4:-} snapshot=${5:-1} incumbent_policy=${6:-} key
  local -A policy_cfg=()
  secure_file "$policy" "$description"
  reject_mixed_role
  if [[ "$snapshot" == 1 ]]; then
    snapshot=$(mktemp "$state_root/.policy-check.XXXXXX")
    policy_check_snapshot=$snapshot
    install -m 0600 "$policy" "$snapshot"
    policy=$snapshot
  fi
  parse_file "$policy" policy_cfg "$description" "$config_keys"
  [[ ${policy_cfg[SCHEMA_VERSION]:-} == 1 ]] || die "$description has an unsupported or missing schema version"
  for key in ADAPTER_PATH ADAPTER_SHA256 CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE ENVIRONMENT; do [[ -v "policy_cfg[$key]" ]] || die "$description is missing $key"; done
  [[ ${policy_cfg[ADAPTER_SHA256]} =~ ^[0-9a-f]{64}$ ]] || die "$description has an invalid adapter digest"
  inside "${policy_cfg[ADAPTER_PATH]}" "$etc_root/adapters" || die "$description adapter path is outside the protected adapter directory"
  [[ ${policy_cfg[CREDENTIAL_SCOPE]} == "${policy_cfg[ENVIRONMENT]}" ]] || die "$description credential scope does not match its environment"
  credential_reference_safe "${policy_cfg[CREDENTIAL_PROVIDER]}" "${policy_cfg[CREDENTIAL_REF]}" "$description"
  local status
  run_verified_adapter "$policy" "${policy_cfg[ADAPTER_PATH]}" "${policy_cfg[ADAPTER_SHA256]}" "$operation_name" "$marker" "$incumbent_policy" >/dev/null
  status=$?
  if [[ "$snapshot" != 0 ]]; then rm -f "$snapshot"; policy_check_snapshot=; fi
  return "$status"
}

perform_check() {
  local transactions=() tx stop_info=''
  shopt -s nullglob
  transactions=("$state_root"/.transaction.* "$transaction_root"/.transaction.*)
  shopt -u nullglob
  for tx in "${transactions[@]}"; do
    if exclusive_stop_unresolved "$tx"; then
      stop_info=$(python3 "$repo_root/scripts/deployer_adapter.py" stop-status --journal "$tx/exclusive-stop.json" 2>/dev/null || true)
      failure_next=reconcile-exclusive-stop
      block "interrupted installer transaction requires recovery: unresolved exclusive-service stop ($stop_info); rerun --rollback after the workload exits or with --force-stop-timeout"
    fi
  done
  ((${#transactions[@]} == 0)) || block 'interrupted installer transaction requires recovery'
  if active_deployment; then block 'active deployment prevents a consistent check'; fi
  if [[ -e "$active_operation" || -L "$active_operation" ]]; then block 'stale operation marker requires a mutating recovery'; fi
  converged || block 'installed deployer state is absent or drifted'
  policy_adapter_operation "$active_policy" health 'active policy' '' 0 || block 'active deployer health check failed'
  health=healthy
  report NO_CHANGE no none "$(rollback_available)"
}

perform_converge() {
  local had_state=0 old_environment old_target candidate_changed=1 old_release
  [[ -f "$state_file" ]] && had_state=1
  if ((!had_state)) && { [[ -L "$current" ]] || compgen -G "$systemd_root/ci-fleet-deployer*" >/dev/null || [[ -e "$active_policy" || -L "$active_policy" || -e "$deployed_current" || -L "$deployed_current" ]]; }; then
    block 'installed deployer state is absent or drifted; restore install state before convergence'
  fi
  if ((had_state)); then
    read -r old_environment old_target < <(python3 - "$state_file" <<'PY'
import json,sys
v=json.load(open(sys.argv[1])); print(v.get('environment',''),v.get('target',''))
PY
)
    [[ "$old_environment" == "$environment" && "$old_target" == "$target" ]] || block 'installed environment and target identity cannot change in place'
    old_deployer_identity=$(python3 - "$state_file" <<'PY'
import json,sys
print(json.load(open(sys.argv[1])).get('deployer_identity',''))
PY
)
    [[ -z "$old_deployer_identity" || "$old_deployer_identity" == "${cfg[DEPLOYER_IDENTITY]}" ]] || block 'installed deployer ownership identity cannot change in place'
    [[ -e "$deployed_current" || -L "$deployed_current" ]] || block 'deployed rollback snapshot is missing; restore it before convergence'
    # Repair can rebuild this candidate's core; retained older cores must exist.
    load_deployed_snapshot "$mode"
    python3 "$repo_root/scripts/deployer_adapter.py" validate-stop-policy --policy "$deployed_snapshot_policy" --incumbent-policy "$config" >/dev/null || block 'candidate and deployed rollback stop policies are incompatible'
    if [[ "$mode" == install && -L "$current" ]] && ! state_matches; then block 'install cannot select a new candidate; use --upgrade or --repair'; fi
  elif [[ "$mode" == upgrade ]]; then
    block '--upgrade requires an existing installation'
  fi
  if state_matches; then candidate_changed=0; fi
  if [[ "$mode" == upgrade && ! -L "$current" ]]; then block '--upgrade requires an active installation; use --install after uninstall'; fi
  if active_deployment; then block 'active deployment prevents this operation'; fi
  if converged; then
    policy_adapter_operation "$active_policy" health 'active policy' || block 'active deployer health check failed'
    health=healthy; report NO_CHANGE no none "$(rollback_available)"; return
  fi
  if [[ -L "$current" ]]; then
    old_release=$(readlink -m "$current")
    if [[ "$mode" == repair ]]; then
      # Repair must not trust or execute a damaged old release; the validated
      # checkout replaces it transactionally below. Upgrade and install still
      # require a complete active release.
      release_complete "$old_release" || true
    else
      release_complete "$old_release" || block 'active deployer release is incomplete'
      policy_adapter_operation "$active_policy" health 'active policy' || block 'active deployer is unhealthy; recover or roll back before replacement'
    fi
  fi
  reject_mixed_role
  credential_reference_safe "${cfg[CREDENTIAL_PROVIDER]}" "${cfg[CREDENTIAL_REF]}" 'candidate policy'
  candidate_policy_sha=$(sha256sum "$config" | cut -d' ' -f1)
  run_verified_adapter "$config" "${cfg[ADAPTER_PATH]}" "${cfg[ADAPTER_SHA256]}" validate >/dev/null || die 'candidate adapter validation failed'
  secure_file "$config" 'candidate policy snapshot'
  [[ $(sha256sum "$config" | cut -d' ' -f1) == "$candidate_policy_sha" ]] || die 'candidate policy changed during adapter validation'
  install_release
  secure_directory "$state_root" 700 1
  secure_directory "$log_root" 700 1
  begin_transaction
  if ((had_state && candidate_changed)); then
    if [[ -e "$deployed_current" || -L "$deployed_current" ]]; then
      load_deployed_snapshot
      install -m 0600 "$deployed_snapshot_state" "$previous_state"
      install -m 0600 "$deployed_snapshot_policy" "$previous_policy"
    fi
  fi
  ln -sfn "releases/$core_ref" "$install_root/.current.new"
  # Publish the candidate activation pointer before unit verification so the
  # units' /opt/ci-fleet-deployer/current/... ExecStart paths resolve on a
  # fresh install; transaction recovery restores the prior pointer.
  mv -Tf "$install_root/.current.new" "$current"
  install_units
  install -m 0600 "$config" "$active_policy.new"
  write_state "$state_root/.install-state.new"
  reject_mixed_role
  mv -Tf "$active_policy.new" "$active_policy"
  mv -Tf "$state_root/.install-state.new" "$state_file"
  policy_adapter_operation "$active_policy" health 'candidate policy' || die 'candidate health check failed after activation'
  restore_adapter_state || die 'candidate health state restoration failed'
  if ! state_matches || ! current_matches || ! units_match; then die 'candidate health changed installed core state'; fi
  if [[ ! -e "$deployed_current" && ! -L "$deployed_current" ]]; then
    publish_deployed_snapshot "$active_policy" "$state_file" "$transaction_dir/deployed-created"
  fi
  commit_transaction
  health=healthy
  report CHANGED yes run-check "$(rollback_available)"
}

perform_rollback() {
  local deployer_identity key exclusive_services_csv='' stop_escalation=${recovered_stop_escalation:-none} stop_elapsed_s=${recovered_stop_elapsed_s:-0.000} stop_status=0 incumbent_tx_policy='' stop_json=''
  local -A rollback_policy=() incumbent_policy=()
  if ((recovered_rollback)); then report_committed_rollback; return; fi
  active_deployment && block 'active deployment prevents rollback'
  [[ -f "$previous_state" && -f "$previous_policy" ]] || block 'no last-known-good release is available'
  secure_directory "$state_root" 700 0
  secure_file "$previous_state" 'last-known-good state'
  secure_file "$previous_policy" 'last-known-good policy'
  parse_file "$previous_policy" rollback_policy 'last-known-good policy' "$config_keys"
  for key in CORE_REF ENVIRONMENT TARGET_ID DEPLOYER_IDENTITY SOURCE_COMMIT ARTIFACT_IMAGE; do [[ -v "rollback_policy[$key]" ]] || block "last-known-good policy is missing $key"; done
  [[ ${rollback_policy[SCHEMA_VERSION]:-} == 1 ]] || block 'last-known-good policy has an unsupported or missing schema version'
  read -r core_ref environment target source_commit artifact deployer_identity < <(python3 - "$previous_state" <<'PY'
import json, sys
try: value=json.load(open(sys.argv[1], encoding='utf-8'))
except (OSError, ValueError): raise SystemExit(1)
print(*(value.get(k, '') for k in ('core_ref','environment','target','source_commit','artifact','deployer_identity')))
PY
  ) || block 'last-known-good state is malformed'
  [[ "$core_ref" =~ ^[0-9a-f]{40}$ && "$source_commit" =~ ^[0-9a-f]{40}$ && "$artifact" =~ @sha256:[0-9a-f]{64}$ ]] || block 'last-known-good state has unsafe immutable identifiers'
  [[ "$core_ref" == "${rollback_policy[CORE_REF]}" && "$environment" == "${rollback_policy[ENVIRONMENT]}" && "$target" == "${rollback_policy[TARGET_ID]}" && "$source_commit" == "${rollback_policy[SOURCE_COMMIT]}" && "$artifact" == "${rollback_policy[ARTIFACT_IMAGE]}" && "$deployer_identity" == "${rollback_policy[DEPLOYER_IDENTITY]}" ]] || block 'last-known-good state and policy do not match'
  [[ "$environment" =~ ^[a-z][a-z0-9-]{0,31}$ && "$target" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || block 'last-known-good identity is malformed'
  # Production deployment paths, including application rollback, remain
  # separately gated; no accepted decision enables them yet.
  [[ $environment != production ]] || block 'production rollback is not authorized by the current accepted scope'
  # A deployed snapshot published at install time describes a candidate that
  # was never deployed; rollback is meaningful only after a deployment has
  # completed (the runtime records last-request.conf on success).
  [[ -e "$state_root/last-request.conf" || -L "$state_root/last-request.conf" ]] || block 'no completed deployment is available to roll back to'
  validate_completed_request "$state_root/last-request.conf" "$environment" "$target"
  cfg[ENVIRONMENT]=$environment
  cfg[TARGET_ID]=$target
  cfg[DEPLOYER_IDENTITY]=${rollback_policy[DEPLOYER_IDENTITY]}
  [[ $testing == 1 || -v 'rollback_policy[DOCKER_SOCKET]' ]] || block 'last-known-good policy requires its dedicated Docker socket'
  DOCKER_HOST=unix://${rollback_policy[DOCKER_SOCKET]:-$(root_path /run/docker.sock)}
  export DOCKER_HOST
  unset DOCKER_CONTEXT
  command -v docker >/dev/null || block 'docker is required for rollback isolation validation'
  release_complete "$releases/$core_ref" || die 'last-known-good release is incomplete'
  if [[ -v 'rollback_policy[ROLLBACK_EXCLUSIVE_SERVICES]' || -v 'rollback_policy[ROLLBACK_STOP_TIMEOUT_SECONDS]' || -v 'rollback_policy[ROLLBACK_STOP_SIGNAL]' ]]; then
    if ! grep -Fq 'ROLLBACK_EXCLUSIVE_SERVICES' "$releases/$core_ref/scripts/deployer-runtime.sh" || ! grep -Fq 'ROLLBACK_EXCLUSIVE_SERVICES' "$releases/$core_ref/scripts/install-deployer.sh" || ! grep -Fq 'ROLLBACK_EXCLUSIVE_SERVICES' "$releases/$core_ref/scripts/deployer_adapter.py"; then
      block 'retained last-known-good core release does not support rollback exclusive-service policy keys'
    fi
  fi
  if [[ -e "$active_policy" || -L "$active_policy" ]]; then
    secure_file "$active_policy" 'active policy'
    parse_file "$active_policy" incumbent_policy 'active policy' "$config_keys"
    stop_json=$(python3 "$repo_root/scripts/deployer_adapter.py" validate-stop-policy --policy "$previous_policy" --incumbent-policy "$active_policy" 2>&1) || block "${stop_json#ERROR: }"
  else
    stop_json=$(python3 "$repo_root/scripts/deployer_adapter.py" validate-stop-policy --policy "$previous_policy" 2>&1) || block "${stop_json#ERROR: }"
  fi
  exclusive_services_csv=$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(",".join(d["services"]))' <<<"$stop_json")
  reject_mixed_role
  if [[ -n $exclusive_services_csv ]]; then
    check_unit_boundary
    local retained_units=$releases/$core_ref/deploy/deployer
    systemd-analyze verify "${unit_names[@]/#/$retained_units/}" >/dev/null || die 'systemd unit verification failed before stop'
    policy_adapter_operation "$previous_policy" validate 'last-known-good policy' || block 'last-known-good adapter validation failed before stop'
  fi
  if ((resume_rollback == 0)); then begin_transaction; fi
  if [[ -f "$transaction_dir/state/active-policy.conf" ]]; then
    incumbent_tx_policy=$transaction_dir/state/active-policy.conf
  fi
  if [[ -n $exclusive_services_csv ]]; then
    secure_directory "$log_root" 700 1
    local -a stop_cmd=(python3 "$repo_root/scripts/deployer_adapter.py" stop-exclusive --policy "$previous_policy" --journal "$transaction_dir/exclusive-stop.json" --audit-log "$log_root/audit.log")
    ((resume_rollback == 0)) || stop_cmd+=(--reconcile)
    [[ -z "$incumbent_tx_policy" ]] || stop_cmd+=(--incumbent-policy "$incumbent_tx_policy")
    ((force_stop_timeout == 0)) || stop_cmd+=(--force-stop-timeout)
    if [[ $testing != 1 ]]; then
      stop_cmd=(systemd-inhibit --what=shutdown:sleep --mode=block --who=ci-fleet-deployer --why='transactional rollback stop is active' -- "${stop_cmd[@]}")
    fi
    stop_status=0
    timeout --kill-after=5s 2850s "${stop_cmd[@]}" || stop_status=$?
    sync_transaction_audit "$transaction_dir"
    if ((stop_status == 3)) || { ((stop_status != 0)) && ! exclusive_stop_unresolved "$transaction_dir"; }; then
      block 'rollback exclusive-service stop failed before signaling'
    elif ((stop_status != 0)); then
      failure_next=reconcile-exclusive-stop
      die 'rollback exclusive-service stop timed out or could not be verified'
    fi
    local stop_status_out cur_esc cur_elapsed
    stop_status_out=$(python3 "$repo_root/scripts/deployer_adapter.py" stop-status --journal "$transaction_dir/exclusive-stop.json" 2>/dev/null || true)
    IFS=$'\t' read -r cur_esc cur_elapsed < <(python3 -c 'import json,sys
try: d=json.loads(sys.stdin.read())
except Exception: d={}
val=float(d.get("total_elapsed_seconds",0.0))
print(d.get("escalation","none"), f"{val:.3f}", sep="\t")' <<<"$stop_status_out")
    if [[ $cur_esc == sigkill || $stop_escalation == sigkill ]]; then stop_escalation=sigkill; fi
    stop_elapsed_s=$(python3 -c 'import sys; print(f"{float(sys.argv[1]) + float(sys.argv[2]):.3f}")' "$stop_elapsed_s" "$cur_elapsed")
    if [[ $recovered_stop_escalation == sigkill || $recovered_stop_elapsed_s != 0.000 ]]; then
      python3 - "$repo_root/scripts" "$transaction_dir/exclusive-stop.json" "$stop_escalation" "$stop_elapsed_s" <<'PY_STOP'
import json
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from deployer_adapter import durable_file
journal = Path(sys.argv[2])
data = json.loads(journal.read_text())
data.update(escalation=sys.argv[3], total_elapsed_seconds=float(sys.argv[4]))
durable_file(journal, json.dumps(data, sort_keys=True).encode())
PY_STOP
    fi
  fi

  install -m 0600 "$previous_state" "$state_file.new"
  install -m 0600 "$previous_policy" "$active_policy.new"
  release_complete "$releases/$core_ref" || die 'last-known-good release is incomplete'
  unit_source=$releases/$core_ref/deploy/deployer
  ln -sfn "releases/$core_ref" "$install_root/.current.new"
  # Publish before unit verification so the units' current/... paths resolve;
  # transaction recovery restores the prior pointer.
  mv -Tf "$install_root/.current.new" "$current"
  install_units
  mv -Tf "$active_policy.new" "$active_policy"
  mv -Tf "$state_file.new" "$state_file"
  reject_mixed_role
  # The adapter publishes the authoritative commit marker; the rolled-back
  # core (pointer, units, policy, state) must be durable before that call, or
  # a power loss could leave the marker durable over reverted core state.
  sync -f "$state_file" "$active_policy" 2>/dev/null || die 'rolled-back host state is not durable'
  sync -f "$state_root" 2>/dev/null || die 'rolled-back host state is not durable'
  sync -f "$install_root" 2>/dev/null || die 'rolled-back install root is not durable'
  sync -f "$systemd_root" 2>/dev/null || die 'rolled-back systemd boundary is not durable'
  backup_transaction
  # Run the adapter call under a shutdown inhibitor, like the deploy runtime,
  # so a normal shutdown cannot strand a partially applied adapter rollback
  # between core mutation and commit-marker publication.
  if ! policy_adapter_operation "$active_policy" rollback 'last-known-good policy' "$rollback_commit_file" 1 "$incumbent_tx_policy" && ! rollback_commit_marker_safe "$rollback_commit_file"; then
    die 'application adapter rollback failed'
  fi
  # The rollback already replaced the activation pointer and units on possibly
  # separate filesystems; the rolled-back core must be durable before the
  # commit marker, or recovery could treat the marker as authoritative while
  # the pointer, policy, or units reverted.
  sync -f "$install_root" 2>/dev/null || die 'rolled-back install root is not durable'
  sync -f "$systemd_root" 2>/dev/null || die 'rolled-back systemd boundary is not durable'
  # The authoritative commit marker becomes durable
  # only after the /opt and /etc boundaries, so recovery can never observe it
  # over reverted core state.
  sync -f "$rollback_commit_file" 2>/dev/null || sync "$rollback_commit_file" 2>/dev/null || die 'application rollback commit marker is not durable'
  sync -f "$state_file" "$active_policy" 2>/dev/null || die 'rolled-back host state is not durable'
  sync -f "$state_root" 2>/dev/null || die 'rolled-back host state is not durable'
  sync -f "$transaction_dir" 2>/dev/null || sync "$transaction_dir" 2>/dev/null || die 'application rollback commit marker is not durable'
  finalize_committed_rollback || die 'could not finalize committed rollback'
  report_committed_rollback
}

perform_drain() {
  reject_other_role_state
  secure_directory "$state_root" 700 0 || block 'drain requires an installed deployer'
  secure_file "$state_file" 'deployer install state'
  python3 - "$state_file" "$environment" "$target" <<'PY' || block 'installed environment and target do not match the drain configuration'
import json, sys
try:
    state = json.load(open(sys.argv[1], encoding='utf-8'))
except (OSError, ValueError):
    raise SystemExit(1)
raise SystemExit(0 if isinstance(state, dict) and state.get('environment') == sys.argv[2] and state.get('target') == sys.argv[3] else 1)
PY
  [[ -L $current && $(readlink "$current") =~ ^releases/[0-9a-f]{40}$ ]] || block 'drain requires an installed deployer'
  if active_deployment; then block 'active deployment prevents drain'; fi
  if [[ -e "$drained" || -L "$drained" ]]; then
    secure_file "$drained" 'drain marker'
    report NO_CHANGE no safe-to-maintain "$(rollback_available)"; return
  fi
  temporary=$(mktemp "$state_root/.drained.XXXXXX")
  chmod 0600 "$temporary"
  mv -Tf "$temporary" "$drained"
  sync -f "$drained" 2>/dev/null || sync "$drained" 2>/dev/null || block 'drain marker is not durable'
  sync -f "$state_root" 2>/dev/null || block 'drain marker publication is not durable'
  report CHANGED yes safe-to-maintain "$(rollback_available)"
}

perform_resume() {
  secure_directory "$state_root" 700 0 || block 'deployer state directory is missing'
  if active_deployment; then block 'active deployment prevents resume'; fi
  local was_drained=0
  if [[ -e "$drained" || -L "$drained" ]]; then secure_file "$drained" 'drain marker'; was_drained=1; fi
  converged || block 'installed deployer state is absent or drifted; repair before resume'
  policy_adapter_operation "$active_policy" health 'active policy' || block 'active deployer health check failed; repair before resume'
  health=healthy
  ((was_drained == 1)) || { report NO_CHANGE no ready-to-deploy "$(rollback_available)"; return; }
  rm -f "$drained"
  sync -f "$state_root" 2>/dev/null || block 'cleared drain marker is not durable'
  report CHANGED yes ready-to-deploy "$(rollback_available)"
}

perform_uninstall() {
  local changed=no unit managed_present=no
  if [[ -e "$state_root" || -L "$state_root" || -e "$lock_root" || -L "$lock_root" || -e "$current" || -L "$current" ]]; then managed_present=yes; fi
  for unit in "${unit_names[@]}"; do [[ ! -e "$systemd_root/$unit" && ! -L "$systemd_root/$unit" ]] || managed_present=yes; done
  if [[ $managed_present == no ]]; then
    for unit in "${timer_names[@]}"; do
      systemctl is-enabled "$unit" >/dev/null 2>&1 || systemctl is-active "$unit" >/dev/null 2>&1 || continue
      managed_present=yes
    done
  fi
  if [[ "$managed_present" == no ]]; then report NO_CHANGE no retained-state "$(rollback_available)"; return; fi
  if active_deployment; then block 'active deployment prevents this operation'; fi
  acquire_lock
  secure_directory "$state_root" 700 1
  for unit in "${unit_names[@]}"; do [[ ! -e "$systemd_root/$unit" || -L "$systemd_root/$unit" || -f "$systemd_root/$unit" ]] || block "managed unit $unit has an unsafe type"; done
  if [[ -e "$drained" || -L "$drained" ]]; then
    secure_file "$drained" 'drain marker'
  else
    temporary=$(mktemp "$state_root/.drained.XXXXXX")
    chmod 0600 "$temporary"
    mv -Tf "$temporary" "$drained"
    # The drain guard must be durable before the first mutation beneath it.
    sync -f "$drained" 2>/dev/null || sync "$drained" 2>/dev/null || block 'drain marker is not durable'
    sync -f "$state_root" 2>/dev/null || block 'drain marker publication is not durable'
  fi
  if active_deployment; then block 'active deployment started while draining'; fi
  for unit in "${timer_names[@]}"; do
    if [[ -e "$systemd_root/$unit" || -L "$systemd_root/$unit" ]] || systemctl is-enabled "$unit" >/dev/null 2>&1 || systemctl is-active "$unit" >/dev/null 2>&1; then
      systemctl disable --now "$unit" >/dev/null 2>&1 || block 'deployer timers did not stop during uninstall'
      changed=yes
    fi
  done
  if [[ -L "$current" ]]; then
    [[ -d "$install_root" && ! -L "$install_root" && $(stat -c '%u:%a' "$install_root") == "$expected_uid:755" ]] || block 'managed install boundary has an unsafe owner, mode, or type'
    rm -f "$current"; changed=yes
  fi
  [[ ! -e "$current" ]] || block 'activation pointer has an unsafe type'
  for unit in "${unit_names[@]}"; do if [[ -e "$systemd_root/$unit" || -L "$systemd_root/$unit" ]]; then rm -f "$systemd_root/$unit"; changed=yes; fi; done
  systemctl daemon-reload >/dev/null 2>&1 || block 'systemd manager reload failed after unit removal'
  # Persist pointer, unit, and timer removals across their filesystems before
  # the drain marker guarding this maintenance window is cleared.
  if [[ -d "$install_root" && ! -L "$install_root" ]]; then
    sync -f "$install_root" 2>/dev/null || block 'uninstalled install root is not durable'
  fi
  sync -f "$systemd_root" 2>/dev/null || block 'uninstalled systemd boundary is not durable'
  sync -f "$state_root" 2>/dev/null || block 'uninstalled host state is not durable'
  rm -f "$drained" "$active_operation"
  sync -f "$state_root" 2>/dev/null || block 'cleared drain marker is not durable'
  if [[ "$changed" == yes ]]; then report CHANGED yes retained-state "$(rollback_available)"; else report NO_CHANGE no retained-state "$(rollback_available)"; fi
}

observer_boot_link() {
  case $1 in
    *.socket) printf '%s/sockets.target.wants/%s\n' "$systemd_root" "$1" ;;
    *.timer) printf '%s/timers.target.wants/%s\n' "$systemd_root" "$1" ;;
  esac
}

verify_observer_units() {
  local unit managed expected effective boot settings path owned
  for unit in "${observer_units[@]}"; do
    owned=0
    managed=$systemd_root/$unit
    expected=$observer/host/systemd/$unit
    boot=$(observer_boot_link "$unit")
    if [[ -n $boot && ( -e ${boot%/*} || -L ${boot%/*} ) ]]; then
      secure_directory "${boot%/*}" 755 0
    fi
    for path in "$managed" "$boot"; do
      if [[ -n $path && ( -e $path || -L $path ) ]]; then
        if [[ ! -L $path ]] || { [[ $(readlink "$path") != "$expected" ]] &&
          [[ $path != "$boot" || $(readlink "$path") != "$managed" || ! -L $managed ]]; }; then
          block "unmanaged deployer observer unit or boot link: $unit"
        fi
        owned=1
      fi
    done
    settings=$(systemctl show --property=FragmentPath,DropInPaths,NeedDaemonReload "$unit") ||
      block "could not inspect deployer observer unit: $unit"
    effective=$(sed -n 's/^FragmentPath=//p' <<<"$settings")
    [[ -z $effective || $effective == "$expected" || ( $effective == "$managed" && -L $managed ) ]] ||
      block "unmanaged deployer observer unit: $unit"
    [[ -z $effective ]] || owned=1
    if [[ $mode == enable-observer ]]; then
      grep -Fxq 'DropInPaths=' <<<"$settings" || block "deployer observer unit has overrides: $unit"
      if [[ ${1:-} == loaded ]] && { [[ -z $effective ]] || ! grep -Fxq 'NeedDaemonReload=no' <<<"$settings"; }; then
        block "effective deployer observer unit is unverified: $unit"
      fi
    fi
    if ((owned)); then printf '%s\n' "$unit"; fi
  done
}

verify_observer_identity() {
  local database entry dynamic active status
  for database in passwd group; do
    status=0
    getent -s files "$database" ci-fleet-deployer-web >/dev/null || status=$?
    [[ $status == 2 ]] || block 'deployer observer web identity collides with a local account'
    status=0
    entry=$(getent "$database" ci-fleet-deployer-web) || status=$?
    if [[ $status == 2 ]]; then continue; fi
    [[ $status == 0 ]] || block 'could not inspect deployer observer web identity'
    dynamic=$(getent -s systemd "$database" ci-fleet-deployer-web) ||
      block 'deployer observer web identity collides with an existing account'
    active=$(systemctl show --property=ActiveState,DynamicUser,User ci-fleet-deployer-observer.service)
    if [[ $entry != "$dynamic" ]] || ! grep -Fxq 'ActiveState=active' <<<"$active" ||
      ! grep -Fxq 'DynamicUser=yes' <<<"$active" || ! grep -Fxq 'User=ci-fleet-deployer-web' <<<"$active"; then
      block 'deployer observer web identity cannot be verified'
    fi
  done
}

enable_observer() {
  local observer_group=ci-fleet-deployer-observer output gid members name path metadata blob file_mode kind socket_before
  local access=$etc_root/observer
  local -a payload=(scripts/deployer_observer.py scripts/deployer_snapshot.py scripts/endpoint_snapshot_store.py
    scripts/observer_http.py scripts/tester_observer.css)
  payload+=("${observer_units[@]/#/host/systemd/}")
  for path in "$install_root" "$systemd_root"; do
    secure_directory "$path" 755 0 || block 'deployer installation directories are absent or unsafe'
  done
  secure_directory "$state_root" 700 0 || block 'deployer installation state is absent'
  core_ref=$observer_ref
  current_matches || block 'observer revision must match the installed deployer release'
  secure_file "$state_file" 'deployer install state'
  secure_file "$active_policy" 'active deployer policy'
  [[ $(git -C "$repo_root" --no-replace-objects rev-parse 'HEAD^{commit}') == "$observer_ref" ]] ||
    block 'observer revision must match the exact reviewed checkout HEAD'
  verify_observer_units >/dev/null
  verify_observer_identity

  if [[ -e $observer_stage || -L $observer_stage ]]; then
    secure_observer_stage
    rm -rf -- "$observer_stage"
  fi
  install -d -m 0700 "$observer_stage"
  staging_path=$observer_stage
  install -d -m 0755 "$observer_stage/scripts" "$observer_stage/host/systemd"
  for path in "${payload[@]}"; do
    metadata=$(git -C "$repo_root" --no-replace-objects ls-tree "$observer_ref" -- "$path") ||
      block 'could not read the reviewed observer package'
    read -r file_mode kind blob name <<<"$metadata"
    [[ $file_mode =~ ^100(644|755)$ && $kind == blob && $blob =~ ^[0-9a-f]{40}$ && $name == "$path" ]] ||
      block 'reviewed observer package contains invalid files'
    git -C "$repo_root" --no-replace-objects cat-file blob "$blob" >"$observer_stage/$path"
    [[ $(git hash-object "$observer_stage/$path") == "$blob" ]] || block 'observer package blob does not match its commit'
    chmod 0444 "$observer_stage/$path"
  done
  printf '%s\n' "$observer_ref" >"$observer_stage/.revision"
  chmod 0444 "$observer_stage/.revision"
  python3 -EsB "$observer_stage/scripts/deployer_snapshot.py" check-access "$access" ||
    block 'deployer observer gateway policy or separate read bearer is missing or unsafe'

  if [[ -e $observer || -L $observer ]]; then
    secure_directory "$observer" 555 0
    for path in .revision "${payload[@]}"; do
      secure_file "$observer/$path" 'installed deployer observer file' 444
      cmp -s "$observer/$path" "$observer_stage/$path" || block 'disable the previous observer before replacing it'
    done
    rm -rf -- "$observer_stage"
  else
    chmod 0555 "$observer_stage" "$observer_stage/scripts" "$observer_stage/host" "$observer_stage/host/systemd"
    mv -T -- "$observer_stage" "$observer"
    observer_changed=yes
    sync -f "$install_root"
  fi
  staging_path=

  printf 'g %s -\n' "$observer_group" | systemd-sysusers - >/dev/null
  output=$(getent group "$observer_group") || block 'dedicated deployer observer group is missing'
  IFS=: read -r _ _ gid members <<<"$output"
  [[ $gid =~ ^[1-9][0-9]*$ && -z $members ]] || block 'deployer observer requires a dedicated group without members'
  output=$(getent passwd) || block 'could not inspect observer group members'
  if awk -F: -v gid="$gid" '$4 == gid {found=1} END {exit !found}' <<<"$output"; then
    block 'a local account uses the deployer observer group'
  fi
  for path in "$observer_store" "$observer_store/exports"; do
    if [[ ! -e $path && ! -L $path ]]; then
      install -d -m 0750 -g "$gid" "$path"
      observer_changed=yes
    fi
    secure_directory "$path" 750 0
    [[ $(stat -c %g "$path") == "$gid" ]] || block 'deployer export group differs from the dedicated group'
  done
  for name in "${observer_units[@]}"; do
    if [[ ! -L $systemd_root/$name ]]; then
      ln -s "$observer/host/systemd/$name" "$systemd_root/$name"
      observer_changed=yes
    fi
  done
  systemctl daemon-reload
  verify_observer_units loaded >/dev/null
  socket_before=$(systemctl show --property=ActiveState --value "$observer_socket") ||
    block 'could not read deployer observer socket status'
  systemctl start "$observer_socket" || block 'cannot start deployer observer on loopback port 80; inspect the existing listener'
  observer_changed=yes
  if ! systemctl start "$observer_timer"; then
    if [[ $socket_before != active ]]; then systemctl stop "$observer_socket" || true; fi
    block 'could not start deployer observer publisher timer'
  fi
  systemctl enable "$observer_socket" "$observer_timer"
  report CHANGED yes none
}

secure_observer_stage() {
  [[ ! -L $observer_stage && -d $observer_stage && $(stat -c '%u:%a' "$observer_stage") =~ ^$expected_uid:(700|555)$ ]] ||
    block 'unsafe deployer observer staging directory'
}

disable_observer() {
  local unit path boot active managed
  for path in "$install_root" "$systemd_root"; do
    secure_directory "$path" 755 0 || block 'deployer installation directories are absent or unsafe'
  done
  managed=$(verify_observer_units)
  while IFS= read -r unit; do
    [[ -n $unit ]] || continue
    systemctl stop "$unit" || true
    active=$(systemctl show --property=ActiveState --value "$unit") ||
      block "could not verify observer service stopped: $unit"
    [[ $active == inactive || $active == failed ]] || block "observer service is still running: $unit"
  done <<<"$managed"
  for unit in "${observer_units[@]}"; do
    boot=$(observer_boot_link "$unit")
    if [[ -n $boot ]]; then rm -f -- "$boot"; fi
    rm -f -- "$systemd_root/$unit"
  done
  systemctl daemon-reload
  sync -f "$systemd_root"
  for path in "$observer" "$observer_stage" "$observer_store"; do
    [[ -e $path || -L $path ]] || continue
    case "$path" in
      "$observer") secure_directory "$path" 555 0 || block 'unsafe deployer observer package' ;;
      "$observer_stage") secure_observer_stage ;;
      *) secure_directory "$path" 750 0 || block 'unsafe deployer export directory' ;;
    esac
    rm -rf -- "$path"
  done
  report CHANGED yes none
}

if [[ $mode == enable-observer || $mode == disable-observer ]]; then
  secure_directory "$lock_root" 700 0 || block 'the installed deployer operation lock is unavailable'
  acquire_role_lock
  if [[ $mode == enable-observer ]]; then enable_observer; else disable_observer; fi
  exit
fi

validate_config
if [[ "$mode" == drain || "$mode" == uninstall || "$mode" == rollback ]]; then
  require_maintenance_host
else
  validate_checkout
  require_host
fi
case "$mode" in
  check) acquire_check_lock; perform_check ;;
  install|upgrade|repair) acquire_lock
    if ((recovered_rollback)); then report_committed_rollback; else perform_converge; fi ;;
  rollback) acquire_lock; perform_rollback ;;
  drain) acquire_lock; perform_drain ;;
  resume) acquire_lock; perform_resume ;;
  uninstall) perform_uninstall ;;
esac
