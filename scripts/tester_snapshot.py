#!/usr/bin/env python3
"""Publish allowlisted tester evidence without running a tester lifecycle command."""

from contextlib import contextmanager, ExitStack
from datetime import datetime, timezone
import fcntl
import grp
import os
from pathlib import Path
import re
import subprocess
import sys
import time

import endpoint_snapshot_store as store


BASE = Path("/var/lib/ci-fleet-tester-observer")
GROUP = "ci-fleet-tester-observer"
STATE = Path("/var/lib/ci-fleet-tester")
RELEASES = Path("/opt/ci-fleet-tester/releases")
LOCKS = Path("/run/lock/ci-fleet-tester")
ID = re.compile(r"[a-z0-9][a-z0-9-]{0,62}")
REVISION = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
BEARER = re.compile(rb"[A-Za-z0-9_-]{43}")
INVOCATION = re.compile(r"(?!0{32})[0-9a-f]{32}")
OPERATIONS = ("converge", "reset", "remove", "cleanup")
MAINTENANCE = ("health", "cleanup")
UNIT_STATES = {"active", "inactive", "failed", "activating", "deactivating", "unknown"}
RECOVERY_STATES = {"none_recorded", "activation_pending", "rollback_pending", "unknown"}
MAX_ENVIRONMENTS = 100
MAX_DIGESTS = 128


def require(condition):
    if not condition:
        raise ValueError("invalid_tester_evidence")


def matches(pattern, value):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def timestamp(value):
    return type(value) is int and 0 < value <= 253402300799


def unix(value):
    if matches(re.compile(r"[0-9]{1,12}"), value) and timestamp(int(value)):
        return int(value)
    raise ValueError("invalid_tester_timestamp")


def protected(path, limit=8192):
    return store.read_bytes(path, max_bytes=limit, directory_mode=0o700).decode("utf-8")


def check_access(directory):
    policy = store.read_bytes(directory / "gateway.json", gid=0, max_bytes=4096, directory_mode=0o700)
    require(store.decode_json(policy) == {
        "operator_access": "authenticated-authorized-https",
        "upstream": "loopback-backend-bearer",
        "client_authentication_headers": "stripped",
    })
    bearer = store.read_bytes(directory / "backend-bearer", gid=0, max_bytes=43, directory_mode=0o700)
    require(BEARER.fullmatch(bearer))


def current_revision(root):
    current = root / "opt/ci-fleet-tester/current"
    try:
        link = Path(store.read_selection(current))
        revision = link.name
        require(matches(REVISION, revision) and link == root / RELEASES.relative_to("/") / revision)
        marker = store.read_bytes(link / ".ci-fleet-source-revision", modes=(0o444,), max_bytes=41,
                                  directory_mode=0o555)
        require(marker == (revision + "\n").encode("ascii"))
        return revision
    except (OSError, ValueError):
        return None


def recovery(state):
    try:
        descriptor = store._open_directory(state)
        with ExitStack() as stack:
            stack.callback(os.close, descriptor)
            metadata = os.fstat(descriptor)
            require(metadata.st_uid == store.OWNER_UID and metadata.st_mode & 0o777 == 0o700)
    except (OSError, ValueError):
        return "unknown"
    try:
        fields = protected(state / "activation-pending", 512).split()
        require(len(fields) == 7)
        previous, candidate, record_previous, phase, pid, start, boot = fields
        require(previous == "none" or matches(REVISION, previous))
        require(matches(REVISION, candidate) and record_previous in {"0", "1"} and phase in {"validate", "probes"})
        require(pid.isascii() and pid.isdecimal() and start.isascii() and start.isdecimal())
        require(matches(re.compile(r"[0-9a-f-]{36}"), boot))
        return "rollback_pending" if record_previous == "0" else "activation_pending"
    except store.StoreError as error:
        return "none_recorded" if error.code == "not_found" else "unknown"
    except (OSError, ValueError):
        return "unknown"


@contextmanager
def shared_locks(root):
    with ExitStack() as stack:
        lockdir = root / LOCKS.relative_to("/")
        directory = store._open_directory(lockdir, sticky_directory=lockdir.parent)
        stack.callback(os.close, directory)
        metadata = os.fstat(directory)
        require(metadata.st_uid == store.OWNER_UID and metadata.st_mode & 0o777 == 0o755)
        store._no_acl(directory, "unsafe_path")
        for name in ("lifecycle.lock", "runtime.lock"):
            descriptor = os.open(name, store.READ_FLAGS, dir_fd=directory)
            stack.callback(os.close, descriptor)
            store._regular(os.fstat(descriptor), modes=(0o600,), max_bytes=0)
            store._no_acl(descriptor, "unsafe_file")
            fcntl.flock(descriptor, fcntl.LOCK_SH | fcntl.LOCK_NB)
        yield


def read_environment(path, now):
    environment = path.stem
    require(matches(ID, environment))
    fields = {}
    for line in protected(path).splitlines():
        key, separator, value = line.partition("=")
        require(bool(separator) and key not in fields)
        fields[key] = value
    require(set(fields) == {"ENVIRONMENT", "PROJECT", "OWNER", "COMPOSE_FILE", "ROUTE_SERVICE", "ROUTE_PORT",
                            "EXPIRES_AT", "SOURCE_REVISION", "IMAGE_DIGESTS", "UPDATED_AT"})
    require(fields["ENVIRONMENT"] == environment and matches(ID, fields["PROJECT"]))
    require(fields["COMPOSE_FILE"] == str(path.with_suffix(".compose.json")))
    require(matches(ID, fields["ROUTE_SERVICE"]) and 1024 <= unix(fields["ROUTE_PORT"]) <= 65535)
    revision = fields["SOURCE_REVISION"]
    require(revision == "unknown" or matches(REVISION, revision))
    declared_at, expiry = unix(fields["UPDATED_AT"]), unix(fields["EXPIRES_AT"])
    require(declared_at <= now and expiry - declared_at <= 604800)
    digests = fields["IMAGE_DIGESTS"].split(",")
    require(0 < len(digests) <= MAX_DIGESTS and digests == sorted(set(digests)) and
            all(matches(DIGEST, item) for item in digests))
    return {"environment": environment, "project": fields["PROJECT"], "recorded_by_tester_revision":
            None if revision == "unknown" else revision, "image_digests": digests, "recorded_at": declared_at,
            "expires_at": expiry, "declared_route": "approved_loopback", "observation": None}


def health(path, evidence, revision, boot, invocation, health_after, now):
    if revision is None or boot is None or invocation is None:
        return None
    try:
        observed, observed_boot, docker_invocation, recorded_by, identity, status, route = protected(
            evidence / f"health.{path.stem}", 512).splitlines()
        observed = unix(observed)
        # This is the same stat identity that the runtime recorded for this state file.
        actual = subprocess.run(["stat", "-c", "%d:%i:%y:%z", path], check=True, capture_output=True,
                                text=True, timeout=1, env={"LC_ALL": "C", "TZ": "UTC"}).stdout.strip()
        require(observed_boot == boot and docker_invocation == invocation and recorded_by == revision and identity == actual)
        require(health_after <= observed <= now and status in {"running", "unhealthy"} and
                route in {"reachable", "unreachable"} and (status != "running" or route == "reachable"))
        return {"observed_at": observed, "health": "healthy" if status == "running" else status,
                "reachability": route}
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def operation(evidence, name, now):
    try:
        finished, environment, outcome = protected(evidence / name, 256).splitlines()
        finished = unix(finished)
        require(finished <= now and matches(ID, environment) and outcome in {"unknown", "succeeded"})
        return {"environment": environment, "recorded_at": finished, "outcome": outcome}
    except (OSError, ValueError):
        return None


def unit_properties(unit, *properties):
    try:
        output = subprocess.run(["systemctl", "--timestamp=unix", "show",
                                 *[f"--property={name}" for name in properties], unit],
                                capture_output=True, text=True, check=True, timeout=2,
                                env={"LC_ALL": "C", "TZ": "UTC"}).stdout
        return dict(line.split("=", 1) for line in output.splitlines() if "=" in line)
    except (OSError, ValueError, subprocess.SubprocessError):
        return {}


def unit_time(value):
    try:
        return unix(value.removeprefix("@"))
    except ValueError:
        pass
    # Some systemd versions still print these properties in the pretty format.
    printed = re.fullmatch(r"[A-Z][a-z]{2} ([0-9-]{10} [0-9:]{8}) UTC", value)
    if printed:
        try:
            parsed = datetime.fromisoformat(printed[1]).replace(tzinfo=timezone.utc)
            seconds = int(parsed.timestamp())
            return seconds if timestamp(seconds) else None
        except ValueError:
            pass
    return None


def unit_state(properties):
    state = properties.get("ActiveState")
    return state if state in UNIT_STATES else "unknown"


def docker_service():
    properties = unit_properties("docker.service", "ActiveState", "InvocationID")
    state = unit_state(properties)
    invocation = properties.get("InvocationID")
    return state, invocation if state == "active" and matches(INVOCATION, invocation) else None


def maintenance(name, now):
    timer = unit_properties(f"ci-fleet-tester-{name}.timer", "ActiveState")
    service = unit_properties(f"ci-fleet-tester-{name}.service",
                              "ActiveState", "Result", "ExecMainExitTimestamp", "ExecMainStartTimestamp")
    finished = unit_time(service.get("ExecMainExitTimestamp", ""))
    state = unit_state(service)
    result = service.get("Result") if state in {"inactive", "failed"} else None
    return {"timer": unit_state(timer),
            "service": state,
            "last_result": "succeeded" if finished and finished <= now and result == "success" else
            "failed" if result in {"exit-code", "signal", "timeout", "resources", "core-dump", "start-limit-hit",
                                   "oom-kill", "watchdog", "protocol"} else "unknown",
            "last_finished_at": finished if finished and finished <= now else None}, unit_time(
                service.get("ExecMainStartTimestamp", ""))


def collect(root, now):
    state = root / STATE.relative_to("/")
    evidence = state / "observation"
    environments = state / "environments"
    docker_state, invocation = docker_service()
    health_service, last_health_start = maintenance("health", now)
    health_after = last_health_start or 0
    if health_service["service"] == "unknown":
        health_after = None
    elif health_service["last_result"] == "failed":
        health_after = last_health_start + 1 if last_health_start is not None else None
    try:
        boot = (root / "proc/sys/kernel/random/boot_id").read_text().strip()
    except OSError:
        boot = None
    snapshot = {"schema_version": 1, "role": "tester", "published_at": now, "tester_revision": None,
                "recovery": "unknown", "inventory": "unavailable", "docker": docker_state,
                "environments": [], "operations": {name: None for name in OPERATIONS},
                "maintenance": {"health": health_service, "cleanup": maintenance("cleanup", now)[0]}}
    try:
        with shared_locks(root):
            pending = recovery(state)
            snapshot["recovery"] = pending
            revision = current_revision(root)
            # The release pointer alone cannot prove a completed activation or rollback.
            if pending == "none_recorded":
                snapshot["tester_revision"] = revision
            snapshot["operations"] = {name: operation(evidence, name, now) for name in OPERATIONS}
            try:
                with ExitStack() as stack:
                    descriptor = store._open_directory(environments)
                    stack.callback(os.close, descriptor)
                    metadata = os.fstat(descriptor)
                    require(metadata.st_uid == store.OWNER_UID and metadata.st_mode & 0o777 == 0o700)
                    store._no_acl(descriptor, "unsafe_path")
                    entries = stack.enter_context(os.scandir(descriptor))
                    snapshot["inventory"] = "available"
                    for index, entry in enumerate(entries):
                        if index >= 4 * MAX_ENVIRONMENTS:
                            snapshot["inventory"] = "incomplete"
                            break
                        if not entry.name.endswith(".state"):
                            continue
                        try:
                            path = environments / entry.name
                            row = read_environment(path, now)
                            if pending == "none_recorded" and health_after is not None:
                                row["observation"] = health(path, evidence, revision, boot, invocation,
                                                            max(health_after, row["recorded_at"]), now)
                            require(len(snapshot["environments"]) < MAX_ENVIRONMENTS)
                            snapshot["environments"].append(row)
                        except (OSError, ValueError):
                            snapshot["inventory"] = "incomplete"
            except (OSError, ValueError):
                snapshot["inventory"] = "incomplete" if snapshot["environments"] else "unavailable"
    except (OSError, ValueError):
        pending = recovery(state)
        snapshot["recovery"] = pending if pending.endswith("_pending") else "unknown"
    snapshot["docker"], final_invocation = docker_service()
    if final_invocation is None or final_invocation != invocation:
        for row in snapshot["environments"]:
            row["observation"] = None
    snapshot["environments"].sort(key=lambda row: row["environment"])
    # Keep a bounded projection even if the protected inventory has many image digests.
    while len(store.encode_json(snapshot)) > store.MAX_ENDPOINT_BYTES:
        snapshot["environments"].pop()
        snapshot["inventory"] = "incomplete"
    return snapshot


def main():
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "check-access":
            check_access(Path(sys.argv[2]))
            return 0
        require(len(sys.argv) == 1)
        gid = grp.getgrnam(GROUP).gr_gid
        store.publish_endpoint(BASE, collect(Path("/"), int(time.time())), gid)
    except (OSError, ValueError, KeyError):
        print("tester_observation_unavailable", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
