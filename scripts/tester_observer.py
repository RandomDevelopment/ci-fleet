#!/usr/bin/env python3
"""Serve the tester's allowlisted observations on an inherited loopback socket."""

from datetime import datetime, timezone
import grp
import hmac
from html import escape
import os
from pathlib import Path
import socket
import sys
import time

import endpoint_snapshot_store as store
from observer_http import HTML, JSON, ObserverServer, RequestError
from tester_snapshot import (
    BASE, BEARER, DIGEST, GROUP, ID, MAINTENANCE, MAX_DIGESTS, MAX_ENVIRONMENTS, OPERATIONS,
    RECOVERY_STATES, REVISION, UNIT_STATES, matches, require, timestamp,
)


def fields(value, *names):
    require(type(value) is dict and value.keys() == set(names))


def before(value, limit):
    return timestamp(value) and value <= limit


def validate(snapshot):
    fields(snapshot, "schema_version", "role", "published_at", "tester_revision", "recovery", "inventory",
           "docker", "environments", "operations", "maintenance")
    published = snapshot["published_at"]
    require(type(snapshot["schema_version"]) is int and snapshot["schema_version"] == 1 and
            snapshot["role"] == "tester" and timestamp(published))
    require(snapshot["recovery"] in RECOVERY_STATES and snapshot["docker"] in UNIT_STATES and
            snapshot["inventory"] in {"available", "unavailable", "incomplete"})
    revision = snapshot["tester_revision"]
    require(revision is None or (snapshot["recovery"] == "none_recorded" and matches(REVISION, revision)))
    rows = snapshot["environments"]
    require(type(rows) is list and len(rows) <= MAX_ENVIRONMENTS)
    identities = set()
    for row in rows:
        fields(row, "environment", "project", "recorded_by_tester_revision", "image_digests", "recorded_at",
               "expires_at", "declared_route", "observation")
        require(matches(ID, row["environment"]) and row["environment"] not in identities and
                matches(ID, row["project"]))
        identities.add(row["environment"])
        require(row["recorded_by_tester_revision"] is None or matches(REVISION, row["recorded_by_tester_revision"]))
        digests = row["image_digests"]
        require(type(digests) is list and 0 < len(digests) <= MAX_DIGESTS and
                all(matches(DIGEST, digest) for digest in digests) and digests == sorted(set(digests)))
        require(before(row["recorded_at"], published) and timestamp(row["expires_at"]) and
                row["expires_at"] - row["recorded_at"] <= 604800 and row["declared_route"] == "approved_loopback")
        observation = row["observation"]
        if observation is not None:
            fields(observation, "observed_at", "health", "reachability")
            require(revision is not None and snapshot["docker"] == "active" and
                    before(observation["observed_at"], published) and
                    row["recorded_at"] <= observation["observed_at"] and
                    observation["health"] in {"healthy", "unhealthy"} and
                    observation["reachability"] in {"reachable", "unreachable"} and
                    (observation["health"] != "healthy" or observation["reachability"] == "reachable"))
    require(snapshot["inventory"] != "unavailable" or not rows)
    fields(snapshot["operations"], *OPERATIONS)
    for operation in snapshot["operations"].values():
        if operation is not None:
            fields(operation, "environment", "recorded_at", "outcome")
            require(matches(ID, operation["environment"]) and before(operation["recorded_at"], published) and
                    operation["outcome"] in {"unknown", "succeeded"})
    fields(snapshot["maintenance"], *MAINTENANCE)
    for item in snapshot["maintenance"].values():
        fields(item, "timer", "service", "last_result", "last_finished_at")
        require(item["timer"] in UNIT_STATES and item["service"] in UNIT_STATES and
                item["last_result"] in {"succeeded", "failed", "unknown"})
        require(item["last_finished_at"] is None or before(item["last_finished_at"], published))


def current_view(snapshot, now):
    age = now - snapshot["published_at"]
    freshness = "unknown" if age < 0 else "stale" if age > 120 else "current"
    for item in snapshot["environments"]:
        item["application_source_revision"] = None
        observation = item["observation"]
        if observation is not None:
            observation["freshness"] = ("unknown" if freshness == "unknown" else
                                        "stale" if freshness == "stale" or now - observation["observed_at"] > 900
                                        else "current")
        item["expiry_status"] = ("unknown" if freshness == "unknown" else
                                 "expired" if now >= item["expires_at"] else "scheduled")
    return {"read_schema_version": 1, "freshness": freshness, **snapshot}


def time_text(value):
    return datetime.fromtimestamp(value, timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC") if value else "Unknown"


def details(items):
    return "<dl>" + "".join(f"<dt>{label}</dt><dd>{escape(str(value))}</dd>" for label, value in items) + "</dl>"


def display(value):
    return "Unknown" if value is None else value.replace("_", " ").capitalize()


def page(snapshot):
    output = ['<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" '
              'content="width=device-width, initial-scale=1"><title>Tester observation</title>'
              '<link rel="stylesheet" href="/tester.css"><main><header><h1>Tester observation</h1></header>']
    if snapshot is None:
        output.append("<p>The tester snapshot is unavailable. Environment health and recovery are unknown.</p>")
    else:
        recovery = {"none_recorded": "No pending journal observed", "activation_pending": "Activation recovery pending",
                    "rollback_pending": "Rollback recovery pending", "unknown": "Unknown"}[snapshot["recovery"]]
        if snapshot["freshness"] != "current" and snapshot["recovery"] != "unknown":
            recovery = "Unknown. Last snapshot: " + recovery.lower()
        output.append(details((("Snapshot", display(snapshot["freshness"]) + " · " + time_text(snapshot["published_at"])),
                               ("Tester service revision", snapshot["tester_revision"] or "Unknown"),
                               ("Activation and rollback", recovery), ("Docker service", display(snapshot["docker"])))))
        output.append("<section><h2>Environments</h2>")
        if snapshot["inventory"] != "available":
            output.append(f'<p>Environment inventory is {display(snapshot["inventory"]).lower()}.</p>')
        elif not snapshot["environments"]:
            output.append("<p>No tracked environments at the snapshot time.</p>")
        for row in snapshot["environments"]:
            observation = row["observation"]
            health, route = "Unknown", "Unknown"
            if observation is not None:
                health, route = display(observation["health"]), display(observation["reachability"])
                if observation["freshness"] != "current":
                    health = f"Unknown. Last observed: {health.lower()}"
                    route = f"Unknown. Last observed: {route.lower()}"
            output.append("<article><h3>" + escape(row["environment"]) + "</h3>")
            output.append(details((
                ("Project", row["project"]),
                ("Reviewed application image digests", "\n".join(row["image_digests"])),
                ("Application source revision", "Unknown"),
                ("Recorded by tester revision", row["recorded_by_tester_revision"] or "Unknown"),
                ("Environment record", time_text(row["recorded_at"])),
                ("Declared route", "Approved loopback"),
                ("Environment health", health),
                ("Observed route reachability", route),
                ("Health and route measured", "Unknown" if observation is None else
                 display(observation["freshness"]) + " · " + time_text(observation["observed_at"])),
                ("Expiry", display(row["expiry_status"]) + " · " + time_text(row["expires_at"])),
            )))
            output.append("</article>")
        output.append("</section><section><h2>Maintenance timers</h2>")
        for name, label in (("health", "Health"), ("cleanup", "Expiry cleanup")):
            item = snapshot["maintenance"][name]
            output.append(f"<article><h3>{label}</h3>")
            output.append(details((("Timer", display(item["timer"])), ("Service", display(item["service"])),
                                   ("Last service result", display(item["last_result"])),
                                   ("Last finished", time_text(item["last_finished_at"])))))
            output.append("</article>")
        output.append("</section><section><h2>Last recorded environment operations</h2>")
        for name, label in (("converge", "Converge"), ("reset", "Reset"), ("remove", "Remove"),
                            ("cleanup", "Expiry removal")):
            item = snapshot["operations"][name]
            output.append(details(((label, "Unknown" if item is None else
                                    f'{display(item["outcome"])} · {item["environment"]} · {time_text(item["recorded_at"])}'),)))
        output.append("</section>")
    output.append("</main></html>")
    return "".join(output).encode("utf-8")


class TesterObserver:
    def __init__(self, base, gid, bearer):
        require(BEARER.fullmatch(bearer.encode("ascii")))
        self.base, self.gid = base, gid
        self.bearer = "Bearer " + bearer
        self.styles = Path(__file__).with_name("tester_observer.css").read_bytes()

    def _authenticated(self, headers):
        return hmac.compare_digest(headers.get("authorization", ""), self.bearer)

    def _response(self, method, target, headers):
        if method not in {"GET", "HEAD"}:
            raise RequestError(405, "method_not_allowed")
        if target == "/tester.css":
            return 200, "text/css; charset=utf-8", self.styles
        if target not in {"/", "/api/v1/tester"}:
            raise RequestError(404, "not_found")
        try:
            snapshot = store.read_endpoint(self.base, self.gid)
            validate(snapshot)
            snapshot = current_view(snapshot, int(time.time()))
        except (OSError, TypeError, ValueError):
            if target == "/api/v1/tester":
                raise RequestError(503, "observation_unavailable") from None
            snapshot = None
        if target == "/":
            return 200, HTML, page(snapshot)
        return 200, JSON, store.encode_json(snapshot)


def main():
    try:
        if (os.geteuid() == 0 or os.environ.pop("LISTEN_PID", "") != str(os.getpid())
                or os.environ.pop("LISTEN_FDS", "") != "1"):
            raise ValueError
        credential = Path(os.environ["CREDENTIALS_DIRECTORY"]) / "backend-bearer"
        with credential.open("rb") as stream:
            bearer = stream.read(44).decode("ascii")
        observer = TesterObserver(BASE, grp.getgrnam(GROUP).gr_gid, bearer)
        with socket.socket(fileno=3) as listener:
            if listener.getsockname() != ("127.0.0.1", 80):
                raise ValueError
            with ObserverServer(listener, observer) as server:
                server.serve_forever()
    except (OSError, ValueError, KeyError):
        print("tester_observer_unavailable", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
