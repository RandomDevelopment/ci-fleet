#!/usr/bin/env python3
from __future__ import annotations

import argparse
import fcntl
from collections import deque
from contextlib import contextmanager
import math
import http.client
import ipaddress
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

sys.dont_write_bytecode = True
from status_auth import read_status_key, sign_headers


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_args: Any, **_kwargs: Any) -> None:
        return None


@dataclass(frozen=True)
class Thresholds:
    disk_warn_percent: int = 80
    disk_critical_percent: int = 90
    inode_warn_percent: int = 80
    inode_critical_percent: int = 90
    memory_warn_available_percent: int = 15
    memory_critical_available_percent: int = 8
    swap_warn_percent: int = 25
    swap_critical_percent: int = 50
    restart_warn_count: int = 3
    load_warn_per_cpu: float = 1.0
    load_critical_per_cpu: float = 1.5


def thresholds_from(values: dict[str, str]) -> Thresholds:
    mapping = {
        "disk_warn_percent": "CI_FLEET_HEALTH_DISK_WARN_PERCENT",
        "disk_critical_percent": "CI_FLEET_HEALTH_DISK_CRITICAL_PERCENT",
        "inode_warn_percent": "CI_FLEET_HEALTH_INODE_WARN_PERCENT",
        "inode_critical_percent": "CI_FLEET_HEALTH_INODE_CRITICAL_PERCENT",
        "memory_warn_available_percent": "CI_FLEET_HEALTH_MEMORY_WARN_AVAILABLE_PERCENT",
        "memory_critical_available_percent": "CI_FLEET_HEALTH_MEMORY_CRITICAL_AVAILABLE_PERCENT",
        "swap_warn_percent": "CI_FLEET_HEALTH_SWAP_WARN_PERCENT",
        "swap_critical_percent": "CI_FLEET_HEALTH_SWAP_CRITICAL_PERCENT",
        "restart_warn_count": "CI_FLEET_HEALTH_RESTART_WARN_COUNT",
    }
    defaults = Thresholds()
    kwargs = {field: int(values.get(env, getattr(defaults, field))) for field, env in mapping.items()}
    kwargs["load_warn_per_cpu"] = float(values.get("CI_FLEET_HEALTH_LOAD_WARN_PER_CPU", defaults.load_warn_per_cpu))
    kwargs["load_critical_per_cpu"] = float(values.get("CI_FLEET_HEALTH_LOAD_CRITICAL_PER_CPU", defaults.load_critical_per_cpu))
    for field, value in kwargs.items():
        if (value < 0 or (field.endswith("percent") and value > 100)
                or (isinstance(value, float) and not math.isfinite(value))):
            raise ValueError(f"invalid health threshold: {field}")
    if kwargs["disk_warn_percent"] >= kwargs["disk_critical_percent"]:
        raise ValueError("disk thresholds must increase from warning to critical")
    if kwargs["inode_warn_percent"] >= kwargs["inode_critical_percent"]:
        raise ValueError("inode thresholds must increase from warning to critical")
    if kwargs["memory_critical_available_percent"] >= kwargs["memory_warn_available_percent"]:
        raise ValueError("memory available thresholds must decrease from warning to critical")
    if kwargs["swap_warn_percent"] >= kwargs["swap_critical_percent"]:
        raise ValueError("swap thresholds must increase from warning to critical")
    if kwargs["load_warn_per_cpu"] >= kwargs["load_critical_per_cpu"]:
        raise ValueError("load thresholds must increase from warning to critical")
    return Thresholds(**kwargs)


def render_human(report: dict[str, Any]) -> str:
    lines = [f'{report["status"].upper()} controller={report.get("controller", "fleet")}']
    for check in report.get("checks", []):
        if check["status"] != "ok":
            suffix = " unavailable" if check.get("state") == "unavailable" else ""
            lines.append(f'{check["status"].upper()} {check["id"]}{suffix}')
    return "\n".join(lines)


def evaluate_heartbeats(
    controllers: dict[str, dict[str, Any]],
    records: dict[str, dict[str, Any]],
    *,
    now: int,
    grace_seconds: int,
) -> dict[str, Any]:
    hosts = []
    rank = 0
    for controller, desired in sorted(controllers.items()):
        state = desired["state"]
        if state == "disabled":
            status = "retired"
        elif state == "drained":
            status = "maintenance"
        else:
            record = records.get(controller)
            try:
                timestamp = int(record["timestamp"]) if record else 0
                reported = record["status"] if record else ""
                reported_controller = record["controller"] if record else ""
            except (KeyError, TypeError, ValueError):
                timestamp, reported, reported_controller = 0, "", ""
            if reported_controller != controller or abs(now - timestamp) > grace_seconds or reported not in {"healthy", "warning", "unhealthy"}:
                status = "missing"
                rank = 2
            else:
                status = reported
                rank = max(rank, {"healthy": 0, "warning": 1, "unhealthy": 2}[status])
        hosts.append({"controller": controller, "status": status})
    return {"schema_version": 1, "status": ("healthy", "warning", "unhealthy")[rank], "exit_code": rank, "hosts": hosts}


def evaluate(snapshot: dict[str, Any], thresholds: Thresholds) -> dict[str, Any]:
    checks: list[dict[str, Any]] = []

    def add(check_id: str, severity: str, **details: Any) -> None:
        checks.append({"id": check_id, "status": severity, **details})

    if snapshot.get("observation_failed"):
        add("health_observation", "critical", state="unavailable")

    for name, usage in snapshot["disks"].items():
        used = usage["used_percent"]
        severity = "critical" if used >= thresholds.disk_critical_percent else "warning" if used >= thresholds.disk_warn_percent else "ok"
        add(f"disk_{name}", severity, used_percent=used)
        inodes = usage["inode_used_percent"]
        severity = "critical" if inodes >= thresholds.inode_critical_percent else "warning" if inodes >= thresholds.inode_warn_percent else "ok"
        add(f"inode_{name}", severity, used_percent=inodes)

    available = snapshot["memory_available_percent"]
    add("memory", "critical" if available <= thresholds.memory_critical_available_percent else "warning" if available <= thresholds.memory_warn_available_percent else "ok", available_percent=available)
    load = snapshot.get("load_per_cpu", 0)
    add("load", "critical" if load >= thresholds.load_critical_per_cpu else "warning" if load >= thresholds.load_warn_per_cpu else "ok", load_per_cpu=load)
    swap = snapshot["swap_used_percent"]
    add("swap", "critical" if swap >= thresholds.swap_critical_percent else "warning" if swap >= thresholds.swap_warn_percent else "ok", used_percent=swap)
    add("oom", "critical" if snapshot["recent_oom"] or snapshot["controller"]["oom_killed"] else "ok")
    add("docker", "ok" if snapshot["docker_available"] else "critical")
    network = snapshot.get("docker_network_headroom")
    if network and network.get("state") != "not_configured":
        if network.get("state") == "unavailable":
            add("docker_network_inspection", "critical")
        else:
            severity = {"healthy": "ok", "warning": "warning", "critical": "critical"}.get(network.get("state"), "critical")
            add(
                "docker_network_headroom",
                severity,
                configured=network.get("configured", 0),
                used=network.get("used", 0),
                free=network.get("free", 0),
                reserve=network.get("reserve", 0),
            )
            add("docker_network_legacy", "warning" if network.get("legacy", 0) else "ok", count=network.get("legacy", 0))
            if "default_bridge" in network:
                add("docker_default_bridge", "ok" if network["default_bridge"] == "matched" else "critical")

    desired = snapshot["desired_state"]
    controller_state = snapshot["controller"]["state"]
    controller_ok = controller_state == "running" if desired == "active" else controller_state in {"missing", "exited", "created"}
    container_id = snapshot["controller"].get("container_id")
    identity = {"container_id": container_id} if container_id else {}
    add("controller", "ok" if controller_ok else "critical", state=controller_state, desired_state=desired, **identity)
    status_expected = desired == "active" and controller_state == "running"
    add("controller_status", "warning" if status_expected and not snapshot.get("controller_status_valid", True) else "ok")
    proxy = snapshot.get("docker_socket_proxy", "not_required")
    if status_expected and proxy != "not_required":
        add("docker_socket_proxy", "ok" if proxy == "healthy" else "critical")
    restarts = snapshot["controller"]["restart_count"]
    add("restarts", "warning" if restarts >= thresholds.restart_warn_count else "ok", count=restarts)

    configured = snapshot["configured_capacity"]
    effective = snapshot["effective_capacity"]
    expected = configured if desired == "active" else {"min": 0, "max": 0}
    add("capacity", "ok" if effective == expected else "critical", configured=configured, effective=effective)

    def resources(check_id: str, severity: str, **counts: int | None) -> None:
        if None in counts.values():
            add(check_id, "warning", state="unavailable")
        else:
            add(check_id, severity if any(counts.values()) else "ok", **counts)

    managed = snapshot["managed"]
    if managed.get("confirmed_failure"):
        add("managed_unhealthy", "critical", state="unavailable")
    else:
        resources("managed_unhealthy", "critical", unhealthy=managed["unhealthy"], restarting=managed["restarting"])
    resources("managed_inactive", "warning", count=managed["inactive"])
    for kind, count in snapshot["stale"].items():
        resources(f"stale_{kind.removesuffix('s')}", "warning", count=count)

    for name, state in snapshot["services"].items():
        add(name, "ok" if state == "ok" else "critical" if state == "failed" else "warning", state=state)
    for name, state in snapshot["timers"].items():
        add(f"timer_{name}", "ok" if state == "ok" else "critical" if state == "failed" else "warning", state=state)
    add("updates", "critical" if snapshot["failed_packages"] else "ok")
    add("reboot", "warning" if snapshot["pending_reboot"] else "ok")
    add("clock", "ok" if snapshot["clock_synchronized"] else "warning")
    backup = snapshot["backup"]
    add("backup", "warning" if backup == "failed" else "ok", state=backup)
    reconciliation = snapshot.get("reconciliation")
    if reconciliation:
        reconciliation_severity = (
            "ok" if reconciliation["status"] in {"converged", "bootstrap"}
            else "warning" if reconciliation["status"] in {"missing", "pending", "reconciling"}
            else "critical"
        )
        add(
            "reconciliation",
            reconciliation_severity,
            state=reconciliation["status"],
            desired_commit=reconciliation["desired_commit"],
            applied_commit=reconciliation["applied_commit"],
            reported_health=reconciliation["health"],
        )

    rank = max(({"ok": 0, "warning": 1, "critical": 2}[check["status"]] for check in checks), default=0)
    overall = ("healthy", "warning", "unhealthy")[rank]
    if rank == 0 and desired in {"drained", "disabled"}:
        overall = "maintenance"
    return {
        "schema_version": 1,
        "controller": snapshot["controller_id"],
        "desired_state": desired,
        "status": overall,
        "exit_code": rank,
        "checks": checks,
    }


def build_status_report(snapshot: dict[str, Any], health_report: dict[str, Any], *, generated_at: int) -> dict[str, Any]:
    reconciliation = snapshot.get("reconciliation") or {}
    state = reconciliation.get("status", "missing")
    status_expected = snapshot.get("desired_state") == "active" and snapshot.get("controller", {}).get("state") == "running"
    error_code = "health_controller_status" if status_expected and snapshot.get("controller_status_valid") is False else ""
    if not error_code:
        error_code = f"reconciliation_{state}" if state in {"drift", "failed", "invalid", "rolled_back"} else ""
    if not error_code:
        checks = health_report.get("checks", [])
        failed = next((check for check in checks if check.get("status") == "critical"), None)
        failed = failed or next((check for check in checks if check.get("status") == "warning"), None)
        if failed:
            suffix = "_unavailable" if failed.get("state") == "unavailable" else ""
            error_code = f"health_{failed['id']}{suffix}"
    error = {"code": error_code, "message": error_code.replace("_", " ")} if error_code else None
    timers = snapshot.get("timers", {})
    disks = snapshot["disks"]
    process_state = snapshot["controller"].get("state", "unknown")
    if process_state not in {"created", "exited", "missing", "paused", "restarting", "running"}:
        process_state = "unknown"
    commits = [reconciliation.get(name, "") for name in ("desired_commit", "applied_commit")]
    commits = [commit if isinstance(commit, str) and (not commit or re.fullmatch(r"[0-9a-f]{40}", commit)) else "" for commit in commits]
    last_success = reconciliation.get("last_success_at")
    if not isinstance(last_success, int) or isinstance(last_success, bool) or last_success > generated_at:
        last_success = None
    docker = {
        "healthy": bool(snapshot.get("docker_available")),
        "oom": bool(snapshot.get("recent_oom") or snapshot["controller"].get("oom_killed")),
    }
    network = snapshot.get("docker_network_headroom")
    if network and network.get("state") in {"healthy", "warning", "critical"}:
        docker["network"] = {key: network.get(key, 0) for key in ("configured", "used", "free", "legacy")}
    return {
        "schema_version": 1,
        "controller": {
            "id": snapshot["controller_id"],
            "software_version": snapshot.get("software_version", "unknown"),
            "boot_time": snapshot.get("boot_time", 0),
            "ssh": snapshot.get("ssh", "unknown"),
        },
        "configuration": {
            "desired_commit": commits[0],
            "applied_commit": commits[1],
        },
        "reconciliation": {"state": state, "last_success_at": last_success},
        "drift": {"state": snapshot.get("services", {}).get("drift", "unknown")},
        "process": {
            "state": process_state,
            "restart_count": snapshot["controller"].get("restart_count", 0),
        },
        "timers": {
            "reconciliation": timers.get("reconcile", "unknown"),
            "drift": timers.get("drift", "unknown"),
            "health": timers.get("health", "unknown"),
            "cleanup": timers.get("cleanup", "unknown"),
        },
        "runners": snapshot.get("runners", {"current": 0, "busy": 0, "maximum": 0}),
        "metrics": {
            "cpu": {name: snapshot.get("cpu", {}).get(name, default) for name, default in (("logical", 1), ("used_percent", 0))},
            "memory": snapshot.get("memory", {"total_bytes": 0, "available_bytes": 0}),
            "swap": snapshot.get("swap", {"total_bytes": 0, "used_bytes": 0}),
            "disk": {name: {"total_bytes": value.get("total_bytes", 0), "used_bytes": value.get("used_bytes", 0)} for name, value in disks.items()},
            "inodes": {name: {"total": value.get("inode_total", 0), "used": value.get("inode_used", 0)} for name, value in disks.items()},
            "load": snapshot.get("load", {"one": 0, "five": 0, "fifteen": 0}),
        },
        "docker": docker,
        "error": error,
        "generated_at": generated_at,
    }


Runner = Callable[[list[str]], subprocess.CompletedProcess[str]]


def _run(args: list[str]) -> subprocess.CompletedProcess[str]:
    try:
        errors = subprocess.PIPE if args[0] in ("journalctl", "dpkg") else subprocess.DEVNULL
        return subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=errors, check=False, timeout=30)
    except subprocess.TimeoutExpired as error:
        # A complete row before the timeout can still prove a container failed.
        partial = error.stdout if args[:3] == ["docker", "ps", "-a"] else None
        if isinstance(partial, bytes):
            partial = partial.decode(errors="replace")
        return subprocess.CompletedProcess(args, 124, partial or "", "")
    except OSError:
        return subprocess.CompletedProcess(args, 127, "", "")


def _disk(path: str, *, strict: bool = False, admission: bool = False) -> dict[str, int]:
    try:
        value = os.statvfs(path)
    except OSError:
        if strict:
            raise
        value = os.statvfs("/")
    if strict and not (value.f_blocks > 0 and value.f_frsize > 0 and value.f_files > 0
                       and 0 <= value.f_bavail <= value.f_bfree <= value.f_blocks
                       and 0 <= value.f_ffree <= value.f_files):
        raise ValueError("invalid filesystem counters")
    used = value.f_blocks - value.f_bfree
    iused = value.f_files - value.f_ffree
    percent = round(100 * used / max(value.f_blocks, 1))
    if admission:
        # Match the installer's df -P, including reserved blocks and upward rounding.
        total = used + value.f_bavail
        if total <= 0:
            raise ValueError("invalid Docker filesystem usage")
        percent = (100 * used + total - 1) // total
    return {
        "used_percent": percent,
        "inode_used_percent": round(100 * iused / max(value.f_files, 1)),
        "total_bytes": value.f_blocks * value.f_frsize,
        "used_bytes": used * value.f_frsize,
        "inode_total": value.f_files,
        "inode_used": iused,
    }


def _count(run: Runner, args: list[str]) -> int | None:
    result = run(args)
    return sum(1 for line in result.stdout.splitlines() if line.strip()) if result.returncode == 0 else None


def _inventory_json(raw: str, strict: bool):
    if strict:
        from managed_image_identity import json_value
        return json_value(raw.encode())
    return json.loads(raw)


def _managed_resources(run: Runner, *, docker_ok: bool, stopped: dict | None = None,
                       values: dict[str, str] | None = None) -> dict[str, Any]:
    managed = {"running": 0, "inactive": 0, "unhealthy": 0, "restarting": 0}
    options = ["--no-trunc"] if stopped is not None else []
    result = run(["docker", "ps", "-a", *options, "--filter", "label=io.randomdevelopment.ci-fleet.managed=true",
                  "--format", "{{json .}}"]) if docker_ok else None
    if result is None:
        return dict.fromkeys(managed)
    complete = result.returncode == 0
    for line in result.stdout.splitlines():
        try:
            item = _inventory_json(line, values is not None)
        except ValueError:
            complete = False
            continue
        if not isinstance(item, dict):
            complete = False
            continue
        state, status = item.get("State"), item.get("Status")
        if not isinstance(state, str) or not state or not isinstance(status, str):
            complete = False
        status = status.lower() if isinstance(status, str) else ""
        managed["unhealthy"] += int("unhealthy" in status)
        managed["restarting"] += int(state == "restarting" or "restarting" in status)
        if stopped is not None and values is not None and not managed.get("controller"):
            # Cleanup must independently confirm this exact managed controller.
            from managed_image_identity import first_lkg_controller_matches
            if (state == stopped["state"] and item.get("ID") == stopped["container_id"]
                    and item.get("Names") == "ci-fleet-controller-1"
                    and first_lkg_controller_matches(item, values, managed_listing=True)):
                managed["controller"] = 1
                if "Networks" in item:
                    names = item["Networks"]
                    if not isinstance(names, str):
                        complete = False
                    else:
                        managed["networks"] = sorted(names.split(",")) if names else []
                continue
        managed["running" if state == "running" else "inactive"] += 1
    if not complete:
        return dict.fromkeys(managed) | {"confirmed_failure": bool(managed["unhealthy"] or managed["restarting"])}
    return managed


def _stale_resources(run: Runner, instance: str, *, docker_ok: bool = True,
                     expected_inventories: list[str] | None = None, networks: list[str] | None = None) -> dict[str, int | None]:
    result = run([str(Path(__file__).with_name("cleanup.sh")), "--instance", instance]) if docker_ok else None
    stale = {"containers": 0, "networks": 0, "volumes": 0, "images": 0}
    if result is None or result.returncode:
        return dict.fromkeys(stale)
    lines = result.stdout.splitlines()
    if expected_inventories is not None:
        inventories = [line for line in lines if line.startswith("FIRST_LKG_INVENTORY")]
        if not lines or inventories != expected_inventories or not lines[-1].startswith("DRY_RUN "):
            return dict.fromkeys(stale)
        if networks is not None:
            names = [line for line in lines if line.startswith("FIRST_LKG_NETWORKS")]
            if names != ["FIRST_LKG_NETWORKS " + json.dumps(networks)]:
                return dict.fromkeys(stale)
        reports = [line for line in lines if line.startswith("REPORT container ")]
        identity = inventories[0].split()[-1]
        if reports and (identity == "missing" or reports != [f"REPORT container {identity} uncertain-ownership-or-unexpired"]):
            return dict.fromkeys(stale)
    for line in lines:
        match = re.match(r"(?:WOULD_REMOVE|KEEP) (container|network|volume) ", line)
        if match:
            stale[f"{match.group(1)}s"] += 1
        elif line.startswith("ELIGIBLE image "):
            stale["images"] += 1
    return stale


def _parse_network_pool(values: dict[str, str], index: int) -> tuple[ipaddress.IPv4Network, int] | None:
    base = values.get(f"CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_{index}_BASE")
    size = values.get(f"CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_{index}_SIZE")
    if not base or not size:
        return None
    try:
        network = ipaddress.ip_network(base, strict=True)
        subnet_size = int(size)
    except ValueError:
        return None
    if network.version != 4 or subnet_size < network.prefixlen or subnet_size > 29:
        return None
    return network, subnet_size


def _docker_network_headroom(run: Runner, values: dict[str, str], *, docker_ok: bool) -> dict[str, Any]:
    unavailable = {"state": "unavailable"}
    try:
        configured_count = int(values.get("CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT", "0"))
        configured_max = int(values.get("CI_FLEET_CONFIGURED_MAX_RUNNERS", values.get("CI_FLEET_MAX_RUNNERS", "0")))
        networks_per_runner = int(values.get("CI_FLEET_DOCKER_NETWORKS_PER_RUNNER", "1"))
        reserve = int(values.get("CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS", "0"))
    except ValueError:
        return unavailable
    if configured_count == 0 and "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT" not in values:
        return {"state": "not_configured"}
    pools: list[tuple[ipaddress.IPv4Network, int]] = []
    for index in range(configured_count):
        pool = _parse_network_pool(values, index)
        if pool is None:
            return unavailable
        pools.append(pool)
    if not pools or configured_max < 0 or networks_per_runner < 1 or reserve < 1:
        return unavailable
    bridge_value = values.get("CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR")
    try:
        expected_bridge = ipaddress.ip_interface(bridge_value) if bridge_value else None
    except ValueError:
        return unavailable
    if expected_bridge is not None and expected_bridge.version != 4:
        return unavailable
    configured = sum(1 << (size - pool.prefixlen) for pool, size in pools)
    unavailable = {"configured": configured, "reserve": reserve, "state": "unavailable"}
    if not docker_ok:
        return unavailable
    listed = run(["docker", "network", "ls", "--format", "{{.Name}}"])
    if listed.returncode != 0:
        return unavailable
    occupied: list[list[tuple[int, int]]] = [[] for _ in pools]
    bridge_occupied: list[list[tuple[int, int]]] = [[] for _ in pools]
    default_bridge_matches = expected_bridge is None
    legacy_networks = 0
    for name in [line.strip() for line in listed.stdout.splitlines() if line.strip()]:
        inspected = run(["docker", "network", "inspect", name])
        if inspected.returncode != 0:
            refreshed = run(["docker", "network", "ls", "--format", "{{.Name}}"])
            if refreshed.returncode != 0:
                return unavailable
            if name not in {line.strip() for line in refreshed.stdout.splitlines() if line.strip()}:
                continue
            return unavailable
        try:
            payload = _inventory_json(inspected.stdout, values.get("CI_FLEET_FIRST_LKG") == "1")
        except ValueError:
            return unavailable
        if not isinstance(payload, list) or not payload:
            return unavailable
        subnets: list[ipaddress.IPv4Network] = []
        saw_ipv6 = False
        for entry in payload:
            if not isinstance(entry, dict) or not isinstance(entry.get("IPAM"), dict):
                return unavailable
            if values.get("CI_FLEET_FIRST_LKG") == "1" and entry.get("Containers") != {}:
                return unavailable
            configs = entry["IPAM"].get("Config", [])
            if configs is None and name in {"host", "none"}:
                configs = []
            if not isinstance(configs, list):
                return unavailable
            for config in configs:
                subnet = config.get("Subnet") if isinstance(config, dict) else None
                gateway = config.get("Gateway") if isinstance(config, dict) else None
                if not isinstance(subnet, str):
                    return unavailable
                try:
                    network = ipaddress.ip_network(subnet, strict=False)
                    gateway_address = ipaddress.ip_address(gateway) if isinstance(gateway, str) else None
                except ValueError:
                    return unavailable
                if name == "bridge" and expected_bridge is not None:
                    default_bridge_matches = default_bridge_matches or (
                        network == expected_bridge.network and gateway_address == expected_bridge.ip
                    )
                if network.version == 6:
                    saw_ipv6 = True
                    continue
                subnets.append(network)
        if not subnets:
            if saw_ipv6 or name in {"bridge", "host", "none"}:
                continue
            legacy_networks += 1
            continue
        network_legacy = False
        for subnet in subnets:
            overlaps = 0
            for index, (pool, size) in enumerate(pools):
                first = max(int(subnet.network_address), int(pool.network_address))
                last = min(int(subnet.broadcast_address), int(pool.broadcast_address))
                if first > last:
                    continue
                block_size = 1 << (32 - size)
                pool_start = int(pool.network_address)
                interval = ((first - pool_start) // block_size, (last - pool_start) // block_size)
                occupied[index].append(interval)
                if name == "bridge":
                    bridge_occupied[index].append(interval)
                overlaps += 1
            if overlaps == 0:
                network_legacy = True
            elif overlaps != 1 or not any(subnet.subnet_of(pool) and subnet.prefixlen == size for pool, size in pools):
                network_legacy = True
        if network_legacy and name != "bridge":
            legacy_networks += 1

    def count_used(groups):
        used = 0
        for intervals in groups:
            end = -1
            for start, stop in sorted(intervals):
                if start > end:
                    used += stop - start + 1
                elif stop > end:
                    used += stop - end
                end = max(end, stop)
        return used

    used = count_used(occupied)
    bridge_used = count_used(bridge_occupied)
    free = max(configured - used, 0)
    policy_max = 0 if values.get("CI_FLEET_CONTROLLER_STATE") == "disabled" else configured_max
    required = policy_max * networks_per_runner + reserve + 1
    if not default_bridge_matches or free == 0:
        state = "critical"
    elif legacy_networks > 0 or configured - bridge_used < required or free <= reserve:
        state = "warning"
    else:
        state = "healthy"
    result = {
        "configured": configured,
        "used": used,
        "free": free,
        "reserve": reserve,
        "legacy": legacy_networks,
        "state": state,
    }
    if expected_bridge is not None:
        result["default_bridge"] = "matched" if default_bridge_matches else "mismatch"
    return result


def _timespan_seconds(value: str) -> float | None:
    units = {"y": 365.25 * 86400, "month": 365.25 * 86400 / 12, "w": 7 * 86400, "d": 86400, "h": 3600, "min": 60, "s": 1, "ms": 0.001, "us": 0.000001, "µs": 0.000001, "ns": 0.000000001}
    matches = list(re.finditer(r"([0-9]+(?:\.[0-9]+)?)(month|min|ms|us|µs|ns|y|w|d|h|s)", value))
    if not matches or "".join(match.group(0) for match in matches) != re.sub(r"\s+", "", value):
        return None
    return sum(float(match.group(1)) * units[match.group(2)] for match in matches)


def _ssh_state(run: Runner) -> str:
    results = [run(["systemctl", action, unit]) for unit in ("ssh.service", "ssh.socket", "sshd.service") for action in ("is-enabled", "is-active")]
    states = [result.stdout.strip().lower() for result in results]
    if any(result.returncode == 0 and state in {"active", "enabled"} for result, state in zip(results, states)):
        return "enabled"
    disabled = {"disabled", "inactive", "masked", "not-found", "failed", "static"}
    return "disabled" if all(state in disabled for state in states) else "unknown"


def _unit_state(run: Runner, unit: str, timer: bool = False, max_age_seconds: int = 0, *, strict: bool = False) -> str:
    if timer:
        active = run(["systemctl", "is-active", unit])
        if active.returncode != 0 or (strict and active.stdout.strip() != "active"):
            return "failed"
        enabled = run(["systemctl", "is-enabled", unit])
        if enabled.returncode != 0 or (strict and enabled.stdout.strip() != "enabled"):
            return "failed" if strict else "stale"
        if max_age_seconds:
            last = run(["systemctl", "show", unit, "--property=LastTriggerUSecMonotonic", "--value"])
            triggered = _timespan_seconds(last.stdout.strip())
            now = time.clock_gettime(time.CLOCK_BOOTTIME)
            if strict and (triggered is None or not 0 < triggered <= now):
                return "failed"
            if last.returncode != 0 or triggered is None or now - triggered > max_age_seconds:
                return "stale"
    result = run(["systemctl", "show", unit, "--property=Result", "--value"])
    allowed = {"success"} if strict else {"", "success"}
    return "failed" if result.returncode != 0 or result.stdout.strip() not in allowed else "ok"


def _container(run: Runner, name: str, *, first_lkg: dict[str, str] | None = None) -> tuple[dict[str, Any], dict[str, int]]:
    strict = first_lkg is not None
    template = "{{.State.Status}} {{.Id}}" if strict else "{{.State.Status}}"
    state = run(["docker", "inspect", "--format", template, name])
    if state.returncode != 0:
        if strict and (state.returncode != 1 or state.stdout.strip()):
            return {"state": "invalid", "restart_count": 0, "oom_killed": False}, {"min": 0, "max": 0}
        return {"state": "missing", "restart_count": 0, "oom_killed": False}, {"min": 0, "max": 0}
    controller_state = state.stdout.strip() or "missing"
    if strict:
        # Pin the remaining inspections to the container we observed by name.
        controller_state, _, name = controller_state.partition(" ")
        if controller_state not in ("created", "exited") or not re.fullmatch("[0-9a-f]{64}", name):
            return {"state": "invalid", "restart_count": 0, "oom_killed": False}, {"min": 0, "max": 0}
    oom = run(["docker", "inspect", "--format", "{{.State.OOMKilled}}", name])
    restarts = run(["docker", "inspect", "--format", "{{.RestartCount}}", name])
    template = "{{json .Config.Env}}" if strict else "{{range .Config.Env}}{{println .}}{{end}}"
    environment = run(["docker", "inspect", "--format", template, name])
    try:
        lines = json.loads(environment.stdout) if strict else environment.stdout.splitlines()
    except ValueError:
        lines = None
    invalid = {"state": "invalid", "restart_count": 0, "oom_killed": False}, {"min": 0, "max": 0}
    if strict and (oom.returncode or oom.stdout.strip() not in ("true", "false") or restarts.returncode
                   or not re.fullmatch("[0-9]+", restarts.stdout.strip()) or environment.returncode
                   or not isinstance(lines, list) or not all(isinstance(line, str) for line in lines)):
        return invalid
    env = {}
    for entry in lines:
        key, sep, value = entry.partition("=")
        if strict and key.startswith("CI_FLEET_") and (not sep or key in env):
            return invalid
        if sep:
            env[key] = value
    if first_lkg is not None:
        if any(env.get(k) != first_lkg[k] for k in ("CI_FLEET_INSTANCE", "CI_FLEET_CONFIG_REF")):
            return invalid
        # Check supplied render fields with Compose's container-side values.
        from desired_state import rendered_env_names
        expected = {name: first_lkg.get(name) for name in rendered_env_names(first_lkg)}
        expected["CI_FLEET_RUNNER_IMAGE"] = first_lkg.get("CI_FLEET_RUNNER_RUNTIME_IMAGE_ID")
        expected["CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE"] = "/run/secrets/github_app_private_key"
        for key in ("CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR", "CI_FLEET_APT_HTTP_PROXY", "CI_FLEET_NO_PROXY"):
            expected[key] = first_lkg.get(key, "")
        for key in ("CI_FLEET_DOCKER_NETWORKS_PER_RUNNER", "CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS"):
            expected[key] = first_lkg.get(key, "0")
        for key in env.keys() & expected.keys():
            if key == "CI_FLEET_CONTROLLER_IMAGE" and expected[key] is None:
                # A display name alone is not a runtime ID.
                if not re.fullmatch(r"(?:sha256:)?[0-9a-f]{64}", env[key]):
                    continue
                expected[key] = first_lkg.get("CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID")
            if env[key] != expected[key]:
                return invalid
    try:
        capacity = {"min": int(env.get("CI_FLEET_MIN_RUNNERS", 0)), "max": int(env.get("CI_FLEET_MAX_RUNNERS", 0))}
    except ValueError:
        return {"state": "invalid", "restart_count": 0, "oom_killed": False}, {"min": 0, "max": 0}
    try:
        restart_count = int(restarts.stdout.strip() or 0)
    except ValueError:
        restart_count = 0
    if controller_state != "running":
        capacity = {"min": 0, "max": 0}
    return {
        "state": controller_state,
        **({"container_id": name} if strict else {}),
        "restart_count": restart_count,
        "oom_killed": oom.stdout.strip().lower() == "true",
    }, capacity


def _memory_details(root: Path, *, strict: bool = False) -> tuple[dict[str, int], dict[str, int]]:
    values: dict[str, int] = {}
    try:
        for line in (root / "proc/meminfo").read_text().splitlines():
            key, value = line.split(":", 1)
            fields = value.split()
            if strict and key in {"MemTotal", "MemAvailable", "SwapTotal", "SwapFree"}:
                if key in values or len(fields) != 2 or fields[1] != "kB" or not re.fullmatch("[0-9]+", fields[0]):
                    raise ValueError("invalid memory counter")
            values[key] = int(fields[0]) * 1024
    except (OSError, ValueError, IndexError) as error:
        if strict:
            raise ValueError("memory counters are unavailable") from error
        return {"total_bytes": 0, "available_bytes": 0}, {"total_bytes": 0, "used_bytes": 0}
    if strict and (not {"MemTotal", "MemAvailable", "SwapTotal", "SwapFree"} <= values.keys()
                   or values["MemTotal"] <= 0 or any(value < 0 for value in values.values())
                   or values["MemAvailable"] > values["MemTotal"] or values["SwapFree"] > values["SwapTotal"]):
        raise ValueError("memory counters are invalid")
    swap_total = values.get("SwapTotal", 0)
    return (
        {"total_bytes": values.get("MemTotal", 0), "available_bytes": values.get("MemAvailable", 0)},
        {"total_bytes": swap_total, "used_bytes": max(0, swap_total - values.get("SwapFree", 0))},
    )


def _cpu(root: Path) -> dict[str, float | int | None]:
    try:
        fields = next(line for line in (root / "proc/stat").read_text().splitlines() if line.startswith("cpu ")).split()[1:]
        counters = [int(value) for value in fields]
        total = sum(counters[:8])
        idle = counters[3]
        if any(value < 0 for value in counters) or total <= 0 or idle > total:
            raise ValueError("invalid CPU counters")
        percent = round(100 * (total - idle) / max(total, 1), 1)
    except (OSError, ValueError, IndexError, StopIteration):
        total, idle, percent = None, None, 0.0
    return {"logical": max(os.cpu_count() or 1, 1), "used_percent": percent, "total_ticks": total, "idle_ticks": idle}


def _boot_time(root: Path) -> int:
    try:
        line = next(line for line in (root / "proc/stat").read_text().splitlines() if line.startswith("btime "))
        return max(int(line.split()[1]), 0)
    except (OSError, ValueError, IndexError, StopIteration):
        return 0


def _controller_status(result: subprocess.CompletedProcess[str], controller: str, maximum: int) -> tuple[dict[str, int], str, bool]:
    try:
        value = json.loads(result.stdout) if result.returncode == 0 else {}
        current, busy, reported_max = (value[key] for key in ("current", "busy", "maximum"))
        version = value["software_version"]
        generated_at = value["generated_at"]
        valid = (
            value.get("controller") == controller
            and all(isinstance(count, int) and not isinstance(count, bool) and count >= 0 for count in (current, busy, reported_max))
            and busy <= current <= reported_max == maximum
            and isinstance(version, str)
            and bool(re.fullmatch(r"[A-Za-z0-9_.+-]{1,64}", version))
            and isinstance(generated_at, int) and not isinstance(generated_at, bool)
            and abs(int(time.time()) - generated_at) <= 120
        )
        if valid:
            return {"current": current, "busy": busy, "maximum": reported_max}, version, True
    except (KeyError, TypeError, ValueError, json.JSONDecodeError):
        pass
    return {"current": 0, "busy": 0, "maximum": maximum}, "unknown", False


def _memory_pressure(root: Path) -> float | None:
    try:
        for line in (root / "proc/pressure/memory").read_text().splitlines():
            if line.startswith("some "):
                match = re.search(r"avg300=([0-9.]+)", line)
                return float(match.group(1)) if match else None
    except OSError:
        pass
    return None


def _backup_state(values: dict[str, str], run: Runner) -> str:
    command = values.get("CI_FLEET_HEALTH_BACKUP_CHECK")
    if not command:
        return "not_configured"
    path = Path(command)
    try:
        mode = path.stat()
    except OSError:
        return "failed"
    if not path.is_absolute() or mode.st_uid != 0 or mode.st_mode & (stat.S_IWGRP | stat.S_IWOTH) or not os.access(path, os.X_OK):
        return "failed"
    return "ok" if run([str(path)]).returncode == 0 else "failed"


def _reconcile_state(path: Path) -> dict[str, Any]:
    empty = {"status": "missing", "desired_commit": "", "applied_commit": "", "health": "", "last_success_at": None}
    try:
        value = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return empty
    if not isinstance(value, dict):
        return {**empty, "status": "invalid"}
    status = value.get("status", "")
    if not isinstance(status, str) or status not in {"converged", "drift", "invalid", "pending", "reconciling", "rolled_back", "failed"}:
        status = "invalid"
    commits = [value.get(name, "") for name in ("desired_commit", "applied_commit")]
    commits = [commit if isinstance(commit, str) and (not commit or re.fullmatch(r"[0-9a-f]{40}", commit)) else "invalid" for commit in commits]
    reported_health = value.get("health", "")
    if not isinstance(reported_health, str) or reported_health not in {"", "healthy", "warning", "unhealthy", "maintenance", "drift", "unknown"}:
        reported_health = "invalid"
    last_success = value.get("last_success_at")
    if not isinstance(last_success, int) or isinstance(last_success, bool) or last_success < 0:
        last_success = None
    return {"status": status, "desired_commit": commits[0], "applied_commit": commits[1], "health": reported_health, "last_success_at": last_success}


def _docker_socket_proxy(run: Runner, controller_name: str) -> str:
    protocol = run(["docker", "inspect", "--format", '{{index .Config.Labels "io.randomdevelopment.ci-fleet.network-cleanup-lock"}}', controller_name])
    if protocol.returncode != 0:
        return "unavailable"
    if protocol.stdout.strip() in {"", "<no value>"}:
        return "not_required"
    checked = run(["docker", "exec", controller_name, "/usr/local/bin/ci-fleet-controller", "--check-docker-socket-proxy"])
    return "healthy" if checked.returncode == 0 else "unavailable"


def collect_snapshot(values: dict[str, str], *, root: Path = Path("/"), run: Runner = _run) -> dict[str, Any]:
    docker_root = values.get("CI_FLEET_DOCKER_ROOT", "/var/lib/docker")
    strict = values.get("CI_FLEET_FIRST_LKG") == "1"
    memory, swap_metrics = _memory_details(root, strict=strict)
    available = round(100 * memory["available_bytes"] / max(memory["total_bytes"], 1))
    swap = round(100 * swap_metrics["used_bytes"] / max(swap_metrics["total_bytes"], 1)) if swap_metrics["total_bytes"] else 0
    loads = os.getloadavg()
    docker_ok = run(["docker", "info"]).returncode == 0
    controller_name = values.get("CI_FLEET_CONTROLLER_CONTAINER", "ci-fleet-controller-1")
    instance = values.get("CI_FLEET_INSTANCE", "unknown")
    configured = {"min": int(values.get("CI_FLEET_MIN_RUNNERS", 0)), "max": int(values.get("CI_FLEET_MAX_RUNNERS", 0))}
    controller, effective = _container(run, controller_name, first_lkg=values if strict else None) if docker_ok else ({"state": "missing", "restart_count": 0, "oom_killed": False}, {"min": 0, "max": 0})
    docker_socket_proxy = _docker_socket_proxy(run, controller_name) if docker_ok and controller["state"] == "running" and values.get("CI_FLEET_CONTROLLER_STATE", "active") == "active" else "not_required"
    status = run(["docker", "exec", controller_name, "cat", "/run/ci-fleet/status.json"]) if docker_ok else None
    if status is not None:
        runners, software_version, controller_status_valid = _controller_status(status, instance, configured["max"])
    else:
        runners, software_version, controller_status_valid = {"current": 0, "busy": 0, "maximum": configured["max"]}, "unknown", False
    managed = _managed_resources(run, values=values if strict else None, docker_ok=docker_ok,
                                 stopped=controller if strict and "container_id" in controller else None)
    oom = run(["journalctl", "--dmesg", "--since=-24h", "--grep=Out of memory|Killed process", "--quiet"])
    timer_ages = {"health": 900, "cleanup": 7200, "drift": 3600}
    capacity_installed = (root / "etc/systemd/system/ci-fleet-capacity.timer").is_file()
    if capacity_installed:
        timer_ages["capacity"] = 120
    remote_config = bool(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", values.get("CI_FLEET_CONFIG_REPOSITORY", "")))
    reconciliation = _reconcile_state(root / "var/lib/ci-fleet/reconcile/state.json") if remote_config else None
    if reconciliation and values.get("CI_FLEET_HEALTH_BOOTSTRAP") == "1":
        reconciliation["status"] = "bootstrap"
    if remote_config:
        timer_ages["reconcile"] = 900
    timers = {name: _unit_state(run, f"ci-fleet-{name}.timer", timer=True, max_age_seconds=age, strict=strict)
              for name, age in timer_ages.items()}
    service_units = {"cleanup": "ci-fleet-cleanup.service", "drift": "ci-fleet-drift.service"}
    if strict:
        service_units["health"] = "ci-fleet-health.service"
    if capacity_installed:
        service_units["capacity"] = "ci-fleet-capacity.service"
    if remote_config:
        service_units["reconcile"] = "ci-fleet-reconcile.service"
    services = {name: _unit_state(run, unit, strict=strict) for name, unit in service_units.items()}
    capacity_history = root / "var/lib/ci-fleet/capacity/samples.jsonl"
    capacity_failure = None
    if capacity_installed and _capacity_directory(capacity_history):
        failure = capacity_history.parent / "failure.json"
        if strict:
            # Preserve any failure evidence, including malformed records, for investigation.
            try:
                failure.lstat()
            except FileNotFoundError:
                pass
            else:
                services["capacity"] = "failed"
        else:
            capacity_failure = _capacity_json(failure)
        if capacity_failure is not None:
            services["capacity"] = "failed"
    debian = (root / "etc/debian_version").is_file()
    if strict or debian:
        timers["updates"] = _unit_state(run, "apt-daily-upgrade.timer", timer=True, max_age_seconds=172800, strict=strict)
        services["updates"] = _unit_state(run, "apt-daily-upgrade.service", strict=strict)
    if values.get("CI_FLEET_HEALTH_BOOTSTRAP") == "1":
        # ponytail: activation validates unit installation separately; scheduled runs verify maintenance state after commit.
        timers = {name: "ok" for name in timers}
        services = {name: "ok" for name in services}
    # Storage retention takes a second inventory from Docker's accounting API.
    inventories = 2 if values.get("CI_FLEET_DOCKER_STORAGE_RETENTION") else 1
    marker = "managed " if managed.get("controller") else ""
    expected = [f"FIRST_LKG_INVENTORY {marker}{controller['state']} {controller.get('container_id', '')}".rstrip()] * inventories if strict else None
    stale = _stale_resources(run, instance, docker_ok=docker_ok, expected_inventories=expected,
                             networks=managed.get("networks"))
    if docker_ok and not values.get("CI_FLEET_DOCKER_STORAGE_RETENTION"):
        stale["images"] = _count(run, ["docker", "images", "-q", "--filter", "dangling=true", "--filter", "label=io.randomdevelopment.ci-fleet.managed=true"])
    stale["build_cache"] = _count(run, ["docker", "buildx", "du", "--filter", "until=168h", "--format", "json"]) if docker_ok else None
    docker_network_headroom = _docker_network_headroom(run, values, docker_ok=docker_ok)
    audit = run(["dpkg", "--audit"]) if strict or debian else None
    clock = run(["timedatectl", "show", "--property=NTPSynchronized", "--value"])
    # journalctl --grep returns 1 for no matches. A timeout never proves absence.
    unavailable = strict and (
        oom.returncode not in (0, 1) or bool(oom.stderr) or (oom.returncode == 1 and bool(oom.stdout.strip()))
        or not debian or audit is None or audit.returncode != 0 or bool(audit.stderr) or clock.returncode != 0
        # Even a successful exec with no valid status contradicts a stopped or absent controller.
        or status is None or status.returncode != 1 or bool(status.stdout.strip())
        or managed["running"] != 0 or managed["inactive"] != 0 or stale["containers"] is None
        or values.get("CI_FLEET_HEALTH_BOOTSTRAP") == "1"
    )
    return {
        "observation_failed": unavailable,
        "controller_id": instance,
        "pool_id": values.get("CI_FLEET_POOL", instance),
        "desired_state": values.get("CI_FLEET_CONTROLLER_STATE", "active"),
        "disks": {"root": _disk(str(root), strict=strict),
                  "docker": _disk(str(root / docker_root.lstrip("/")), strict=strict, admission=strict)},
        "cpu": _cpu(root),
        "memory": memory,
        "swap": swap_metrics,
        "load": {"one": loads[0], "five": loads[1], "fifteen": loads[2]},
        "boot_time": _boot_time(root),
        "ssh": _ssh_state(run),
        "software_version": software_version if software_version != "unknown" else values.get("CI_FLEET_ENGINE_REF", "unknown"),
        "runners": runners,
        "controller_status_valid": controller_status_valid,
        "capacity_failure": capacity_failure,
        "memory_available_percent": available,
        "load_per_cpu": loads[2] / max(os.cpu_count() or 1, 1),
        "swap_used_percent": swap if (pressure := _memory_pressure(root)) is None or pressure >= 0.1 else 0,
        "recent_oom": oom.returncode == 0 and bool(oom.stdout.strip()),
        "docker_available": docker_ok,
        "docker_socket_proxy": docker_socket_proxy,
        "controller": controller,
        "configured_capacity": configured,
        "effective_capacity": effective,
        "managed": managed,
        "stale": stale,
        "services": services,
        "timers": timers,
        "pending_reboot": (root / "var/run/reboot-required").exists(),
        "failed_packages": audit is not None and bool(audit.stdout.strip()),
        "clock_synchronized": clock.stdout.strip() == "yes",
        "backup": _backup_state(values, run),
        "reconciliation": reconciliation,
        "docker_network_headroom": docker_network_headroom,
    }


def load_monitoring_config(path: Path) -> dict[str, str]:
    try:
        info = path.lstat()
    except FileNotFoundError:
        return {}
    expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    if not stat.S_ISREG(info.st_mode) or info.st_uid != expected_owner or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError(f"monitoring configuration must be root-owned mode 0600: {path}")
    values: dict[str, str] = {}
    for number, raw in enumerate(path.read_text().splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if not re.fullmatch(r"CI_FLEET_HEALTH_[A-Z0-9_]+=[^\n]*", line):
            raise ValueError(f"invalid monitoring configuration at line {number}")
        key, value = line.split("=", 1)
        values[key] = value
    return values


def _write_report(path: Path, report: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(report, sort_keys=True) + "\n")
    os.chmod(temporary, 0o644)
    temporary.replace(path)


CAPACITY_RETENTION_SECONDS = 8 * 24 * 60 * 60
CAPACITY_MAX_SAMPLES = 24000
CAPACITY_COMPACT_SAMPLES = 26000


def _quantity_bytes(value: str) -> int:
    match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)\s*([KMGT]?i?B)", value.strip(), re.IGNORECASE)
    if not match:
        raise ValueError("invalid Docker memory quantity")
    units = {"b": 1, "kb": 1000, "mb": 1000**2, "gb": 1000**3, "tb": 1000**4,
             "kib": 1024, "mib": 1024**2, "gib": 1024**3, "tib": 1024**4}
    return round(float(match.group(1)) * units[match.group(2).lower()])


def _runner_capacity(run: Runner, instance: str) -> list[dict[str, int | float]]:
    result = run(["docker", "ps", "-q", "--filter", "label=io.randomdevelopment.ci-fleet.managed=true",
                  "--filter", "label=io.randomdevelopment.ci-fleet.kind=runner",
                  "--filter", f"label=io.randomdevelopment.ci-fleet.instance={instance}"])
    if result.returncode != 0:
        raise ValueError("managed runner discovery failed")
    ids = [value for value in result.stdout.splitlines() if re.fullmatch(r"[0-9a-f]{12,64}", value)]
    if not ids:
        return []
    result = run(["docker", "stats", "--no-stream", "--format", "{{.CPUPerc}}\t{{.MemUsage}}", *ids])
    if result.returncode != 0:
        raise ValueError("managed runner stat collection failed")
    metrics = []
    for line in result.stdout.splitlines():
        try:
            cpu, memory = line.split("\t", 1)
            used, limit = memory.split("/", 1)
            cpu_percent = float(cpu.removesuffix("%"))
            if not math.isfinite(cpu_percent) or cpu_percent < 0:
                raise ValueError
            metrics.append({"cpu_percent": cpu_percent, "memory_used_bytes": _quantity_bytes(used), "memory_limit_bytes": _quantity_bytes(limit)})
        except ValueError as error:
            raise ValueError("managed runner stat output is invalid") from error
    if len(metrics) != len(ids):
        raise ValueError("managed runner stat output is incomplete")
    return metrics


def _capacity_directory(path: Path, *, create: bool = False) -> bool:
    expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    for ancestor in reversed(path.absolute().parent.parents):
        if ancestor.is_symlink():
            raise ValueError("capacity history ancestor must not be a symlink")
    try:
        parent = path.parent.lstat()
    except FileNotFoundError:
        if not create:
            return False
        path.parent.mkdir(parents=True, mode=0o700)
        parent = path.parent.lstat()
    if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != expected_owner or stat.S_IMODE(parent.st_mode) != 0o700:
        raise ValueError("capacity history directory must be root-owned mode 0700")
    return True


def _capacity_json(path: Path) -> Any:
    expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_uid != expected_owner or stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("capacity metadata must be root-owned mode 0600")
    return json.loads(path.read_text())


def _write_capacity_json(path: Path, value: Any) -> None:
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, separators=(",", ":"), sort_keys=True) + "\n")
    os.chmod(temporary, 0o600)
    temporary.replace(path)


@contextmanager
def _capacity_lock(path: Path):
    _capacity_directory(path, create=True)
    descriptor = os.open(path.parent / "lock", os.O_CREAT | os.O_NOFOLLOW | os.O_RDWR, 0o600)
    with os.fdopen(descriptor, "r+") as lock:
        info = os.fstat(lock.fileno())
        expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
        if not stat.S_ISREG(info.st_mode) or info.st_uid != expected_owner or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("capacity lock must be root-owned mode 0600")
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def _capacity_state(path: Path, timestamp: int, *, create: bool = False) -> tuple[list[dict[str, Any]], bool]:
    expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    if not _capacity_directory(path, create=create):
        return [], False
    retained = deque(maxlen=CAPACITY_COMPACT_SAMPLES)
    dirty = False
    try:
        info = path.lstat()
    except FileNotFoundError:
        info = None
    if info is not None:
        if not stat.S_ISREG(info.st_mode) or info.st_uid != expected_owner or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("capacity history must be root-owned mode 0600")
        with path.open(encoding="utf-8") as stream:
            for line in stream:
                try:
                    previous = json.loads(line)
                    observed_at = max(timestamp, previous["timestamp"]) if isinstance(previous, dict) and type(previous.get("timestamp")) is int else timestamp
                    if _sample_values(previous, observed_at, retention_seconds=CAPACITY_RETENTION_SECONDS) is not None:
                        retained.append(previous)
                    else:
                        dirty = True
                except (KeyError, TypeError, ValueError, json.JSONDecodeError):
                    dirty = True
    return list(retained), dirty or len(retained) == CAPACITY_COMPACT_SAMPLES


def _write_capacity(path: Path, samples: list[dict[str, Any]]) -> None:
    temporary = path.with_suffix(".tmp")
    with temporary.open("w", encoding="utf-8") as stream:
        stream.writelines(json.dumps(value, separators=(",", ":"), sort_keys=True) + "\n" for value in samples)
    os.chmod(temporary, 0o600)
    temporary.replace(path)


def _append_capacity(path: Path, sample: dict[str, Any]) -> None:
    with path.open("a", encoding="utf-8") as stream:
        stream.write(json.dumps(sample, separators=(",", ":"), sort_keys=True) + "\n")
    os.chmod(path, 0o600)


def _update_cpu_baseline(path: Path, timestamp: int, cpu: dict[str, Any]) -> dict[str, int] | None:
    baseline = path.with_suffix(path.suffix + ".cpu")
    expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    previous = None
    if baseline.exists():
        info = baseline.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != expected_owner or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("capacity CPU baseline must be root-owned mode 0600")
        try:
            value = json.loads(baseline.read_text())
            if set(value) != {"timestamp", "total_ticks", "idle_ticks"} or any(type(value[name]) is not int or value[name] < 0 for name in value):
                raise ValueError
            if value["idle_ticks"] > value["total_ticks"]:
                raise ValueError
            previous = value
        except (TypeError, ValueError, json.JSONDecodeError) as error:
            raise ValueError("capacity CPU baseline is invalid") from error
    current = {"timestamp": timestamp, "total_ticks": cpu.get("total_ticks"), "idle_ticks": cpu.get("idle_ticks")}
    if any(type(current[name]) is not int or current[name] < 0 for name in current) or current["idle_ticks"] > current["total_ticks"]:
        raise ValueError("current CPU counters are invalid")
    _write_capacity_json(baseline, current)
    if previous and 0 < timestamp - previous["timestamp"] <= 120 and current["total_ticks"] >= previous["total_ticks"] and current["idle_ticks"] >= previous["idle_ticks"]:
        return previous
    return None


def record_capacity(path: Path, snapshot: dict[str, Any], *, run: Runner = _run, now: int | None = None, cached: bool = False) -> bool:
    timestamp = int(time.time() if now is None else now)
    _capacity_directory(path, create=True)
    index_path = path.with_suffix(path.suffix + ".index")
    index = _capacity_json(index_path) if cached else None
    size = path.lstat().st_size if path.exists() else 0
    expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
    if path.exists() or path.is_symlink():
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != expected_owner or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("capacity history must be root-owned mode 0600")
    if (isinstance(index, dict) and set(index) == {"checked_at", "count", "size", "expires_at"}
            and all(type(value) is int and value >= 0 for value in index.values())
            and 0 <= timestamp - index["checked_at"] < 3600 and timestamp < index["expires_at"]
            and index["size"] == size and index["count"] < CAPACITY_COMPACT_SAMPLES):
        retained, dirty = [], False
    else:
        retained, dirty = _capacity_state(path, timestamp, create=True)
        index = {"checked_at": timestamp, "count": len(retained), "size": size,
                 "expires_at": min((sample["timestamp"] + CAPACITY_RETENTION_SECONDS + 1 for sample in retained), default=timestamp + 3600)}
    cpu = snapshot["cpu"]
    previous_host = _update_cpu_baseline(path, timestamp, cpu)
    runners = _runner_capacity(run, snapshot["controller_id"]) if snapshot.get("runners", {}).get("current", 0) >= 1 else []
    if not runners:
        if dirty:
            _write_capacity(path, retained[-CAPACITY_MAX_SAMPLES:])
            index["count"] = min(len(retained), CAPACITY_MAX_SAMPLES)
        if cached:
            index["size"] = path.stat().st_size if path.exists() else 0
            _write_capacity_json(index_path, index)
        return False
    pool_id = snapshot.get("pool_id", snapshot["controller_id"])
    memory = snapshot["memory"]
    host = {
        "memory_used_bytes": memory["total_bytes"] - memory["available_bytes"],
        "swap_used_bytes": snapshot["swap"]["used_bytes"],
        "disk_used_bytes": {name: value["used_bytes"] for name, value in snapshot["disks"].items()},
        "inode_used": {name: value["inode_used"] for name, value in snapshot["disks"].items()},
        "cpu_total_ticks": cpu["total_ticks"],
        "cpu_idle_ticks": cpu["idle_ticks"],
    }
    if previous_host:
        total_delta = cpu["total_ticks"] - previous_host["total_ticks"]
        idle_delta = cpu["idle_ticks"] - previous_host["idle_ticks"]
        if total_delta > 0 and 0 <= idle_delta <= total_delta:
            host["cpu_percent"] = round(100 * (total_delta - idle_delta) / total_delta, 1)
    sample = {"timestamp": timestamp, "pool": pool_id, "host": host, "runners": runners}
    if _sample_values(sample, timestamp) is None:
        raise ValueError("capacity sample is invalid")
    if dirty:
        _write_capacity(path, (retained + [sample])[-CAPACITY_MAX_SAMPLES:])
        index["count"] = min(len(retained) + 1, CAPACITY_MAX_SAMPLES)
    else:
        _append_capacity(path, sample)
        index["count"] += 1
    if cached:
        index["size"] = path.stat().st_size
        _write_capacity_json(index_path, index)
    return True


def _percentiles(values: list[int | float]) -> dict[str, int | float] | None:
    if not values:
        return None
    ordered = sorted(values)
    return {name: ordered[max(0, math.ceil(len(ordered) * percentile) - 1)] for name, percentile in (("p50", 0.50), ("p95", 0.95))}


def _sample_values(sample: Any, timestamp: int, *, retention_seconds: int = 7 * 24 * 60 * 60) -> tuple[str, dict[str, list[int | float]], int] | None:
    if not isinstance(sample, dict) or set(sample) != {"timestamp", "pool", "host", "runners"}:
        return None
    if type(sample["timestamp"]) is not int or not timestamp - retention_seconds <= sample["timestamp"] <= timestamp:
        return None
    if not isinstance(sample["pool"], str) or not re.fullmatch(r"[A-Za-z0-9._-]+", sample["pool"]):
        return None
    host, runners = sample["host"], sample["runners"]
    required_host = {"memory_used_bytes", "swap_used_bytes", "disk_used_bytes", "inode_used", "cpu_total_ticks", "cpu_idle_ticks"}
    if not isinstance(host, dict) or not required_host <= set(host) <= required_host | {"cpu_percent"} or not isinstance(runners, list):
        return None
    total_ticks, idle_ticks = host["cpu_total_ticks"], host["cpu_idle_ticks"]
    if any(type(value) is not int or value < 0 for value in (total_ticks, idle_ticks)) or idle_ticks > total_ticks:
        return None
    values: dict[str, list[int | float]] = {}
    for name in ("memory_used_bytes", "swap_used_bytes"):
        if type(host[name]) is not int or host[name] < 0:
            return None
        values[f"host_{name}"] = [host[name]]
    if "cpu_percent" in host:
        if type(host["cpu_percent"]) not in (int, float) or not math.isfinite(host["cpu_percent"]) or not 0 <= host["cpu_percent"] <= 100:
            return None
        values["host_cpu_percent"] = [host["cpu_percent"]]
    for kind in ("disk_used_bytes", "inode_used"):
        if not isinstance(host[kind], dict):
            return None
        for name, value in host[kind].items():
            if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", name) or type(value) is not int or value < 0:
                return None
            values[f"host_{kind}_{name}"] = [value]
    if runners:
        values["runner_cpu_percent"] = cpu_values = []
        values["runner_memory_used_bytes"] = used_values = []
        values["runner_memory_limit_bytes"] = limit_values = []
    for runner in runners:
        if not isinstance(runner, dict) or runner.keys() != {"cpu_percent", "memory_used_bytes", "memory_limit_bytes"}:
            return None
        cpu, used, limit = runner["cpu_percent"], runner["memory_used_bytes"], runner["memory_limit_bytes"]
        if type(cpu) not in (int, float) or not math.isfinite(cpu) or cpu < 0:
            return None
        if type(used) is not int or used < 0 or type(limit) is not int or limit < 0:
            return None
        cpu_values.append(cpu)
        used_values.append(used)
        limit_values.append(limit)
    return sample["pool"], values, len(runners)


def capacity_report(path: Path, *, now: int | None = None) -> dict[str, Any]:
    timestamp = int(time.time() if now is None else now)
    pools: dict[str, dict[str, Any]] = {}
    samples, _ = _capacity_state(path, timestamp)
    for sample in samples:
        parsed = _sample_values(sample, timestamp)
        if parsed is None:
            continue
        pool_name, sample_values, runner_count = parsed
        pool = pools.setdefault(pool_name, {"samples": 0, "runner_observations": 0, "values": {}})
        pool["samples"] += 1
        pool["runner_observations"] += runner_count
        for name, observed in sample_values.items():
            pool["values"].setdefault(name, []).extend(observed)
    for pool in pools.values():
        pool["metrics"] = {name: _percentiles(values) for name, values in sorted(pool.pop("values").items())}
    return {"schema_version": 1, "generated_at": timestamp, "period_seconds": 7 * 24 * 60 * 60, "pools": pools}


def collect_capacity_snapshot(values: dict[str, str], *, root: Path = Path("/"), run: Runner = _run) -> dict[str, Any]:
    instance = values.get("CI_FLEET_INSTANCE", "")
    if not re.fullmatch(r"[A-Za-z0-9._-]+", instance):
        raise ValueError("controller identity is invalid")
    docker_root_result = run(["docker", "info", "--format", "{{.DockerRootDir}}"])
    docker_root = docker_root_result.stdout.strip()
    if docker_root_result.returncode != 0 or not docker_root.startswith("/"):
        raise ValueError("Docker root directory is unavailable")
    runners = run(["docker", "ps", "-q", "--filter", "label=io.randomdevelopment.ci-fleet.managed=true",
                   "--filter", "label=io.randomdevelopment.ci-fleet.kind=runner",
                   "--filter", f"label=io.randomdevelopment.ci-fleet.instance={instance}"])
    if runners.returncode != 0:
        raise ValueError("managed runner discovery failed")
    current = len([value for value in runners.stdout.splitlines() if re.fullmatch(r"[0-9a-f]{12,64}", value)])
    memory, swap = _memory_details(root, strict=True)
    return {
        "controller_id": instance,
        "pool_id": values.get("CI_FLEET_POOL", instance),
        "cpu": _cpu(root),
        "memory": memory,
        "swap": swap,
        "disks": {"root": _disk(str(root), strict=True), "docker": _disk(str(root / docker_root.lstrip("/")), strict=True)},
        "runners": {"current": current},
    }


def _send_status(
    values: dict[str, str],
    report: dict[str, Any],
    *,
    now: int | None = None,
    nonce: str | None = None,
    opener: Callable[..., Any] | None = None,
) -> int:
    url = values.get("CI_FLEET_HEALTH_STATUS_URL")
    if not url:
        return 0
    try:
        parsed = urllib.parse.urlsplit(url)
        parsed.port
    except ValueError:
        return 1
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password or parsed.path != "/v1/status" or parsed.query or parsed.fragment:
        return 1
    key_file = values.get("CI_FLEET_HEALTH_STATUS_KEY_FILE")
    if not key_file:
        return 1
    try:
        owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
        key = read_status_key(Path(key_file), owner)
    except (OSError, ValueError):
        return 1
    body = json.dumps(report, separators=(",", ":"), sort_keys=True).encode()
    if len(body) > 32_768:
        return 1
    generated_at = int(now if now is not None else time.time())
    request = urllib.request.Request(
        url,
        data=body,
        headers=sign_headers(report["controller"]["id"], body, key, timestamp=generated_at, nonce=nonce or secrets.token_hex(16)),
        method="POST",
    )
    return _post(request, opener)


def _post(request: urllib.request.Request, opener: Callable[..., Any] | None) -> int:
    try:
        transport = opener or urllib.request.build_opener(_NoRedirect).open
        with transport(request, timeout=10) as response:
            return 0 if 200 <= response.status < 300 else 1
    except (OSError, ValueError, http.client.HTTPException):
        return 1


def _send_heartbeat(
    values: dict[str, str],
    report: dict[str, Any],
    *,
    opener: Callable[..., Any] | None = None,
) -> int:
    url = values.get("CI_FLEET_HEALTH_HEARTBEAT_URL")
    if not url:
        return 0
    try:
        parsed = urllib.parse.urlsplit(url)
        parsed.port
    except ValueError:
        return 2
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
        return 2
    headers = {"Content-Type": "application/json"}
    token_file = values.get("CI_FLEET_HEALTH_HEARTBEAT_TOKEN_FILE")
    if token_file:
        path = Path(token_file)
        try:
            info = path.stat()
            expected_owner = os.getuid() if os.environ.get("CI_FLEET_TESTING") == "1" else 0
            if info.st_uid != expected_owner or stat.S_IMODE(info.st_mode) & 0o077:
                return 2
            headers["Authorization"] = f"Bearer {path.read_text().strip()}"
        except OSError:
            return 2
    request = urllib.request.Request(url, data=json.dumps(report).encode(), headers=headers, method="POST")
    return _post(request, opener)


def _local(args: argparse.Namespace) -> int:
    environment = dict(os.environ)
    values = dict(environment)
    config_invalid = False
    try:
        values.update(load_monitoring_config(args.monitoring_config))
        thresholds = thresholds_from(values)
    except (OSError, UnicodeError, ValueError):
        if environment.get("CI_FLEET_FIRST_LKG") == "1" or environment.get("CI_FLEET_STATUS_REPORTING_REQUIRED") != "1":
            raise
        config_invalid = True
        values = environment
        thresholds = thresholds_from(values)
    snapshot = collect_snapshot(values)
    report = evaluate(snapshot, thresholds)
    now = int(time.time())
    report["timestamp"] = now
    delivery = 0
    if environment.get("CI_FLEET_HEALTH_SUPPRESS_DELIVERY") != "1":
        if config_invalid:
            delivery = 1
            reporting_state = "failed"
        elif values.get("CI_FLEET_HEALTH_STATUS_URL") or values.get("CI_FLEET_STATUS_REPORTING_REQUIRED") == "1":
            delivery = (
                _send_status(values, build_status_report(snapshot, report, generated_at=now), now=now)
                if values.get("CI_FLEET_HEALTH_STATUS_URL") else 1
            )
            reporting_state = "failed" if delivery else "delivered"
        else:
            reporting_state = "not_configured"
            delivery = _send_heartbeat(values, report)
        report["status_reporting"] = {
            "state": reporting_state,
            "config_commit": values.get("CI_FLEET_CONFIG_REF"),
            "observed_at": int(time.time()),
        }
    if delivery:
        severity = "critical" if delivery == 2 else "warning"
        report["checks"].append({"id": "status_delivery", "status": severity})
        if delivery > report["exit_code"]:
            report["status"], report["exit_code"] = ("unhealthy", 2) if delivery == 2 else ("warning", 1)
    _write_report(args.output, report)
    if snapshot.get("capacity_failure") is not None and delivery == 0 and values.get("CI_FLEET_HEALTH_BOOTSTRAP") != "1":
        history = Path("/var/lib/ci-fleet/capacity/samples.jsonl")
        if os.environ.get("CI_FLEET_TESTING") == "1":
            history = Path(os.environ.get("CI_FLEET_ROOT_PREFIX", "/")) / "var/lib/ci-fleet/capacity/samples.jsonl"
        with _capacity_lock(history):
            failure = history.parent / "failure.json"
            if _capacity_json(failure) == snapshot["capacity_failure"]:
                failure.unlink()
    print(json.dumps(report, sort_keys=True) if args.json else render_human(report))
    return int(report["exit_code"])


def _heartbeats(args: argparse.Namespace) -> int:
    config = json.loads(args.config.read_text())
    records = {}
    for controller in config["controllers"]:
        path = args.input_dir / f"{controller}.json"
        if path.exists():
            records[controller] = json.loads(path.read_text())
    report = evaluate_heartbeats(config["controllers"], records, now=int(time.time()), grace_seconds=args.grace_seconds)
    print(json.dumps(report, sort_keys=True) if args.json else "\n".join(f'{host["status"].upper()} controller={host["controller"]}' for host in report["hosts"]))
    return int(report["exit_code"])


def _capacity(args: argparse.Namespace) -> int:
    print(json.dumps(capacity_report(args.history), indent=2, sort_keys=True))
    return 0


def _capacity_sample(args: argparse.Namespace) -> int:
    with _capacity_lock(args.history):
        try:
            clock = _run(["timedatectl", "show", "--property=NTPSynchronized", "--value"])
            if clock.returncode != 0 or clock.stdout.strip() != "yes":
                raise ValueError("capacity sampling requires a synchronized clock")
            snapshot = collect_capacity_snapshot(dict(os.environ), root=args.root)
            recorded = record_capacity(args.history, snapshot, cached=True)
        except (OSError, ValueError, KeyError):
            _write_capacity_json(args.history.parent / "failure.json", {"timestamp": int(time.time()), "event": secrets.token_hex(16)})
            raise
    print(f"CAPACITY_SAMPLE recorded={str(recorded).lower()}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Redacted ci-fleet host health")
    commands = parser.add_subparsers(dest="command", required=True)
    local = commands.add_parser("local")
    local.add_argument("--json", action="store_true")
    local.add_argument("--monitoring-config", type=Path, default=Path("/etc/ci-fleet/monitoring.env"))
    local.add_argument("--output", type=Path, default=Path("/var/lib/ci-fleet/health/latest.json"))
    local.set_defaults(handler=_local)
    heartbeats = commands.add_parser("heartbeats")
    heartbeats.add_argument("--config", type=Path, required=True)
    heartbeats.add_argument("--input-dir", type=Path, required=True)
    heartbeats.add_argument("--grace-seconds", type=int, default=900)
    heartbeats.add_argument("--json", action="store_true")
    heartbeats.set_defaults(handler=_heartbeats)
    capacity = commands.add_parser("capacity-report")
    capacity.add_argument("--history", type=Path, default=Path("/var/lib/ci-fleet/capacity/samples.jsonl"))
    capacity.set_defaults(handler=_capacity)
    sample = commands.add_parser("capacity-sample")
    sample.add_argument("--history", type=Path, default=Path("/var/lib/ci-fleet/capacity/samples.jsonl"))
    sample.add_argument("--root", type=Path, default=Path("/"))
    sample.set_defaults(handler=_capacity_sample)
    args = parser.parse_args()
    try:
        return args.handler(args)
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as error:
        print(f"CRITICAL health_configuration_invalid: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
