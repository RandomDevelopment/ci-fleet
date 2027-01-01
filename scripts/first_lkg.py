"""Record one externally authorized, drained installation before enrollment."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata

from desired_state import parse_env_lines, rendered_env_names
from managed_image_identity import (Docker, SHA, installation_metadata, json_value, protected_directory,
                                    protected_read, read_bindings, require, validate_role)

ROOT = Path("/")
SCRIPTS = Path(__file__).resolve().parent
ETC = ROOT / "etc/ci-fleet"
DATA = ROOT / "var/lib/ci-fleet"
STATE = DATA / "install-state.json"
ENV = ETC / "ci-fleet.env"
SOURCE = DATA / "first-lkg-source"
LKG = DATA / "last-known-good/metadata.json"
STATUS = DATA / "reconcile/state.json"
AUTHORITY = ETC / "first-lkg-authority"
GATES = ("config-review-policy.json", "config-review-required", "config-review-baselines.json")
LOCKS = {9: "ci-fleet-installer.lock", 6: "ci-fleet-role-admission.lock"}
MISSING = {"missing reconciliation record": "verified absent"}


def encode(value):
    return (json.dumps(value, sort_keys=True, allow_nan=False) + "\n").encode()


def absent(path):
    try:
        path.lstat()
    except FileNotFoundError:
        return True
    return False


def lock(name, number):
    with protected_directory(ROOT / "run") as directory:
        fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=directory)
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_nlink == 1
                and not info.st_mode & 0o022, "unsafe lock")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if fd != number:
        os.dup2(fd, number, inheritable=False)
        os.close(fd)


def check_exclusion():
    require(all(absent(ETC / name) for name in GATES), "enrollment in progress")
    for fd, name in LOCKS.items():
        info = (ROOT / "run" / name).lstat()
        locks = Path(f"/proc/self/fdinfo/{fd}").read_text()
        require(info.st_nlink == 1 and os.path.samestat(info, os.fstat(fd))
                and re.search(r"^lock:\s+\d+: FLOCK\s+ADVISORY\s+WRITE ", locks, re.M), "lost lock")


def private_directory(path, create=False):
    if absent(path):
        if not create:
            return
        with protected_directory(path.parent) as parent:
            os.mkdir(path.name, 0o700, dir_fd=parent)
            os.fsync(parent)
    with protected_directory(path) as directory:
        require(stat.S_IMODE(os.fstat(directory).st_mode) == 0o700, "unsafe private directory")


def publish(path, record, previous=None):
    private_directory(path.parent, create=True)
    raw = encode(record)
    with protected_directory(path.parent) as directory:
        fd, tmp = tempfile.mkstemp(dir=path.parent)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(raw)
                handle.flush()
                os.fsync(fd)
                original = os.fstat(fd)
            if previous is None:
                # A hard link publishes the complete file only if the name is free.
                os.link(tmp, path.name, dst_dir_fd=directory)
            else:
                require(path == STATUS and protected_read(path, single_private=True) == previous,
                        "conflicting terminal evidence")
                os.replace(tmp, path.name, dst_dir_fd=directory)
        finally:
            Path(tmp).unlink(missing_ok=True)
        published = os.stat(path.name, dir_fd=directory, follow_symlinks=False)
        require(os.path.samestat(original, published), "publication replaced")
        os.fsync(directory)
    # Byte equality also rejects duplicate keys, extra fields and bool/int aliases.
    require(protected_read(path, single_private=True, published=published) == raw, "publication readback failed")
    return published


def authorize(phase, request):
    protected_read(AUTHORITY)
    result = subprocess.run([AUTHORITY, phase], input=encode(request), stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, check=True, timeout=120)
    reply = json_value(result.stdout, 16384)
    if phase == "consume":
        installation = reply["installation"]
        require(reply["enrollment"] == "never-enrolled" and type(reply["generation"]) is int
                and reply["generation"] > 0 and isinstance(installation, str) and installation
                and installation == installation.strip()
                and not any(unicodedata.category(c) in {"Cc", "Cf", "Cs"} for c in installation)
                and type(reply["expires_at"]) is int
                and reply["expires_at"] >= time.time(), "invalid enrollment decision")
        request = dict(request, **{k: reply[k] for k in ("installation", "generation", "enrollment", "expires_at")})
    require(encode(reply) == encode(request), "external decision differs")
    return reply


def prior_status(identity):
    private_directory(STATUS.parent)
    if absent(STATUS):
        return None
    raw = protected_read(STATUS, single_private=True)
    prior = json_value(raw)
    require(prior["status"] == "converged" and prior["controller"] == identity["controller"]
            and prior["desired_commit"] == prior["applied_commit"] == identity["config_ref"]
            and prior["health"] in ("maintenance", "warning", "healthy")
            and prior.get("transaction_outcome", "applied") == "applied"
            and prior.get("transaction_phase", "") == prior.get("failure_reason", "") == ""
            and {"pending_health_commit", "operation", "lkg_sha256"}.isdisjoint(prior)
            and type(prior["last_success_at"]) is int
            and 0 <= prior["last_success_at"] <= time.time(), "unverified prior reconciliation")
    return raw


def health(values, prior):
    with tempfile.TemporaryDirectory(dir=ROOT / "run") as directory:
        report = Path(directory) / "health.json"
        started = int(time.time())
        probe = subprocess.run([sys.executable, SCRIPTS / "health.py", "local", "--output", report],
                               env=dict(os.environ, **values, CI_FLEET_FIRST_LKG="1", CI_FLEET_HEALTH_SUPPRESS_DELIVERY="1"),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        result = json_value(protected_read(report))
    missing = prior is None
    status, code = ("warning", 1) if missing else ("maintenance", 0)
    require(type(result["schema_version"]) is int and result["schema_version"] == 1
            and result["controller"] == values["CI_FLEET_INSTANCE"] and result["desired_state"] == "drained"
            and "status_reporting" not in result and result["status"] == status and type(result["exit_code"]) is int
            and result["exit_code"] == probe.returncode == code and type(result["timestamp"]) is int
            and started <= result["timestamp"] <= time.time(), "health identity or exit mismatch")
    checks = {}
    for check in result["checks"]:
        name = check["id"]
        # The collector reuses capacity and updates for the corresponding services.
        require(name not in ("capacity_service", "updates_service"), "invalid service check")
        if name in ("capacity", "updates") and "state" in check:
            name += "_service"
        expected = "warning" if missing and name == "reconciliation" else "ok"
        require(name not in checks and check["status"] == expected, "duplicate or undisposed health check")
        checks[name] = check
    required = {"disk_root", "disk_docker", "inode_root", "inode_docker", "memory", "load", "swap", "oom",
                "docker", "controller_status", "restarts", "managed_unhealthy", "managed_inactive",
                "stale_container", "stale_image", "stale_volume", "stale_network", "stale_build_cache",
                "updates", "reboot", "clock", "backup", "capacity", "controller", "reconciliation"}
    if "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT" in values:
        required.update(("docker_network_headroom", "docker_network_legacy"))
        if values.get("CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR"):
            required.add("docker_default_bridge")
    services = {"health", "cleanup", "drift", "capacity_service", "reconcile", "timer_health", "timer_cleanup",
                "timer_drift", "timer_capacity", "timer_reconcile", "updates_service", "timer_updates"}
    require(required | services == checks.keys() and all(checks[k]["state"] == "ok" for k in services),
            "incomplete health or failed service")
    used = [checks[k]["used_percent"] for k in ("disk_root", "disk_docker", "inode_root", "inode_docker", "swap")]
    available = checks["memory"]["available_percent"]
    restarts = checks["restarts"]["count"]
    load = checks["load"]["load_per_cpu"]
    require(all(type(n) is int and 0 <= n < 100 for n in used)
            and checks["disk_docker"]["used_percent"] < 80
            and type(available) is int and 0 < available <= 100
            and type(restarts) is int and restarts >= 0 and type(load) in (int, float) and load >= 0
            and checks["backup"]["state"] in ("ok", "not_configured"), "invalid health measurements")
    counts = [checks[k]["count"] for k in checks if k.startswith("stale_") or k == "managed_inactive"]
    managed = checks["managed_unhealthy"]
    require(all(type(n) is int and n == 0 for n in [*counts, managed["unhealthy"], managed["restarting"]]),
            "unexpected managed or stale resources")
    reconciliation, controller, capacity = checks["reconciliation"], checks["controller"], checks["capacity"]
    require(reconciliation["state"] == ("missing" if missing else "converged")
            and reconciliation["reported_health"] == ("" if missing else json_value(prior)["health"])
            and reconciliation["desired_commit"] == reconciliation["applied_commit"] == (
                "" if missing else values["CI_FLEET_CONFIG_REF"])
            and controller["state"] in ("missing", "exited", "created") and controller["desired_state"] == "drained"
            and encode(capacity["configured"]) == encode(capacity["effective"]) == encode({"min": 0, "max": 0}),
            "health evidence differs")
    identity = controller.get("container_id", "")
    if controller["state"] == "missing":
        require(identity == "", "unexpected controller ID")
        return status, "missing"
    require(re.fullmatch("[0-9a-f]{64}", identity), "invalid controller ID")
    return status, controller["state"] + " " + identity


def record(operation):
    require(os.geteuid() == 0 and re.fullmatch(r"[A-Za-z0-9._-]{1,128}", operation)
            and not any(k.startswith("CI_FLEET_") for k in os.environ), "invalid invocation")
    os.umask(0o077)
    os.environ.clear()
    os.environ.update(PATH="/usr/bin:/bin", HOME="/root", PYTHONDONTWRITEBYTECODE="1",
                      GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null", GIT_NO_REPLACE_OBJECTS="1",
                      GIT_ALLOW_PROTOCOL="file", DOCKER_HOST="unix:///var/run/docker.sock")
    for fd, name in LOCKS.items():
        lock(name, fd)
    raw = protected_read(STATE, single_private=True)
    env = protected_read(ENV, single_private=True)
    state = installation_metadata(raw)
    values = parse_env_lines(env.decode().splitlines(), "installed environment", allow_unknown=True)
    identity = {k: state[k] for k in ("config_repository", "config_ref", "controller")}
    repo, ref, controller = identity.values()
    engine = state["engine_ref"]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*", repo)
            and SHA.fullmatch(ref) and SHA.fullmatch(engine) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", controller)
            and state["controller_state"] == "drained" and state["architecture"] == "amd64"
            and type(state["configured_max_runners"]) is int and state["configured_max_runners"] == 1
            and type(state["effective_max_runners"]) is int and state["effective_max_runners"] == 0
            and {"configuration_approval_required", "config_tree", "configuration_recovery_required"}.isdisjoint(state),
            "not a drained pre-enrollment installation")
    expected = dict(CONFIG_REPOSITORY=repo, CONFIG_REF=ref, INSTANCE=controller, CONTROLLER_STATE="drained",
                    ENGINE_REF=engine, CONFIGURED_MAX_RUNNERS="1", MIN_RUNNERS="0", MAX_RUNNERS="0")
    require(values.keys() <= rendered_env_names(values) and "CI_FLEET_ENDPOINT_UI_ENABLED" not in values
            and all(values["CI_FLEET_" + key] == value for key, value in expected.items()), "render differs")
    private_directory(LKG.parent)
    prior = prior_status(identity)
    check_exclusion()
    require(absent(LKG), "existing LKG")
    with protected_directory(SOURCE / ".git"):
        tree = subprocess.check_output(["git", "-C", SOURCE, "rev-parse", ref + "^{tree}"], text=True).strip()
    require(SHA.fullmatch(tree), "invalid source tree")
    decision = authorize("consume", dict(
        identity, operation=operation, config_tree=tree, state_sha256=hashlib.sha256(raw).hexdigest(),
        env_sha256=hashlib.sha256(env).hexdigest(), dispositions=MISSING if prior is None else {}))
    check_exclusion()
    check = subprocess.run([SCRIPTS / "install-worker-controller.sh", "--check", "--config-repo", SOURCE,
                            "--config-identity", repo, "--ref", ref, "--controller", controller],
                           pass_fds=(9, 6), env=dict(os.environ, CI_FLEET_INSTALLER_LOCK_FD="9",
                           CI_FLEET_ROLE_ADMISSION_LOCK_FD="6", CI_FLEET_FIRST_LKG="1"), check=True, capture_output=True, text=True)
    expected_line = f"CHECK_OK controller={controller} config_ref={ref} engine_ref={engine} state=drained"
    require([line for line in check.stdout.splitlines() if line.startswith("CHECK_")] == [expected_line]
            and not re.search(r"^\s*DRIFT\b", check.stdout + "\n" + check.stderr, re.M),
            "drift check identity differs")
    daemon = Docker().identity()
    require(daemon == state["managed_image_bindings"]["daemon"], "installed daemon differs")
    # An index ID does not identify the platform manifest used by a container.
    # Give both inventories the selected descriptor from the protected proof.
    _, manifest = validate_role(state["managed_image_bindings"]["roles"]["controller"], engine, state["architecture"])
    status, observed = health(dict(values, CI_FLEET_DOCKER_ROOT=daemon["root"],
                                   CI_FLEET_FIRST_LKG_MANIFEST=json.dumps(manifest)), prior)
    require([line for line in check.stdout.splitlines() if line.startswith("FIRST_LKG_INVENTORY")]
            == ["FIRST_LKG_INVENTORY " + observed], "installer disagrees with health")
    inventory = subprocess.check_output(["docker", "ps", "--all", "--no-trunc", "--format", "{{.Names}} {{.State}} {{.ID}}"], text=True)
    require(inventory.strip() == ("" if observed == "missing" else "ci-fleet-controller-1 " + observed),
            "inventory disagrees with health")
    binding = read_bindings(STATE, values)
    require(binding["daemon"] == daemon, "daemon changed during health")
    roles = binding["roles"]
    require(len({role["runtime_image_id"] for role in roles.values()}) == 2 and all(
        values["CI_FLEET_" + name.upper() + "_RUNTIME_IMAGE_ID"] == role["runtime_image_id"]
        for name, role in roles.items()), "invalid runtime pair")
    authorize("confirm", dict(decision, health=status, drift="CHECK_OK"))

    def check_decision():
        check_exclusion()
        require(raw == protected_read(STATE, single_private=True) and env == protected_read(ENV, single_private=True)
                and time.time() <= decision["expires_at"], "decision expired or installation changed")

    check_decision()
    require(prior == prior_status(identity), "prior reconciliation changed")
    saved = int(time.time())
    require(saved >= 0, "invalid creation time")
    record = dict(identity, saved_at=saved)
    digest = hashlib.sha256(encode(record)).hexdigest()
    published = publish(LKG, record)
    terminal = dict(status="converged", desired_commit=ref, applied_commit=ref, controller=controller,
                    health=status, checked_at=saved, last_success_at=saved, message="first LKG recorded",
                    transaction_phase="", failure_reason="", operation=operation, lkg_sha256=digest)
    outcome = publish(STATUS, terminal, prior)
    try:
        authorize("complete", dict(decision, terminal="completed", saved_at=saved, lkg_sha256=digest, health=status))
        require(protected_read(LKG, single_private=True, published=published) == encode(record)
                and protected_read(STATUS, single_private=True, published=outcome) == encode(terminal),
                "terminal readback changed")
        check_decision()
    except Exception:
        if protected_read(STATUS, single_private=True, published=outcome) == encode(terminal):
            publish(STATUS, dict(terminal, status="failed", last_success_at=None, message="first LKG unverified"),
                    encode(terminal))
        raise
    print("FIRST_LKG_OK", operation, digest)


if __name__ == "__main__":
    try:
        if len(sys.argv) != 2:
            raise ValueError
        record(sys.argv[1])
    except (ValueError, OSError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
        sys.exit("STOP: first LKG unverified. Inspect protected state and decision history before any further action.")
