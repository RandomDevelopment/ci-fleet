#!/usr/bin/env python3
"""Collect a private worker sample or evaluate saved reliability observations offline."""

import argparse
import hashlib
import json
import re
import time
from pathlib import Path

import endpoint_snapshot as snapshot
import endpoint_snapshot_sources as sources
import observe_admission as admission
from endpoint_snapshot import integer, token
from observe_admission import positive

WINDOW = 600
GAP = 120
DEFERRALS = ("network_cleanup_deferred", "storage_cleanup_deferred")
ACTIONS = {
    "restart_storm": "Check controller exits and OOM evidence before considering recovery.",
    "listener_failures": "Inspect the local listener error class and last successful poll.",
    "capacity_mismatch": "Compare reviewed limits, applied lifecycle and running controller settings.",
    "network_reserve": "Check subnet use and scoped cleanup guards. Preserve the reserve.",
    "network_cleanup_deferred": "Review network maintenance guards and remaining subnets.",
    "storage_cleanup_deferred": "Review storage maintenance guards and disk admission.",
    "queue_stalled": "Compare the exact attempts with admission, listener polls and recent assignments.",
}


def fresh(at, now, age=GAP):
    return positive(at) and 0 <= now - at <= age


def optional(read, *args, **kwargs):
    try:
        return read(*args, **kwargs)
    except (ValueError, OSError):
        return None


def measurement(value):
    if not integer(value):
        raise ValueError
    return value


def worker_sample(controller, root=Path("/")):
    if not token(controller):
        raise ValueError
    installation = sources._protected_document(root, "installation")
    snapshot.project_installation(installation or {}, controller, int(time.time()))
    per_runner = installation.get("docker_networks_per_runner")
    if installation["docker_network_policy_configured"] and not positive(per_runner):
        raise ValueError
    docs = {"installation": installation, "rendered": optional(sources._protected_document, root, "rendered"),
            "health": optional(sources._protected_document, root, "health")}
    docs["boot"] = optional(sources._boot, root)
    docs["cleanup_diagnostics"] = optional(sources._diagnostic_file, root, cleanup=True)
    runtime = optional(sources._inspect_controller, controller, 5)
    docs["controller"] = optional(sources._docker_status) if runtime and runtime["state"] == "running" else None
    now = int(time.time())
    view = snapshot.build_snapshot(controller, docs, {}, now=now)
    fields = view["sources"]
    installed = snapshot.require_observed(fields["installation"])
    if view["clock_state"] != "synchronized" or not fresh(fields["health"]["observed_at"], now, 360):
        raise ValueError
    result = {"controller": controller, "observed_at": now, "commit": installed["applied_commit"],
              "pool": installed["pool"], "state": installed["policy_state"],
              "configured": installed["reviewed_maximum"], "ready": False}
    cleanup = fields["cleanup_failures"]["data"].get("failures")
    if cleanup is not None:
        result["cleanup"] = {key: cleanup[key]["last_at"] for key in DEFERRALS if key in cleanup}
    if runtime:
        identity = runtime["id"]
        result.update(generation=hashlib.sha256(identity.encode()).hexdigest(), restarts=measurement(runtime["restarts"]))
        # The controller writes terminal listener errors to stderr. Never export the lines.
        logs = optional(sources._command_output, ["docker", "--host", "unix:///var/run/docker.sock",
                        "logs", "--since", str(now - WINDOW), "--until", str(now), identity],
                        timeout_seconds=5, stderr_only=True)
        if logs is not None:
            result["listener_failures"] = sum(line.startswith(b"listener: ") for line in logs.splitlines())
    health = {row["id"]: row for row in docs["health"]["checks"] if "state" not in row or row["id"] != "capacity"}
    result["health_at"] = fields["health"]["observed_at"]
    if "capacity" in health:
        result["effective"] = measurement(health["capacity"]["effective"]["max"])
        network = health.get("docker_network_headroom")
        if network and installed["network_policy_configured"]:
            result["network"] = {
                "free": measurement(network["free"]), "reserve": measurement(network["reserve"]),
                "per_runner": per_runner,
            }
        elif not installed["network_policy_configured"]:
            result["network"] = None
    live = fields["controller"]
    if fresh(live["observed_at"], now):
        counts = live["data"]
        result.update(current=counts["current"], busy=counts["busy"], controller_at=live["observed_at"])
        if counts["maximum"] != result["configured"]:
            result["effective"] = counts["maximum"]
        disk = docs["controller"].get("disk_admission", {})
        result.update(labels=fields["configuration"]["data"].get("routing_labels"),
                      poll_at=fields["enrollment_listener"]["observed_at"])
        if disk.get("state") == "ready" and fresh(disk.get("observed_at"), live["observed_at"], 75):
            result["disk_at"] = disk["observed_at"]
        result["ready"] = (fresh(result["poll_at"], now)
                           and fresh(result.get("disk_at"), now, 75)
                           and all(health[key]["status"] == "ok" for key in ("controller", "capacity", "docker"))
                           and all(health[key]["status"] == "ok" for key in
                                   ("docker_socket_proxy", "docker_default_bridge") if key in health))
    return result


def worker_checks(worker, label, now, alerts):
    configured, effective = worker.get("configured"), worker.get("effective")
    current, busy = worker.get("current"), worker.get("busy")
    slots = None
    if positive(configured) and integer(effective):
        if configured != effective:
            alerts.append("capacity_mismatch")
        elif integer(current) and integer(busy) and busy <= current <= effective and worker.get("ready") is True:
            status = worker.get("controller_at")
            if (fresh(status, worker["observed_at"]) and fresh(status, now)
                    and fresh(worker.get("poll_at"), status) and fresh(worker.get("poll_at"), now)
                    and fresh(worker.get("disk_at"), status, 75) and fresh(worker.get("disk_at"), now, 75)
                    and snapshot.labels(worker.get("labels")) and label in worker["labels"]):
                slots = effective - current
    network = worker.get("network", {})
    if network is not None:
        free, reserve, cost = (network.get(key) for key in ("free", "reserve", "per_runner"))
        if not (integer(free) and positive(reserve) and positive(cost)):
            slots = None
        elif free < reserve + cost:
            alerts.append("network_reserve")
            if slots is not None:
                slots = 0
        elif slots is not None:
            slots = max(0, min(effective, (free - reserve) // cost) - current)
    for key in DEFERRALS:
        if fresh(worker.get("cleanup", {}).get(key), now, WINDOW) and worker["cleanup"][key] <= worker["observed_at"]:
            alerts.append(key)
    failures = worker.get("listener_failures")
    if integer(failures) and failures >= 3:
        alerts.append("listener_failures")
    return slots


def queue(policy, label, sample, now, known_assignments):
    at = sample["observed_at"]
    if (sample.get("coverage") != "complete" or sample.get("routing_verified") is not True
            or not isinstance(sample.get("jobs"), list) or not isinstance(sample.get("admission"), dict)
            or not fresh(sample["admission"].get("observed_at"), at, admission.MAX_AGE - 1)
            or admission.replay_policy(policy, sample["admission"], now)["status"] != "match"):
        return None, 0
    seen, waiting, assigned = {}, {}, set()
    for report in sample["jobs"]:
        job = report.get("job", {})
        key = (report.get("repository"), report.get("run_id"), report.get("run_attempt"), report.get("job_id"))
        observed = report.get("observed_at")
        if (report.get("source") != "github_attempt_jobs_rest" or report.get("status") != "observed"
                or type(report.get("schema_version")) is not int or report["schema_version"] != 1 or not fresh(observed, at)
                or not fresh(observed, now)
                or key[0] not in policy.repositories or not all(map(positive, key[1:]))
                or not positive(report.get("expected_group_id")) or report["expected_group_id"] != policy.group_id
                or report.get("expected_label") != label
                or job.get("only_expected_label") is not True or job.get("has_expected_label") is not True
                or not snapshot.commit(job.get("head_sha")) or key in seen and report != seen[key]):
            return None, 0
        seen[key] = report
        if job.get("status") not in admission.JOB_STATES:
            return None, 0
        if job.get("assignment") == "expected_group" and positive(job.get("runner_id")):
            assigned.add(key)
            continue
        if job.get("assignment") != "unassigned" or "runner_id" in job or job["status"] == "in_progress":
            return None, 0
        if job.get("status") == "queued":
            created = job.get("created_at")
            if not positive(created) or created > observed:
                return None, 0
            waiting[(*key, job["head_sha"], created)] = observed
    progress = max((seen[key]["observed_at"] for key in assigned - known_assignments), default=0)
    known_assignments.update(assigned)
    return waiting, progress


def restart_increase(workers, now):
    latest = workers[-1]
    count, generation = latest.get("restarts"), latest.get("generation")
    if not integer(count) or not isinstance(generation, str) or not re.fullmatch("[0-9a-f]{64}", generation):
        return None
    baseline, end = count, latest["observed_at"]
    increase = None
    for worker in reversed(workers[:-1]):
        stamp, earlier = worker.get("observed_at"), worker.get("restarts")
        if not worker or worker.get("generation") is None:
            continue
        if not fresh(stamp, now, WINDOW) or stamp > end or worker["generation"] != generation:
            break
        if stamp == end:
            if integer(earlier) and earlier == baseline:
                continue
            break
        if not integer(earlier):
            continue
        if earlier > baseline:
            break
        baseline, end = earlier, stamp
        increase = count - baseline
    return increase


def evaluate(policy, controller, label, samples, now):
    if (not token(controller) or not token(label) or label not in policy.routing_labels
            or not isinstance(samples, list) or not samples):
        raise ValueError
    since, previous, workers = {}, 0, []
    capacity_times = {}
    known_assignments = set()
    last_assignment = 0
    for index, sample in enumerate(samples):
        at = sample["observed_at"]
        if not positive(at) or not previous < at <= now:
            raise ValueError
        check_at = now if index == len(samples) - 1 else at
        if not fresh(at, check_at):
            raise ValueError
        worker = sample.get("worker") or {}
        stamp = worker.get("observed_at")
        if (not fresh(stamp, at) or not fresh(stamp, check_at)
                or not fresh(worker.get("health_at"), stamp, 360) or not fresh(worker.get("health_at"), check_at, 360)
                or worker.get("controller") != controller or worker.get("commit") != policy.commit
                or worker.get("pool") != policy.pool or worker.get("state") != "active"):
            worker = {}
        workers.append(worker)
        alerts = []
        slots = worker_checks(worker, label, check_at, alerts)
        waiting, progress = queue(policy, label, sample, check_at, known_assignments)
        last_assignment = max(last_assignment, progress)
        if at - previous > GAP or progress:
            since = {}
        previous = at
        if slots and waiting:
            # A new collection can carry an older controller status or disk measurement.
            times = {key: worker[key] for key in ("observed_at", "controller_at", "poll_at", "disk_at")}
            if any(not 0 <= value - capacity_times.get(key, value) <= GAP for key, value in times.items()):
                since = {}
            capacity_times = times
            end = min(times.values())
            ongoing = {}
            for key, observed in waiting.items():
                start = max(stamp, observed, last_assignment)
                if key in since and 0 <= observed - since[key][1] <= GAP:
                    start = since[key][0]
                ongoing[key] = (start, observed)
            since = ongoing
            if any(min(end, last) - start >= WINDOW for start, last in since.values()):
                alerts.append("queue_stalled")
        else:
            since = {}
            capacity_times = {}
    increase = restart_increase(workers, now)
    if increase is not None and increase >= 3:
        alerts.append("restart_storm")
    pending = sample.get("pending_without_jobs") if sample.get("coverage") == "complete" else None
    network = worker.get("network")
    if isinstance(network, dict) and all(integer(network.get(k)) for k in ("free", "reserve", "per_runner")):
        network = {k: network[k] for k in ("free", "reserve", "per_runner")}
    else:
        network = None
    result = {"schema_version": 1, "observed_at": previous, "alerts": alerts,
              "actions": [ACTIONS[code] for code in alerts],
              "queued": len(waiting) if waiting is not None else None,
              "oldest_queue_seconds": max((now - key[-1] for key in waiting or {}), default=None),
              "pending_without_jobs": pending if integer(pending) else None,
              "slots": slots, "network": network,
              "restart_increase": increase}
    for key in ("configured", "effective", "current", "busy", "listener_failures"):
        result[key] = worker[key] if integer(worker.get(key)) else None
    result["unknown"] = [key for key in ("queued", "slots", "listener_failures", "restart_increase")
                         if result[key] is None]
    if not isinstance(worker.get("cleanup"), dict):
        result["unknown"].append("cleanup")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("worker").add_argument("--controller", required=True)
    report = commands.add_parser("report")
    for name in ("controller", "commit", "pool", "label"):
        report.add_argument("--" + name, required=True)
    report.add_argument("--group-id", type=int, required=True)
    report.add_argument("--config-repo", type=Path, required=True)
    report.add_argument("--history", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.command == "worker":
            result = worker_sample(args.controller)
        else:
            policy = admission.load_policy(args.config_repo, args.commit, args.pool, args.group_id)
            with args.history.open("rb") as stream:
                history = admission.document(stream.read(admission.MAX_BODY + 1), "invalid_report")
            result = evaluate(policy, args.controller, args.label, history["samples"], int(time.time()))
    except (ValueError, OSError, TypeError, KeyError, AttributeError):
        print('{"status":"unavailable"}')
        return 2
    print(json.dumps(result, sort_keys=True))
    return 1 if result.get("alerts") else 2 if result.get("unknown") else 0


if __name__ == "__main__":
    raise SystemExit(main())
