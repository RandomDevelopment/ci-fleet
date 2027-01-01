#!/usr/bin/env bash
# Remote Git-authored configuration reconciliation for ci-fleet controllers.
#
# Fetches the private desired-state repository using a short-lived GitHub App
# installation token, resolves the default-branch HEAD to an immutable commit,
# validates the configuration, checks for drift, and reconciles if needed.
#
# Usage:
#   remote-reconcile.sh [--check-only] [--installed-ref] [--no-op]
#   remote-reconcile.sh --accept-installed
set -Eeuo pipefail
set +x
export PYTHONDONTWRITEBYTECODE=1

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
installer=$repo_root/scripts/install-worker-controller.sh
state_file=${CI_FLEET_REMOTE_STATE_FILE:-/var/lib/ci-fleet/install-state.json}
rendered_env=${CI_FLEET_RENDERED_ENV:-/etc/ci-fleet/ci-fleet.env}
host_env=${CI_FLEET_HOST_ENV:-/etc/ci-fleet/host.env}
config_review_root=${CI_FLEET_ROOT_PREFIX:-}
[[ -z "$config_review_root" || ${CI_FLEET_TESTING:-0} == 1 ]] || { echo 'ERROR: root prefix is test-only' >&2; exit 2; }
config_review_policy=$config_review_root/etc/ci-fleet/config-review-policy.json
config_review_required=$config_review_root/etc/ci-fleet/config-review-required
config_review_baselines=$config_review_root/etc/ci-fleet/config-review-baselines.json
token_script=$script_dir/github-app-token.sh
reconcile_state_dir=${CI_FLEET_RECONCILE_STATE_DIR:-/var/lib/ci-fleet/reconcile}
reconcile_state_file=$reconcile_state_dir/state.json
lkg_dir=${CI_FLEET_LKG_DIR:-/var/lib/ci-fleet/last-known-good}

mode=reconcile  # reconcile or check-only
no_op=false
installed_ref=false
accept_installed=false
explicit_ref=
max_attempts=${CI_FLEET_RECONCILE_MAX_ATTEMPTS:-3}
# ponytail: one-hour queue cap; align with any future installer transaction timeout.
lock_wait_seconds=3600

usage() {
  cat >&2 <<'EOF'
usage:
  remote-reconcile.sh [--check-only] [--installed-ref] [--no-op]
  remote-reconcile.sh --accept-installed
  remote-reconcile.sh --record-first-lkg OPERATION

  Fetches the desired-state repository at the current default-branch HEAD,
  validates it, and reconciles the controller if a newer commit is available.

  --ref SHA     Mutating opt-in drained recovery at one full lowercase 40-hex
                commit; unchanged controller/fleet policy and runtime engine only.
                Incompatible with --check-only, --installed-ref, --no-op and --accept-installed.
  --check-only  Validate and report without reconciling.
  --installed-ref Check the locked installation's commit (check-only only).
  --accept-installed Verify only the locked installed commit and full health,
                then accept it as LKG without applying or repairing configuration.
                Incompatible with --check-only, --installed-ref, --no-op and --ref.
  --record-first-lkg OPERATION
                Record a drained pre-enrollment baseline with external authorization.
                Run alone. Never install, upgrade or repair.
  --no-op       Log what would be done without side effects.
EOF
}

if [[ ${1:-} == --record-first-lkg ]]; then
  [[ $# == 2 ]] || { usage; exit 2; }
  exec /usr/bin/python3 -EBs "$script_dir/first_lkg.py" "$2"
fi

while (($#)); do
  case "$1" in
    --ref)
      [[ $# -ge 2 && -z "$explicit_ref" && "$2" =~ ^[0-9a-f]{40}$ ]] || { echo 'ERROR: --ref requires one full lowercase commit SHA' >&2; exit 2; }
      explicit_ref=$2; shift ;;
    --check-only) mode=check-only ;;
    --installed-ref) installed_ref=true ;;
    --accept-installed)
      [[ "$accept_installed" == false ]] || { echo 'ERROR: duplicate --accept-installed' >&2; exit 2; }
      accept_installed=true ;;
    --no-op) no_op=true ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
  shift
done
[[ -z "$explicit_ref" || ( "$installed_ref" == false && "$no_op" == false && "$mode" == reconcile ) ]] || { echo 'ERROR: --ref is incompatible with --installed-ref, --check-only and --no-op' >&2; exit 2; }
[[ "$installed_ref" == false || "$mode" == check-only ]] || { echo 'ERROR: --installed-ref requires --check-only' >&2; exit 2; }
[[ "$accept_installed" == false || ( "$mode" == reconcile && "$installed_ref" == false && "$no_op" == false && -z "$explicit_ref" ) ]] || { echo 'ERROR: --accept-installed cannot be combined with another mode' >&2; exit 2; }

temp_dir=$(mktemp -d) || exit 2
transaction_result=$temp_dir/transaction-result.json
: >"$transaction_result"
chmod 0600 "$transaction_result"
exec 7>"$transaction_result"
# shellcheck disable=SC2317,SC2329 # cleanup_temp is invoked indirectly via trap
cleanup_temp() { rm -rf "$temp_dir"; }
trap cleanup_temp EXIT

note() { printf 'RECONCILE %s\n' "$*"; }
report_installer_cleanup() {
  grep -aFx 'WARNING: installer cleanup incomplete' "$1" >&2 || true
}
die() {
  printf 'RECONCILE_ERROR: %s\n' "$*" >&2
  save_reconcile_state 'failed' "${2:-}" "${3:-}" "${4:-}" "${5:-$*}"
  exit 2
}

require_commands() {
  local cmd
  for cmd in git python3 openssl curl cmp flock; do
    command -v "$cmd" >/dev/null || die "$cmd is required"
  done
}

# --- State persistence ---

capture_desired_engine() {
  [[ "$fetch_ref" == HEAD ]] || return 0
  python3 - "$temp_dir/fleet.json" "$installed_controller" "$desired_commit" \
    >"$temp_dir/desired-engine.json" 2>/dev/null <<'PY' || true
import json, re, sys, time

path, controller, config_commit = sys.argv[1:]
with open(path, "rb") as handle:
    raw = handle.read(1024 * 1024 + 1)
if len(raw) <= 1024 * 1024:
    ref = json.loads(raw)["controllers"][controller]["engine_ref"]
    if isinstance(ref, str) and re.fullmatch(r"[0-9a-f]{40}", ref) and ref != "0" * 40:
        json.dump({"controller": controller, "lookup": "default_branch", "config_commit": config_commit,
                   "revision": ref, "observed_at": int(time.time())}, sys.stdout)
PY
}

save_reconcile_state() {
  [[ "$no_op" == false ]] || return 0
  local status=${1:-} desired_commit=${2:-} applied_commit=${3:-} health=${4:-} message=${5:-} mark_success=${6:-false}
  local transaction_phase=${7:-} failure_reason=${8:-} strict=${9:-false} transaction_outcome=${10:-} write_status=0
  local pending_health_commit=${11:-}
  local desired_evidence=$temp_dir/desired-engine.json
  if [[ "$installed_ref" == true || "$accept_installed" == true || -n "$explicit_ref" ]]; then
    desired_evidence=$reconcile_state_file
  fi
  install -d -m 0700 "$reconcile_state_dir"
  python3 - "$reconcile_state_file" "$status" "$desired_commit" "$applied_commit" "$health" "$message" "$mark_success" "$transaction_phase" "$failure_reason" "${installed_controller:-}" "$desired_evidence" "$transaction_outcome" "$pending_health_commit" <<'PY' 2>/dev/null || write_status=$?
import json, os, re, stat, sys, tempfile
from pathlib import Path

path = sys.argv[1]
now = int(__import__("time").time())
try:
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, encoding="utf-8") as handle:
        info = os.fstat(handle.fileno())
        owner = os.geteuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600 or info.st_uid != owner or info.st_nlink != 1:
            raise ValueError("reconciliation state is unsafe")
        previous = json.load(handle)
    if not isinstance(previous, dict):
        raise ValueError("reconciliation state must be an object")
    last_success_at = previous.get("last_success_at")
    if not isinstance(last_success_at, int) or last_success_at < 0:
        last_success_at = None
except (OSError, ValueError, TypeError, RecursionError):
    previous = {}
    last_success_at = None
if sys.argv[7] == "true":
    last_success_at = now
state = {
    "status": sys.argv[2],
    "desired_commit": sys.argv[3] or "",
    "applied_commit": sys.argv[4] or "",
    "health": sys.argv[5] or "",
    "message": sys.argv[6] or "",
    "checked_at": now,
    "last_success_at": last_success_at,
    "transaction_phase": sys.argv[8],
    "failure_reason": sys.argv[9],
}
if sys.argv[10]:
    state["controller"] = sys.argv[10]
try:
    if sys.argv[11] == path:
        desired = previous.get("desired_engine")
    else:
        with open(sys.argv[11], encoding="utf-8") as handle:
            desired = json.load(handle)
    if isinstance(desired, dict) and desired.get("controller") == sys.argv[10]:
        state["desired_engine"] = desired
except (OSError, ValueError, RecursionError):
    pass
if sys.argv[12] in {"applied", "rollback_unverified"}:
    state["transaction_outcome"] = sys.argv[12]
pending = sys.argv[13]
if not pending and previous.get("controller") == sys.argv[10]:
    pending = previous.get("pending_health_commit", "")
    if previous.get("status") == "converged" and previous.get("health") == "unknown":
        if previous.get("applied_commit") == previous.get("desired_commit"):
            pending = previous.get("applied_commit", "")
if (isinstance(pending, str) and re.fullmatch(r"[0-9a-f]{40}", pending)
        and not (state["status"] == "rolled_back"
                 or state["status"] == "converged" and sys.argv[7] == "true")):
    state["pending_health_commit"] = pending
fd, tmp = tempfile.mkstemp(prefix=".reconcile-state.", dir=os.path.dirname(path), text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(state, f, indent=2, sort_keys=True)
        f.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
except:
    Path(tmp).unlink(missing_ok=True)
    raise
PY
  [[ "$strict" == true ]] || return 0
  ((write_status == 0)) || return 1
  python3 -c '
import json, sys
path, status, desired, applied, health, message, phase, reason = sys.argv[1:]
value = json.load(open(path, encoding="utf-8"))
expected = {"status": status, "desired_commit": desired, "applied_commit": applied,
            "health": health, "message": message, "transaction_phase": phase, "failure_reason": reason}
if not isinstance(value, dict) or any(value.get(key) != item for key, item in expected.items()):
    raise SystemExit(1)
' "$reconcile_state_file" "$status" "$desired_commit" "$applied_commit" "$health" "$message" "$transaction_phase" "$failure_reason" 2>/dev/null
}

finalize_rollback_state() {
  local health=$1 message=$2 restored_config_ref=$3
  if save_reconcile_state 'rolled_back' "$desired_commit" "$restored_config_ref" "$health" "$message" false '' '' true; then
    return 0
  fi
  if save_reconcile_state 'failed' "$desired_commit" "$restored_config_ref" "$health" 'terminal rollback state persistence rejected' false '' '' true; then
    printf 'RECONCILE_ERROR: terminal rollback state persistence rejected; failure record verified\n' >&2
  else
    printf 'STOP: reconciliation state persistence unverified; operator intervention required\n' >&2
  fi
  # Never use die here: another unchecked write cannot establish the outcome.
  return 1
}

load_installed_state() {
  if [[ ! -f "$state_file" ]]; then
    return 1
  fi
  local values
  if ! values=$(python3 -IB - "$state_file" "$script_dir" "$config_review_baselines" \
    "$config_review_policy" "$config_review_required" 2>/dev/null <<'PY'
import os, stat, sys
sys.path.insert(0, sys.argv[2])
from managed_image_identity import MAX_STATE, installation_metadata, json_value

descriptor = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
with os.fdopen(descriptor, "rb") as handle:
    metadata = os.fstat(handle.fileno())
    owner = os.geteuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    if not stat.S_ISREG(metadata.st_mode) or stat.S_IMODE(metadata.st_mode) != 0o600 or metadata.st_uid != owner or metadata.st_nlink != 1:
        raise ValueError("installed state metadata is unsafe")
    raw = handle.read(MAX_STATE + 1)
if any(os.path.lexists(path) for path in sys.argv[3:]):
    state = installation_metadata(raw, sys.argv[3])
else:
    state = json_value(raw, MAX_STATE)
    if not {"configuration_approval_required", "configuration_recovery_required", "config_tree"}.isdisjoint(state):
        raise ValueError("missing configuration approval files")
for key in ("config_repository", "config_ref", "controller", "controller_state"):
    print(state[key])
print(state.get("config_tree", "-"))
PY
  ); then
    return 1
  fi
  mapfile -t vals <<<"$values"
  [[ ${#vals[@]} == 5 ]] || return 1
  installed_config_repo=${vals[0]}
  installed_config_ref=${vals[1]}
  installed_controller=${vals[2]}
  installed_controller_state=${vals[3]}
  installed_config_tree=${vals[4]}
}

installed_verification_pending() {
  python3 - "$reconcile_state_file" "$installed_controller" "$installed_config_ref" <<'PYTHON' 2>/dev/null
import json, os, stat, sys
path, controller, commit = sys.argv[1:]
fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
with os.fdopen(fd, encoding="utf-8") as handle:
    info = os.fstat(handle.fileno())
    owner = os.geteuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600 or info.st_uid != owner or info.st_nlink != 1:
        raise SystemExit(1)
    state = json.load(handle)
pending = isinstance(state, dict) and state.get("controller") == controller and (
    state.get("pending_health_commit") == commit
    or state.get("status") == "converged" and state.get("health") == "unknown"
    and state.get("desired_commit") == state.get("applied_commit") == commit
)
raise SystemExit(0 if pending else 1)
PYTHON
}

report_failed_restore() {
  local message=$1 observed_ref='' controller=$installed_controller repository=$installed_config_repo
  if load_installed_state && [[ "$installed_controller" == "$controller" && "$installed_config_repo" == "$repository" &&
      "$installed_config_ref" =~ ^[0-9a-f]{40}$ ]]; then
    observed_ref=$installed_config_ref
  fi
  installed_controller=$controller
  save_reconcile_state 'failed' "$desired_commit" "$observed_ref" 'unknown' "$message" false '' '' false "${lkg_failure_outcome:-unknown}"
  printf 'RECONCILE_ERROR: %s\n' "$message" >&2
}

# --- GitHub App token ---

generate_token() {
  local env_file=$1
  "$token_script" --env-file "$env_file" 2>"$temp_dir/token_err" || {
    local err
    err=$(<"$temp_dir/token_err")
    [[ -n "$err" ]] || err="unknown error"
    printf '%s' "$err" >"$temp_dir/last_token_err"
    return 1
  }
}

# --- Remote fetch ---

fetch_remote_config() (
  local fetch_dir=$1 ref=$2 variable
  # Ignore inherited tracing, URL rewrites, credential stores and Git templates.
  for variable in "${!GIT_@}"; do
    [[ "$variable" == GIT_ALLOW_PROTOCOL ]] || unset "$variable"
  done
  unset SSH_ASKPASS
  export HOME="$temp_dir" LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
  export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
  export GIT_CONFIG_KEY_1=credential.useHttpPath GIT_CONFIG_VALUE_1=true
  export GIT_CONFIG_KEY_2=http.followRedirects GIT_CONFIG_VALUE_2=false
  git init -q --template= "$fetch_dir" || return 1
  # Fetch blobs now so validation and checkout never need the token.
  # shellcheck disable=SC2016 # Git's shell must expand HOME after parsing the command.
  GIT_CONFIG_COUNT=4 GIT_CONFIG_KEY_3=credential.helper GIT_CONFIG_VALUE_3='!/bin/sh "$HOME/git-credential"' \
    CI_FLEET_FETCH_REPO="$installed_config_repo" \
    git -C "$fetch_dir" fetch -q --depth=2 "https://github.com/${installed_config_repo}.git" "$ref" >/dev/null 2>&1 || return 1
  git -C "$fetch_dir" rev-parse 'FETCH_HEAD^{commit}' || die "cannot resolve FETCH_HEAD"
)

validate_config() {
  local checkout_dir=$1 commit=$2 parent_ref
  parent_ref=$(git -C "$checkout_dir" cat-file -p "$commit" | awk '$1 == "parent" {print $2; exit}') || return 1
  local args=(--config "$temp_dir/fleet.json" --strict --tree-paths "$temp_dir/tree-paths")
  git -C "$checkout_dir" show "$commit:fleet.json" >"$temp_dir/fleet.json" 2>/dev/null || return 1
  git -C "$checkout_dir" ls-tree -rz --name-only "$commit" >"$temp_dir/tree-paths" 2>/dev/null || return 1

  # Validate using the installer's validation chain
  # Also run the template validator with --strict + --tree-paths (like installer does)
  python3 "$repo_root/scripts/desired_state.py" validate --config "$temp_dir/fleet.json" 2>"$temp_dir/validate_err" || {
    log_json "ERROR" "validation" "config validation failed"
    return 1
  }
  if git -C "$checkout_dir" show "$commit:engine-rollout-evidence.json" >"$temp_dir/rollout-evidence.json" 2>/dev/null; then
    args+=(--rollout-evidence "$temp_dir/rollout-evidence.json")
  fi
  if git -C "$checkout_dir" cat-file -e "$commit:next-engine-rollout-evidence.json" 2>/dev/null; then
    git -C "$checkout_dir" show "$commit:next-engine-rollout-evidence.json" >"$temp_dir/next-evidence.json" || return 1
    args+=(--next-engine-rollout-evidence "$temp_dir/next-evidence.json")
  fi
  if [[ -n "$parent_ref" ]]; then
    git -C "$checkout_dir" cat-file -e "$parent_ref^{commit}" 2>/dev/null || return 1
    git -C "$checkout_dir" show "$commit^:fleet.json" >"$temp_dir/previous-fleet.json" 2>/dev/null || return 1
    args+=(--previous-config "$temp_dir/previous-fleet.json")
    if git -C "$checkout_dir" show "$commit^:engine-rollout-evidence.json" >"$temp_dir/previous-evidence.json" 2>/dev/null; then
      args+=(--previous-rollout-evidence "$temp_dir/previous-evidence.json")
    fi
    if git -C "$checkout_dir" cat-file -e "$commit^:next-engine-rollout-evidence.json" 2>/dev/null; then
      git -C "$checkout_dir" show "$commit^:next-engine-rollout-evidence.json" >"$temp_dir/previous-next-evidence.json" || return 1
      args+=(--previous-next-engine-rollout-evidence "$temp_dir/previous-next-evidence.json")
    fi
  fi
  python3 "$repo_root/templates/config-repository/scripts/validate.py" "${args[@]}" 2>"$temp_dir/strict_err" || {
    log_json "ERROR" "validation" "strict validation rejected"
    return 1
  }

  # Secret scan
  python3 "$repo_root/scripts/scan_committed_secrets.py" \
    --repository "$checkout_dir" --commit "$commit" 2>"$temp_dir/scan_err" || {
    log_json "ERROR" "secrets" "secret scan rejected"
    return 1
  }

  return 0
}

# Restore LKG by re-applying the known-good config via the installer
# with the durable config_repo identity, not a temp checkout path.
apply_lkg() {
  note "ROLLING_BACK_TO_LKG"
  if [[ "$no_op" == true ]]; then
    note "NO_OP would restore last-known-good"
    return
  fi

  local lkg_ref lkg_repo lkg_controller lkg_status=0 outcome
  lkg_failure_outcome=unknown
  local rollback_metadata=$lkg_dir/metadata.json
  [[ -z "$explicit_ref" ]] || rollback_metadata=$temp_dir/recovery-lkg.json
  mapfile -t lkg_vals <<<"$(python3 - "$rollback_metadata" <<'PY' 2>/dev/null || true
import json, sys
d = json.load(open(sys.argv[1]))
for k in ("config_ref", "config_repository", "controller"):
    print(d.get(k, ""))
PY
)"
  [[ ${#lkg_vals[@]} == 3 && -n "${lkg_vals[0]}" ]] || { log_json "ERROR" "rollback" "LKG metadata incomplete"; return 1; }
  lkg_ref=${lkg_vals[0]}
  lkg_repo=${lkg_vals[1]}
  lkg_controller=${lkg_vals[2]}

  # Re-apply the LKG ref via the installer
  # Create a checkout containing the LKG ref (may differ from fetched HEAD)
  local lkg_pinned=$temp_dir/lkg-pinned
  if [[ "$lkg_repo" != "$installed_config_repo" || "$lkg_controller" != "$installed_controller" ||
        ! "$lkg_ref" =~ ^[0-9a-f]{40}$ ]] || ! fetch_remote_config "$lkg_pinned" "$lkg_ref" >/dev/null; then
    log_json "ERROR" "rollback" "LKG fetch failed"
    return 1
  fi
  git -C "$lkg_pinned" checkout -q FETCH_HEAD || return 1

  exec 7>"$transaction_result"
  CI_FLEET_TRANSACTION_RESULT_FD=7 CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --upgrade \
    --restore-last-known-good \
    --config-repo "$lkg_pinned" \
    --config-identity "$lkg_repo" \
    --ref "$lkg_ref" \
    --controller "$lkg_controller" 2>"$temp_dir/rollback_err" || lkg_status=$?
  outcome=$(transaction_outcome)
  if ((lkg_status == 0)) && [[ "$outcome" == applied ]]; then
    report_installer_cleanup "$temp_dir/rollback_err"
    log_json "WARN" "rollback" "restored last-known-good"
    return 0
  fi
  if ((lkg_status == 21)) && [[ "$outcome" == rollback_unverified ]]; then
    lkg_failure_outcome=rollback_unverified
  fi
  local err
  err=$(<"$temp_dir/rollback_err")
  log_json "ERROR" "rollback" "rollback failed: ${err}"
  return 1
}

save_lkg() {
  [[ "$no_op" == false ]] || return 0
  local commit=$1 replace=${2:-false}
  install -d -m 0700 "$lkg_dir" || return 1
  python3 - "$lkg_dir/metadata.json" "$installed_config_repo" "$commit" "$installed_controller" "$replace" <<'PY' 2>/dev/null
import json, os, stat, sys, tempfile
from pathlib import Path

path = sys.argv[1]
replace = sys.argv[5] == "true"
meta = {
    "config_repository": sys.argv[2],
    "config_ref": sys.argv[3],
    "controller": sys.argv[4],
    "saved_at": int(__import__("time").time()),
}
try:
    metadata = os.lstat(path)
    current = json.load(open(path, encoding="utf-8"))
except (OSError, TypeError, ValueError):
    metadata = None
    current = None
valid = (
    metadata is not None
    and stat.S_ISREG(metadata.st_mode)
    and not stat.S_ISLNK(metadata.st_mode)
    and metadata.st_uid == os.getuid()
    and stat.S_IMODE(metadata.st_mode) == 0o600
    and isinstance(current, dict)
    and set(current) == set(meta)
    and all(isinstance(current[key], str) and current[key] for key in ("config_repository", "config_ref", "controller"))
    and type(current["saved_at"]) is int
    and current["saved_at"] >= 0
)
if valid and (
    not replace
    or all(current[key] == meta[key] for key in ("config_repository", "config_ref", "controller"))
):
    raise SystemExit(0)
fd, tmp = tempfile.mkstemp(prefix=".lkg-meta.", dir=os.path.dirname(path), text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(meta, f, indent=2, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    with open(path, encoding="utf-8") as handle:
        if json.load(handle) != meta:
            raise OSError("LKG persistence readback mismatch")
except:
    Path(tmp).unlink(missing_ok=True)
    raise
PY
}

lkg_readback_matches() {
  python3 -c '
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
if [value.get(key) for key in ("config_repository", "config_ref", "controller")] != sys.argv[2:]:
    raise SystemExit(1)
' "$lkg_dir/metadata.json" "$installed_config_repo" "$1" "$installed_controller"
}

transaction_outcome() {
  python3 - "$transaction_result" "${1:-outcome}" <<'PY' 2>/dev/null || printf 'unknown\n'
import json, sys
def unique_fields(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise ValueError("duplicate result field")
    return value

raw = open(sys.argv[1], encoding="utf-8").read(4097)
if len(raw) > 4096:
    raise SystemExit(1)
lines = raw.splitlines()
if len(lines) != 1:
    raise SystemExit(1)
value = json.loads(lines[0], object_pairs_hook=unique_fields)
if not isinstance(value, dict) or type(value.get("schema_version")) is not int or value["schema_version"] != 1:
    raise SystemExit(1)
if value.get("outcome") == "rejected":
    if (set(value) != {"schema_version", "outcome", "phase", "reason"}
            or value["phase"] != "pre_transaction"
            or value["reason"] not in {"docker_disk_capacity", "installer_precondition"}):
        raise SystemExit(1)
elif set(value) != {"schema_version", "outcome"} or value["outcome"] not in {"applied", "rollback_verified", "rollback_unverified"}:
    raise SystemExit(1)
print(value.get(sys.argv[2], "unknown"))
PY
}

# --- Logging (sanitized, no secrets) ---
# message passed via argv, never interpolated into Python source

log_json() {
  local level=$1 component=$2 message=$3
  python3 - "$level" "$component" "$message" "$installed_controller" <<'PY' 2>/dev/null || true
import json, sys, time
level, component, message, controller = sys.argv[1:]
print(json.dumps({
    'time': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
    'level': level,
    'component': component,
    'message': message,
    'controller': controller,
}))
PY
}

# --- Health (with rendered env) ---

run_health_check() {
  local output=$1 probe_status=0
  # Every invocation must produce its own report, including rollback probes.
  if ! rm -f -- "$output"; then
    printf 'unknown\n'
    return
  fi
  (
    set -a
    # shellcheck disable=SC1090
    [[ ! -f "$rendered_env" ]] || . "$rendered_env"
    set +a
    export CI_FLEET_HEALTH_SUPPRESS_DELIVERY=1
    python3 "$repo_root/scripts/health.py" local --output "$output" >/dev/null 2>&1
  ) || probe_status=$?
  # health.py uses 0 for healthy/maintenance, 1 for warning, 2 for
  # unhealthy. A nonzero warning is valid only with its fresh warning report.
  python3 - "$output" "$probe_status" <<'PY' 2>/dev/null || printf 'unknown\n'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
status = value["status"]
expected = {"healthy": 0, "maintenance": 0, "warning": 1, "unhealthy": 2}[status]
if int(sys.argv[2]) != expected:
    raise SystemExit(1)
print(status)
PY
}

verify_explicit_rollback_health() {
  if [[ -n "$explicit_ref" ]]; then
    [[ ${1:-unknown} == maintenance || ${1:-unknown} == warning ]] || return 1
    load_installed_state || return 1
    [[ "$installed_config_ref" == "$restored_config_ref" && "$installed_controller_state" == drained ]] || return 1
    python3 "$script_dir/explicit_recovery.py" "$temp_dir/recovery-baseline.json" "$temp_dir/recovery-baseline.json" \
      "$state_file" "$config_review_root/opt/ci-fleet/current" "$temp_dir/nonexistent-lkg" || return 1
  fi
  [[ -z "$explicit_ref" ]] || python3 - "$temp_dir/health.json" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
if value.get("desired_state") != "drained" or value.get("status") not in {"maintenance", "warning"}:
    raise SystemExit(1)
PY
}

# --- Main ---

require_commands

# Serialize with installer mutations — share the installer's lock
lock_file=${CI_FLEET_INSTALLER_LOCK:-/run/ci-fleet-installer.lock}
install -d -m 0755 "$(dirname "$lock_file")"
exec 9>"$lock_file"
if ! flock -w "$lock_wait_seconds" 9; then
  printf '%s\n' 'RECONCILE_ERROR: timed out waiting for another reconcile or installer' >&2
  exit 2
fi

# Refusing an untrusted baseline must preserve any pending health obligation.
if ! load_installed_state; then
  printf '%s\n' 'RECONCILE_ERROR: installed state or approval baseline rejected' >&2
  [[ -f "$state_file" ]] || exit 2
  exit 3
fi
[[ "$installed_config_repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$ &&
   ${installed_config_repo#*/} != . && ${installed_config_repo#*/} != .. ]] || die 'installed config repository must be OWNER/REPOSITORY'
[[ "$installed_config_ref" =~ ^[0-9a-f]{40}$ ]] || die "installed config ref is not a full lowercase commit SHA"
fetch_ref=HEAD
if [[ -n "$explicit_ref" ]]; then
  [[ "$installed_controller_state" == drained ]] || die 'explicit recovery requires a drained installation'
  fetch_ref=$explicit_ref
fi
[[ "$installed_ref" == false ]] || fetch_ref=$installed_config_ref
[[ "$accept_installed" == false ]] || fetch_ref=$installed_config_ref
note "INSTALLED controller=${installed_controller} config_repo=${installed_config_repo} config_ref=${installed_config_ref}"

# Prefer host.env for token generation; fall back to rendered_env
token_env=
if [[ -f "$host_env" ]]; then
  token_env=$host_env
elif [[ -f "$rendered_env" ]]; then
  token_env=$rendered_env
else
  die "no host environment file found for token generation"
fi

install -m 0600 /dev/null "$temp_dir/reconcile-token"
cat >"$temp_dir/git-credential" <<'SH'
protocol= host= path= username=x-access-token
while IFS='=' read -r key value && [ -n "$key" ]; do
  case "$key" in
    protocol) protocol=$value ;;
    host) host=$value ;;
    path) path=$value ;;
    username) username=$value ;;
  esac
done
[ "$1" = get ] && [ "$protocol" = https ] && [ "$host" = github.com ] &&
  [ "$path" = "$CI_FLEET_FETCH_REPO.git" ] && [ "$username" = x-access-token ] || exit 0
printf 'username=x-access-token\npassword='
cat "$HOME/reconcile-token"
printf '\n'
SH
chmod 0600 "$temp_dir/git-credential"

attempt=0
while ((attempt < max_attempts)); do
  attempt=$((attempt + 1))

  # Generate token — retry on transient failure
  note "GENERATING_TOKEN attempt=${attempt}"
  generate_token "$token_env" >"$temp_dir/reconcile-token" || {
    err=$(cat "$temp_dir/last_token_err" 2>/dev/null || echo "unknown")
    note "TOKEN_FAILED attempt=${attempt} error=${err}"
    ((attempt < max_attempts)) && { sleep 5; continue; }
    die "token generation exhausted after ${max_attempts} attempts"
  }
  # Fetch remote config
  note "FETCHING_CONFIG repo=${installed_config_repo}"
  desired_commit=$(fetch_remote_config "$temp_dir/config-repo" "$fetch_ref") || {
    note "FETCH_FAILED attempt=${attempt}"
    ((attempt < max_attempts)) && { sleep 5; continue; }
    die "fetch exhausted after ${max_attempts} attempts"
  }
  break
done

note "RESOLVED desired_ref=${desired_commit}"
[[ "$accept_installed" == false || "$desired_commit" == "$installed_config_ref" ]] || die 'installed acceptance fetch identity mismatch'
if [[ -n "$explicit_ref" ]]; then
  [[ "$desired_commit" == "$explicit_ref" ]] || die 'explicit ref fetch identity mismatch'
  git -C "$temp_dir/config-repo" show "$desired_commit:fleet.json" >"$temp_dir/recovery-candidate.json" || die 'candidate unavailable'
  fetch_remote_config "$temp_dir/config-repo" "$installed_config_ref" >/dev/null || die 'drained baseline unavailable'
  git -C "$temp_dir/config-repo" show "$installed_config_ref:fleet.json" >"$temp_dir/recovery-baseline.json" || die 'baseline unavailable'
  python3 "$script_dir/explicit_recovery.py" "$temp_dir/recovery-candidate.json" "$temp_dir/recovery-baseline.json" \
    "$state_file" "$config_review_root/opt/ci-fleet/current" "$lkg_dir/metadata.json" || die 'explicit recovery policy rejected'
fi

if [[ "$installed_config_tree" != - || -e "$config_review_policy" || -L "$config_review_policy" ||
      -e "$config_review_required" || -L "$config_review_required" ||
      -e "$config_review_baselines" || -L "$config_review_baselines" ]]; then
  if [[ "$installed_config_tree" == - ]] ||
     ! desired_tree=$(git -C "$temp_dir/config-repo" rev-parse "$desired_commit^{tree}") ||
     [[ "$desired_commit" == "$installed_config_ref" && "$desired_tree" != "$installed_config_tree" ]]; then
    printf '%s\n' 'RECONCILE_ERROR: configuration tree or approval baseline rejected' >&2
    exit 3
  fi
  if ! python3 "$script_dir/verify_config_approval.py" --policy "$config_review_policy" \
    --repository "$installed_config_repo" --commit "$desired_commit" --tree "$desired_tree" --installed-state "$state_file" \
    <"$temp_dir/reconcile-token"; then
    save_reconcile_state 'invalid' "$desired_commit" "$installed_config_ref" 'unknown' 'configuration approval rejected'
    exit 3
  fi
fi

if [[ "$accept_installed" == true ]]; then
  git -C "$temp_dir/config-repo" show "$desired_commit:fleet.json" >"$temp_dir/acceptance-fleet.json" \
    || die 'installed acceptance configuration is unavailable'
  python3 - "$temp_dir/acceptance-fleet.json" <<'PY' || die 'installed acceptance requires an activated managed-image configuration'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
images = value.get("managed_images") if isinstance(value, dict) else None
raise SystemExit(0 if isinstance(images, dict) and images else 1)
PY
fi

# Compare with installed
if [[ "$desired_commit" == "$installed_config_ref" && -z "$explicit_ref" ]]; then
  verification_pending=false
  if installed_verification_pending; then
    verification_pending=true
    if [[ "$no_op" == true || "$mode" == check-only ]]; then
      note 'PENDING installed configuration requires health verification'
      exit 3
    fi
  fi
  note "NO_CHANGE desired=${desired_commit}"
  if [[ "$no_op" == true ]]; then
    note "NO_OP would run drift check"
    exit 0
  fi

  # Run drift check using the fetched local checkout
  local_pinned=$temp_dir/config-repo
  if [[ -d "$local_pinned/.git" ]]; then
    if CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --check \
      --config-repo "$local_pinned" \
      --config-identity "$installed_config_repo" \
      --ref "$installed_config_ref" \
      --controller "$installed_controller" 2>"$temp_dir/drift_err"; then
      if git -C "$local_pinned" show "$desired_commit:fleet.json" >"$temp_dir/fleet.json" 2>/dev/null; then
        capture_desired_engine
      fi
      health_status=healthy
      if [[ "$accept_installed" == true || "$verification_pending" == true ]]; then
        save_reconcile_state 'reconciling' "$desired_commit" "$installed_config_ref" 'unknown' 'installed configuration checked; verifying health' false '' '' true '' "$installed_config_ref" \
          || die 'installed acceptance state persistence unverified'
        health_status=$(run_health_check "$temp_dir/health.json")
        health_desired_state=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["desired_state"])' "$temp_dir/health.json" 2>/dev/null || echo unknown)
        case "$installed_controller_state:$health_desired_state:$health_status" in
          active:active:healthy|active:active:warning|drained:drained:maintenance|drained:drained:warning|disabled:disabled:maintenance|disabled:disabled:warning) ;;
          *)
            save_reconcile_state 'failed' "$desired_commit" "$installed_config_ref" "$health_status" 'installed configuration health rejected' false '' '' false applied
            exit 3
            ;;
        esac
        # A failed verification must never replay an older, potentially incompatible LKG.
        if ! { save_lkg "$installed_config_ref" true && lkg_readback_matches "$installed_config_ref"; }; then
          save_reconcile_state 'failed' "$desired_commit" "$installed_config_ref" "$health_status" 'installed LKG persistence failed' false '' '' false applied
          exit 3
        fi
      fi
      save_reconcile_state 'converged' "$desired_commit" "$installed_config_ref" "$health_status" 'no change, converged' true '' '' true \
        || die 'installed convergence state persistence unverified'
      note "CONVERGED controller=${installed_controller} config_ref=${installed_config_ref}"
      exit 0
    fi
  fi
  if [[ "$accept_installed" == true ]]; then
    save_reconcile_state 'failed' "$desired_commit" "$installed_config_ref" 'unknown' 'installed configuration check rejected; no repair attempted'
    exit 3
  fi
  # Same commit + drift is still drift: check-only reports it, normal mode repairs it.
  if [[ "$mode" == check-only ]]; then
    save_reconcile_state 'drift' "$desired_commit" "$installed_config_ref" 'drift' 'internal drift detected'
    exit 3
  fi
  note "DRIFT falling through to reconcile"
fi

# New commit or drift — validate and reconcile
fetch_dir=$temp_dir/config-repo
if ! validate_config "$fetch_dir" "$desired_commit"; then
  log_json "ERROR" "validation" "desired config commit rejected by validation"
  note "INVALID_CONFIG commit=${desired_commit}"
  save_reconcile_state 'invalid' "$desired_commit" "$installed_config_ref" 'healthy' "config rejected at ${desired_commit}"
  if [[ "$installed_config_ref" != "$desired_commit" ]]; then
    save_lkg "$installed_config_ref"
  fi
  exit 3
fi

note "VALIDATED commit=${desired_commit}"
capture_desired_engine

if [[ "$mode" == check-only ]]; then
  note "CHECK_ONLY would reconcile to ${desired_commit}"
  save_reconcile_state 'pending' "$desired_commit" "$installed_config_ref" 'healthy' "would reconcile to ${desired_commit}"
  exit 0
fi

if [[ "$no_op" == true ]]; then
  note "NO_OP would reconcile to ${desired_commit}"
  exit 0
fi

# Preserve an existing accepted LKG; bootstrap it only when absent or invalid.
save_lkg "$installed_config_ref" || die 'cannot persist baseline LKG'
if [[ -n "$explicit_ref" ]]; then
  lkg_readback_matches "$installed_config_ref" || die 'drained baseline LKG readback rejected'
  cp "$lkg_dir/metadata.json" "$temp_dir/recovery-lkg.json" || die 'cannot retain verified recovery baseline'
fi
restored_config_ref=$(python3 - "$lkg_dir/metadata.json" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
ref = value.get("config_ref")
if not isinstance(ref, str) or not ref:
    raise SystemExit(1)
print(ref)
PY
) || die 'LKG metadata incomplete'

# Create a pinned local checkout for the installer.
# Keep the durable repository identity while the installer reads the fetched checkout.
pinned_dir=$temp_dir/pinned-config
cp -a "$fetch_dir" "$pinned_dir"
git -C "$pinned_dir" checkout -q "$desired_commit"

# Preserve an existing obligation if the new attempt is rejected before it starts.
prior_pending_health=none
if installed_verification_pending; then
  prior_pending_health=$installed_config_ref
fi
note "RECONCILING controller=${installed_controller} config_ref=${desired_commit}"
save_reconcile_state 'reconciling' "$desired_commit" "$installed_config_ref" 'unknown' "reconciling to ${desired_commit}" false '' '' false '' "$desired_commit"
incumbent_commit=$installed_config_ref
incumbent_controller=$installed_controller
incumbent_repo=$installed_config_repo
upgrade_status=0
if CI_FLEET_TRANSACTION_RESULT_FD=7 CI_FLEET_INSTALLER_LOCK_FD=9 "$installer" --upgrade \
  --config-repo "$pinned_dir" \
  --config-identity "$installed_config_repo" \
  --ref "$desired_commit" \
  --controller "$installed_controller" 2>"$temp_dir/upgrade_err"; then
  report_installer_cleanup "$temp_dir/upgrade_err"
  outcome=$(transaction_outcome)
  [[ -z "$explicit_ref" || "$outcome" == applied ]] || die 'explicit recovery apply outcome unverified'
  if ! load_installed_state || [[ "$installed_controller" != "$incumbent_controller" || "$installed_config_repo" != "$incumbent_repo" ]]; then
    die 'installed state identity readback rejected' "$desired_commit"
  fi
  if [[ "$installed_config_ref" != "$desired_commit" ]]; then
    if [[ -z "$explicit_ref" && "$outcome" == applied && "$installed_config_ref" == "$incumbent_commit" ]] \
      && python3 -c 'import json,sys; raise SystemExit(json.load(open(sys.argv[1])).get("managed_images") is not None)' "$temp_dir/fleet.json" 2>/dev/null; then
      save_reconcile_state 'pending' "$desired_commit" "$installed_config_ref" 'unknown' 'installer selected manager only'
      note "RECONCILE_STAGED controller=${installed_controller} desired=${desired_commit} applied=${installed_config_ref}"
      exit 0
    fi
    die 'installed configuration readback did not match the candidate' "$desired_commit" "$installed_config_ref"
  fi
  note "RECONCILED controller=${installed_controller} config_ref=${installed_config_ref}"

  # Run health check
  save_reconcile_state 'reconciling' "$desired_commit" "$desired_commit" 'unknown' "applied ${desired_commit}; checking health" false '' '' false '' "$desired_commit"
  if [[ -n "$explicit_ref" ]]; then
    [[ "$installed_config_ref" == "$desired_commit" && "$installed_controller_state" == drained ]] || die 'explicit recovery installed state readback rejected'
    python3 "$script_dir/explicit_recovery.py" "$temp_dir/recovery-candidate.json" "$temp_dir/recovery-candidate.json" \
      "$state_file" "$config_review_root/opt/ci-fleet/current" "$temp_dir/nonexistent-lkg" || die 'explicit recovery runtime readback rejected'
  fi
  health_status=$(run_health_check "$temp_dir/health.json")
  health_desired_state=$(python3 - "$temp_dir/health.json" <<'PY' 2>/dev/null || echo unknown
import json, sys
desired_state = json.load(open(sys.argv[1], encoding="utf-8"))["desired_state"]
if desired_state not in {"active", "drained", "disabled"}:
    raise ValueError("unknown desired state")
print(desired_state)
PY
  )

  case "$installed_controller_state:$health_desired_state:$health_status" in
    active:active:healthy|active:active:warning|drained:drained:maintenance|drained:drained:warning|disabled:disabled:maintenance|disabled:disabled:warning) ;;
    *)
      save_reconcile_state 'failed' "$desired_commit" "$desired_commit" "$health_status" "reconciled to ${desired_commit}; final health rejected"
      if ! apply_lkg; then
        report_failed_restore 'final health rejected and last-known-good restore failed'
        exit 3
      fi
      save_reconcile_state 'reconciling' "$desired_commit" "$restored_config_ref" 'unknown' 'restored last-known-good; checking rollback health' false '' '' true \
        || die 'rollback verification state persistence unverified' "$desired_commit" "$restored_config_ref" 'unknown'
      rollback_health_status=$(run_health_check "$temp_dir/health.json")
      verify_explicit_rollback_health "$rollback_health_status" \
        || die 'drained rollback health unverified' "$desired_commit" "$restored_config_ref" "$rollback_health_status"
      finalize_rollback_state "$rollback_health_status" "final health ${health_status} for ${health_desired_state} rejected for applied state ${installed_controller_state}; rolled back to ${restored_config_ref}" "$restored_config_ref" || exit 2
      note "ROLLBACK_OK controller=${installed_controller} restored=${restored_config_ref}"
      exit 3
      ;;
  esac

  if ! { save_lkg "$desired_commit" true && lkg_readback_matches "$desired_commit"; }; then
    save_reconcile_state 'failed' "$desired_commit" "$desired_commit" "$health_status" 'candidate LKG persistence failed'
    if [[ -n "$explicit_ref" ]]; then
      # Candidate promotion may already have replaced the live record before a
      # readback failure. Restore the retained, verified record atomically before
      # the installer consults it for approval AND image-free checkpoint lookup.
      python3 - "$temp_dir/recovery-lkg.json" "$lkg_dir/metadata.json" <<'PY' || die 'baseline metadata restoration failed'
import os, sys, tempfile
source, target = sys.argv[1:]
original = open(source, "rb").read()
fd, temporary = tempfile.mkstemp(prefix=".lkg-restore.", dir=os.path.dirname(target))
try:
    with os.fdopen(fd, "wb") as handle:
        handle.write(original)
        handle.flush()
        os.fsync(handle.fileno())
    os.chmod(temporary, 0o600)
    os.replace(temporary, target)
    if open(target, "rb").read() != original:
        raise OSError("baseline restoration readback mismatch")
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
PY
      lkg_readback_matches "$restored_config_ref" || die 'baseline metadata restoration readback rejected'
      if ! apply_lkg; then
        report_failed_restore 'LKG persistence failed and drained baseline restore failed'
        exit 3
      fi
      save_reconcile_state 'reconciling' "$desired_commit" "$restored_config_ref" 'unknown' 'restored last-known-good after LKG persistence failure; checking rollback health' false '' '' true \
        || die 'rollback verification state persistence unverified' "$desired_commit" "$restored_config_ref" 'unknown'
      rollback_health_status=$(run_health_check "$temp_dir/health.json")
      verify_explicit_rollback_health "$rollback_health_status" \
        || die 'drained rollback health unverified' "$desired_commit" "$restored_config_ref" "$rollback_health_status"
      [[ "$rollback_health_status" == maintenance || "$rollback_health_status" == warning ]] || die 'LKG persistence failed; rollback health unverified'
      finalize_rollback_state "$rollback_health_status" 'LKG persistence failed; restored drained baseline' "$restored_config_ref" || exit 2
    fi
    exit 3
  fi
  save_reconcile_state 'converged' "$desired_commit" "$desired_commit" "$health_status" "reconciled to ${desired_commit}" true '' '' false "$outcome"
  note "RECONCILE_OK controller=${installed_controller} desired=${desired_commit} applied=${desired_commit} health=${health_status}"
  exit 0
else
  upgrade_status=$?
  upg_err=$(<"$temp_dir/upgrade_err")
  note "RECONCILE_FAILED error=${upg_err:-unknown}"
  outcome=$(transaction_outcome)
  if [[ "$upgrade_status" == 2 && "$outcome" == rejected ]]; then
    rejection_reason=$(transaction_outcome reason)
    save_reconcile_state 'failed' "$desired_commit" "$installed_config_ref" 'unknown' "reconcile rejected before transaction: ${rejection_reason}" false pre_transaction "$rejection_reason" false '' "$prior_pending_health"
    note "REJECTED phase=pre_transaction reason=${rejection_reason}"
    exit 3
  fi
  [[ "$outcome" != rejected ]] || outcome=unknown
  if [[ "$outcome" == applied ]]; then
    save_reconcile_state 'failed' "$desired_commit" "$desired_commit" 'unknown' "reconcile failed after apply: ${upg_err:-unknown}" false '' '' false applied "$desired_commit"
    exit 3
  fi
  if [[ "$upgrade_status" == 20 && "$outcome" == rollback_verified ]]; then
    health_status=$(run_health_check "$temp_dir/health.json")
    verify_explicit_rollback_health "$health_status" || die 'installer drained rollback readback unverified'
    finalize_rollback_state "$health_status" "reconcile failed; installer verified rollback to ${installed_config_ref}" "$installed_config_ref" || exit 2
    note "ROLLBACK_OK controller=${installed_controller} restored=${installed_config_ref}"
    exit 3
  fi
  save_reconcile_state 'failed' "$desired_commit" "$installed_config_ref" 'unknown' "reconcile failed; installer rollback ${outcome}" false '' '' false "$outcome"
  note "ROLLBACK_UNVERIFIED outcome=${outcome}"
  exit 3
fi
