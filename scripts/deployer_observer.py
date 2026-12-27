#!/usr/bin/env python3
"""Serve read-only deployer observations on an inherited management socket."""

from html import escape
import time
from datetime import datetime, timezone

from deployer_snapshot import (
    BASE, BEARER, BLOCKERS, DIGEST, ENVIRONMENT, EVIDENCE_STATES, GROUP, GUARD_STATES,
    REVISION, SERVICES, TARGET, TRANSACTION_PHASES, UNIT_STATES, matches, require, timestamp,
)
from observer_http import SnapshotObserver, serve_activated


IDENTITIES = ("request", "approval", "deployed", "last_known_good")
EVIDENCE = (*IDENTITIES, "checkpoint")
GUARD_LABELS = {
    "active_operation": "Active deployment marker",
    "installer_adapter": "Installer adapter guard",
    "runtime_adapter": "Runtime adapter guard",
    "approval_consumption": "Pending approval consumption",
    "transaction_adapter": "Transaction adapter guard",
    "rollback_health": "Rollback health guard",
}
EVIDENCE_LABELS = {
    "request": "Requested", "approval": "Approval evidence", "deployed": "Deployed evidence",
    "last_known_good": "Last known good", "checkpoint": "Recovery checkpoint",
}
EVIDENCE_TEXT = {
    "missing": "No record found", "invalid": "Invalid or unreadable evidence", "unknown": "Unknown",
    "mismatch": "Evidence does not match", "matches": "Matching evidence", "recorded": "Recorded",
    "retained": "Retained identity. Rollback readiness unverified.", "unconfirmed": "Outcome unconfirmed",
}
BLOCKER_LABELS = {
    **GUARD_LABELS,
    "operation_lock_busy": "Another deployer operation holds the lock",
    "operation_lock_unavailable": "Operation lock unavailable",
    "operation_evidence_changed": "Evidence changed during observation",
    "guard_evidence_unknown": "Guard evidence unavailable",
    "transaction_pending": "Installer transaction needs reconciliation",
    "transaction_unknown": "Installer transaction state unknown",
    "runtime_identity_unknown": "Selected runtime revision unverified",
    "deployed_evidence_unknown": "Completed deployment unverified",
    "last_known_good_unverified": "Last-known-good evidence unverified",
    "rollback_readiness_unverified": "Rollback prerequisites require independent verification",
    "approval_evidence_unverified": "Exact-target approval evidence unverified",
    "checkpoint_evidence_unverified": "Checkpoint evidence unverified",
    "production_restricted": "Production deployment, cleanup and rollback remain restricted",
}
PHASE_TEXT = {
    "none_recorded": "No pending installer journal observed", "preparing": "Preparation recorded",
    "convergence_pending": "Convergence recovery pending", "rollback_pending": "Rollback recovery pending",
    "rollback_stop_recorded": "Exclusive-service stop journal present",
    "rollback_commit_pending": "Rollback commit marker pending",
    "rollback_commit_recorded": "Rollback commit marker present. Finalization unverified.",
    "unknown": "Unknown",
}
RUNBOOK = "https://github.com/RandomDevelopment/ci-fleet/blob/main/docs/DEPLOYER-HOST.md"


def fields(value, *names):
    require(type(value) is dict and value.keys() == set(names))


def validate_identity(value):
    fields(value, "source_commit", "artifact_digest")
    require(matches(REVISION, value["source_commit"]) and matches(DIGEST, value["artifact_digest"]))


def validate(snapshot):
    fields(snapshot, "schema_version", "role", "published_at", "services_observed_at", "services",
           "environment", "target", "runtime_revision", "drain", "guards", "transaction_phase", "blockers",
           "rollback_baseline", *EVIDENCE)
    published = snapshot["published_at"]
    require(type(snapshot["schema_version"]) is int and snapshot["schema_version"] == 1 and
            snapshot["role"] == "deployer" and timestamp(published))
    environment, target = snapshot["environment"], snapshot["target"]
    require((environment is None and target is None) or (matches(ENVIRONMENT, environment) and matches(TARGET, target)))
    require(snapshot["runtime_revision"] is None or (environment is not None and
                                                     matches(REVISION, snapshot["runtime_revision"])))
    require(snapshot["drain"] in {"drained", "not_drained", "unknown"} and
            snapshot["transaction_phase"] in TRANSACTION_PHASES)
    fields(snapshot["guards"], *GUARD_LABELS)
    require(all(value in GUARD_STATES for value in snapshot["guards"].values()))
    blockers = snapshot["blockers"]
    require(type(blockers) is list and len(blockers) <= len(BLOCKERS) and
            all(type(value) is str and value in BLOCKERS for value in blockers) and len(set(blockers)) == len(blockers))
    require(all(value != "present" or name in blockers for name, value in snapshot["guards"].items()))
    fields(snapshot["services"], *SERVICES)
    require(all(value in UNIT_STATES for value in snapshot["services"].values()))
    observed = snapshot["services_observed_at"]
    require(timestamp(observed) and published <= observed <= published + 20)
    if snapshot["rollback_baseline"] is not None:
        require(environment is not None)
        validate_identity(snapshot["rollback_baseline"])
    for name in EVIDENCE:
        item = snapshot[name]
        fields(item, "status", "identity", "recorded_at")
        require(item["status"] in EVIDENCE_STATES)
        when = item["recorded_at"]
        require(when is None or (timestamp(when) and when <= published))
        pair = item["identity"]
        if pair is not None:
            require(name != "checkpoint" and environment is not None)
            validate_identity(pair)
        if name == "deployed":
            if item["status"] == "recorded":
                require(pair is not None and pair == snapshot["rollback_baseline"] and when is not None and
                        snapshot["transaction_phase"] == "none_recorded" and
                        all(value == "absent" for value in snapshot["guards"].values()))
            else:
                require(pair is None)


def current_view(snapshot, now):
    age = now - snapshot["published_at"]
    freshness = "unknown" if now < snapshot["services_observed_at"] else "stale" if age > 120 else "current"
    result = {"read_schema_version": 1, "freshness": freshness, **snapshot}
    for name in EVIDENCE:
        at = snapshot[name]["recorded_at"]
        result[name] = {**snapshot[name], "age_seconds": None if at is None or now < at else now - at}
    return result


def time_text(value):
    return datetime.fromtimestamp(value, timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


def details(items):
    return "<dl>" + "".join(f"<dt>{label}</dt><dd>{escape(str(value))}</dd>" for label, value in items) + "</dl>"


def display(value):
    return "Unknown" if value is None else value.replace("_", " ").capitalize()


def age_text(seconds):
    if seconds is None:
        return "Age unknown"
    days, rest = divmod(seconds, 86400)
    return f"{days}d {rest // 3600}h old" if days else f"{rest // 3600}h {rest % 3600 // 60}m old"


def page(snapshot):
    output = ['<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" '
              'content="width=device-width, initial-scale=1"><title>Deployer observation</title>'
              '<link rel="stylesheet" href="/observer.css"><main><header><h1>Deployer observation</h1></header>']
    if snapshot is None:
        output.append("<p>The deployer snapshot is unavailable. Deployment and recovery state are unknown.</p>")
    else:
        if snapshot["freshness"] != "current":
            output.append("<p>Current deployment and recovery state are unknown. The details below are from the last snapshot.</p>")
        output.append(details((("Snapshot", f'{display(snapshot["freshness"])} · {time_text(snapshot["published_at"])}'),
                               ("Environment", snapshot["environment"] or "Unknown"),
                               ("Target", snapshot["target"] or "Unknown"),
                               ("Selected deployer runtime revision", snapshot["runtime_revision"] or "Unknown"),
                               ("Drain", display(snapshot["drain"])))))
        output.append("<section><h2>Source and artifact evidence</h2>")
        for name in EVIDENCE:
            item = snapshot[name]
            label = EVIDENCE_LABELS[name]
            output.append(f"<article><h3>{label}</h3>")
            rows = [("Status", EVIDENCE_TEXT[item["status"]])]
            if name in IDENTITIES:
                pair = item["identity"] or {}
                rows.extend((("Source commit", pair.get("source_commit", "Unknown")),
                             ("Artifact digest", pair.get("artifact_digest", "Unknown"))))
                baseline = snapshot["rollback_baseline"]
                if name == "deployed" and not pair and baseline:
                    rows.extend((("Rollback baseline commit", baseline["source_commit"]),
                                 ("Rollback baseline digest", baseline["artifact_digest"])))
            at = item["recorded_at"]
            if at is not None:
                rows.append(("Evidence time", f'{time_text(at)} · {age_text(item["age_seconds"])}'))
            output.append(details(rows) + "</article>")
        output.append("</section><section><h2>Operation and recovery</h2>")
        output.append(details((("Installer transaction", PHASE_TEXT[snapshot["transaction_phase"]]),)))
        output.append("<h3>Operation guards</h3>" + details((label, display(snapshot["guards"][name]))
                                                              for name, label in GUARD_LABELS.items()))
        output.append("<h3>Recovery and evidence blockers</h3>")
        if snapshot["blockers"]:
            output.append("<ul>" + "".join(f"<li>{BLOCKER_LABELS[key]}</li>" for key in snapshot["blockers"]) + "</ul>")
        else:
            output.append("<p>No blockers recorded in the snapshot.</p>")
        output.append("</section><section><h2>Deployer services</h2>")
        output.append(details((display(name), display(snapshot["services"][name])) for name in SERVICES))
        output.append("<p>Service state does not establish deployment, rollback, or recovery completion.</p></section>")
    output.append(f'<section><h2>Runbooks</h2><ul><li><a href="{RUNBOOK}">Deployer host</a></li>'
                  f'<li><a href="{RUNBOOK}#failure-recovery">Deployer recovery</a></li></ul></section></main></html>')
    return "".join(output).encode("utf-8")


class DeployerObserver(SnapshotObserver):
    css_path = "/observer.css"
    api_path = "/api/v1/deployer"
    page = staticmethod(page)

    def __init__(self, base, gid, bearer):
        require(BEARER.fullmatch(bearer.encode("ascii")))
        super().__init__(base, gid, bearer)

    @staticmethod
    def current_snapshot(snapshot):
        validate(snapshot)
        return current_view(snapshot, int(time.time()))


def main():
    return serve_activated("deployer", GROUP, lambda gid, bearer: DeployerObserver(BASE, gid, bearer))


if __name__ == "__main__":
    raise SystemExit(main())
