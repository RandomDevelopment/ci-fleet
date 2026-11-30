#!/usr/bin/env python3
"""Publish deployer observations without invoking the deployment runtime."""

from contextlib import contextmanager
from datetime import datetime, timezone
import grp
import hashlib
from itertools import islice
import os
from pathlib import Path
import pwd
import re
import stat
import subprocess
import sys
import time

import endpoint_snapshot_store as store


BASE = Path("/var/lib/ci-fleet-deployer-observer")
GROUP = "ci-fleet-deployer-observer"
ROOT_GID = 0
ENVIRONMENT = re.compile(r"[a-z][a-z0-9-]{0,31}")
TARGET = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
REVISION = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
IMAGE = re.compile(r"[a-z0-9][a-z0-9.-]*(?::[0-9]{1,5})?/[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}")
BEARER = re.compile(rb"[A-Za-z0-9_-]{43}")
EVIDENCE_ID = re.compile(r"[A-Za-z0-9._:@/-]{1,128}")
APPROVAL_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}")
REQUEST_KEYS = set("SCHEMA_VERSION ENVIRONMENT TARGET_ID SOURCE_COMMIT ARTIFACT_IMAGE APPROVAL_IDENTITY "
                   "POLICY_IDENTITY APPROVAL_ID APPROVED_AT".split())
CHECKPOINT_KEYS = set("SCHEMA_VERSION ENVIRONMENT TARGET_ID CHECKPOINT_ID RECORDED_AT".split())
CAPABILITY_KEYS = set("SCHEMA_VERSION ENVIRONMENT TARGET_ID ENVIRONMENT_PROTECTION EXACT_HEAD CAPABILITY_ID CHECKED_AT".split())
POLICY_REQUIRED = set("SCHEMA_VERSION CORE_REF ENVIRONMENT TARGET_ID DEPLOYER_IDENTITY DOCKER_SOCKET ADAPTER_PATH "
                      "ADAPTER_SHA256 CREDENTIAL_PROVIDER CREDENTIAL_REF CREDENTIAL_SCOPE APPROVAL_PROVIDER "
                      "APPROVAL_EVIDENCE_PATH CHECKPOINT_EVIDENCE_PATH SOURCE_COMMIT ARTIFACT_IMAGE NETWORK_HOST "
                      "MIN_DISK_GIB REQUIRE_COMPOSE".split())
POLICY_OPTIONAL = set("APPROVAL_CAPABILITY_EVIDENCE_PATH PRODUCTION_AUTHORIZATION_EVIDENCE_PATH "
                      "ROLLBACK_EXCLUSIVE_SERVICES ROLLBACK_STOP_TIMEOUT_SECONDS ROLLBACK_STOP_SIGNAL".split())
CORE_SCRIPTS = ("scripts/install-deployer.sh", "scripts/deployer-runtime.sh", "scripts/deployer_adapter.py")
CORE_UNITS = ("ci-fleet-deployer-cleanup.service", "ci-fleet-deployer-cleanup.timer",
              "ci-fleet-deployer-drain.service", "ci-fleet-deployer-health.service",
              "ci-fleet-deployer-health.timer", "ci-fleet-deployer.service")
PAIR_FIELDS = {
    "core_ref": "CORE_REF", "environment": "ENVIRONMENT", "target": "TARGET_ID",
    "deployer_identity": "DEPLOYER_IDENTITY", "source_commit": "SOURCE_COMMIT", "artifact": "ARTIFACT_IMAGE",
}
GUARDS = {
    "active_operation": "var/lib/ci-fleet-deployer/active-operation",
    "installer_adapter": "var/lock/ci-fleet-deployer/adapter-unit",
    "runtime_adapter": "var/lib/ci-fleet-deployer/.adapter-recovery/pending-unit",
    "approval_consumption": "var/log/ci-fleet-deployer/pending-consumption.json",
}
TRANSACTION_GUARDS = {"transaction_adapter": "adapter-unit", "rollback_health": "rollback-health-unit"}
SERVICES = {"deployment": "ci-fleet-deployer.service", "health": "ci-fleet-deployer-health.service",
            "cleanup": "ci-fleet-deployer-cleanup.service"}
UNIT_STATES = {"active", "inactive", "failed", "activating", "deactivating", "unknown"}
EVIDENCE_STATES = {"missing", "invalid", "unknown", "mismatch", "matches", "recorded", "retained", "unconfirmed"}
TRANSACTION_PHASES = {"none_recorded", "preparing", "convergence_pending", "rollback_pending",
                      "rollback_stop_recorded", "rollback_commit_pending", "rollback_commit_recorded", "unknown"}
GUARD_STATES = {"present", "absent", "unknown"}
BLOCKERS = set(GUARDS) | TRANSACTION_GUARDS.keys() | {"operation_lock_busy", "operation_lock_unavailable",
                         "operation_evidence_changed", "guard_evidence_unknown",
                         "transaction_pending", "transaction_unknown", "runtime_identity_unknown",
                         "deployed_evidence_unknown", "last_known_good_unverified", "approval_evidence_unverified",
                         "checkpoint_evidence_unverified", "rollback_readiness_unverified", "production_restricted"}


def require(condition):
    if not condition:
        raise ValueError("invalid_deployer_evidence")


def matches(pattern, value):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def timestamp(value):
    return type(value) is int and 0 < value <= 253402300799


def utc(value, now):
    require(matches(re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"), value))
    seconds = int(datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())
    require(timestamp(seconds) and seconds <= now)
    return seconds


def check_access(directory):
    policy = store.read_bytes(directory / "gateway.json", gid=ROOT_GID, max_bytes=4096, directory_mode=0o700)
    require(store.decode_json(policy) == {
        "operator_access": "authenticated-authorized-https",
        "upstream": "loopback-backend-bearer",
        "client_authentication_headers": "stripped",
    })
    require(BEARER.fullmatch(store.read_bytes(directory / "backend-bearer", gid=ROOT_GID,
                                              max_bytes=43, directory_mode=0o700)))


@contextmanager
def directory(path, mode, *, sticky_directory=None):
    fd = store._open_directory(path, sticky_directory=sticky_directory)
    try:
        metadata = os.fstat(fd)
        require(metadata.st_uid == store.OWNER_UID and stat.S_IMODE(metadata.st_mode) == mode)
        store._no_acl(fd, "unsafe_path")
        yield fd
    finally:
        os.close(fd)


def lock_path(root):
    path = root / "var/lock"
    # Debian and Ubuntu normally make /var/lock a symlink to /run/lock.
    if path.is_symlink():
        require(path.lstat().st_uid == store.OWNER_UID and os.readlink(path) in {"../run/lock", "/run/lock"})
        path = root / "run/lock"
    return path / "ci-fleet-deployer"


def protected(path, max_bytes=16384):
    return store.read_bytes(path, gid=ROOT_GID, max_bytes=max_bytes, directory_mode=0o700)


def status_for_error(error):
    return "missing" if isinstance(error, store.StoreError) and error.code == "not_found" else "invalid"


def config(path, keys=None):
    value = {}
    for line in protected(path).decode("utf-8").split("\n"):
        if not line or line.startswith("#"):
            continue
        key, equal, item = line.partition("=")
        require(equal and re.fullmatch(r"[A-Z][A-Z0-9_]*", key) and item and
                "\r" not in item and "\0" not in item and key not in value)
        value[key] = item
    require(value.get("SCHEMA_VERSION") == "1" and (keys is None or value.keys() == keys))
    return value


def identity(value):
    source, image = value.get("SOURCE_COMMIT"), value.get("ARTIFACT_IMAGE")
    require(matches(REVISION, source) and matches(IMAGE, image))
    return {"source_commit": source, "artifact_digest": image.rsplit("@", 1)[1]}


def scope(value):
    environment, target = value.get("ENVIRONMENT"), value.get("TARGET_ID")
    require(matches(ENVIRONMENT, environment) and matches(TARGET, target))
    return environment, target


def state_pair(state_path, policy_path, now):
    state = store.decode_json(protected(state_path))
    policy = config(policy_path)
    scope(policy)
    identity(policy)
    require(matches(REVISION, policy.get("CORE_REF")) and matches(TARGET, policy.get("DEPLOYER_IDENTITY")))
    require(all(state.get(key) == policy.get(field) for key, field in PAIR_FIELDS.items()))
    return state, policy, utc(state.get("installed_at"), now)


def local_reference(value, directory_name):
    base = Path("/etc/ci-fleet-deployer") / directory_name
    require(isinstance(value, str))
    path = Path(value)
    require(path.is_absolute() and path != base and path.is_relative_to(base) and
            ".." not in path.parts and value == str(path))
    return path


def retained_policy(policy):
    require(POLICY_REQUIRED <= policy.keys() <= POLICY_REQUIRED | POLICY_OPTIONAL)
    require(matches(re.compile(r"[0-9a-f]{64}"), policy["ADAPTER_SHA256"]) and
            policy["CREDENTIAL_SCOPE"] == policy["ENVIRONMENT"])
    local_reference(policy["ADAPTER_PATH"], "adapters")
    local_reference(policy["APPROVAL_EVIDENCE_PATH"], "evidence")
    local_reference(policy["CHECKPOINT_EVIDENCE_PATH"], "evidence")
    require(policy["APPROVAL_PROVIDER"] in {"manual-exact-head", "external-exact-head", "github-environment"})
    if policy["APPROVAL_PROVIDER"] == "github-environment":
        local_reference(policy.get("APPROVAL_CAPABILITY_EVIDENCE_PATH"), "evidence")
    provider = policy["CREDENTIAL_PROVIDER"]
    if provider == "file":
        local_reference(policy["CREDENTIAL_REF"], "credentials")
    else:
        require(provider == "external" and re.fullmatch(r"external:[a-z0-9][a-z0-9-]{0,31}:[A-Za-z0-9._/-]{1,128}",
                                                        policy["CREDENTIAL_REF"]))


def verify_release(release):
    # The core installer hashes its fixed scripts followed by the sorted unit paths.
    aggregate = hashlib.sha256()
    with directory(release, 0o755), directory(release / "deploy", 0o755):
        with directory(release / "deploy/deployer", 0o755) as fd, os.scandir(fd) as entries:
            require(sorted(entry.name for entry in islice(entries, len(CORE_UNITS) + 1)) == list(CORE_UNITS))
        for name in (*CORE_SCRIPTS, *(f"deploy/deployer/{unit}" for unit in CORE_UNITS)):
            content = store.read_bytes(release / name, gid=ROOT_GID, directory_mode=0o755,
                                       modes=(0o755 if name.startswith("scripts/") else 0o644,),
                                       max_bytes=256 * 1024)
            require(content)
            aggregate.update(f"{hashlib.sha256(content).hexdigest()}  {name}\n".encode("ascii"))
        expected = store.read_bytes(release / ".ci-fleet-tree-sha256", gid=ROOT_GID, directory_mode=0o755,
                                    modes=(0o644,), max_bytes=65)
        require(expected == (aggregate.hexdigest() + "\n").encode("ascii"))


def evidence(state, identity_value=None, recorded_at=None):
    return {"status": state, "identity": identity_value, "recorded_at": recorded_at}


def evidence_path(root, reference):
    base = Path("/etc/ci-fleet-deployer/evidence")
    # Host references are canonical absolute paths. Tests map them into their fixture root.
    path = local_reference(reference, "evidence")
    with directory(root / base.relative_to("/"), 0o700):
        return root / path.relative_to("/")


def approval_record(path, now):
    record = config(path, REQUEST_KEYS)
    scope(record)
    identity(record)
    require(all(matches(APPROVAL_ID, record[key]) for key in ("APPROVAL_IDENTITY", "POLICY_IDENTITY", "APPROVAL_ID")))
    return record, utc(record["APPROVED_AT"], now)


def approval(root, policy, now):
    try:
        record, at = approval_record(evidence_path(root, policy.get("APPROVAL_EVIDENCE_PATH")), now)
    except (OSError, ValueError) as error:
        return evidence(status_for_error(error)), None
    status = "matches" if all(record[key] == policy[key] for key in
                               ("ENVIRONMENT", "TARGET_ID", "SOURCE_COMMIT", "ARTIFACT_IMAGE")) else "mismatch"
    provider = policy.get("APPROVAL_PROVIDER")
    if status == "matches" and provider == "github-environment":
        try:
            capability = config(evidence_path(root, policy.get("APPROVAL_CAPABILITY_EVIDENCE_PATH")), CAPABILITY_KEYS)
            scope(capability)
            require(matches(REVISION, capability["EXACT_HEAD"]) and matches(EVIDENCE_ID, capability["CAPABILITY_ID"]))
            utc(capability["CHECKED_AT"], now)
            if (scope(capability) != scope(record) or capability["ENVIRONMENT_PROTECTION"] != "verified"
                    or capability["EXACT_HEAD"] != record["SOURCE_COMMIT"]):
                status = "mismatch"
        except (OSError, ValueError) as error:
            status = status_for_error(error)
    elif provider not in {"manual-exact-head", "external-exact-head", "github-environment"}:
        status = "invalid"
    return evidence(status, identity(record) if scope(record) == scope(policy) else None, at), record


def checkpoint(root, policy, now):
    try:
        record = config(evidence_path(root, policy.get("CHECKPOINT_EVIDENCE_PATH")), CHECKPOINT_KEYS)
        require(matches(EVIDENCE_ID, record["CHECKPOINT_ID"]))
        at = utc(record["RECORDED_AT"], now)
        return evidence("matches" if scope(record) == scope(policy) else "mismatch", recorded_at=at)
    except (OSError, ValueError) as error:
        return evidence(status_for_error(error))


def requested(state, policy, approved, now):
    try:
        record, at = approval_record(state / "request.conf", now)
        if scope(record) != scope(policy):
            return evidence("mismatch", recorded_at=at)
        if any(record[key] != policy[key] for key in ("SOURCE_COMMIT", "ARTIFACT_IMAGE")):
            return evidence("mismatch", identity(record), at)
        status = "unknown" if approved is None else "matches" if record == approved else "mismatch"
        return evidence(status, identity(record), at)
    except (OSError, ValueError) as error:
        return evidence(status_for_error(error))


def audit_tail(log):
    with directory(log, 0o700) as fd:
        audit = os.open("audit.log", store.READ_FLAGS, dir_fd=fd)
        try:
            metadata = os.fstat(audit)
            store._regular(metadata, modes=(0o600,), max_bytes=metadata.st_size, gid=ROOT_GID)
            store._no_acl(audit, "unsafe_file")
            offset = max(0, metadata.st_size - 65536)
            raw = os.pread(audit, metadata.st_size - offset, offset)
            require(len(raw) == metadata.st_size - offset and raw.endswith(b"\n"))
            data = raw.split(b"\n")
            return reversed(data[bool(offset):-1])
        finally:
            os.close(audit)


def deployment_receipt(log, state, policy, selected_at, now):
    try:
        environment, target = scope(policy)
        for line in audit_tail(log):
            fields = {}
            for part in line.decode("ascii").split():
                key, equal, value = part.partition("=")
                if equal:
                    require(key not in fields)
                    fields[key] = value
            found_environment, found_target = fields.get("environment"), fields.get("target")
            require(matches(ENVIRONMENT, found_environment) and matches(TARGET, found_target))
            if (found_environment, found_target) != (environment, target):
                continue
            action = fields.get("action")
            if action not in {None, "rollback"} or fields.get("result") not in {"success", "unhealthy"}:
                return "unconfirmed", None
            if (fields["result"] != "success" or fields.get("source") != policy["SOURCE_COMMIT"]
                    or fields.get("artifact") != identity(policy)["artifact_digest"]):
                return "mismatch", None
            if action == "rollback":
                require(fields.get("core") == policy["CORE_REF"] and fields.get("health") == "healthy")
            else:
                request, _ = approval_record(state / "last-request.conf", now)
                require(scope(request) == scope(policy) and request["ARTIFACT_IMAGE"] == policy["ARTIFACT_IMAGE"]
                        and request["SOURCE_COMMIT"] == policy["SOURCE_COMMIT"] and
                        all(fields.get(audit_key) == request[request_key] for audit_key, request_key in
                            (("approval", "APPROVAL_ID"), ("approver", "APPROVAL_IDENTITY"), ("policy", "POLICY_IDENTITY"))))
            at = utc(fields.get("time"), now)
            return ("recorded", at) if at >= selected_at else ("unconfirmed", None)
    except (OSError, ValueError):
        pass
    return "unconfirmed", None


def presence(path, consistent):
    try:
        metadata = path.lstat()
        # A malformed marker remains an outstanding concern.
        return "present" if metadata.st_uid == store.OWNER_UID else "unknown"
    except FileNotFoundError:
        return "absent" if consistent else "unknown"
    except OSError:
        return "unknown"


def transaction(state, journal_root, consistent):
    markers = {}
    try:
        candidates = []
        for parent in (state, journal_root):
            try:
                with directory(parent, 0o700) as fd, os.scandir(fd) as entries:
                    for count, item in enumerate(islice(entries, 129), start=1):
                        require(count <= 128)
                        if item.name.startswith((".transaction.", ".transaction-preparing.")):
                            candidates.append(parent / item.name)
                            require(len(candidates) == 1)
            except FileNotFoundError:
                require(parent == journal_root)
        if not candidates:
            return "none_recorded" if consistent else "unknown", {}
        candidate = candidates[0]
        with directory(candidate, 0o700):
            markers = {name: presence(candidate / filename, consistent) for name, filename in TRANSACTION_GUARDS.items()}
            if candidate.name.startswith(".transaction-preparing."):
                return "preparing", markers
            try:
                kind = protected(candidate / "kind", 16).decode("ascii").rstrip("\n")
            except store.StoreError as error:
                if error.code == "not_found" and candidate.parent == state:
                    return "unknown", markers
                raise
            require(kind in {"convergence", "rollback"})
            if kind == "convergence":
                return "convergence_pending", markers
            commit = candidate / "commit"
            if presence(commit, True) != "absent":
                with directory(commit, 0o700):
                    pass
            else:
                commit = candidate
            marker = commit / "application-rollback-committed"
            pending = presence(marker.with_suffix(".pending"), consistent)
            if pending == "present":
                return "rollback_commit_pending", markers
            if pending == "unknown":
                return "unknown", markers
            if presence(marker, consistent) == "present":
                if protected(marker, 10) == b"committed\n":
                    return "rollback_commit_recorded", markers
                return "unknown", markers
            if presence(candidate / "exclusive-stop.json", consistent) == "present":
                return "rollback_stop_recorded", markers
            if any(presence(path, consistent) == "unknown" for path in
                   (marker, marker.with_suffix(".pending"), candidate / "exclusive-stop.json")):
                return "unknown", markers
            return "rollback_pending", markers
    except (OSError, ValueError):
        return "unknown", markers


def observations(root, lock, status, now):
    state = root / "var/lib/ci-fleet-deployer"
    install = root / "opt/ci-fleet-deployer"
    log = root / "var/log/ci-fleet-deployer"
    consistent = status == "available"
    guards = {}
    for name, path in GUARDS.items():
        guards[name] = "unknown"
        marker = root / path
        sticky = None
        if name == "installer_adapter":
            if lock is None:
                continue
            marker, sticky = lock / "adapter-unit", lock.parent
        try:
            with directory(marker.parent, 0o700, sticky_directory=sticky):
                guards[name] = presence(marker, consistent)
        except FileNotFoundError:
            if name == "runtime_adapter":
                try:
                    with directory(state, 0o700):
                        guards[name] = presence(marker.parent, consistent)
                    if guards[name] == "present":
                        guards[name] = "unknown"
                except (OSError, ValueError):
                    pass
        except (OSError, ValueError):
            pass
    phase, transaction_guards = transaction(state, install / ".installer-transactions", consistent)
    guards.update({name: transaction_guards.get(name, "absent" if phase == "none_recorded" else "unknown")
                   for name in TRANSACTION_GUARDS})
    blockers = [name for name, result in guards.items() if result == "present"]
    if status != "available":
        blockers.append("operation_evidence_changed" if status == "changed" else "operation_lock_" + status)
    if "unknown" in guards.values():
        blockers.append("guard_evidence_unknown")
    if phase != "none_recorded":
        blockers.append("transaction_unknown" if phase == "unknown" else "transaction_pending")
    snapshot = {
        "schema_version": 1, "role": "deployer", "published_at": now, "environment": None, "target": None,
        "runtime_revision": None, "drain": "unknown", "guards": guards, "transaction_phase": phase,
        "blockers": blockers, "approval": evidence("unknown"), "request": evidence("unknown"),
        "checkpoint": evidence("unknown"), "deployed": evidence("unknown"), "last_known_good": evidence("unknown"),
        "rollback_baseline": None,
    }
    if not consistent:
        return snapshot
    try:
        with directory(state, 0o700):
            try:
                if protected(state / "drained", 1) == b"":
                    snapshot["drain"] = "drained"
            except store.StoreError as error:
                if error.code == "not_found":
                    snapshot["drain"] = "not_drained"
        installed, policy, _ = state_pair(state / "install-state.json", state / "active-policy.conf", now)
        snapshot["environment"], snapshot["target"] = scope(policy)
    except (OSError, ValueError):
        blockers.append("runtime_identity_unknown")
        return snapshot
    try:
        revision = installed["core_ref"]
        require(store.read_selection(install / "current") == "releases/" + revision)
        verify_release(install / "releases" / revision)
        if phase == "none_recorded":
            snapshot["runtime_revision"] = revision
    except (OSError, ValueError):
        pass
    if snapshot["runtime_revision"] is None:
        blockers.append("runtime_identity_unknown")
    if snapshot["environment"] == "production":
        blockers.append("production_restricted")
    snapshot["approval"], approved = approval(root, policy, now)
    snapshot["checkpoint"] = checkpoint(root, policy, now)
    snapshot["request"] = requested(state, policy, approved if snapshot["approval"]["status"] == "matches" else None, now)
    for field in ("approval", "checkpoint"):
        if snapshot[field]["status"] != "matches":
            blockers.append(field + "_evidence_unverified")
    for field, basename in (("deployed", "state.json"), ("last_known_good", "last-known-good.json")):
        try:
            parent, paired = state, "last-known-good-policy.conf"
            if field == "deployed":
                deployed = state / "deployed"
                with directory(deployed, 0o700):
                    pointer = store.read_selection(deployed / "current")
                require(re.fullmatch(r"\.snapshot\.[A-Za-z0-9._-]{1,128}", pointer))
                parent, paired = deployed / pointer, "policy.conf"
            _, record, at = state_pair(parent / basename, parent / paired, now)
            if scope(record) != scope(policy) or record["DEPLOYER_IDENTITY"] != policy["DEPLOYER_IDENTITY"]:
                snapshot[field] = evidence("mismatch")
            elif field == "deployed":
                result, completed = deployment_receipt(log, state, record, at, now)
                if phase != "none_recorded" or any(value != "absent" for value in guards.values()):
                    result, completed = "unconfirmed", None
                snapshot["rollback_baseline"] = identity(record)
                snapshot[field] = evidence(result, identity(record) if result == "recorded" else None, completed)
            else:
                snapshot[field] = evidence("unconfirmed", identity(record), at)
                if phase == "none_recorded":
                    retained_policy(record)
                    verify_release(install / "releases" / record["CORE_REF"])
                    snapshot[field]["status"] = "retained"
        except (OSError, ValueError) as error:
            if snapshot[field]["identity"] is None:
                snapshot[field] = evidence(status_for_error(error))
    if snapshot["deployed"]["status"] != "recorded":
        blockers.append("deployed_evidence_unknown")
    if snapshot["last_known_good"]["status"] != "retained":
        blockers.append("last_known_good_unverified")
    else:
        blockers.append("rollback_readiness_unverified")
    return snapshot


def service_state(unit):
    try:
        result = subprocess.run(["/usr/bin/systemctl", "show", "--property=LoadState,ActiveState", unit],
                                capture_output=True, text=True, check=True, timeout=2)
        data = dict(line.split("=", 1) for line in result.stdout.splitlines())
        if data.get("LoadState") == "loaded" and data.get("ActiveState") in UNIT_STATES:
            return data["ActiveState"]
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return "unknown"


def lock_held(fd):
    metadata = os.fstat(fd)
    match = (os.major(metadata.st_dev), os.minor(metadata.st_dev), metadata.st_ino)
    # /proc/locks reports flock ownership without acquiring a competing lock.
    with open("/proc/locks", "rb") as locks:
        for index, line in enumerate(islice(locks, 8193), start=1):
            require(index <= 8192)
            fields = line.split()
            if len(fields) >= 6 and fields[1] == b"FLOCK":
                major, minor, inode = fields[5].split(b":")
                if (int(major, 16), int(minor, 16), int(inode)) == match:
                    return True
    return False


def publication_fence(root, lock):
    state = root / "var/lib/ci-fleet-deployer"
    install = root / "opt/ci-fleet-deployer"
    log = root / "var/log/ci-fleet-deployer"
    paths = (lock, lock / "adapter-unit", state, state / ".adapter-recovery", state / "active-operation",
             state / "active-policy.conf", state / "install-state.json", state / "request.conf",
             state / "last-request.conf", state / "drained", state / "last-known-good.json",
             state / "last-known-good-policy.conf", state / "deployed", install / "current",
             install / ".installer-transactions", log / "audit.log", log / "pending-consumption.json")
    versions = []
    for path in paths:
        try:
            item = path.lstat()
            versions.append((item.st_dev, item.st_ino, item.st_ctime_ns, item.st_mtime_ns, item.st_size))
        except FileNotFoundError:
            versions.append(None)
    return versions


def collect(root, now):
    lock = None
    try:
        lock = lock_path(root)
        with directory(lock, 0o700, sticky_directory=lock.parent) as fd:
            if lock_held(fd):
                return observations(root, lock, "busy", now)
            # The fence catches a completed write between reads without delaying deployer operations.
            before = publication_fence(root, lock)
            metadata = os.fstat(fd)
            if before[0] is None or before[0][:2] != (metadata.st_dev, metadata.st_ino):
                return observations(root, lock, "changed", now)
            first = observations(root, lock, "available", now)
            second = observations(root, lock, "available", now)
            if first == second and before == publication_fence(root, lock) and not lock_held(fd):
                return second
            return observations(root, lock, "changed", now)
    except (OSError, ValueError):
        return observations(root, lock, "unavailable", now)


def check_web_identity(runtime=Path("/run/systemd/dynamic-uid")):
    # Read the lease independently of NSS, including when nss-systemd is disabled.
    try:
        (runtime / "direct:ci-fleet-deployer-web").lstat()
    except FileNotFoundError:
        pass
    else:
        raise ValueError("observer_web_identity_in_use")
    for lookup in (pwd.getpwnam, grp.getgrnam):
        try:
            lookup("ci-fleet-deployer-web")
        except KeyError:
            continue
        raise ValueError("observer_web_identity_in_use")


def main():
    try:
        if sys.argv[1:] == ["check-web-identity"]:
            require(os.geteuid() == 0)
            check_web_identity()
            return 0
        if len(sys.argv) == 3 and sys.argv[1] in {"check-access", "check-socket-access"}:
            check_access(Path(sys.argv[2]))
            if sys.argv[1] == "check-socket-access":
                check_web_identity()
            return 0
        require(len(sys.argv) == 1 and os.geteuid() == 0)
        now = int(time.time())
        snapshot = collect(Path("/"), now)
        snapshot["services"] = {name: service_state(unit) for name, unit in SERVICES.items()}
        snapshot["services_observed_at"] = int(time.time())
        store.publish_endpoint(BASE, snapshot, grp.getgrnam(GROUP).gr_gid)
    except (OSError, ValueError, KeyError):
        print("deployer_observation_unavailable", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
