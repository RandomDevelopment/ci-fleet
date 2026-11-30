"""Allowlisted failure details shared by the snapshot producer and worker views."""

CONTROLLER_CODES = {
    "github_auth_configuration", "github_auth_rejected", "github_enrollment_failed", "scale_set_mismatch",
    "controller_docker_unavailable", "runner_image_unverified", "disk_admission_blocked",
    "disk_admission_unknown", "subnet_inspection_unavailable", "subnet_reserve", "subnet_exhausted",
    "runner_creation_deferred", "runner_exit", "runner_cleanup_failed",
}
CLEANUP_CODES = {
    "network_cleanup_deferred", "storage_cleanup_deferred", "cleanup_result_uncertain", "cleanup_failed",
}
HOST_CODES = {"docker_unavailable", "docker_proxy_unavailable", "cleanup_unit_unverified"}

DOCS = "https://github.com/RandomDevelopment/ci-fleet/blob/main/docs/"
ISSUES = "https://github.com/RandomDevelopment/ci-fleet/issues/"
ENROLLMENT = DOCS + "GITHUB-APP-SETUP.md"
MAINTENANCE = DOCS + "HOST-MAINTENANCE.md"
UPGRADES = DOCS + "DESIRED-STATE.md#check-upgrade-roll-back-and-remove"

# Only these literals and validated evidence fields enter the diagnostic export.
CATALOG = {
    "github_auth_configuration": ("GitHub App", "GitHub App credentials could not be read or initialized.", ENROLLMENT),
    "github_auth_rejected": ("GitHub App", "GitHub rejected authentication for the controller.", ENROLLMENT),
    "github_enrollment_failed": ("Scale set", "A scale-set request or session setup failed. Authentication is unverified.", ENROLLMENT),
    "scale_set_mismatch": ("Scale set", "The scale set did not match the selected identity, labels, or runner settings.", ENROLLMENT),
    "controller_docker_unavailable": ("Controller", "The controller could not connect to Docker. Check the daemon and any required socket proxy.", ISSUES + "113"),
    "runner_image_unverified": ("Controller", "The controller could not inspect or verify the runner image.", DOCS + "MANAGED-IMAGES.md"),
    "disk_admission_blocked": ("Disk admission", "Disk admission suppressed advertised capacity, job acquisition, or runner creation.", DOCS + "DISK-ADMISSION.md"),
    "disk_admission_unknown": ("Disk admission", "Disk admission lacked a usable measurement and suppressed capacity, job acquisition, or runner creation.", DOCS + "DISK-ADMISSION.md"),
    "subnet_inspection_unavailable": ("Docker networks", "The controller could not verify subnet capacity.", MAINTENANCE),
    "subnet_reserve": ("Docker networks", "Subnet headroom did not permit more runners above the reserve.", MAINTENANCE),
    "subnet_exhausted": ("Docker networks", "The inspected default address pools had no free subnet slots.", MAINTENANCE),
    "runner_creation_deferred": ("Controller", "Runner creation waited for Docker maintenance.", MAINTENANCE),
    "runner_exit": ("Runner", "The controller observed a runner exit before it had completion evidence.", DOCS + "CONTROLLER-DESIGN.md"),
    "runner_cleanup_failed": ("Runner cleanup", "The controller could not confirm runner container removal.", MAINTENANCE),
    "network_cleanup_deferred": ("Network maintenance", "A maintenance guard deferred network cleanup. Remaining resources were retained.", MAINTENANCE),
    "storage_cleanup_deferred": ("Storage maintenance", "Storage cleanup left remaining resources in place. Review the storage guards and headroom.", MAINTENANCE),
    "cleanup_result_uncertain": ("Docker maintenance", "Docker maintenance has an unresolved request or could not confirm a result. Inspect protected recovery evidence.", MAINTENANCE),
    "cleanup_failed": ("Docker maintenance", "A cleanup operation reported a failure.", MAINTENANCE),
    "docker_unavailable": ("Host", "The host health report could not reach Docker.", DOCS + "HEALTH-MONITORING.md"),
    "docker_proxy_unavailable": ("Socket proxy", "The host health report could not verify the controller's required socket proxy.", ISSUES + "113"),
    "cleanup_unit_unverified": ("Docker maintenance", "The host health report could not verify a successful cleanup unit result.", MAINTENANCE),
    "docker_disk_capacity": ("Installer", "The Docker filesystem reached the installer's pre-transaction capacity limit.", DOCS + "DISK-ADMISSION.md"),
    "installer_precondition": ("Installer", "An installer precondition rejected the upgrade before the transaction began.", UPGRADES),
    "reconcile_rollback_verified": ("Reconciler", "The failed attempt has a verified rollback.", UPGRADES),
    "reconcile_rollback_unverified": ("Reconciler", "Rollback was reported without verification. Check installed and actual runtime evidence.", UPGRADES),
    "reconcile_outcome_unknown": ("Reconciler", "The attempt has no verified outcome. A recorded in-progress state may also remain after an interruption.", UPGRADES),
    "reconcile_failed_after_apply": ("Reconciler", "The installer applied the candidate, then reconciliation failed.", UPGRADES),
    "reconcile_config_rejected": ("Reconciler", "Configuration validation or approval rejected the candidate.", UPGRADES),
    "manager_staged": ("Installer manager", "The manager selection matches the desired engine while the applied runtime still points to its prior release.", DOCS + "MANAGED-IMAGES.md"),
    "runtime_proxy_unavailable": ("Socket proxy", "Docker reported that a required socket proxy is absent or unavailable.", ISSUES + "113"),
    "runtime_revision_mismatch": ("Controller runtime", "The container image reports a different engine revision from applied policy.", ISSUES + "113"),
}


def diagnostic_export(snapshot, now):
    """Build the shareable projection without copying snapshot or job payloads."""
    sources = snapshot["sources"]

    def signal(name, fields):
        source = sources[name]
        return {
            "availability": source["availability"],
            "freshness": source["freshness"],
            "evidence_at": source["observed_at"] or source["last_success_at"],
            **{target: source["data"].get(key) for target, key in fields.items()},
        }

    def observation(code, source, first=None, last=None, phase=None, recovery="unknown"):
        component, summary, runbook = CATALOG[code]
        evidence_at = source["observed_at"] or source["last_success_at"]
        freshness = source["freshness"]
        if freshness == "current" and (snapshot["publisher_freshness"] == "stale"
                                       or (now is not None and last is not None and now - last > 900)):
            freshness = "stale"
        return {"code": code, "component": component, "summary": summary, "runbook": runbook,
                "phase": phase, "first_observed_at": first, "last_observed_at": last,
                "evidence_at": evidence_at, "freshness": freshness, "recovery": recovery}

    failures = []
    for name in ("controller_failures", "cleanup_failures", "host_failures"):
        source = sources[name]
        for code, times in source["data"].get("failures", {}).items():
            recovery = "deferred" if code.endswith("_deferred") else "unknown"
            positive = {
                "github_auth_configuration": "enrollment_authentication",
                "github_auth_rejected": "enrollment_authentication",
                "github_enrollment_failed": "enrollment_authentication",
                "scale_set_mismatch": "enrollment_scale_set",
                "controller_docker_unavailable": "controller",
            }.get(code)
            if positive and snapshot["clock_state"] == "synchronized":
                proof = sources[positive]
                if proof["freshness"] == "current" and proof["observed_at"] > times["last_at"]:
                    recovery = "later_success_observed"
            host_check = {"docker_unavailable": "docker", "docker_proxy_unavailable": "docker_socket_proxy"}.get(code)
            health = sources["health"]
            if (host_check and snapshot["clock_state"] == "synchronized" and health["freshness"] == "current" and health["observed_at"] > times["last_at"]
                    and any(check == {"id": host_check, "status": "ok"} for check in health["data"]["checks"])):
                recovery = "later_success_observed"
            failures.append(observation(code, source, times["first_at"], times["last_at"], recovery=recovery))

    reconcile, transaction = sources["reconciliation"], sources["transaction"]
    state = reconcile["data"].get("state")
    outcome = transaction["data"].get("outcome")
    if state in {"failed", "rolled_back", "reconciling", "invalid"} or outcome == "rollback_unverified":
        details = {
            "rejected": (transaction["data"].get("reason"), "pre_transaction", "no_transaction"),
            "rollback_verified": ("reconcile_rollback_verified", "rollback", "rollback_verified"),
            "rollback_unverified": ("reconcile_rollback_unverified", "rollback", "rollback_unverified"),
            "applied": ("reconcile_failed_after_apply", "post_apply", "unknown"),
        }.get(outcome)
        if details is None:
            code = "reconcile_config_rejected" if state == "invalid" else "reconcile_outcome_unknown"
            details = (code, None, "unknown")
        code, phase, recovery = details
        source = transaction if outcome else reconcile
        failures.append(observation(code, source, last=source["observed_at"] or source["last_success_at"],
                                    phase=phase, recovery=recovery))

    staged = sources["staged_manager_revision"]
    if staged["data"]:
        failures.append(observation("manager_staged", staged, last=staged["observed_at"],
                                    phase="manager_staging", recovery="pending"))
    runtime, applied = sources["runtime_container"], sources["installation"]
    if (runtime["availability"] == applied["availability"] == "available"
            and runtime["data"].get("revision") and applied["data"].get("engine_ref")
            and runtime["data"]["revision"] != applied["data"]["engine_ref"]):
        failures.append(observation("runtime_revision_mismatch", runtime, last=runtime["observed_at"]))
    if runtime["data"].get("proxy_state") in {"absent", "unhealthy", "unavailable"}:
        failures.append(observation("runtime_proxy_unavailable", runtime,
                                    last=runtime["observed_at"] or runtime["last_success_at"]))

    return {
        "schema_version": 1,
        "published_at": snapshot["published_at"],
        "publisher_freshness": snapshot["publisher_freshness"],
        "clock_state": snapshot["clock_state"],
        "observations": sorted(failures, key=lambda row: (-(row["last_observed_at"] or 0), row["code"])),
        "evidence": {
            "controller_failures": signal("controller_failures", {}),
            "cleanup_failures": signal("cleanup_failures", {}),
            "host_failures": signal("host_failures", {}),
            "reconciliation": signal("reconciliation", {"state": "state"}),
            "transaction": signal("transaction", {"outcome": "outcome"}),
            "systemd": signal("reconcile_systemd", {"unit_result": "unit_result", "timer_state": "timer_state"}),
            "applied": signal("installation", {"config_revision": "applied_commit", "engine_revision": "engine_ref"}),
            "selected_runtime": signal("runtime_revision", {"revision": "revision"}),
            "manager": signal("manager_revision", {"revision": "revision"}),
            "controller_runtime": signal("runtime_container", {"state": "state", "revision": "revision", "proxy_state": "proxy_state"}),
        },
    }
