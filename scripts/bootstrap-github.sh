#!/usr/bin/env bash
set +x
set -Eeuo pipefail
export PYTHONDONTWRITEBYTECODE=1
umask 077

usage() {
  cat <<'EOF'
Usage: bootstrap-github.sh [--dry-run|--check] --organization ORG --instance ID
  --config-repository ORG/PRIVATE_CONFIG_REPO --runner-group GROUP
  --allow-repository ORG/PROJECT=NUMERIC_ID [--allow-repository ORG/PROJECT=NUMERIC_ID ...]
  [--bind ADDRESS --callback-host HOST --port PORT --timeout SECONDS]
  [--operator-uid UID]
  [--app-name UNIQUE_NAME]
  [--config-repo LOCAL_CHECKOUT --config-ref COMMIT] [--install]
EOF
}
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*"; }

mode=live; mode_selected=false; organization=; instance=; runner_group=; config_repository=; bind=127.0.0.1; callback_host=127.0.0.1
port=8765; timeout=600; run_installer=false; config_repo=; config_ref=; operator_uid=; requested_app_name=
repositories=()
while (($#)); do
  case $1 in
    --dry-run) if $mode_selected; then die '--dry-run and --check are mutually exclusive'; fi; mode=dry-run; mode_selected=true; shift ;;
    --check) if $mode_selected; then die '--dry-run and --check are mutually exclusive'; fi; mode=check; mode_selected=true; shift ;;
    --organization) (($# >= 2)) || die '--organization requires a value'; organization=$2; shift 2 ;;
    --instance) (($# >= 2)) || die '--instance requires a value'; instance=$2; shift 2 ;;
    --runner-group) (($# >= 2)) || die '--runner-group requires a value'; runner_group=$2; shift 2 ;;
    --config-repository) (($# >= 2)) || die '--config-repository requires a value'; config_repository=$2; shift 2 ;;
    --allow-repository) (($# >= 2)) || die '--allow-repository requires a value'; repositories+=("$2"); shift 2 ;;
    --bind) (($# >= 2)) || die '--bind requires a value'; bind=$2; shift 2 ;;
    --callback-host) (($# >= 2)) || die '--callback-host requires a value'; callback_host=$2; shift 2 ;;
    --port) (($# >= 2)) || die '--port requires a value'; port=$2; shift 2 ;;
    --timeout) (($# >= 2)) || die '--timeout requires a value'; timeout=$2; shift 2 ;;
    --operator-uid) (($# >= 2)) || die '--operator-uid requires a value'; operator_uid=$2; shift 2 ;;
    --app-name) (($# >= 2)) || die '--app-name requires a value'; requested_app_name=$2; shift 2 ;;
    --install) run_installer=true; shift ;;
    --config-repo) (($# >= 2)) || die '--config-repo requires a value'; config_repo=$2; shift 2 ;;
    --config-ref) (($# >= 2)) || die '--config-ref requires a value'; config_ref=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown argument: $1" ;;
  esac
done
[[ $organization =~ ^[a-z0-9][a-z0-9-]{0,38}$ ]] || die 'organization must be lowercase'
[[ $instance =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die 'invalid instance identity'
[[ $runner_group =~ ^[a-z0-9][a-z0-9-]{0,62}$ && $runner_group != default ]] || die 'runner group must be a lowercase schema-v3 slug and non-default'
[[ $config_repository =~ ^${organization}/[A-Za-z0-9_.-]+$ ]] || die "configuration repository must belong to $organization"
app_name=${requested_app_name:-ci-fleet-$organization-$instance}
[[ $app_name =~ ^[a-z0-9][a-z0-9-]{0,33}$ ]] || die 'GitHub App name must be a lowercase slug of at most 34 characters'
((${#repositories[@]} > 0)) || die 'at least one --allow-repository is required'
[[ $port =~ ^[0-9]+$ && $port -ge 1 && $port -le 65535 ]] || die 'invalid callback port'
[[ $timeout =~ ^[0-9]+$ && $timeout -ge 30 && $timeout -le 1800 ]] || die 'timeout must be 30-1800 seconds'
[[ $bind == 127.0.0.1 && $callback_host == 127.0.0.1 ]] || die 'callback bind/host must both be IPv4 loopback 127.0.0.1'
for repository in "${repositories[@]}"; do
  [[ $repository =~ ^${organization}/[A-Za-z0-9_.-]+=([1-9][0-9]*)$ ]] || die "project repository must use ORG/REPO=NUMERIC_ID: $repository"
done
mapfile -t repositories < <(printf '%s\n' "${repositories[@]}" | LC_ALL=C sort -u)
((${#repositories[@]} > 0)) || die 'repository allowlist is empty'
repository_names=(); repository_id_values=()
declare -A names_seen=() ids_seen=()
for repository in "${repositories[@]}"; do
  repository_name=${repository%=*}; repository_id=${repository##*=}
  normalized_name=${repository_name,,}
  [[ ! -v names_seen[$normalized_name] && ! -v ids_seen[$repository_id] ]] || die 'repository names and IDs must have a one-to-one mapping'
  names_seen[$normalized_name]=1; ids_seen[$repository_id]=1
  repository_names+=("$repository_name"); repository_id_values+=("$repository_id")
done
operator_uid=${operator_uid:-${SUDO_UID:-$(id -u)}}
[[ $operator_uid =~ ^[0-9]+$ && $operator_uid -le 4294967294 ]] || die 'invalid operator UID'
if $run_installer; then
  [[ $mode == live ]] || die '--install is available only in live mode'
fi
if [[ $mode == live || -n $config_repo || -n $config_ref ]]; then
  [[ -n $config_repo && $config_ref =~ ^[0-9a-f]{40}$ ]] || die 'live bootstrap requires --config-repo and a 40-character --config-ref'
fi
root_prefix=${CI_FLEET_ROOT_PREFIX:-}
if [[ -n $root_prefix && ${CI_FLEET_TESTING:-0} != 1 ]]; then die 'CI_FLEET_ROOT_PREFIX is test-only'; fi
if [[ $mode == dry-run ]]; then
  note "DRY_RUN organization=$organization instance=$instance runner_group=$runner_group repositories=${#repositories[@]}"
  note "CALLBACK_URL http://$callback_host:$port/"
  note 'NO_GITHUB_MUTATION credentials_written=false installer_run=false'
  exit 0
fi
for command in bash curl flock openssl python3 install mktemp stat; do command -v "$command" >/dev/null || die "required command is unavailable: $command"; done
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
temporary=$(mktemp -d)
callback_pid=
portal_directory=
created_group=false
group_creation_pending=false
installation_token=
group_id=
callback_is_running() {
  local pid
  while read -r pid; do [[ $pid == "$callback_pid" ]] && return 0; done < <(jobs -pr)
  return 1
}
reap_callback_if_exited() {
  [[ -n $callback_pid ]] || return 0
  callback_is_running && return 0
  wait "$callback_pid" >/dev/null 2>&1 || true
  callback_pid=
}
cleanup() {
  local status=$?
  trap - EXIT HUP INT TERM
  # The callback binds its lifetime to this process with PR_SET_PDEATHSIG; never
  # signal a stale numeric PID from cleanup.
  reap_callback_if_exited
  if $created_group && declare -F rollback_new_group >/dev/null; then
    rollback_new_group || printf 'ERROR: automatic rollback of the unverified runner group failed\n' >&2
  elif $group_creation_pending; then
    local observed_group
    observed_group=$(discover_group) || observed_group=unknown
    printf 'ERROR: runner-group creation outcome is uncertain; observed group ID=%s. Owner reconciliation is required before removing %s\n' "${observed_group:-not-observed}" "$group_pending" >&2
  fi
  rm -rf "$temporary"
  [[ -z $portal_directory ]] || rm -rf "$portal_directory"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -n $config_repo ]]; then
  command -v git >/dev/null || die 'required command is unavailable: git'
  git -C "$config_repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die 'bootstrap requires a local configuration checkout; remote handoff has no pre-mutation credential proof'
  [[ $(git -C "$config_repo" rev-parse "$config_ref^{commit}" 2>/dev/null || true) == "$config_ref" ]] || die 'local configuration repository does not contain --config-ref'
  candidate_config=$temporary/fleet.json
  tree_paths=$temporary/config-tree-paths
  git -C "$config_repo" show "$config_ref:fleet.json" >"$candidate_config" || die 'fleet.json is absent at the requested configuration commit'
  git -C "$config_repo" ls-tree -rz --name-only "$config_ref" >"$tree_paths" || die 'cannot inspect the configuration commit tree'
  validator_args=(--config "$candidate_config" --strict --tree-paths "$tree_paths")
  if git -C "$config_repo" cat-file -e "$config_ref:engine-rollout-evidence.json" 2>/dev/null; then
    rollout_evidence=$temporary/engine-rollout-evidence.json
    git -C "$config_repo" show "$config_ref:engine-rollout-evidence.json" >"$rollout_evidence" || die 'cannot read engine rollout evidence'
    validator_args+=(--rollout-evidence "$rollout_evidence")
  fi
  if git -C "$config_repo" cat-file -e "$config_ref:next-engine-rollout-evidence.json" 2>/dev/null; then
    git -C "$config_repo" show "$config_ref:next-engine-rollout-evidence.json" >"$temporary/next-evidence.json" || die 'cannot read pending engine evidence'
    validator_args+=(--next-engine-rollout-evidence "$temporary/next-evidence.json")
  fi
  # A shallow checkout can hide a committed parent from rev-parse.
  parent_ref=$(git -C "$config_repo" cat-file -p "$config_ref" | awk '!NF {exit} $1 == "parent" {print $2; exit}') || die 'cannot inspect configuration history'
  if python3 -c 'import json, sys; sys.exit(0 if "managed_images" not in json.load(open(sys.argv[1])) else 1)' "$candidate_config"; then
    : # As in --install, strict validation must reject image-free manager staging.
  elif [[ -n $parent_ref ]]; then
    git -C "$config_repo" cat-file -e "$parent_ref^{commit}" 2>/dev/null || die 'previous integrated configuration history is unavailable'
    git -C "$config_repo" show "$config_ref^:fleet.json" >"$temporary/previous-fleet.json" || die 'previous integrated configuration is unavailable'
    validator_args+=(--previous-config "$temporary/previous-fleet.json")
    if git -C "$config_repo" cat-file -e "$config_ref^:engine-rollout-evidence.json" 2>/dev/null; then
      git -C "$config_repo" show "$config_ref^:engine-rollout-evidence.json" >"$temporary/previous-evidence.json" || die 'cannot read previous engine rollout evidence'
      validator_args+=(--previous-rollout-evidence "$temporary/previous-evidence.json")
    fi
    if git -C "$config_repo" cat-file -e "$config_ref^:next-engine-rollout-evidence.json" 2>/dev/null; then
      git -C "$config_repo" show "$config_ref^:next-engine-rollout-evidence.json" >"$temporary/previous-next-evidence.json" || die 'cannot read previous pending evidence'
      validator_args+=(--previous-next-engine-rollout-evidence "$temporary/previous-next-evidence.json")
    fi
  fi
  python3 "$script_dir/../templates/config-repository/scripts/validate.py" "${validator_args[@]}" || die 'pinned configuration commit validation failed'
  python3 "$script_dir/scan_committed_secrets.py" --repository "$config_repo" --commit "$config_ref" || die 'pinned configuration commit secret scan failed'
  python3 - "$candidate_config" "$organization" "$instance" "$runner_group" "${repository_names[@]}" <<'PY' || die 'pinned desired-state routing differs from bootstrap arguments'
import json,sys
organization, controller_id, runner_group = sys.argv[2:5]
repositories=sorted(item.lower() for item in sys.argv[5:])
value=json.load(open(sys.argv[1]))
controller=value["controllers"][controller_id]
pool=value["runner_pools"][controller["pool"]]
if value["organization"]["slug"] != organization or pool["runner_group"] != runner_group or pool.get("public_repositories") is not False or sorted(item.lower() for item in pool["allowed_repositories"]) != repositories: raise SystemExit(1)
PY
fi

root_path() { printf '%s%s' "$root_prefix" "$1"; }
etc_dir=$(root_path /etc/ci-fleet)
secret_dir=$etc_dir/secrets
pem=$secret_dir/github-app.pem
host_env=$etc_dir/host.env
host_options=(CI_FLEET_RUNNER_TTL=6h)
bootstrap_state=$etc_dir/bootstrap-app.env
bootstrap_recovery=$etc_dir/bootstrap-recovery.json
bootstrap_pending=$etc_dir/bootstrap-recovery.pending
group_pending=$etc_dir/bootstrap-group.pending
registration_pending=$etc_dir/bootstrap-registration.pending
registration_code=$etc_dir/bootstrap-registration-code
expected_uid=0
[[ ${CI_FLEET_TESTING:-0} != 1 ]] || expected_uid=$(id -u)

if [[ $mode != dry-run && ${CI_FLEET_TESTING:-0} != 1 && ${EUID:-$(id -u)} -ne 0 ]]; then die 'run live/check bootstrap as root'; fi

write_auth_config() {
  local credential=$1 method=$2 url=$3 output=$4 payload=${5:-} transfer_timeout=${6:-30}
  local config=$temporary/curl.$RANDOM.conf
  python3 - "$credential" "$method" "$url" "$output" "$payload" "$config" "$transfer_timeout" <<'PY'
from pathlib import Path
import sys
credential, method, url, output, payload, target, transfer_timeout = sys.argv[1:]
token = Path(credential).read_text().strip()
lines = ['silent', 'show-error', 'fail-with-body', 'connect-timeout = "10"', f'max-time = "{transfer_timeout}"', f'request = "{method}"', f'url = "{url}"',
         f'output = "{output}"', 'header = "Accept: application/vnd.github+json"',
         'header = "X-GitHub-Api-Version: 2022-11-28"', f'header = "Authorization: Bearer {token}"']
if payload:
    lines += ['header = "Content-Type: application/json"', f'data-binary = "@{payload}"']
Path(target).write_text('\n'.join(lines) + '\n')
PY
  chmod 600 "$config"
  local status=0 http_status
  http_status=$(curl -q --config "$config" --write-out '%{http_code}') || status=$?
  if ((status == 0)); then
    [[ $http_status =~ ^2[0-9][0-9]$ && ( $method != DELETE || $http_status == 204 ) ]] || status=1
  fi
  rm -f "$config"
  return "$status"
}

publish_private() {
  python3 - "$script_dir" "$1" "$2" <<'PY'
from pathlib import Path
import os,sys
sys.path.insert(0,sys.argv[1])
from desired_state import write_private
source,target=map(Path,sys.argv[2:])
write_private(target,source.read_text())
descriptor=os.open(target.parent,os.O_RDONLY | os.O_DIRECTORY)
try: os.fsync(descriptor)
finally: os.close(descriptor)
PY
}

publish_conversion() {
  python3 - "$bootstrap_pending" "$bootstrap_recovery" <<'PY'
import json,os,sys
from pathlib import Path
source,target=map(Path,sys.argv[1:])
descriptor=os.open(source,os.O_RDONLY | os.O_NOFOLLOW)
with os.fdopen(descriptor) as handle:
    value=json.load(handle)
    if any(not value.get(key) for key in ('id','client_id','pem','slug')): raise SystemExit(1)
    os.fsync(handle.fileno())
os.replace(source,target)
descriptor=os.open(target.parent,os.O_RDONLY | os.O_DIRECTORY)
try: os.fsync(descriptor)
finally: os.close(descriptor)
PY
}

rollback_new_group() {
  $created_group || return 0
  local deleted=$temporary/group-delete.json
  write_auth_config "$installation_token" DELETE "https://api.github.com/orgs/$organization/actions/runner-groups/$group_id" "$deleted" || return 1
  rm -f "$deleted"
  rm -f "$group_pending"
  created_group=false
}

make_app_jwt() {
  local app_id=$1 key=$2 output=$3 now header payload
  now=$(date +%s)
  header=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "$app_id" | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  printf '%s.%s' "$header" "$payload" >"$temporary/jwt-input"
  openssl dgst -sha256 -sign "$key" "$temporary/jwt-input" | openssl base64 -A | tr '+/' '-_' | tr -d '=' >"$temporary/jwt-signature"
  printf '%s.%s\n' "$(<"$temporary/jwt-input")" "$(<"$temporary/jwt-signature")" >"$output"
  chmod 600 "$output"
}

load_metadata() {
  if [[ -f $bootstrap_state && ! -L $bootstrap_state && $(stat -c %a "$bootstrap_state") == 600 && $(stat -c %u "$bootstrap_state") == "$expected_uid" ]]; then
    # shellcheck disable=SC1090
    . "$bootstrap_state"
    [[ ${CI_FLEET_BOOTSTRAP_ORGANIZATION:-} == "$organization" && ${CI_FLEET_BOOTSTRAP_INSTANCE:-} == "$instance" ]] || die 'existing bootstrap state belongs to another identity'
    if [[ -e $host_env || -L $host_env ]]; then
      [[ -f $host_env && ! -L $host_env && $(stat -c %a "$host_env") == 600 && $(stat -c %u "$host_env") == "$expected_uid" ]] || die 'existing host configuration is invalid'
      mapfile -t host_data < <(python3 - "$script_dir" "$host_env" "$CI_FLEET_GITHUB_APP_CLIENT_ID" <<'PY'
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
from desired_state import HOST_OPTIONAL, parse_env, validate_host_values
values = validate_host_values(parse_env(Path(sys.argv[2]), allow_unknown=False))
if values['CI_FLEET_GITHUB_APP_CLIENT_ID'] != sys.argv[3] or values['CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE'] != '/etc/ci-fleet/secrets/github-app.pem': raise SystemExit(1)
print(values['CI_FLEET_GITHUB_APP_INSTALLATION_ID'])
for name, value in values.items():
    if name in HOST_OPTIONAL:
        print(f"{name}={value}")
PY
)
      ((${#host_data[@]} >= 2)) || die 'existing host configuration differs from bootstrap identity or is invalid'
      CI_FLEET_GITHUB_APP_INSTALLATION_ID=${host_data[0]}
      host_options=("${host_data[@]:1}")
    fi
  else
    return 1
  fi
  [[ ${CI_FLEET_GITHUB_APP_ID:-} =~ ^([0-9]+|(Iv1\.)?[A-Za-z0-9]+)$ && ${CI_FLEET_GITHUB_APP_CLIENT_ID:-} =~ ^[A-Za-z0-9._-]+$ && ${CI_FLEET_GITHUB_APP_SLUG:-} =~ ^[a-z0-9-]+$ ]] || die 'existing bootstrap state is invalid'
  [[ -z $requested_app_name || $requested_app_name == "$CI_FLEET_GITHUB_APP_SLUG" ]] || die 'requested App name differs from persisted identity'
  [[ ${CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE:-/etc/ci-fleet/secrets/github-app.pem} == /etc/ci-fleet/secrets/github-app.pem ]] || die 'existing bootstrap PEM path is unsupported'
  [[ -f $pem && ! -L $pem && $(stat -c %a "$pem") == 600 && $(stat -c %u "$pem") == "$expected_uid" ]] || die 'existing bootstrap PEM is invalid'
}

recover_conversion() {
  [[ -f $bootstrap_recovery && ! -L $bootstrap_recovery && $(stat -c %a "$bootstrap_recovery") == 600 && $(stat -c %u "$bootstrap_recovery") == "$expected_uid" ]] || die 'bootstrap recovery record is invalid'
  local staged_pem=$temporary/recovered.pem staged_state=$temporary/recovered.env
  python3 - "$bootstrap_recovery" "$staged_pem" "$staged_state" "$organization" "$instance" "$app_name" <<'PY' || die 'bootstrap recovery record is malformed'
import json, os, re, sys
from pathlib import Path
source, pem, state = map(Path, sys.argv[1:4]); organization, instance, app_name = sys.argv[4:]
value=json.loads(source.read_text())
if not isinstance(value.get('pem'),str) or 'PRIVATE KEY' not in value['pem']: raise SystemExit(1)
if not isinstance(value.get('id'),int) or not re.fullmatch(r'^[A-Za-z0-9._-]+$',str(value.get('client_id',''))): raise SystemExit(1)
slug=str(value.get('slug',''))
if slug != app_name or not re.fullmatch(r'[a-z0-9-]+',slug): raise SystemExit(1)
pem.write_text(value['pem']); os.chmod(pem,0o600)
state.write_text(f'CI_FLEET_BOOTSTRAP_ORGANIZATION={organization}\nCI_FLEET_BOOTSTRAP_INSTANCE={instance}\nCI_FLEET_GITHUB_APP_ID={value["id"]}\nCI_FLEET_GITHUB_APP_CLIENT_ID={value["client_id"]}\nCI_FLEET_GITHUB_APP_SLUG={slug}\n'); os.chmod(state,0o600)
PY
  openssl pkey -in "$staged_pem" -check -noout >/dev/null 2>&1 || die 'bootstrap recovery PEM is invalid'
  local target staged
  for target in "$pem" "$bootstrap_state"; do
    if [[ -e $target || -L $target ]]; then
      staged=$staged_pem
      [[ $target != "$bootstrap_state" ]] || staged=$staged_state
      [[ -f $target && ! -L $target && $(stat -c %a "$target") == 600 && $(stat -c %u "$target") == "$expected_uid" ]] || die 'active credential destination is unsafe'
      cmp -s "$staged" "$target" || die 'recovery record conflicts with active credentials; owner reconciliation is required'
    fi
  done
  if [[ -e $host_env || -L $host_env ]]; then
    [[ -f $pem && -f $bootstrap_state ]] || die 'recovery record beside host configuration lacks matching active credentials'
    load_metadata
  fi
  publish_private "$staged_pem" "$pem"
  if [[ ${CI_FLEET_TEST_FAIL_AFTER_PEM_PUBLISH:-0} == 1 && ${CI_FLEET_TESTING:-0} == 1 ]]; then die 'injected interruption after atomic PEM publication'; fi
  publish_private "$staged_state" "$bootstrap_state"
  load_metadata
  rm -f "$bootstrap_recovery" "$registration_code"
}

for directory in "$etc_dir" "$secret_dir"; do
  if [[ -e $directory || -L $directory ]]; then
    [[ -d $directory && ! -L $directory && $(stat -c %a "$directory") == 700 && $(stat -c %u "$directory") == "$expected_uid" ]] || die "protected directory is unsafe: $directory"
  else
    install -d -m 0700 "$directory"
  fi
done
bootstrap_lock=$etc_dir/bootstrap.lock
if [[ ! -e $bootstrap_lock && ! -L $bootstrap_lock ]]; then (set -o noclobber; : >"$bootstrap_lock") 2>/dev/null || true; fi
[[ -f $bootstrap_lock && ! -L $bootstrap_lock && $(stat -c %a "$bootstrap_lock") == 600 && $(stat -c %u "$bootstrap_lock") == "$expected_uid" ]] || die 'bootstrap lock file is unsafe'
exec {bootstrap_lock_fd}<>"$bootstrap_lock"
flock -n "$bootstrap_lock_fd" || die 'another bootstrap transaction is active'
[[ ! -e $group_pending && ! -L $group_pending ]] || die "uncertain runner-group creation remains at $group_pending; owner reconciliation is required"
approval_gate=false
approval_repository_id=; approval_branch=
approval_policy=$etc_dir/config-review-policy.json
approval_marker=$etc_dir/config-review-required
if [[ -e $approval_policy || -L $approval_policy || -e $approval_marker || -L $approval_marker ]]; then
  approval_identity=$(python3 - "$script_dir" "$approval_policy" "$expected_uid" <<'PY'
from pathlib import Path
import sys
sys.path.insert(0,sys.argv[1])
from verify_config_approval import read_policy
policy=read_policy(Path(sys.argv[2]),int(sys.argv[3]))
print(policy['configuration_repository_id'],policy['branch'])
PY
  ) || die 'configuration approval policy is invalid'
  read -r approval_repository_id approval_branch <<<"$approval_identity"
  approval_gate=true
fi
if [[ -e $registration_pending || -L $registration_pending ]]; then
  [[ -f $registration_pending && ! -L $registration_pending && $(stat -c %u "$registration_pending") == "$expected_uid" && $(stat -c %a "$registration_pending") == 600 ]] || die 'registration marker is unsafe'
  python3 - "$registration_pending" "$organization" "$instance" "$app_name" <<'PY' || die 'registration marker belongs to another identity'
import json,sys
if json.load(open(sys.argv[1])) != dict(zip(('organization','instance','app_name'),sys.argv[2:])): raise SystemExit(1)
PY
  [[ -f $registration_code && ! -L $registration_code && $(stat -c %u "$registration_code") == "$expected_uid" && $(stat -c %a "$registration_code") == 600 ]] || die "registration outcome is uncertain; owner reconciliation is required before removing $registration_pending"
  [[ $mode != check ]] || die 'registration callback recovery is pending; rerun live bootstrap first'
  [[ ! -e $bootstrap_state && ! -e $pem && ! -e $host_env ]] || die 'registration recovery conflicts with active identity'
elif [[ -e $registration_code || -L $registration_code ]]; then
  [[ -e $bootstrap_pending || -e $bootstrap_recovery ]] || die 'orphaned registration code requires owner reconciliation'
fi
if [[ -f $bootstrap_pending && ! -L $bootstrap_pending && $(stat -c %u "$bootstrap_pending") == "$expected_uid" && $(stat -c %a "$bootstrap_pending") == 600 ]]; then
  [[ ! -e $bootstrap_recovery && ! -L $bootstrap_recovery ]] || die 'pending and recovery records both exist; owner reconciliation is required'
  publish_conversion || die "incomplete protected conversion response remains at $bootstrap_pending; do not retry or delete it without owner recovery/abandonment approval"
elif [[ -e $bootstrap_pending || -L $bootstrap_pending ]]; then
  die 'pending conversion response has unsafe ownership, mode, or type'
fi
if [[ -e $bootstrap_recovery || -L $bootstrap_recovery ]]; then
  [[ $mode != check ]] || die 'bootstrap credential recovery is pending; rerun live bootstrap first'
  recover_conversion
fi
if [[ -e $bootstrap_state || -L $bootstrap_state ]]; then
  [[ -f $bootstrap_state && ! -L $bootstrap_state && $(stat -c %a "$bootstrap_state") == 600 && $(stat -c %u "$bootstrap_state") == "$expected_uid" ]] || die 'existing bootstrap state is unsafe'
fi
if ! load_metadata; then
  [[ $mode != check ]] || die 'bootstrap state is missing; run live bootstrap first'
  [[ ! -e $pem && ! -L $pem && ! -e $host_env && ! -L $host_env ]] || die 'existing credentials lack matching bootstrap identity; no replacement made'
  code_file=$registration_code
  if [[ ! -e $registration_pending ]]; then
    printf '{"organization":"%s","instance":"%s","app_name":"%s"}\n' "$organization" "$instance" "$app_name" >"$temporary/registration-pending"
    publish_private "$temporary/registration-pending" "$registration_pending"
    state=$(openssl rand -hex 32)
    state_file=$temporary/manifest-state
    printf '%s' "$state" >"$state_file"
    callback_url="http://$callback_host:$port/callback"
    manifest=$(python3 - "$organization" "$app_name" "$callback_url" "$approval_gate" <<'PY'
import json, sys
organization, app_name, callback, approval_gate = sys.argv[1:]
permissions={'contents': 'read', 'metadata': 'read', 'organization_self_hosted_runners': 'write'}
if approval_gate=='true': permissions.update(actions='read',pull_requests='read')
print(json.dumps({
  'name': app_name, 'url': 'https://github.com/RandomDevelopment/ci-fleet',
  'redirect_url': callback, 'public': False, 'hook_attributes': {'active': False, 'url': callback},
  'default_permissions': permissions,
  'default_events': []
}, separators=(',', ':')))
PY
    )
    handoff_file=$temporary/installation-url
    if [[ ${CI_FLEET_TESTING:-0} == 1 ]]; then
      # Keep test sockets below Linux's Unix-socket pathname limit.
      portal_directory=$(mktemp -d /tmp/ci-fleet-bootstrap.XXXXXX)
    else
      portal_directory=$(mktemp -d /run/ci-fleet-bootstrap.XXXXXX)
    fi
    install -d -m 0700 "$portal_directory"
    callback_socket=$portal_directory/callback.sock
    python3 "$script_dir/bootstrap-github-callback.py" --parent-pid "$$" --socket "$callback_socket" --operator-uid "$operator_uid" --port "$port" --organization "$organization" --state-file "$state_file" --manifest "$manifest" --output "$code_file" --handoff "$handoff_file" --timeout "$timeout" &
    callback_pid=$!
    note "CALLBACK_SOCKET $callback_socket"
    note "TUNNEL ssh -N -L 127.0.0.1:$port:$callback_socket HOST"
    note "REGISTRATION_URL http://$callback_host:$port/"
    note 'Open the URL, authenticate to GitHub, and approve App creation. Return here without copying any value.'
    deadline=$((SECONDS + timeout))
    while [[ ! -f $code_file && $SECONDS -lt $deadline ]]; do
      callback_is_running || { reap_callback_if_exited; die 'registration callback stopped before receiving approval'; }
      sleep 1
    done
    [[ -f $code_file ]] || die 'registration callback timed out'
  fi
  if [[ ${CI_FLEET_TEST_CANCEL_AFTER_CALLBACK:-0} == 1 && ${CI_FLEET_TESTING:-0} == 1 ]]; then kill -TERM "$$"; fi
  conversion_config=$temporary/conversion.conf
  python3 - "$code_file" "$bootstrap_pending" "$conversion_config" "$expected_uid" <<'PY'
from pathlib import Path
import os,stat,sys
code_file, output, config = map(Path, sys.argv[1:4])
descriptor=os.open(code_file,os.O_RDONLY | os.O_NOFOLLOW)
with os.fdopen(descriptor) as handle:
    metadata=os.fstat(handle.fileno())
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid!=int(sys.argv[4]) or stat.S_IMODE(metadata.st_mode)!=0o600: raise SystemExit(1)
    code=handle.read().strip()
    os.fsync(handle.fileno())
descriptor=os.open(code_file.parent,os.O_RDONLY | os.O_DIRECTORY)
try: os.fsync(descriptor)
finally: os.close(descriptor)
if not code or len(code) > 512 or any(ch.isspace() for ch in code): raise SystemExit(1)
config.write_text('\n'.join(['silent','show-error','fail-with-body','connect-timeout = "10"','max-time = "30"','request = "POST"',
 f'url = "https://api.github.com/app-manifests/{code}/conversions"', f'output = "{output}"',
 'header = "Accept: application/vnd.github+json"','header = "X-GitHub-Api-Version: 2022-11-28"']) + '\n')
PY
  chmod 600 "$conversion_config"
  printf '{}\n' >"$temporary/conversion-pending"
  publish_private "$temporary/conversion-pending" "$bootstrap_pending"
  rm -f "$registration_pending"
  conversion_status=0
  curl -q --config "$conversion_config" || conversion_status=$?
  chmod 600 "$bootstrap_pending"
  rm -f "$code_file" "$conversion_config"
  [[ ! -e $bootstrap_recovery && ! -L $bootstrap_recovery ]] || die 'pending and recovery records both exist; owner reconciliation is required'
  publish_conversion || die "manifest conversion did not produce a complete durable response (curl status $conversion_status); protected recovery records retained for owner recovery"
  if [[ ${CI_FLEET_TEST_FAIL_AFTER_CONVERSION:-0} == 1 && ${CI_FLEET_TESTING:-0} == 1 ]]; then die 'injected failure after manifest conversion'; fi
  recover_conversion
fi

app_jwt=$temporary/app.jwt
make_app_jwt "$CI_FLEET_GITHUB_APP_ID" "$pem" "$app_jwt"
app_response=$temporary/app.json
write_auth_config "$app_jwt" GET https://api.github.com/app "$app_response"
mapfile -t app_data < <(python3 - "$app_response" "$organization" "$CI_FLEET_GITHUB_APP_SLUG" "$CI_FLEET_GITHUB_APP_CLIENT_ID" "$approval_gate" <<'PY'
import json,sys
v=json.load(open(sys.argv[1])); owner=v.get('owner',{}); expected=sys.argv[3]
if (expected and v.get('slug') != expected) or v.get('client_id') != sys.argv[4] or owner.get('login','').lower() != sys.argv[2].lower() or owner.get('type') != 'Organization': raise SystemExit(1)
permissions=v.get('permissions',{})
expected_permissions={'contents':'read','metadata':'read','organization_self_hosted_runners':'write'}
if sys.argv[5]=='true': expected_permissions.update(actions='read',pull_requests='read')
if permissions != expected_permissions or v.get('events') not in ([], None): raise SystemExit(1)
# The documented App response has no visibility field; the owner confirms it in GitHub.
if 'public' in v and v['public'] is not False: raise SystemExit(1)
print(v['slug']); print(v['id'])
PY
) || die 'existing App identity or ownership is unexpected'
((${#app_data[@]} == 2)) || die 'existing App response is incomplete'
CI_FLEET_GITHUB_APP_SLUG=${app_data[0]}
verified_app_id=${app_data[1]}
rm -f "$app_response"
if [[ -n ${handoff_file:-} ]]; then
  printf 'https://github.com/apps/%s/installations/new\n' "$CI_FLEET_GITHUB_APP_SLUG" >"$handoff_file"
  reap_callback_if_exited
fi

installation_id=${CI_FLEET_GITHUB_APP_INSTALLATION_ID:-}
if [[ -z $installation_id ]]; then
  note "INSTALLATION_URL https://github.com/apps/$CI_FLEET_GITHUB_APP_SLUG/installations/new"
  note 'Install the App for only the listed private repositories, then return here; polling continues automatically.'
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    reap_callback_if_exited
    installations=$temporary/installations.json
    make_app_jwt "$CI_FLEET_GITHUB_APP_ID" "$pem" "$app_jwt"
    remaining=$((deadline - SECONDS)); ((remaining > 0)) || break
    request_timeout=$((remaining < 30 ? remaining : 30))
    if write_auth_config "$app_jwt" GET https://api.github.com/app/installations "$installations" '' "$request_timeout"; then
      installation_id=$(python3 - "$installations" "$organization" <<'PY'
import json,sys
for value in json.load(open(sys.argv[1])):
    account=value.get('account',{})
    if value.get('repository_selection')=='selected' and account.get('type')=='Organization' and account.get('login','').lower()==sys.argv[2].lower():
        print(value['id']); break
PY
)
    fi
    rm -f "$installations"
    [[ $installation_id =~ ^[0-9]+$ ]] && break
    sleep 5
  done
  [[ $installation_id =~ ^[0-9]+$ ]] || die 'GitHub App installation was not observed before timeout'
fi

make_app_jwt "$CI_FLEET_GITHUB_APP_ID" "$pem" "$app_jwt"
installations=$temporary/installations.json
write_auth_config "$app_jwt" GET https://api.github.com/app/installations "$installations"
python3 - "$installations" "$organization" "$installation_id" <<'PY' || die 'App installation identity or repository selection is unexpected'
import json,sys
matches=[]
for value in json.load(open(sys.argv[1])):
    account=value.get('account',{})
    if str(value.get('id'))==sys.argv[3] and account.get('type')=='Organization' and account.get('login','').lower()==sys.argv[2].lower() and value.get('repository_selection')=='selected': matches.append(value)
if len(matches)!=1: raise SystemExit(1)
PY
rm -f "$installations"

installation_response=$temporary/installation-token.json
empty_payload=$temporary/empty.json
printf '{}\n' >"$empty_payload"
make_app_jwt "$CI_FLEET_GITHUB_APP_ID" "$pem" "$app_jwt"
write_auth_config "$app_jwt" POST "https://api.github.com/app/installations/$installation_id/access_tokens" "$installation_response" "$empty_payload"
installation_token=$temporary/installation.token
python3 - "$installation_response" "$installation_token" "$approval_gate" <<'PY'
import json,os,sys
from pathlib import Path
value=json.load(open(sys.argv[1])); token=value.get('token')
permissions=value.get('permissions',{})
if not isinstance(token,str) or len(token)<20 or permissions.get('contents') != 'read' or permissions.get('organization_self_hosted_runners') != 'write': raise SystemExit(1)
if sys.argv[3]=='true' and any(permissions.get(name)!='read' for name in ('actions','pull_requests')): raise SystemExit(1)
Path(sys.argv[2]).write_text(token); os.chmod(sys.argv[2],0o600)
PY
rm -f "$installation_response"

repository_ids=$temporary/repository-ids
printf '%s\n' "${repository_id_values[@]}" | sort -n -u >"$repository_ids"
(($(wc -l <"$repository_ids") == ${#repository_id_values[@]})) || die 'duplicate project repository IDs are forbidden'

visible=$temporary/visible.json
write_auth_config "$installation_token" GET 'https://api.github.com/installation/repositories?per_page=100' "$visible"
python3 - "$visible" "$config_repository" "$approval_repository_id" "$approval_branch" <<'PY' || die 'App installation must select only the private configuration repository matching the approval policy'
import json,sys
value=json.load(open(sys.argv[1])); repositories=value.get('repositories',[])
if value.get('total_count') != len(repositories): raise SystemExit(1)
actual=[v for v in repositories if v.get('full_name','').lower()==sys.argv[2].lower() and v.get('private') and not v.get('archived')]
if len(repositories)!=1 or len(actual)!=1: raise SystemExit(1)
if sys.argv[3] and (actual[0].get('id')!=int(sys.argv[3]) or actual[0].get('default_branch')!=sys.argv[4]): raise SystemExit(1)
PY
rm -f "$visible"

if [[ $mode == live ]] && $approval_gate; then
  config_tree=$(git -C "$config_repo" rev-parse "$config_ref^{tree}") || die 'cannot inspect the pinned configuration tree'
  python3 "$script_dir/verify_config_approval.py" --policy "$approval_policy" \
    --repository "$config_repository" --commit "$config_ref" --tree "$config_tree" \
    --installed-state "$(root_path /var/lib/ci-fleet/install-state.json)" <"$installation_token" \
    || die 'configuration approval rejected before runner-group provisioning'
fi

discover_group() {
  local page=1 total=-1 seen=0 groups stats page_total page_count
  local pages=()
  while :; do
    groups=$temporary/groups-$page.json
    write_auth_config "$installation_token" GET "https://api.github.com/orgs/$organization/actions/runner-groups?per_page=100&page=$page" "$groups" || return 1
    pages+=("$groups")
    stats=$(python3 - "$groups" <<'PY'
import json,sys
response=json.load(open(sys.argv[1])); groups=response.get('runner_groups'); total=response.get('total_count')
if type(total) is not int or not 0 <= total <= 10000 or not isinstance(groups,list) or len(groups)>100: raise SystemExit(1)
print(total,len(groups))
PY
    ) || return 1
    read -r page_total page_count <<<"$stats"
    if ((total < 0)); then total=$page_total; else ((page_total == total)) || return 1; fi
    seen=$((seen + page_count))
    ((seen <= total)) || return 1
    ((seen < total)) || break
    ((page_count > 0 && page < 100)) || return 1
    page=$((page + 1))
  done
  python3 - "$runner_group" "${pages[@]}" <<'PY'
import json,sys
responses=[json.load(open(path)) for path in sys.argv[2:]]
groups=[value for response in responses for value in response['runner_groups']]
ids=[value['id'] for value in groups]
if any(type(value) is not int or value < 1 for value in ids) or len(set(ids)) != len(ids): raise SystemExit(1)
matches=[value for value in groups if value.get('name')==sys.argv[1]]
if len(matches)>1: raise SystemExit(1)
if matches: print(matches[0]['id'])
PY
}
group_id=$(discover_group) || die 'runner group discovery is incomplete or malformed'
if [[ -z $group_id ]]; then
  [[ $mode != check ]] || die 'runner group is missing'
  payload=$temporary/group-create.json
  python3 - "$payload" "$runner_group" "$repository_ids" <<'PY'
import json,sys
from pathlib import Path
Path(sys.argv[1]).write_text(json.dumps({'name':sys.argv[2],'visibility':'selected','allows_public_repositories':False,'restricted_to_workflows':False,'selected_repository_ids':[]}))
PY
  response=$temporary/group.json
  printf '%s\n' "organization=$organization" "runner_group=$runner_group" >"$temporary/group-pending"
  publish_private "$temporary/group-pending" "$group_pending"
  group_creation_pending=true
  write_auth_config "$installation_token" POST "https://api.github.com/orgs/$organization/actions/runner-groups" "$response" "$payload"
  group_id=$(python3 - "$response" "$runner_group" <<'PY'
import json,sys
value=json.load(open(sys.argv[1]))
if type(value.get('id')) is not int or value['id']<1 or value.get('name')!=sys.argv[2]: raise SystemExit(1)
print(value['id'])
PY
)
  created_group=true
  group_creation_pending=false
  printf '%s\n' "organization=$organization" "runner_group=$runner_group" "runner_group_id=$group_id" >"$temporary/group-pending"
  publish_private "$temporary/group-pending" "$group_pending"
  if [[ ${CI_FLEET_TEST_CANCEL_AFTER_GROUP_CREATE:-0} == 1 && ${CI_FLEET_TESTING:-0} == 1 ]]; then kill -TERM "$$"; fi
  if [[ ${CI_FLEET_TEST_KILL_AFTER_GROUP_CREATE:-0} == 1 && ${CI_FLEET_TESTING:-0} == 1 ]]; then kill -KILL "$$"; fi
  python3 - "$payload" "$repository_ids" <<'PY'
import json,sys
from pathlib import Path
Path(sys.argv[1]).write_text(json.dumps({'selected_repository_ids':[int(v) for v in Path(sys.argv[2]).read_text().splitlines()]}))
PY
  write_auth_config "$installation_token" PUT "https://api.github.com/orgs/$organization/actions/runner-groups/$group_id/repositories" "$response" "$payload"
  rm -f "$payload" "$response"
fi
[[ $group_id =~ ^[0-9]+$ ]] || die 'runner group ID is invalid'
response=$temporary/group.json
if ! write_auth_config "$installation_token" GET "https://api.github.com/orgs/$organization/actions/runner-groups/$group_id" "$response"; then
  if $created_group; then rollback_new_group || die 'new runner group inspection and rollback both failed'; die 'runner group inspection failed; new group was rolled back'; fi
  die 'existing runner group inspection failed; no change made'
fi
if ! python3 - "$response" "$runner_group" <<'PY'
import json,sys
v=json.load(open(sys.argv[1]))
if v.get('name')!=sys.argv[2] or v.get('visibility')!='selected' or v.get('default') or v.get('inherited') is not False or v.get('allows_public_repositories') is not False or v.get('restricted_to_workflows') is not False: raise SystemExit(1)
PY
then
  if $created_group; then rollback_new_group || die 'new runner group failed identity verification and rollback failed'; die 'new runner group failed identity verification and was rolled back'; fi
  die 'existing runner group is broader or has unexpected identity; no change made'
fi
rm -f "$response"
selected_pages=()
selected_total=-1
selected_seen=0
page=1
while :; do
  selected=$temporary/group-repositories-$page.json
  if ! write_auth_config "$installation_token" GET "https://api.github.com/orgs/$organization/actions/runner-groups/$group_id/repositories?per_page=100&page=$page" "$selected"; then
    if $created_group; then rollback_new_group || die 'new runner group repository inspection and rollback both failed'; die 'runner group repository inspection failed; new group was rolled back'; fi
    die 'existing runner group repository inspection failed; no change made'
  fi
  selected_pages+=("$selected")
  stats=$(python3 - "$selected" <<'PY'
import json,sys
value=json.load(open(sys.argv[1])); repositories=value.get('repositories'); total=value.get('total_count')
if not isinstance(total,int) or total < 0 or not isinstance(repositories,list) or len(repositories)>100: raise SystemExit(1)
print(total,len(repositories))
PY
  ) || die 'runner group repository page is malformed'
  read -r page_total page_count <<<"$stats"
  if ((selected_total < 0)); then selected_total=$page_total; else ((page_total == selected_total)) || die 'runner group repository page totals differ'; fi
  ((selected_seen += page_count))
  ((selected_seen <= selected_total)) || die 'runner group repository pages exceed total_count'
  ((selected_seen < selected_total)) || break
  ((page_count > 0)) || die 'runner group repository pagination made no progress'
  ((page += 1))
done
if ! python3 - "${repositories[@]}" -- "${selected_pages[@]}" <<'PY'
import json,sys
separator = sys.argv.index('--')
pairs = (item.split('=') for item in sys.argv[1:separator])
expected = sorted((name.lower(), int(repo_id)) for name, repo_id in pairs)
responses = [json.load(open(path)) for path in sys.argv[separator+1:]]
repositories = [repo for response in responses for repo in response['repositories']]
if any(response.get('total_count') != len(repositories) for response in responses):
    raise SystemExit(1)
if any(type(repo.get('id')) is not int or repo.get('private') is not True or repo.get('archived') is not False for repo in repositories):
    raise SystemExit(1)
if sorted((repo['full_name'].lower(), repo['id']) for repo in repositories) != expected:
    raise SystemExit(1)
PY
then
  if $created_group; then
    rollback_new_group || die 'new runner group failed verification and rollback failed'
    die 'new runner group repository access differed and was rolled back'
  fi
  die 'existing runner group repository access differs; no change made'
fi
rm -f "${selected_pages[@]}"
if $created_group; then rm -f "$group_pending"; fi
created_group=false

staged=$temporary/host.env
printf '%s\n' "CI_FLEET_GITHUB_APP_CLIENT_ID=$CI_FLEET_GITHUB_APP_CLIENT_ID" "CI_FLEET_GITHUB_APP_INSTALLATION_ID=$installation_id" \
  "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE=/etc/ci-fleet/secrets/github-app.pem" "${host_options[@]}" >"$staged"
if [[ $mode == check ]]; then
  python3 - "$script_dir" "$staged" "$host_env" <<'PY' || die 'host configuration differs from verified GitHub state'
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
from desired_state import parse_env, validate_host_values
if validate_host_values(parse_env(Path(sys.argv[2]), allow_unknown=False)) != validate_host_values(parse_env(Path(sys.argv[3]), allow_unknown=False)): raise SystemExit(1)
PY
else
  publish_private "$staged" "$host_env"
fi
note "BOOTSTRAP_OK organization=$organization instance=$instance app=$CI_FLEET_GITHUB_APP_SLUG app_id=$verified_app_id installation_id=$installation_id runner_group=$runner_group runner_group_id=$group_id repositories=${#repositories[@]}"
if [[ $mode == check ]]; then note "CREDENTIALS_VERIFIED pem=$pem host_config=$host_env"; else note "CREDENTIALS_WRITTEN pem=$pem host_config=$host_env"; fi
if $run_installer; then
  "$script_dir/install-worker-controller.sh" --install --config-repo "$config_repo" --config-identity "$config_repository" --controller "$instance" --ref "$config_ref"
else
  note "NEXT sudo $script_dir/install-worker-controller.sh --install --config-repo OWNER/REPO --controller $instance --ref REVIEWED_COMMIT"
fi
