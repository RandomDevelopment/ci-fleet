#!/usr/bin/env bash
set -Eeuo pipefail
set +x
export PYTHONDONTWRITEBYTECODE=1
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

operation=${1:-}
case "$operation" in health|cleanup|deploy|drain) ;; *) printf 'ERROR: usage: deployer-runtime.sh health|cleanup|deploy|drain\n' >&2; exit 2 ;; esac

root=${CI_FLEET_DEPLOYER_ROOT:-}
testing=${CI_FLEET_DEPLOYER_TESTING:-0}
[[ -z "$root" || "$testing" == 1 ]] || { printf 'ERROR: alternate root is test-only\n' >&2; exit 2; }
[[ -z ${CI_FLEET_DEPLOYER_TEST_DOCKER_SOCKET:-} || "$testing" == 1 ]] || { printf 'ERROR: test Docker socket override is test-only\n' >&2; exit 2; }
if [[ "$testing" == 1 && -z "$root" ]]; then printf 'ERROR: test mode requires an alternate root\n' >&2; exit 2; fi
root_path() { printf '%s%s' "$root" "$1"; }
config=${CI_FLEET_DEPLOYER_CONFIG:-$(root_path /var/lib/ci-fleet-deployer/active-policy.conf)}
request=${CI_FLEET_DEPLOYER_REQUEST:-$(root_path /var/lib/ci-fleet-deployer/request.conf)}
state_root=$(root_path /var/lib/ci-fleet-deployer)
transaction_root=$(root_path /opt/ci-fleet-deployer/.installer-transactions)
log_root=$(root_path /var/log/ci-fleet-deployer)
lock_dir=$(root_path /var/lock/ci-fleet-deployer)
evidence_dir=$(root_path /etc/ci-fleet-deployer/evidence)
deployer_etc=$(root_path /etc/ci-fleet-deployer)
credential_dir=$deployer_etc/credentials
active=$state_root/active-operation
drained=$state_root/drained
last_request=$state_root/last-request.conf
consumed_root=$log_root/consumed-requests
install_state=$state_root/install-state.json
installed_policy=$state_root/active-policy.conf
deployed_root=$state_root/deployed
deployed_current=$deployed_root/current
audit_log=$log_root/audit.log
systemd_root=$(root_path /etc/systemd/system)

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
prepare_restore_target() {
  local destination=$1 parent
  parent=$(dirname "$destination")
  [[ -d $parent && ! -L $parent && $(realpath -e -- "$parent") == "$parent" && $(stat -c '%u:%a' "$parent") == "$expected_uid:700" ]] || return 1
  [[ ! -L $destination && ( ! -e $destination || -f $destination || -d $destination ) ]] || return 1
  if [[ -d $destination ]]; then
    [[ $(stat -c %u "$destination") == "$expected_uid" ]] || return 1
    rm -rf -- "$destination" || return
  fi
}
restore_encoded_file() {
  local destination=$1 encoded=$2 temporary
  prepare_restore_target "$destination" || return
  temporary=$(mktemp "$(dirname "$destination")/.restore.XXXXXX") || return
  printf '%s' "$encoded" | base64 -d >"$temporary" || { rm -f "$temporary"; return 1; }
  chown "$expected_uid" "$temporary" || { rm -f "$temporary"; return 1; }
  chmod 0600 "$temporary" || { rm -f "$temporary"; return 1; }
  mv -Tf "$temporary" "$destination"
}
restore_rollback_pair() {
  local path
  [[ ${lkg_captured:-0} == 1 ]] || return 0
  if [[ ${lkg_backed_up:-0} == 1 ]]; then
    restore_encoded_file "$previous_state" "$lkg_state_backup" || return
    restore_encoded_file "$previous_policy" "$lkg_policy_backup" || return
  else
    for path in "$previous_state" "$previous_policy"; do
      prepare_restore_target "$path" && rm -f -- "$path" || return
    done
  fi
  sync -f "$state_root" 2>/dev/null
}
restore_consumed_requests() {
  local id entry
  local -a entries=()
  local -A retained=()
  [[ -d $log_root && ! -L $log_root && $(realpath -e -- "$log_root") == "$log_root" && $(stat -c '%u:%a' "$log_root") == "$expected_uid:700" ]] || return 1
  if [[ -e $consumed_root || -L $consumed_root ]]; then
    [[ -d $consumed_root && ! -L $consumed_root ]] || return 1
    chown "$expected_uid" "$consumed_root" || return
    chmod 0700 "$consumed_root" || return
  else
    install -d -m 0700 "$consumed_root" || return
  fi
  shopt -s nullglob dotglob
  entries=("$consumed_root"/*)
  shopt -u nullglob dotglob
  for entry in "${entries[@]}"; do
    [[ -f $entry && ! -L $entry ]] || return 1
  done
  for id in "${consumed_requests[@]}"; do
    retained[$id]=1
    [[ ! -L $consumed_root/$id && ( ! -e $consumed_root/$id || -f $consumed_root/$id ) ]] || return 1
    [[ ! -f $consumed_root/$id || $(stat -c '%u:%a:%s' "$consumed_root/$id") != "$expected_uid:600:0" ]] || continue
    install -m 0600 /dev/null "$consumed_root/$id" || return
    sync -f "$consumed_root/$id" 2>/dev/null || return
  done
  # Make every captured approval durable before pruning adapter-added entries.
  sync -f "$consumed_root" "$log_root" 2>/dev/null || return
  for entry in "${entries[@]}"; do
    id=${entry##*/}
    [[ $id =~ ^(approval-)?[0-9a-f]{64}$ && -v "retained[$id]" ]] || { rm -f -- "$entry" || return; }
  done
  sync -f "$consumed_root" "$log_root" 2>/dev/null
}
publish_deployed_backup() {
  local pointer
  if [[ ! -d "$deployed_root" || -L "$deployed_root" || $(stat -c '%u:%a' "$deployed_root" 2>/dev/null) != "$expected_uid:700" ]]; then
    rm -rf -- "$deployed_root"
    install -d -m 0700 "$deployed_root" || return
  fi
  rm -rf -- "$snapshot"
  install -d -m 0700 "$snapshot" || return
  restore_encoded_file "$snapshot/policy.conf" "$snapshot_policy_backup" || return
  restore_encoded_file "$snapshot/state.json" "$snapshot_state_backup" || return
  pointer=$(mktemp -u "$deployed_root/.current.XXXXXX") || return
  snapshot_pointer=$pointer
  ln -s "${snapshot##*/}" "$pointer" || return
  sync -f "$snapshot/policy.conf" "$snapshot/state.json" 2>/dev/null || return
  sync -f "$snapshot" 2>/dev/null || sync "$snapshot" 2>/dev/null || return
  mv -Tf "$pointer" "$deployed_current" || return
  sync -f "$deployed_root" 2>/dev/null || sync "$deployed_root" 2>/dev/null || return
  snapshot_pointer=$deployed_current
  snapshot=
}
if [[ $operation == deploy && -z ${CI_FLEET_DEPLOYER_INHIBITED:-} ]]; then
  export CI_FLEET_DEPLOYER_INHIBITED=1
  [[ $testing != 1 || -z ${CI_FLEET_DEPLOYER_TEST_INHIBITOR_LOG:-} ]] || printf '%s\n' deploy >>"$CI_FLEET_DEPLOYER_TEST_INHIBITOR_LOG"
  exec systemd-inhibit --what=shutdown:sleep --mode=block --who=ci-fleet-deployer \
    --why='approved deployment is active' -- "$0" deploy
fi
discard_unpublished_snapshot() {
  local target
  if [[ -n ${snapshot:-} && -d $snapshot && ! -L $snapshot ]]; then
    target=$(readlink "$deployed_current" 2>/dev/null || true)
    if [[ $target != "${snapshot##*/}" ]]; then rm -rf -- "$snapshot"; fi
  fi
}
deploy_exit() {
  local status=$?
  local recorded_status=${adapter_status:-$status}
  local state_root_safe=1 log_parent=${log_root%/*}
  # The adapter may recursively clear its writable state root or drift its
  # metadata. Recreate or repair only a real directory; unsafe types fail.
  if [[ ${audit_pending:-0} == 1 && ! -e "$state_root" && ! -L "$state_root" ]]; then
    install -d -m 0700 "$state_root" 2>/dev/null || { status=1; state_root_safe=0; }
  fi
  if [[ -e "$state_root" || -L "$state_root" ]]; then
    if [[ -d "$state_root" && ! -L "$state_root" ]]; then
      chown "$expected_uid" "$state_root" 2>/dev/null || status=1
      chmod 0700 "$state_root" 2>/dev/null || status=1
    fi
    [[ -d "$state_root" && ! -L "$state_root" && $(stat -c '%u:%a' "$state_root" 2>/dev/null) == "$expected_uid:700" ]] || { status=1; state_root_safe=0; }
  fi
  if [[ ${audit_pending:-0} == 1 && ! -e $log_root && ! -L $log_root ]]; then
    if [[ -d $log_parent && ! -L $log_parent && $(realpath -e -- "$log_parent") == "$log_parent" && $(stat -c %u "$log_parent") == "$expected_uid" ]]; then
      install -d -m 0700 "$log_root" 2>/dev/null || status=1
    else
      status=1
    fi
  fi
  if [[ ${audit_pending:-0} == 1 && -d $log_root && ! -L $log_root && $(realpath -e -- "$log_root") == "$log_root" ]]; then
    if [[ -d "$log_root" && ! -L "$log_root" ]]; then
      chown "$expected_uid" "$log_root" 2>/dev/null || status=1
      chmod 0700 "$log_root" 2>/dev/null || status=1
    fi
    [[ -d "$log_root" && ! -L "$log_root" && $(stat -c '%u:%a' "$log_root" 2>/dev/null) == "$expected_uid:700" ]] || status=1
    restore_consumed_requests 2>/dev/null || status=1
    # If the adapter replaced the audit log, restore the durable prefix copy
    # (or the opened inode) under its name before appending the terminal
    # failure record, so the record is never written only to an unlinked inode.
    if [[ -f "$audit_log" && ! -L "$audit_log" && $(stat -c '%u:%a' "$audit_log" 2>/dev/null) != "$expected_uid:600" ]]; then
      chown "$expected_uid" "$audit_log" 2>/dev/null || status=1
      chmod 0600 "$audit_log" 2>/dev/null || status=1
    fi
    if [[ ! -e "$audit_log" || $(stat -Lc '%d:%i' /proc/self/fd/8 2>/dev/null) != $(stat -c '%d:%i' "$audit_log" 2>/dev/null) ]] ||
       [[ -n ${audit_prefix_sha:-} && $(sha256sum "$audit_log" 2>/dev/null | cut -d' ' -f1) != "$audit_prefix_sha" ]]; then
      if [[ -L "$audit_log" ]]; then rm -f -- "$audit_log" || status=1; fi
      if [[ -n ${audit_prefix_backup:-} ]]; then
        restore_encoded_file "$audit_log" "$audit_prefix_backup" 2>/dev/null || status=1
      else
        restore_encoded_file "$audit_log" "$(base64 -w0 /proc/self/fd/8)" 2>/dev/null || status=1
      fi
      chmod 0600 "$audit_log" 2>/dev/null || true
      printf 'time=%s environment=%s target=%s source=%s artifact=%s approval=%s approver=%s policy=%s checkpoint=%s authorized_by=%s gate=%s result=failed phase=%s status=%s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${req[ENVIRONMENT]}" "${req[TARGET_ID]}" \
        "${req[SOURCE_COMMIT]}" "${req[ARTIFACT_IMAGE]#*@}" "${req[APPROVAL_ID]}" "${req[APPROVAL_IDENTITY]}" "${req[POLICY_IDENTITY]}" \
        "${checkpoint[CHECKPOINT_ID]:-none}" "${production[AUTHORIZED_BY]:-none}" "${production[GATE_ID]:-none}" \
        "${audit_phase:-post-consumption}" "$recorded_status" >>"$audit_log" || status=1
    else
      printf 'time=%s environment=%s target=%s source=%s artifact=%s approval=%s approver=%s policy=%s checkpoint=%s authorized_by=%s gate=%s result=failed phase=%s status=%s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${req[ENVIRONMENT]}" "${req[TARGET_ID]}" \
        "${req[SOURCE_COMMIT]}" "${req[ARTIFACT_IMAGE]#*@}" "${req[APPROVAL_ID]}" "${req[APPROVAL_IDENTITY]}" "${req[POLICY_IDENTITY]}" \
        "${checkpoint[CHECKPOINT_ID]:-none}" "${production[AUTHORIZED_BY]:-none}" "${production[GATE_ID]:-none}" \
        "${audit_phase:-post-consumption}" "$recorded_status" >&8 || status=1
    fi
    sync -f "$audit_log" 2>/dev/null || sync "$audit_log" 2>/dev/null || status=1
  elif [[ ${audit_pending:-0} == 1 ]]; then
    status=1
  fi
  if [[ ${application_changed:-0} == 1 && ${snapshot_pointer:-} != "$deployed_current" ]]; then
    publish_deployed_backup 2>/dev/null || { rm -f -- "$deployed_current"; status=1; }
  fi
  # On failure, restore the validated incumbent deployed pointer before the
  # active-operation guard is durably cleared — but only when the new pointer
  # was never published. After publication the new pointer is the truth: the
  # application has changed and restoring the incumbent would falsify state.
  if [[ ${audit_pending:-0} == 1 && ${application_changed:-0} != 1 && -n ${incumbent_pointer:-} && ${snapshot_pointer:-} != "$deployed_current" ]]; then
    # Restore the incumbent snapshot content from process memory when the
    # adapter deleted its writable state root.
    if [[ -n ${incumbent_policy_backup:-} && -n ${incumbent_state_backup:-} && $state_root_safe == 1 ]]; then
      if [[ ! -e "$deployed_root" && ! -L "$deployed_root" ]]; then install -d -m 0700 "$deployed_root" 2>/dev/null || status=1; fi
      if [[ -d "$deployed_root" && ! -L "$deployed_root" ]]; then
        chown "$expected_uid" "$deployed_root" 2>/dev/null || status=1
        chmod 0700 "$deployed_root" 2>/dev/null || status=1
      fi
      [[ -d "$deployed_root" && ! -L "$deployed_root" && $(stat -c '%u:%a' "$deployed_root" 2>/dev/null) == "$expected_uid:700" ]] || status=1
      if [[ -e "$deployed_root/$incumbent_pointer" || -L "$deployed_root/$incumbent_pointer" ]]; then
        [[ -d "$deployed_root/$incumbent_pointer" && ! -L "$deployed_root/$incumbent_pointer" ]] || { rm -rf -- "${deployed_root:?}/$incumbent_pointer"; mkdir -m 0700 "$deployed_root/$incumbent_pointer"; }
        chown "$expected_uid" "$deployed_root/$incumbent_pointer" 2>/dev/null || status=1
        chmod 0700 "$deployed_root/$incumbent_pointer" 2>/dev/null || status=1
      fi
      mkdir -m 0700 "$deployed_root/$incumbent_pointer" 2>/dev/null || true
      restore_encoded_file "$deployed_root/$incumbent_pointer/policy.conf" "$incumbent_policy_backup" 2>/dev/null || status=1
      restore_encoded_file "$deployed_root/$incumbent_pointer/state.json" "$incumbent_state_backup" 2>/dev/null || status=1
    fi
    if [[ ! -L "$deployed_current" || $(readlink "$deployed_current") != "$incumbent_pointer" ]]; then
      rm -f -- "$deployed_current"
      ln -s "$incumbent_pointer" "$deployed_current" 2>/dev/null || status=1
      sync -f "$deployed_root" 2>/dev/null || sync "$deployed_root" 2>/dev/null || status=1
    fi
  fi

  if [[ $state_root_safe == 1 ]]; then restore_rollback_pair 2>/dev/null || status=1; fi
  if [[ ${audit_pending:-0} == 1 && ${last_request_captured:-0} == 1 && ${completed_request_published:-0} != 1 && $state_root_safe == 1 ]]; then
    if [[ ${last_request_backed_up:-0} == 1 ]]; then
      restore_encoded_file "$last_request" "$last_request_backup" 2>/dev/null || status=1
    else
      { prepare_restore_target "$last_request" && rm -f -- "$last_request"; } 2>/dev/null || status=1
    fi
  fi
  if [[ ${audit_pending:-0} == 1 && -n ${snapshot_policy_backup:-} && -n ${snapshot_state_backup:-} && $state_root_safe == 1 ]]; then
    restore_encoded_file "$installed_policy" "$snapshot_policy_backup" 2>/dev/null || status=1
    restore_encoded_file "$install_state" "$snapshot_state_backup" 2>/dev/null || status=1
  fi
  rm -f "$active" "${active_temporary:-}" "${request_snapshot:-}" "${policy_snapshot:-}" || true
  sync -f "$state_root" 2>/dev/null || sync "$state_root" 2>/dev/null || status=1
  discard_unpublished_snapshot || status=1
  if [[ -n ${snapshot_pointer:-} && $snapshot_pointer != "$deployed_current" ]]; then rm -f "$snapshot_pointer"; fi
  return "$status"
}
expected_uid=0
[[ "$testing" != 1 ]] || expected_uid=$(id -u)
# Docker checks must target the host's local daemon, not an inherited remote
# DOCKER_HOST or selected context.
DOCKER_HOST=unix://$(root_path /run/docker.sock)
export DOCKER_HOST
unset DOCKER_CONTEXT
declare -A production=()
secure_file() {
  local path=$1 description=$2 mode=${3:-600}
  [[ ! -L "$path" && -f "$path" ]] || die "$description must be a regular file, not a symlink"
  [[ "$path" == "$(realpath -m -- "$path")" ]] || die "$description path contains a symlink or non-canonical component"
  [[ $(realpath -e -- "$path") == $(realpath -m -- "$path") ]] || die "$description path contains a symlink"
  [[ $(stat -c '%u:%a' "$path") == "$expected_uid:$mode" ]] || die "$description has unsafe owner or mode"
}
secure_adapter_input() {
  local links size
  secure_file "$@"
  # The broker's protected_file rejects linked or oversized inputs at dispatch.
  read -r links size < <(stat -c '%h %s' -- "$1") || die "cannot inspect $2"
  [[ $links == 1 ]] || die "$2 must have exactly one link"
  ((size <= 1024 * 1024)) || die "$2 exceeds 1 MiB"
}
secure_directory() {
  local path=$1 description=$2
  [[ ! -L "$path" && -d "$path" && $(stat -c '%u:%a' "$path") == "$expected_uid:700" ]] || die "$description has unsafe owner, mode, or type"
}
reject_other_role_state() {
  local unit runner_unit path output loaded_unit inventory_status
  local -a controller_units=(ci-fleet-health.service ci-fleet-health.timer ci-fleet-reconcile.service ci-fleet-reconcile.timer ci-fleet-cleanup.service ci-fleet-cleanup.timer ci-fleet-drift.service ci-fleet-drift.timer ci-fleet-capacity.service ci-fleet-capacity.timer actions.runner.service)
  for path in "$root/opt/ci-fleet-tester" "$root/etc/ci-fleet-tester" "$root/var/lib/ci-fleet-tester" "$systemd_root"/ci-fleet-tester*; do
    [[ ! -e "$path" && ! -L "$path" ]] || die 'tester host state is present'
  done
  for path in "$systemd_root/ci-fleet-status-receiver.service" "$root/etc/ci-fleet-status" "$root/var/lib/ci-fleet-status" "$root/opt/ci-fleet-status" "$root/var/lib/ci-fleet-status-installer"; do
    [[ ! -e "$path" && ! -L "$path" ]] || die 'status receiver state is present'
  done
  for unit in "${controller_units[@]}"; do
    [[ ! -e "$systemd_root/$unit" && ! -L "$systemd_root/$unit" && ! -L "$systemd_root/multi-user.target.wants/$unit" && ! -L "$systemd_root/timers.target.wants/$unit" ]] || die 'ordinary CI controller or runner state is present'
  done
  shopt -s nullglob
  for runner_unit in "$systemd_root"/actions.runner.*.service "$systemd_root"/multi-user.target.wants/actions.runner.*.service; do
    shopt -u nullglob
    [[ -n "$runner_unit" ]] && die 'ordinary GitHub Actions runner service is present'
  done
  shopt -u nullglob
  for path in "$root/etc/ci-fleet/ci-fleet.env" "$root/etc/ci-fleet/host.env" "$root/etc/ci-fleet/secrets" "$root/opt/ci-fleet/current" "$root/var/lib/ci-fleet/install-state.json" "$root/var/lib/ci-fleet-observer" "$systemd_root"/ci-fleet-observer*; do
    [[ ! -e "$path" && ! -L "$path" ]] || die 'ordinary CI controller or runner state is present'
  done
  inventory_status=0
  output=$(SYSTEMD_COLORS=0 systemctl list-unit-files --all --full --plain --no-legend --no-pager 2>&1) || inventory_status=$?
  # list-unit-files returns status 1 for an empty inventory without diagnostics.
  if ((inventory_status != 0)); then
    [[ $inventory_status == 1 && -z $output ]] || die 'systemd unit-file inventory failed'
  fi
  output+=$'\n'
  output+=$(SYSTEMD_COLORS=0 systemctl list-units --all --full --plain --no-legend --no-pager 2>&1) || die 'systemd loaded-unit inventory failed'
  while read -r loaded_unit _; do
    case "$loaded_unit" in
      ci-fleet-tester*) die 'tester host state is present' ;;
      ci-fleet-status-receiver.service) die 'status receiver state is present' ;;
      actions.runner.service|actions.runner.*.service) die 'ordinary GitHub Actions runner service is present' ;;
      ci-fleet-observer*) die 'ordinary CI observer service is present' ;;
    esac
    for unit in "${controller_units[@]}"; do
      [[ "$loaded_unit" != "$unit" ]] || die 'ordinary CI controller or runner state is present'
    done
  done <<<"$output"
}
reject_mixed_role() {
  local line output expected="deployer|${cfg[DEPLOYER_IDENTITY]}|${cfg[ENVIRONMENT]}|${cfg[TARGET_ID]}"
  reject_other_role_state
  output=$(docker ps -a --format '{{.ID}}|{{.Label "io.randomdevelopment.ci-fleet.role"}}|{{.Label "io.randomdevelopment.ci-fleet.identity"}}|{{.Label "io.randomdevelopment.ci-fleet.environment"}}|{{.Label "io.randomdevelopment.ci-fleet.target"}}') || die 'Docker workload inventory failed'
  while IFS= read -r line; do [[ -z "$line" || ${line#*|} == "$expected" ]] || die 'unrelated Docker workload is present'; done <<<"$output"
  output=$(docker network ls --filter type=custom --format '{{.ID}}|{{.Label "io.randomdevelopment.ci-fleet.role"}}|{{.Label "io.randomdevelopment.ci-fleet.identity"}}|{{.Label "io.randomdevelopment.ci-fleet.environment"}}|{{.Label "io.randomdevelopment.ci-fleet.target"}}') || die 'Docker network inventory failed'
  while IFS= read -r line; do [[ -z "$line" || ${line#*|} == "$expected" ]] || die 'incompatible custom Docker network is present'; done <<<"$output"
  output=$(docker volume ls --format '{{.Name}}|{{.Label "io.randomdevelopment.ci-fleet.role"}}|{{.Label "io.randomdevelopment.ci-fleet.identity"}}|{{.Label "io.randomdevelopment.ci-fleet.environment"}}|{{.Label "io.randomdevelopment.ci-fleet.target"}}') || die 'Docker volume inventory failed'
  while IFS= read -r line; do [[ -z "$line" || ${line#*|} == "$expected" ]] || die 'incompatible Docker volume is present'; done <<<"$output"
}
inside() {
  local path=$1 base=$2
  [[ $(realpath -m -- "$path") == "$(realpath -m -- "$base")/"* ]]
}
valid_utc() {
  local value=$1
  [[ "$value" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] && [[ $(date -u -d "$value" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) == "$value" ]]
}
not_drained() {
  if [[ -e "$drained" || -L "$drained" ]]; then
    secure_file "$drained" 'drain marker'
    die 'deployer is drained'
  fi
}
parse_file() {
  local path=$1 prefix=$2 kind=$3 allowed=$4 line key value
  declare -gA "$prefix=()"
  local -n output=$prefix
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" && ${line:0:1} != '#' ]] || continue
    [[ "$line" == *=* ]] || die "malformed $kind line"
    key=${line%%=*}; value=${line#*=}
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ && -n "$value" && "$value" != *$'\r'* ]] || die "malformed $kind line"
    [[ " $allowed " == *" $key "* ]] || die "unknown $kind key"
    [[ ! -v "output[$key]" ]] || die "duplicate $kind key"
    # key indexes a nameref to an associative array.
    # shellcheck disable=SC2004
    output[$key]=$value
  done <"$path"
}

validate_credential() {
  local -n credential_policy=${1:-cfg}
  local key
  for key in CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE ENVIRONMENT; do [[ -v "credential_policy[$key]" ]] || die "credential policy is missing $key"; done
  [[ $testing == 1 || ${credential_policy[CREDENTIAL_PROVIDER]} == file ]] || die 'contained adapters require a materialized file credential'
  secure_directory "$deployer_etc" 'deployer configuration directory'
  secure_directory "$credential_dir" 'credential directory'
  [[ ${credential_policy[CREDENTIAL_SCOPE]} == "${credential_policy[ENVIRONMENT]}" ]] || die 'credential scope does not match the deployment environment'
  case ${credential_policy[CREDENTIAL_PROVIDER]} in
    file)
      inside "${credential_policy[CREDENTIAL_REF]}" "$credential_dir" || die 'credential reference is outside the protected credential directory'
      secure_adapter_input "${credential_policy[CREDENTIAL_REF]}" 'credential file'
      ;;
    external) [[ ${credential_policy[CREDENTIAL_REF]} =~ ^external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}$ ]] || die 'external credential reference is malformed' ;;
    *) die 'unsupported credential provider' ;;
  esac
}

secure_directory "$lock_dir" 'deployer lock directory'
if [[ -z ${CI_FLEET_DEPLOYER_REEXEC:-} ]]; then
  exec 9<"$lock_dir"
  flock -n 9 || die 'another deployer operation is running'
else
  # The re-executed process inherits the locked descriptor 9 from its parent;
  # reopening it would drop the lock during the handoff.
  [[ ${CI_FLEET_DEPLOYER_REEXEC} == 1 && -e /proc/$$/fd/9 && $(readlink -f /proc/$$/fd/9) == "$(readlink -f "$lock_dir")" ]] || die 'inherited deployer operation lock is absent or invalid'
  flock -n 9 || die 'another deployer operation is running'
fi
[[ ! -e "$lock_dir/adapter-unit" && ! -L "$lock_dir/adapter-unit" ]] || die 'interrupted installer adapter requires recovery'
shopt -s nullglob
transactions=("$state_root"/.transaction.* "$transaction_root"/.transaction.*)
shopt -u nullglob
((${#transactions[@]} == 0)) || die 'interrupted installer transaction requires recovery'
secure_directory "$state_root" 'deployer state directory'
[[ ! -e "$state_root/.adapter-recovery/pending-unit" && ! -L "$state_root/.adapter-recovery/pending-unit" ]] || die 'interrupted runtime adapter requires operator recovery'

secure_file "$config" 'deployer configuration'
if [[ $operation == health || $operation == cleanup ]]; then
  if [[ $testing == 1 ]]; then
    policy_snapshot=$(mktemp "${TMPDIR:-/tmp}/ci-fleet-deployer-policy.XXXXXX")
  else
    secure_directory "$state_root/.adapter-recovery" 'adapter recovery directory'
    policy_snapshot=$(mktemp "$state_root/.adapter-recovery/.policy.XXXXXX")
  fi
else
  policy_snapshot=$(mktemp "$state_root/.active-policy.XXXXXX")
fi
install -m 0600 "$config" "$policy_snapshot"
config=$policy_snapshot
trap 'rm -f "${policy_snapshot:-}"' EXIT
config_keys='SCHEMA_VERSION CORE_REF ENVIRONMENT TARGET_ID DEPLOYER_IDENTITY DOCKER_SOCKET ADAPTER_PATH ADAPTER_SHA256 CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE APPROVAL_PROVIDER APPROVAL_EVIDENCE_PATH APPROVAL_CAPABILITY_EVIDENCE_PATH PRODUCTION_AUTHORIZATION_EVIDENCE_PATH CHECKPOINT_EVIDENCE_PATH SOURCE_COMMIT ARTIFACT_IMAGE NETWORK_HOST MIN_DISK_GIB REQUIRE_COMPOSE ROLLBACK_EXCLUSIVE_SERVICES ROLLBACK_STOP_TIMEOUT_SECONDS ROLLBACK_STOP_SIGNAL'
parse_file "$config" cfg configuration "$config_keys"
[[ $testing == 1 || -v 'cfg[DOCKER_SOCKET]' ]] || die 'configuration requires a dedicated rootless Docker socket'
DOCKER_HOST=unix://${cfg[DOCKER_SOCKET]:-$(root_path /run/docker.sock)}
export DOCKER_HOST
for key in ENVIRONMENT TARGET_ID DEPLOYER_IDENTITY ADAPTER_PATH ADAPTER_SHA256 CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE APPROVAL_PROVIDER CHECKPOINT_EVIDENCE_PATH SOURCE_COMMIT ARTIFACT_IMAGE; do [[ -v "cfg[$key]" ]] || die "configuration is missing $key"; done
[[ ${cfg[SCHEMA_VERSION]:-} == 1 ]] || die 'configuration has an unsupported or missing schema version'
[[ ${cfg[CORE_REF]:-} =~ ^[0-9a-f]{40}$ ]] || die 'configuration is missing a valid core revision'
# A concurrent upgrade may switch current between ExecStart resolution and the
# lock; re-exec the release matching the active policy before trusting it.
own_realpath=$(realpath -e -- "${BASH_SOURCE[0]}")
if [[ $own_realpath == */releases/* ]]; then
  install_prefix=${own_realpath%%/releases/*}
  own_release=${own_realpath#*/releases/}
  own_release=${own_release%%/*}
  if [[ $own_release != "${cfg[CORE_REF]}" ]]; then
    selected=$install_prefix/releases/${cfg[CORE_REF]}/scripts/deployer-runtime.sh
    [[ -x $selected && ! -L $selected ]] || die 'active policy revision runtime is unavailable'
    [[ -z ${CI_FLEET_DEPLOYER_REEXEC:-} ]] || die 'runtime re-exec did not select the active revision'
    # Remove the snapshot before exec skips the EXIT trap.
    rm -f "$policy_snapshot"
    policy_snapshot=
    export CI_FLEET_DEPLOYER_REEXEC=1
    exec "$selected" "$operation"
  fi
fi
[[ ${cfg[ENVIRONMENT]} =~ ^[a-z][a-z0-9-]{0,31}$ && ${cfg[TARGET_ID]} =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || die 'invalid environment or target identity'
if [[ "$operation" == drain ]]; then
  reject_other_role_state
  [[ ! -e "$active" && ! -L "$active" ]] || die 'active deployment prevents drain'
  temporary=$(mktemp "$state_root/.drained.XXXXXX")
  chmod 0600 "$temporary"
  mv -Tf "$temporary" "$drained"
  sync -f "$drained" 2>/dev/null || sync "$drained" 2>/dev/null || die 'drain marker is not durable'
  sync -f "$state_root" 2>/dev/null || die 'drain marker publication is not durable'
  exit 0
fi
[[ ${cfg[ADAPTER_SHA256]} =~ ^[0-9a-f]{64}$ ]] || die 'invalid adapter digest'
inside "${cfg[ADAPTER_PATH]}" "$(root_path /etc/ci-fleet-deployer/adapters)" || die 'application adapter is outside the protected adapter directory'
secure_adapter_input "${cfg[ADAPTER_PATH]}" 'application adapter' 700
exec 7<"${cfg[ADAPTER_PATH]}"
[[ $(sha256sum /proc/$$/fd/7 | cut -d' ' -f1) == "${cfg[ADAPTER_SHA256]}" ]] || die 'application adapter digest mismatch'
adapter_path=/proc/$$/fd/7
validate_credential
python3 "$script_dir/deployer_adapter.py" validate-stop-policy --policy "$config" >/dev/null || die 'configuration has invalid rollback exclusive-service settings'
if [[ -e $log_root/pending-consumption.json || -L $log_root/pending-consumption.json ]]; then
  [[ $operation == deploy ]] || die 'pending approval consumption requires mutating installer recovery'
  reject_mixed_role
  python3 "$script_dir/deployer_adapter.py" consumption --store "$log_root" || die 'approval consumption recovery failed'
fi

run_application_adapter() {
  local action=$1 unit guard=$state_root/.adapter-recovery/pending-unit status=0 seconds=2400 recovery=$state_root/.adapter-recovery
  if [[ $testing == 1 ]]; then
    env CI_FLEET_DEPLOYER_CONFIG="$config" CI_FLEET_DEPLOYER_REQUEST="${request_snapshot:-}" "$adapter_path" "$action" 9<&-
    return
  fi
  [[ ! -e "$guard" && ! -L "$guard" ]] || die 'outstanding adapter guard requires operator recovery'
  secure_directory "$recovery" 'adapter recovery directory'
  case "$action" in health) seconds=120 ;; cleanup) seconds=600 ;; esac
  unit=ci-fleet-deployer-adapter-$$-$RANDOM.service
  (umask 077; printf '%s\n' "$unit" >"$guard")
  sync -f "$guard" "$recovery" 2>/dev/null || die 'adapter guard is not durable'
  local -a command=(python3 "$script_dir/deployer_adapter.py" run --policy "$config" --adapter "$adapter_path" --store "$recovery" --runtime "$(root_path /run/ci-fleet-deployer-adapters)" --credential-store "$(root_path /var/lib/ci-fleet-deployer-container-credentials)" --unit "$unit" --seconds "$seconds")
  [[ -z ${request_snapshot:-} ]] || command+=(--request "$request_snapshot")
  "${command[@]}" "$action" 8>&- 9<&- || status=$?
  python3 - "$script_dir" "$unit" <<'PYCODE' || die 'adapter termination could not be verified'
import sys
sys.path.insert(0, sys.argv[1])
from deployer_adapter import unit_inactive
raise SystemExit(0 if unit_inactive(sys.argv[2]) else 1)
PYCODE
  if [[ $action != deploy ]]; then
    python3 "$script_dir/deployer_adapter.py" journal-complete --store "$recovery" "$unit" || die 'adapter recovery requires operator reconciliation'
    rm -f "$guard"
    sync -f "$recovery" 2>/dev/null || die 'adapter guard retirement is not durable'
    python3 "$script_dir/deployer_adapter.py" journal-retire --store "$recovery" "$unit" || die 'completed adapter journal retirement failed'
  fi
  return "$status"
}

secure_directory "$log_root" 'deployer log directory'

case "$operation" in
  health)
    reject_mixed_role
    validate_credential
    run_application_adapter "$operation"
    ;;
  cleanup)
    not_drained
    reject_mixed_role
    validate_credential
    # Scheduled cleanup mutates application-owned resources; production paths
    # remain separately gated like deploy.
    [[ ${cfg[ENVIRONMENT]} != production ]] || die 'production cleanup is not authorized by the current accepted scope'
    run_application_adapter cleanup
    ;;
  deploy)
    not_drained
    [[ ! -e "$active" && ! -L "$active" ]] || die 'active operation marker requires recovery'
    reject_mixed_role
    secure_file "$request" 'deployment request'
    request_snapshot=$(mktemp "$state_root/.request.XXXXXX")
    snapshot=
    trap 'rm -f -- "$request_snapshot" "$policy_snapshot"; discard_unpublished_snapshot' EXIT
    trap 'exit 2' INT TERM
    install -m 0600 "$request" "$request_snapshot"
    request_snapshot_sha=$(sha256sum "$request_snapshot" | cut -d' ' -f1)
    request_snapshot_backup=$(base64 -w0 "$request_snapshot")
    request_keys='SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID APPROVED_AT'
    parse_file "$request_snapshot" req request "$request_keys"
    for key in SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID APPROVED_AT; do
      [[ -v "req[$key]" ]] || die "deployment request is missing $key"
    done
    [[ ${req[SCHEMA_VERSION]} == 1 ]] || die 'unsupported deployment request schema'
    for key in ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE; do
      [[ ${req[$key]} == "${cfg[$key]}" ]] || die "deployment request $key does not match installed policy"
    done
    [[ ${req[SOURCE_COMMIT]} =~ ^[0-9a-f]{40}$ && ${req[ARTIFACT_IMAGE]} =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]{1,5})?/[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$ ]] || die 'deployment request is not immutable and qualified'
    for key in APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID; do [[ ${req[$key]} =~ ^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$ ]] || die "deployment request has an unsafe $key"; done
    valid_utc "${req[APPROVED_AT]}" || die 'deployment request has an invalid approval time'
    if [[ -e "$last_request" || -L "$last_request" ]]; then
      secure_file "$last_request" 'last completed deployment request'
      parse_file "$last_request" completed 'last completed deployment request' "$request_keys"
      [[ ${completed[APPROVAL_ID]:-} != "${req[APPROVAL_ID]}" ]] || die 'deployment request was already completed'
    fi
    inside "${cfg[CHECKPOINT_EVIDENCE_PATH]}" "$evidence_dir" || die 'checkpoint evidence is outside the protected evidence directory'
    secure_file "${cfg[CHECKPOINT_EVIDENCE_PATH]}" 'checkpoint evidence'
    checkpoint_keys='SCHEMA_VERSION ENVIRONMENT TARGET_ID CHECKPOINT_ID RECORDED_AT'
    parse_file "${cfg[CHECKPOINT_EVIDENCE_PATH]}" checkpoint 'checkpoint evidence' "$checkpoint_keys"
    for key in $checkpoint_keys; do [[ -v "checkpoint[$key]" ]] || die "checkpoint evidence is missing $key"; done
    [[ ${checkpoint[SCHEMA_VERSION]} == 1 && ${checkpoint[ENVIRONMENT]} == "${req[ENVIRONMENT]}" && ${checkpoint[TARGET_ID]} == "${req[TARGET_ID]}" ]] || die 'checkpoint evidence does not match the deployment target'
    if [[ ! ${checkpoint[CHECKPOINT_ID]} =~ ^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$ ]] || ! valid_utc "${checkpoint[RECORDED_AT]}"; then die 'checkpoint evidence is malformed'; fi
    [[ -v 'cfg[APPROVAL_EVIDENCE_PATH]' ]] || die 'installed policy is missing approval evidence'
    inside "${cfg[APPROVAL_EVIDENCE_PATH]}" "$evidence_dir" || die 'approval evidence is outside the protected evidence directory'
    secure_file "${cfg[APPROVAL_EVIDENCE_PATH]}" 'approval evidence'
    approval_keys='SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE APPROVAL_IDENTITY POLICY_IDENTITY APPROVAL_ID APPROVED_AT'
    parse_file "${cfg[APPROVAL_EVIDENCE_PATH]}" approved 'approval evidence' "$approval_keys"
    for key in $approval_keys; do
      [[ -v "approved[$key]" && ${req[$key]} == "${approved[$key]}" ]] || die "deployment request does not match protected approval $key"
    done
    case ${cfg[APPROVAL_PROVIDER]} in
      manual-exact-head|external-exact-head) ;;
      github-environment)
        [[ -v 'cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]' ]] || die 'GitHub Environment approval is missing capability evidence'
        inside "${cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]}" "$evidence_dir" || die 'capability evidence is outside the protected evidence directory'
        secure_file "${cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]}" 'GitHub capability evidence'
        capability_keys='SCHEMA_VERSION ENVIRONMENT TARGET_ID ENVIRONMENT_PROTECTION EXACT_HEAD CAPABILITY_ID CHECKED_AT'
        parse_file "${cfg[APPROVAL_CAPABILITY_EVIDENCE_PATH]}" capability 'capability evidence' "$capability_keys"
        for key in $capability_keys; do [[ -v "capability[$key]" ]] || die "capability evidence is missing $key"; done
        [[ ${capability[ENVIRONMENT]} == "${req[ENVIRONMENT]}" && ${capability[TARGET_ID]} == "${req[TARGET_ID]}" ]] || die 'GitHub Environment capability evidence does not match this installation'
        [[ ${capability[SCHEMA_VERSION]} == 1 && ${capability[ENVIRONMENT_PROTECTION]} == verified && ${capability[EXACT_HEAD]} == "${req[SOURCE_COMMIT]}" ]] || die 'GitHub Environment capability evidence is not exact-head verified'
        if [[ ! ${capability[CAPABILITY_ID]} =~ ^[A-Za-z0-9._:@/-]{1,128}$ ]] || ! valid_utc "${capability[CHECKED_AT]}"; then die 'GitHub Environment capability evidence is malformed'; fi
        ;;
      *) die 'unsupported approval provider' ;;
    esac
    if [[ ${cfg[ENVIRONMENT]} == production ]]; then
      # Production deployment paths remain separately gated
      # (docs/DESIGN-DECISIONS.md); no accepted decision enables them yet.
      die 'production deployment is not authorized by the current accepted scope'
    fi
    declare -a consumed_requests=()
    # Request hashes cannot recover stable approval IDs; legacy ledgers need
    # operator reconciliation rather than silently accepting reused approvals.
    for directory in "$state_root/consumed-requests" "$consumed_root"; do
      [[ -e $directory || -L $directory ]] || continue
      secure_directory "$directory" 'consumed request directory'
      shopt -s nullglob
      for marker in "$directory"/*; do
        id=${marker##*/}
        [[ ! $id =~ ^[0-9a-f]{64}$ ]] || die 'legacy replay ledger requires operator reconciliation'
        [[ $id =~ ^approval-[0-9a-f]{64}$ ]] || die 'consumed request marker has an invalid identity'
        secure_file "$marker" 'consumed request marker'
        consumed_requests+=("$id")
      done
      shopt -u nullglob
    done
    restore_consumed_requests || die 'consumed request ledger migration failed'
    request_id=approval-$(printf '%s' "${req[APPROVAL_ID]}" | sha256sum | cut -d' ' -f1)
    consumed_marker=$consumed_root/$request_id
    [[ ! -e "$consumed_marker" && ! -L "$consumed_marker" ]] || die 'deployment request was already consumed'
    consumed_requests+=("$request_id")
    if [[ -e "$audit_log" || -L "$audit_log" ]]; then secure_file "$audit_log" 'deployer audit log'; else install -m 0600 /dev/null "$audit_log"; fi
    exec 8>>"$audit_log"
    secure_adapter_input "$install_state" 'deployer install state'
    python3 - "$install_state" "${cfg[CORE_REF]}" "${cfg[ENVIRONMENT]}" "${cfg[TARGET_ID]}" "${cfg[DEPLOYER_IDENTITY]}" "${cfg[SOURCE_COMMIT]}" "${cfg[ARTIFACT_IMAGE]}" <<'PY' >/dev/null 2>&1 || die 'deployer install state is malformed'
import json, sys
try: value = json.load(open(sys.argv[1], encoding='utf-8'))
except (OSError, ValueError): raise SystemExit(1)
keys = ('core_ref', 'environment', 'target', 'deployer_identity', 'source_commit', 'artifact')
raise SystemExit(0 if all(value.get(k) == v for k, v in zip(keys, sys.argv[2:])) else 1)
PY
    if [[ -e "$deployed_root" || -L "$deployed_root" ]]; then secure_directory "$deployed_root" 'deployed snapshot directory'; else install -d -m 0700 "$deployed_root"; fi
    [[ -e "$deployed_current" || -L "$deployed_current" ]] || die 'deployed rollback snapshot is missing'
    # The rollback path consumes the retained last-known-good pair, not the
    # deployed snapshot; once that pair exists it must be complete and valid
    # before approval consumption.
    previous_state=$state_root/last-known-good.json
    previous_policy=$state_root/last-known-good-policy.conf
    if [[ -e "$previous_state" || -L "$previous_state" || -e "$previous_policy" || -L "$previous_policy" ]]; then
      secure_adapter_input "$previous_state" 'last-known-good state'
      secure_adapter_input "$previous_policy" 'last-known-good policy'
      declare -A lkg_policy=()
      parse_file "$previous_policy" lkg_policy 'last-known-good policy' "$config_keys"
      [[ ${lkg_policy[CORE_REF]:-} =~ ^[0-9a-f]{40}$ ]] || die 'last-known-good policy has an invalid core revision'
      # Validate the entire retained release as perform_rollback's
      # release_complete does: ownership, modes, types, and tree digest.
      lkg_release=$(root_path /opt/ci-fleet-deployer)/releases/${lkg_policy[CORE_REF]}
      [[ -d "$lkg_release" && ! -L "$lkg_release" && $(stat -c '%u:%a' "$lkg_release") == "$expected_uid:755" ]] || die 'last-known-good release is incomplete'
      for dir in "$lkg_release/scripts" "$lkg_release/deploy" "$lkg_release/deploy/deployer"; do [[ -d "$dir" && ! -L "$dir" && $(stat -c '%u:%a' "$dir") == "$expected_uid:755" ]] || die 'last-known-good release is incomplete'; done
      for entry in "$lkg_release/scripts/install-deployer.sh" "$lkg_release/scripts/deployer-runtime.sh" "$lkg_release/scripts/deployer_adapter.py"; do [[ ! -L "$entry" && -f "$entry" && $(stat -c '%u:%a' "$entry") == "$expected_uid:755" ]] || die 'last-known-good release is incomplete'; done
      [[ -f "$lkg_release/.ci-fleet-tree-sha256" ]] || die 'last-known-good release is incomplete'
      [[ $(<"$lkg_release/.ci-fleet-tree-sha256") == "$(cd "$lkg_release" && sha256sum scripts/install-deployer.sh scripts/deployer-runtime.sh scripts/deployer_adapter.py deploy/deployer/* | sha256sum | cut -d' ' -f1)" ]] || die 'last-known-good release tree digest mismatch'
      for entry in "$lkg_release"/deploy/deployer/*; do [[ -f "$entry" && ! -L "$entry" && $(stat -c '%u:%a' "$entry") == "$expected_uid:644" ]] || die 'last-known-good release is incomplete'; done
      # Cross-validate the retained pair exactly as the rollback path does:
      # state must match policy, and the retained adapter must match its pin.
      python3 - "$previous_state" "$previous_policy" <<'PY' >/dev/null 2>&1 || die 'last-known-good state and policy do not cross-validate'
import json, re, sys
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
        if sep and key not in policy:
            policy[key] = value
except OSError:
    raise SystemExit(1)
sha = re.compile(r'^[0-9a-f]{40}$')
pairs = (('core_ref','CORE_REF'), ('environment','ENVIRONMENT'), ('target','TARGET_ID'), ('source_commit','SOURCE_COMMIT'), ('artifact','ARTIFACT_IMAGE'), ('deployer_identity','DEPLOYER_IDENTITY'))
ok = all(state.get(k) and state.get(k) == policy.get(p) for k, p in pairs)
ok = ok and bool(sha.match(state['core_ref'])) and bool(sha.match(state['source_commit']))
ok = ok and bool(re.search(r'@sha256:[0-9a-f]{64}$', state['artifact']))
ok = ok and policy.get('CREDENTIAL_SCOPE') == policy.get('ENVIRONMENT')
raise SystemExit(0 if ok else 1)
PY
      [[ -v 'lkg_policy[ADAPTER_PATH]' && -v 'lkg_policy[ADAPTER_SHA256]' ]] || die 'last-known-good policy is missing its adapter pin'
      inside "${lkg_policy[ADAPTER_PATH]}" "$deployer_etc/adapters" || die 'last-known-good adapter is outside the protected adapter directory'
      secure_adapter_input "${lkg_policy[ADAPTER_PATH]}" 'last-known-good adapter' 700
      [[ $(sha256sum "${lkg_policy[ADAPTER_PATH]}" | cut -d' ' -f1) == "${lkg_policy[ADAPTER_SHA256]}" ]] || die 'last-known-good adapter digest does not match its retained policy'
      validate_credential lkg_policy
      python3 "$script_dir/deployer_adapter.py" validate-stop-policy --policy "$previous_policy" --incumbent-policy "$installed_policy" >/dev/null || die 'active and last-known-good rollback stop policies are incompatible'
    fi
    [[ -L "$deployed_current" ]] || die 'deployed snapshot pointer is absent or unsafe'
    [[ $(readlink "$deployed_current") =~ ^\.snapshot\.[A-Za-z0-9._-]+$ ]] || die 'deployed snapshot pointer target is not canonical'
    deployed_snapshot=$(readlink -f "$deployed_current")
    inside "$deployed_snapshot" "$deployed_root" || die 'deployed snapshot pointer escapes managed state'
    secure_directory "$deployed_snapshot" 'deployed snapshot'
    secure_adapter_input "$deployed_snapshot/policy.conf" 'deployed rollback policy'
    secure_adapter_input "$deployed_snapshot/state.json" 'deployed rollback state'
    # Deploying consumes the approval; the retained rollback point must be
    # fully usable first, or the change proceeds with no way back.
    declare -A deployed_policy=()
    parse_file "$deployed_snapshot/policy.conf" deployed_policy 'deployed rollback policy' "$config_keys"
    for key in SCHEMA_VERSION CORE_REF SOURCE_COMMIT ARTIFACT_IMAGE DEPLOYER_IDENTITY ADAPTER_PATH ADAPTER_SHA256 CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE ENVIRONMENT TARGET_ID; do [[ -v "deployed_policy[$key]" ]] || die "deployed rollback policy is missing $key"; done
    python3 - "$deployed_snapshot/state.json" "${deployed_policy[SCHEMA_VERSION]}" \
      "${deployed_policy[CORE_REF]}" "${deployed_policy[ENVIRONMENT]}" "${deployed_policy[TARGET_ID]}" \
      "${deployed_policy[DEPLOYER_IDENTITY]}" "${deployed_policy[SOURCE_COMMIT]}" "${deployed_policy[ARTIFACT_IMAGE]}" \
      "${cfg[ENVIRONMENT]}" "${cfg[TARGET_ID]}" "${cfg[DEPLOYER_IDENTITY]}" <<'PY' >/dev/null 2>&1 || die 'deployed rollback snapshot state and policy do not cross-validate'
import json, re, sys
try:
    state = json.load(open(sys.argv[1], encoding='utf-8'))
except (OSError, ValueError):
    raise SystemExit(1)
keys = ('core_ref', 'environment', 'target', 'deployer_identity', 'source_commit', 'artifact')
policy = dict(zip(keys, sys.argv[3:9]))
ok = (sys.argv[2] == '1' and isinstance(state, dict)
      and all(state.get(key) == value for key, value in policy.items())
      and [policy[key] for key in ('environment', 'target', 'deployer_identity')] == sys.argv[9:12]
      and bool(re.fullmatch(r'[0-9a-f]{40}', policy['core_ref']))
      and bool(re.fullmatch(r'[0-9a-f]{40}', policy['source_commit']))
      and bool(re.fullmatch(r'[a-z0-9][a-z0-9.-]*(:[0-9]{1,5})?/[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}', policy['artifact'])))
raise SystemExit(0 if ok else 1)
PY
    inside "${deployed_policy[ADAPTER_PATH]}" "$deployer_etc/adapters" || die 'deployed rollback adapter is outside the protected adapter directory'
    secure_adapter_input "${deployed_policy[ADAPTER_PATH]}" 'deployed rollback adapter' 700
    [[ $(sha256sum "${deployed_policy[ADAPTER_PATH]}" | cut -d' ' -f1) == "${deployed_policy[ADAPTER_SHA256]}" ]] || die 'deployed rollback adapter digest does not match its snapshot policy'
    [[ ${deployed_policy[CREDENTIAL_SCOPE]} == "${deployed_policy[ENVIRONMENT]}" ]] || die 'deployed rollback credential scope does not match its environment'
    if [[ ${deployed_policy[CREDENTIAL_PROVIDER]} == file ]]; then
      inside "${deployed_policy[CREDENTIAL_REF]}" "$credential_dir" || die 'deployed rollback credential is outside the protected credential directory'
      secure_adapter_input "${deployed_policy[CREDENTIAL_REF]}" 'deployed rollback credential'
    elif [[ ${deployed_policy[CREDENTIAL_PROVIDER]} == external ]]; then
      [[ ${deployed_policy[CREDENTIAL_REF]} =~ ^external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}$ ]] || die 'deployed rollback policy has an invalid external secret-manager adapter reference'
    else
      die 'deployed rollback policy has an unsupported credential provider'
    fi
    python3 "$script_dir/deployer_adapter.py" validate-stop-policy --policy "$deployed_snapshot/policy.conf" --incumbent-policy "$installed_policy" >/dev/null || die 'active and deployed rollback stop policies are incompatible'
    snapshot=$(mktemp -d "$deployed_root/.snapshot.XXXXXX")
    chmod 0700 "$snapshot"
    install -m 0600 "$config" "$snapshot/policy.conf"
    install -m 0600 "$install_state" "$snapshot/state.json"
    snapshot_policy_backup=$(base64 -w0 "$snapshot/policy.conf")
    snapshot_state_backup=$(base64 -w0 "$snapshot/state.json")
    reject_mixed_role
    validate_credential
    consumption_record=$(printf 'time=%s environment=%s target=%s source=%s artifact=%s approval=%s approver=%s policy=%s checkpoint=%s authorized_by=%s gate=%s result=consumed phase=pre-adapter status=none\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${req[ENVIRONMENT]}" "${req[TARGET_ID]}" \
      "${req[SOURCE_COMMIT]}" "${req[ARTIFACT_IMAGE]#*@}" "${req[APPROVAL_ID]}" "${req[APPROVAL_IDENTITY]}" "${req[POLICY_IDENTITY]}" \
      "${checkpoint[CHECKPOINT_ID]:-none}" "${production[AUTHORIZED_BY]:-none}" "${production[GATE_ID]:-none}")
    printf '%s\n' "$consumption_record" | python3 "$script_dir/deployer_adapter.py" consumption --store "$log_root" --prepare || die 'deployment consumption record is not durable'
    audit_pending=1
    audit_phase=pre-adapter
    adapter_status=
    trap deploy_exit EXIT
    trap 'exit 2' INT TERM
    umask 077
    temporary=$(mktemp "$state_root/.active.XXXXXX")
    active_temporary=$temporary
    printf 'pid=%s\nstarted_at=%s\n' "$$" "$(date +%s)" >"$temporary"
    if [[ $testing != 1 ]]; then
      printf 'boot_id=%s\nstart_time=%s\n' "$(</proc/sys/kernel/random/boot_id)" "$(awk '{print $22}' /proc/$$/stat)" >>"$temporary"
    fi
    mv -Tf "$temporary" "$active"
    active_temporary=
    sync -f "$active" 2>/dev/null || sync "$active" 2>/dev/null || die 'active operation marker is not durable'
    sync -f "$state_root" 2>/dev/null || die 'active operation marker publication is not durable'
    audit_prefix_sha=$(sha256sum "$audit_log" | cut -d' ' -f1)
    audit_prefix_backup=$(base64 -w0 "$audit_log")
    # Preserve the retained rollback pair in unexported process memory. A
    # filesystem backup under the adapter-writable state root would be lost to
    # the same recursive cleanup as the retained files.
    if [[ -f "$previous_state" && -f "$previous_policy" ]]; then
      lkg_state_backup=$(base64 -w0 "$previous_state")
      lkg_policy_backup=$(base64 -w0 "$previous_policy")
      lkg_backed_up=1
    fi
    lkg_captured=1
    if [[ -f "$last_request" && ! -L "$last_request" ]]; then
      last_request_backup=$(base64 -w0 "$last_request")
      last_request_backed_up=1
    fi
    last_request_captured=1
    # Capture the validated incumbent pointer independently of adapter-writable
    # state so a failed adapter cannot destroy or falsify the rollback point.
    incumbent_pointer=$(readlink "$deployed_current")
    incumbent_policy_backup=$(base64 -w0 "$deployed_current/policy.conf")
    incumbent_state_backup=$(base64 -w0 "$deployed_current/state.json")
    set +e
    run_application_adapter deploy
    adapter_status=$?
    set -e
    if ((adapter_status == 0)); then
      adapter_status=
      audit_phase=post-adapter
      application_changed=1
      # The application has changed. Rebuild the prepared state from the
      # protected in-memory copy and publish it before any later check can fail.
      trap '' INT TERM
      restore_encoded_file "$request_snapshot" "$request_snapshot_backup" || die 'deployment request snapshot restoration failed'
      publish_deployed_backup || die 'prepared deployed snapshot publication failed'
    fi
    if ((adapter_status != 0)); then
      audit_phase=adapter
      die 'deployment adapter failed after approval consumption'
    fi
    # An in-place truncation keeps the same inode; the durable prefix must survive.
    [[ -d $log_root && ! -L $log_root && $(stat -c '%u:%a' "$log_root") == "$expected_uid:700" ]] || die 'deployer audit log changed during deployment'
    [[ -f $audit_log && ! -L $audit_log && $(stat -c '%u:%a' "$audit_log") == "$expected_uid:600" ]] || die 'deployer audit log changed during deployment'
    if [[ $(sha256sum "$audit_log" | cut -d' ' -f1) != "$audit_prefix_sha" ]]; then
      restore_encoded_file "$audit_log" "$audit_prefix_backup" 2>/dev/null || true
      die 'deployer audit log changed during deployment'
    fi
    secure_directory "$state_root" 'deployer state directory'
    restore_encoded_file "$installed_policy" "$snapshot_policy_backup" || die 'active policy restoration failed'
    restore_encoded_file "$install_state" "$snapshot_state_backup" || die 'install state restoration failed'
    sync -f "$installed_policy" "$install_state" "$state_root" 2>/dev/null || die 'active core state restoration is not durable'
    restore_consumed_requests || die 'consumed request ledger restoration failed'
    secure_directory "$deployed_root" 'deployed snapshot directory'
    # The adapter receives the request snapshot path; only verified bytes may
    # become the completed-request record.
    secure_file "$request_snapshot" 'deployment request snapshot'
    [[ $(sha256sum "$request_snapshot" | cut -d' ' -f1) == "$request_snapshot_sha" ]] || die 'deployment request snapshot changed during deployment'

    # Retire the validated pre-adapter incumbent, never an adapter-writable
    # pointer target read after the adapter ran.
    retired_snapshot=$incumbent_pointer
    [[ -z "$retired_snapshot" || "$retired_snapshot" =~ ^\.snapshot\.[A-Za-z0-9._-]+$ ]] || die 'current deployed snapshot pointer is unsafe'
    [[ -z ${CI_FLEET_DEPLOYER_TEST_SIGNAL_SELF:-} || $testing != 1 ]] || kill -"$CI_FLEET_DEPLOYER_TEST_SIGNAL_SELF" $$
    if [[ -f "$request" && ! -L "$request" ]] && cmp -s "$request_snapshot" "$request"; then rm -f "$request"; fi
    prepare_restore_target "$last_request" || die 'completed request restore target is unsafe'
    mv -Tf "$request_snapshot" "$last_request"
    completed_request_published=1
    request_snapshot=
    sync -f "$last_request" "$state_root" 2>/dev/null || die 'completed deployment request is not durable'
    secure_file "$audit_log" 'deployer audit log'
    [[ $(stat -Lc '%d:%i' /proc/self/fd/8) == $(stat -c '%d:%i' "$audit_log") ]] || die 'deployer audit log changed during deployment'
    printf 'time=%s environment=%s target=%s source=%s artifact=%s approval=%s approver=%s policy=%s checkpoint=%s authorized_by=%s gate=%s result=success\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${req[ENVIRONMENT]}" "${req[TARGET_ID]}" \
      "${req[SOURCE_COMMIT]}" "${req[ARTIFACT_IMAGE]#*@}" "${req[APPROVAL_ID]}" "${req[APPROVAL_IDENTITY]}" "${req[POLICY_IDENTITY]}" \
      "${checkpoint[CHECKPOINT_ID]:-none}" "${production[AUTHORIZED_BY]:-none}" "${production[GATE_ID]:-none}" \
      >&8
    sync -f "$audit_log" 2>/dev/null || sync "$audit_log" 2>/dev/null || die 'deployment success audit is not durable'
    # All fallible commit work is done; restore the retained pair if the
    # adapter touched it, then retire the incumbent snapshot.
    restore_rollback_pair || die 'retained rollback pair restoration failed'
    lkg_captured=0
    if [[ -n "$retired_snapshot" && -d "$deployed_root/$retired_snapshot" && ! -L "$deployed_root/$retired_snapshot" ]]; then rm -rf -- "${deployed_root:?}/$retired_snapshot"; fi
    sync -f "$deployed_root" 2>/dev/null || sync "$deployed_root" 2>/dev/null || die 'retired deployed snapshot is not durable'
    if [[ $testing != 1 ]]; then
      sync -f "$state_root" "$log_root" 2>/dev/null || die 'completed deployment is not durable'
      completed_unit=$(<"$state_root/.adapter-recovery/pending-unit")
      rm -f "$state_root/.adapter-recovery/pending-unit"
      sync -f "$state_root/.adapter-recovery" 2>/dev/null || die 'deployment guard retirement is not durable'
      python3 "$script_dir/deployer_adapter.py" journal-retire --store "$state_root/.adapter-recovery" "$completed_unit" || die 'completed deployment journal retirement failed'
    fi
    audit_pending=0
    ;;
esac
