#!/usr/bin/env python3
"""Exercise GitHub observations with fictional inputs and a GET-only transport."""

from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

import observe_admission as observer
import endpoint_snapshot
import reliability
from test_endpoint_snapshot import CONTROLLER, NOW, documents


ORG = "/orgs/example-org"
GROUP = ORG + "/actions/runner-groups/17"
REPOS = GROUP + "/repositories"
COMMIT = "1" * 40
JOB_ROUTE = "/repos/example-org/example-app/actions/runs/31/attempts/2/jobs"
POLICY = {
    "schema_version": 3,
    "organization": {"slug": "example-org"},
    "runner_pools": {"example-pool": {
        "runner_group": "example-group", "public_repositories": False, "routing_labels": ["docker-ci"],
        "allowed_repositories": ["example-org/example-app", "example-org/example-tools"],
    }},
}


def page(path, number=1):
    return f"{path}?per_page={observer.PAGE_SIZE}&page={number}"


def repositories(*names, total=None):
    return {
        "total_count": len(names) if total is None else total,
        "repositories": [
            {"id": i, "full_name": f"example-org/{name}", "private": True}
            for i, name in enumerate(names, 1)
        ],
    }


def job(**changes):
    return {
        "id": 41, "run_id": 31, "run_attempt": 2, "status": "queued",
        "head_sha": "3" * 40, "labels": ["docker-ci"],
        "created_at": "2023-11-14T21:00:00Z",
        "started_at": "2023-11-14T21:00:01Z", "completed_at": None,
        "runner_id": None, "runner_group_id": None, "conclusion": None,
        **changes,
    }


class GitHubFixture:
    def __init__(self):
        self.group = {
            "id": 17, "name": "example-group", "inherited": False, "default": False,
            "visibility": "selected", "allows_public_repositories": False,
            "restricted_to_workflows": False, "selected_workflows": [],
        }
        self.replies = {
            ORG: ({"login": "Example-Org"}, ""),
            GROUP: (self.group, ""),
            page(REPOS): (repositories("Example-App", "example-tools"), ""),
            page(JOB_ROUTE): ({"total_count": 1, "jobs": [job()]}, ""),
        }
        self.calls = []

    def get(self, path):
        self.calls.append(path)
        result = self.replies[path]
        if isinstance(result, Exception):
            raise result
        return deepcopy(result)


class AdmissionTests(unittest.TestCase):
    def setUp(self):
        self.api = GitHubFixture()
        self.policy = observer.desired_policy(POLICY, COMMIT, "example-pool", 17)

    def observe(self):
        return observer.observe_policy(self.policy, self.api.get, clock=lambda: NOW)

    def test_exact_match_and_record_identity(self):
        result = self.observe()
        self.assertEqual(result["status"], "match")
        self.assertEqual(result["desired"]["commit"], COMMIT)
        self.assertEqual(result["source"], "github_runner_groups_rest")
        self.assertEqual(result["observed_at"], NOW)
        self.assertEqual(self.api.calls, [ORG, GROUP, page(REPOS), GROUP])
        self.assertNotIn("example-tools", json.dumps(result))

    def test_membership_drift_directions(self):
        for names, reasons, counts in (
            (("example-app",), ["repositories_missing"], (1, 0)),
            (("example-app", "example-tools", "extra-app"), ["repositories_extra"], (0, 1)),
            (("example-app", "extra-app"), ["repositories_missing", "repositories_extra"], (1, 1)),
        ):
            with self.subTest(names=names):
                self.api.replies[page(REPOS)] = (repositories(*names), "")
                result = self.observe()
                self.assertEqual(result["status"], "mismatch")
                self.assertEqual(result["reasons"], reasons)
                self.assertEqual((result["missing_count"], result["extra_count"]), counts)

    def test_mismatched_policy(self):
        for changes, reason in (
            ({"visibility": "all"}, "visibility_not_selected"),
            ({"allows_public_repositories": True}, "public_repositories_allowed"),
            ({"name": "different-group"}, "runner_group_mismatch"),
            ({"id": 18}, "runner_group_mismatch"),
            ({"inherited": True}, "runner_group_mismatch"),
            ({"restricted_to_workflows": True,
              "selected_workflows": ["example-org/example-app/.github/workflows/example.yml@refs/heads/main"]},
             "workflow_restriction_mismatch"),
        ):
            with self.subTest(changes=changes):
                self.api = GitHubFixture()
                self.api.group.update(changes)
                result = self.observe()
                self.assertEqual(result["status"], "mismatch")
                self.assertIn(reason, result["reasons"])
                if "visibility" in changes or reason == "runner_group_mismatch":
                    self.assertNotIn(page(REPOS), self.api.calls)
        self.api = GitHubFixture()
        self.api.replies[ORG] = ({"login": "different-org"}, "")
        self.assertEqual(self.observe()["reasons"], ["organization_mismatch"])
        self.assertEqual(self.api.calls, [ORG])

    def test_complete_pages_or_no_membership_result(self):
        next_page = f'<https://api.github.com{page(REPOS, 2)}>; rel="next"'
        self.api.replies[page(REPOS)] = (repositories("example-app", total=2), next_page)
        second = repositories("example-tools", total=2)
        second["repositories"][0]["id"] = 2
        self.api.replies[page(REPOS, 2)] = (second, "")
        self.assertEqual(self.observe()["status"], "match")

        for reply in (
            (second, next_page),
            (repositories(total=2), ""),
            (repositories("example-tools", total=3), ""),
            (repositories("example-tools", total=2), ""),
        ):
            with self.subTest(reply=reply):
                self.api.replies[page(REPOS, 2)] = reply
                result = self.observe()
                self.assertEqual(result["status"], "unavailable")
                self.assertEqual(result["reasons"], ["incomplete_pagination"])
                self.assertNotIn("missing_count", result)
        self.api.replies[page(REPOS)] = (repositories("example-app", total=2), "")
        self.assertEqual(self.observe()["reasons"], ["incomplete_pagination"])
        self.api.replies[page(REPOS)] = (repositories("example-app", total=2), next_page.replace("page=2", "page=3"))
        self.assertEqual(self.observe()["reasons"], ["incomplete_pagination"])

    def test_group_changes_during_membership_read(self):
        previous = self.api.get

        def get(path):
            result = previous(path)
            if path == page(REPOS):
                self.api.group["allows_public_repositories"] = True
            return result

        result = observer.observe_policy(self.policy, get, clock=lambda: NOW)
        self.assertEqual(result["status"], "unavailable")
        self.assertEqual(result["reasons"], ["policy_changed_during_read"])
        self.assertNotIn("missing_count", result)

    def test_failure_and_expiry_do_not_become_match(self):
        saved = self.observe()
        self.assertEqual(observer.replay_policy(self.policy, saved, NOW + 1)["status"], "match")
        self.assertEqual(observer.replay_policy(self.policy, saved, NOW + observer.MAX_AGE)["status"], "stale")
        self.assertEqual(observer.replay_policy(self.policy, saved, NOW - 1)["status"], "unavailable")
        different = observer.desired_policy(POLICY, "2" * 40, "example-pool", 17)
        self.assertEqual(observer.replay_policy(different, saved, NOW)["status"], "unavailable")
        self.assertEqual(observer.replay_policy(self.policy, {**saved, "logs": "private"}, NOW)["status"], "unavailable")
        for reason in ("permission_denied", "rate_limited", "api_failure", "invalid_response"):
            with self.subTest(reason=reason):
                self.api.replies[page(REPOS)] = observer.ObservationError(reason)
                result = self.observe()
                self.assertEqual(result["status"], "unavailable")
                self.assertEqual(result["reasons"], [reason])
                self.assertNotIn("missing_count", result)

    def test_config_loaded_from_commit_not_dirty_checkout(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            config = root / "fleet.json"
            config.write_text(json.dumps(POLICY))
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            subprocess.run(
                ["git", "-C", str(root), "-c", "user.name=Fictional",
                 "-c", "user.email=example@example.invalid", "add", "fleet.json"], check=True,
            )
            subprocess.run(
                ["git", "-C", str(root), "-c", "user.name=Fictional",
                 "-c", "user.email=example@example.invalid", "-c", "commit.gpgsign=false",
                 "commit", "-qm", "test: fictional configuration"], check=True,
            )
            commit = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
            config.write_text("{}")
            git_read = subprocess.check_output

            def read_compatible_git(command, **kwargs):
                self.assertNotIn("--no-lazy-fetch", command)
                self.assertEqual(kwargs["env"]["GIT_ALLOW_PROTOCOL"], "")
                return git_read(command, **kwargs)

            with patch.object(observer.subprocess, "check_output", side_effect=read_compatible_git):
                self.assertEqual(observer.load_policy(root, commit, "example-pool", 17).repositories,
                                 self.policy.repositories)

    def test_public_repository_and_missing_policy_fields(self):
        reply, link = self.api.replies[page(REPOS)]
        reply["repositories"][0]["private"] = False
        self.assertEqual(self.observe()["reasons"], ["selected_public_repository"])
        del self.api.group["restricted_to_workflows"]
        self.assertEqual(self.observe()["reasons"], ["invalid_response"])
        public = deepcopy(POLICY)
        public["runner_pools"]["example-pool"]["public_repositories"] = True
        with self.assertRaises(observer.ObservationError):
            observer.desired_policy(public, COMMIT, "example-pool", 17)

    def test_busy_listener_and_fresh_probe_can_coexist_with_old_queue_and_api_failure(self):
        docs = documents()
        docs["boot"] = {"boot_at": NOW - 120}
        docs["controller"].update(current=4, busy=4, software_version="2" * 40, generated_at=NOW - 2, enrollment={
            "scale_set_name": "example-ci-01-scale-set", "routing_labels": ["docker-ci"],
            "config_commit": COMMIT, "matched_at": NOW - 90,
            "session_opened_at": NOW - 85, "polled_at": NOW - 5,
        })
        before = endpoint_snapshot.build_snapshot(CONTROLLER, docs, {}, now=NOW)["sources"]
        older = observer.observe_job(self.api.get, "example-org/example-app", 31, 2, 41, 17, "docker-ci",
                                     clock=lambda: NOW)
        probe_route = "/repos/example-org/example-app/actions/runs/32/attempts/1/jobs"
        canary_route = "/repos/example-org/example-canary/actions/runs/33/attempts/1/jobs"
        completed = job(
            id=42, run_id=32, run_attempt=1, runner_id=71, runner_group_id=17,
            status="completed", conclusion="success",
            labels=["Docker-CI"], started_at="2023-11-14T22:12:00Z",
            completed_at="2023-11-14T22:13:00Z",
        )
        del completed["created_at"]
        self.api.replies[page(probe_route)] = ({"total_count": 1, "jobs": [completed]}, "")
        self.api.replies[page(canary_route)] = ({"total_count": 1, "jobs": [
            {**completed, "id": 43, "run_id": 33, "runner_id": 72},
        ]}, "")
        probe = observer.observe_job(self.api.get, "example-org/example-app", 32, 1, 42, 17, "docker-ci",
                                     clock=lambda: NOW)
        canary = observer.observe_job(self.api.get, "example-org/example-canary", 33, 1, 43, 17, "docker-ci",
                                      clock=lambda: NOW)
        membership = deepcopy(self.api.replies[page(REPOS)])
        self.api.replies[page(REPOS)] = observer.ObservationError("permission_denied")
        self.assertEqual(self.observe()["status"], "unavailable")
        self.assertEqual(self.api.group["visibility"], "selected")
        self.assertEqual(before, endpoint_snapshot.build_snapshot(CONTROLLER, docs, {}, now=NOW)["sources"])
        self.assertEqual(before["controller"]["data"]["busy"], 4)
        self.assertEqual(before["enrollment_listener"]["data"]["state"], "poll_succeeded")
        self.assertEqual(older["job"]["assignment"], "unassigned")
        self.assertNotIn("started_at", older["job"])
        self.assertEqual(probe["job"]["runner_id"], 71)
        self.assertTrue(probe["job"]["has_expected_label"])
        self.assertNotIn("created_at", probe["job"])
        self.assertEqual(probe["job"]["conclusion"], "success")
        self.assertEqual(probe["run_attempt"], 1)
        self.assertLess(older["job"]["created_at"], probe["job"]["started_at"])
        self.assertLess(probe["job"]["started_at"], probe["job"]["completed_at"])
        self.assertEqual(canary["job"]["runner_id"], 72)
        self.assertNotEqual(canary["repository"], probe["repository"])
        self.api.replies[page(REPOS)] = membership
        self.assertEqual(self.observe()["status"], "match")

    def test_worker_projection_limits_private_data_and_retains_failure_evidence(self):
        docs = documents()
        docs["installation"].update(pool="example-pool", docker_network_policy_configured=True,
                                    docker_networks_per_runner=2)
        docs["health"]["checks"].append({"id": "docker_network_headroom", "status": "ok",
                                        "free": 10, "reserve": 2})
        docs["controller"].update(software_version="2" * 40, disk_admission={"state": "ready", "observed_at": NOW - 20},
                                  enrollment={"scale_set_name": "example-ci-01-scale-set", "routing_labels": ["docker-ci"],
                                              "config_commit": COMMIT, "matched_at": NOW - 90,
                                              "session_opened_at": NOW - 85, "polled_at": NOW - 15})
        runtime = {"id": "b" * 64, "restarts": 9, "state": "running"}
        cleanup = {"controller": CONTROLLER, "version": 1,
                   "failures": {"storage_cleanup_deferred": {"first_at": NOW - 90, "last_at": NOW - 30}}}
        with patch.object(reliability.time, "time", return_value=NOW), \
                patch.object(reliability.sources, "_protected_document", side_effect=lambda root, name: docs[name]), \
                patch.object(reliability.sources, "_inspect_controller", return_value=runtime), \
                patch.object(reliability.sources, "_docker_status", return_value=docs["controller"]), \
                patch.object(reliability.sources, "_diagnostic_file", return_value=cleanup), \
                patch.object(reliability.sources, "_boot", return_value={"boot_at": NOW - 200}), \
                patch.object(reliability.sources, "_command_output", return_value=b"listener: private error\n" * 3) as logs:
            sample = self.sample(NOW)
            sample["worker"] = reliability.worker_sample(CONTROLLER)
            self.assertNotIn("private", json.dumps(sample))
            report = self.monitor([sample])
            self.assertEqual(report["slots"], 2)
            self.assertEqual(set(report["alerts"]), {"listener_failures", "storage_cleanup_deferred"})
            logs.assert_called_once_with(["docker", "--host", "unix:///var/run/docker.sock", "logs", "--since",
                                          str(NOW - 600), "--until", str(NOW), runtime["id"]],
                                         timeout_seconds=5, stderr_only=True)
            logs.side_effect = reliability.sources.SourceError("source_too_large")
            self.assertNotIn("listener_failures", reliability.worker_sample(CONTROLLER))
            logs.side_effect = None
            capacity = next(row for row in docs["health"]["checks"] if row["id"] == "capacity")
            capacity["effective"]["max"] = {"private": "untrusted"}
            with self.assertRaises(ValueError):
                reliability.worker_sample(CONTROLLER)
            capacity["effective"]["max"] = 4
            runtime["state"] = "restarting"
            sample["worker"] = reliability.worker_sample(CONTROLLER)
            report = self.monitor([sample])
            self.assertIsNone(report["slots"])
            self.assertIn("listener_failures", report["alerts"])

            installed = docs["installation"]
            for invalid in (None, {**installed, "controller": "other"}, {**installed, "schema_version": 2},
                            {**installed, "docker_networks_per_runner": "2"}, {**installed, "docker_networks_per_runner": 0}):
                with patch.dict(docs, installation=invalid), \
                        patch.object(reliability.sources, "_inspect_controller") as inspect, \
                        patch.object(reliability.sources, "_docker_status") as status, \
                        patch.object(reliability.sources, "_command_output") as logs:
                    with self.assertRaises(ValueError):
                        reliability.worker_sample(CONTROLLER)
                    inspect.assert_not_called()
                    status.assert_not_called()
                    logs.assert_not_called()

    def test_report_exit_status_prefers_alerts_over_missing_data(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "history.json"
            path.write_text('{"samples":[]}')
            args = ["reliability", "report", "--controller", CONTROLLER, "--commit", COMMIT, "--pool", "example-pool",
                    "--label", "docker-ci", "--group-id", "17", "--config-repo", directory, "--history", str(path)]
            for alerts, unknown, code in (([], [], 0), ([], ["logs"], 2), (["listener_failures"], ["logs"], 1)):
                result = {"alerts": alerts, "unknown": unknown}
                with patch.object(sys, "argv", args), patch.object(observer, "load_policy", return_value=self.policy), \
                        patch.object(reliability, "evaluate", return_value=result), patch("builtins.print") as output:
                    self.assertEqual(reliability.main(), code)
                    output.assert_called_once_with(json.dumps(result, sort_keys=True))

    def test_worker_freshness_and_network_boundaries(self):
        sample = self.sample(NOW)
        worker = sample["worker"]
        for field, age in (("poll_at", 120), ("disk_at", 75), ("health_at", 360)):
            for delta, expected in ((0, 1), (1, None)):
                with self.subTest(field=field, delta=delta), patch.dict(worker, {field: NOW - age - delta}):
                    self.assertEqual(self.monitor([sample])["slots"], expected)
        self.assertEqual(reliability.worker_checks(dict(worker, network=None), "docker-ci", NOW, []), 3)
        alerts = []
        self.assertIsNone(reliability.worker_checks(dict(worker, effective=3), "docker-ci", NOW, alerts))
        self.assertIn("capacity_mismatch", alerts)

    def sample(self, at):
        policy = observer.observe_policy(self.policy, self.api.get, clock=lambda: at)
        target = observer.observe_job(self.api.get, "example-org/example-app", 31, 2, 41, 17,
                                      "docker-ci", clock=lambda: at)
        return {"observed_at": at, "coverage": "complete", "routing_verified": True, "admission": policy,
                "jobs": [target], "pending_without_jobs": 2,
                "worker": {"observed_at": at, "controller": CONTROLLER, "commit": COMMIT,
                           "pool": "example-pool", "state": "active", "labels": ["docker-ci"],
                           "health_at": at, "poll_at": at, "controller_at": at, "disk_at": at,
                           "configured": 4, "effective": 4, "current": 1, "busy": 1,
                           "ready": True, "network": {"free": 6, "reserve": 2, "per_runner": 2},
                           "generation": "a" * 64, "restarts": 20, "listener_failures": 0,
                           "cleanup": {}}}

    def monitor(self, samples):
        return reliability.evaluate(self.policy, CONTROLLER, "docker-ci", samples, NOW)

    def test_sustained_same_eligible_job_and_rolling_worker_failures(self):
        samples = [self.sample(at) for at in range(NOW - 600, NOW + 1, 120)]
        self.assertEqual(self.monitor(samples[1:])["alerts"], [])
        last = samples[-1]
        last["jobs"] *= 2
        last["worker"].update(restarts=23, listener_failures=3, cleanup={"network_cleanup_deferred": NOW})
        report = self.monitor(samples)
        self.assertEqual(report["queued"], 1)
        self.assertEqual(report["pending_without_jobs"], 2)
        self.assertEqual(report["slots"], 1)
        self.assertEqual(set(report["alerts"]), {"restart_storm", "listener_failures",
                                                "network_cleanup_deferred", "queue_stalled"})
        self.assertNotIn("example-app", json.dumps(report))
        self.assertNotIn(CONTROLLER, json.dumps(report))

    def test_absent_cleanup_evidence_is_unknown(self):
        sample = self.sample(NOW)
        self.assertNotIn("cleanup", self.monitor([sample])["unknown"])
        del sample["worker"]["cleanup"]
        self.assertIn("cleanup", self.monitor([sample])["unknown"])

    def test_rolling_counters_reset_and_stale_cleanup_expires(self):
        samples = [self.sample(at) for at in (NOW - 601, NOW - 300, NOW)]
        for sample, count in zip(samples, (0, 21, 23)):
            sample["worker"].update(restarts=count, listener_failures=2, cleanup={"storage_cleanup_deferred": NOW - 601})
        report = self.monitor(samples)
        self.assertEqual(report["restart_increase"], 2)
        self.assertEqual(report["alerts"], [])
        between = self.sample(NOW - 120)
        between["worker"] = None
        samples[1]["worker"]["restarts"] = 20
        self.assertIn("restart_storm", self.monitor([samples[1], between, samples[-1]])["alerts"])
        after = self.sample(NOW - 60)
        after["worker"]["restarts"] = 23
        repeated = {**after, "observed_at": NOW - 30}
        self.assertIn("restart_storm", self.monitor([samples[1], after, repeated, samples[-1]])["alerts"])
        for change in ({"generation": "b" * 64}, {"restarts": 1}, {"observed_at": NOW - 300}):
            with self.subTest(change=change), patch.dict(samples[-1]["worker"], change):
                self.assertIsNone(self.monitor(samples)["restart_increase"])

    def test_breaks_in_queue_evidence_restart_the_window(self):
        for key, changes in (
            ("worker", {"ready": False}), ("worker", {"current": 2}),
            ("worker", {"observed_at": NOW - 900}), ("worker", {"pool": "other"}),
            ("job", {"assignment": "expected_group"}), ("job", {"status": "pending"}),
            ("job", {"created_at": None}), ("job", {"only_expected_label": False}),
            ("report", {"job_id": 42}), ("report", {"repository": "example-org/other"}),
            ("report", {"observed_at": NOW + 1}), ("admission", {"observed_at": NOW - 900}),
            ("sample", {"routing_verified": False}), ("worker", {"network": {}}),
            ("sample", {"coverage": "filtered"}), ("sample", {"jobs": []}),
        ):
            with self.subTest(changes=changes):
                samples = [self.sample(at) for at in range(NOW - 600, NOW + 1, 120)]
                middle = samples[2]
                report = middle["jobs"][0]
                {"report": report, "job": report["job"], "worker": middle["worker"],
                 "admission": middle["admission"], "sample": middle}[key].update(changes)
                self.assertEqual(self.monitor(samples)["alerts"], [])

    def test_queue_window_needs_overlapping_capacity_and_no_progress(self):
        samples = [self.sample(at) for at in range(NOW - 600, NOW + 1, 60)]
        last = samples[-1]
        with patch.dict(samples[4], jobs=samples[3]["jobs"]):
            self.assertIn("queue_stalled", self.monitor(samples)["alerts"])
        for key, value in (("disk_at", NOW - 76), ("labels", ["other"])):
            with self.subTest(key=key):
                with patch.dict(last["worker"], {key: value}):
                    self.assertIsNone(self.monitor(samples)["slots"])
        for index, lag in ((-1, 60), (4, 70)):
            with self.subTest(index=index):
                at = samples[index]["observed_at"] - lag
                with patch.dict(samples[index]["worker"], controller_at=at, poll_at=at, disk_at=at):
                    self.assertNotIn("queue_stalled", self.monitor(samples)["alerts"])
        for sample in samples:
            sample["jobs"][0]["observed_at"] -= 60
        self.assertNotIn("queue_stalled", self.monitor(samples)["alerts"])
        for sample in samples:
            sample["jobs"][0]["observed_at"] += 60
        assigned = deepcopy(last["jobs"][0])
        assigned["job_id"] = 42
        assigned["job"].update(assignment="expected_group", runner_id=71, status="in_progress")
        last["jobs"].append(assigned)
        report = self.monitor(samples)
        self.assertEqual(report["queued"], 1)
        self.assertNotIn("queue_stalled", report["alerts"])

        for sample in samples[:-1]:
            sample["jobs"].append({**assigned, "observed_at": sample["observed_at"]})
        self.assertIn("queue_stalled", self.monitor(samples)["alerts"])

        first = samples[0]
        for lag in (1, 50):
            with self.subTest(assignment_lag=lag):
                assigned_at = first["observed_at"] + lag
                with patch.dict(first, observed_at=assigned_at), patch.dict(first["jobs"][1], observed_at=assigned_at):
                    self.assertNotIn("queue_stalled", self.monitor(samples)["alerts"])

    def test_idle_and_reserved_capacity(self):
        sample = self.sample(NOW)
        sample["jobs"] = []
        sample["worker"].update(current=0, busy=0)
        self.assertEqual(self.monitor([sample])["alerts"], [])
        sample["worker"]["network"]["free"] = 3
        self.assertEqual(self.monitor([sample])["alerts"], ["network_reserve"])
        sample["worker"]["effective"] = 2
        self.assertIn("capacity_mismatch", self.monitor([sample])["alerts"])

    def test_wrong_attempt_and_other_runner_group(self):
        for changes, expected in (
            ({"run_attempt": 1}, "job_identity_mismatch"),
            ({"runner_id": 71, "runner_group_id": 18, "status": "in_progress"}, "other_group"),
        ):
            with self.subTest(changes=changes):
                self.api.replies[page(JOB_ROUTE)][0]["jobs"] = [job(**changes)]
                report = observer.observe_job(self.api.get, "example-org/example-app", 31, 2, 41, 17, "docker-ci",
                                              clock=lambda: NOW)
                self.assertEqual(report.get("reason") or report["job"]["assignment"], expected)
                self.assertNotIn("runner_id", report.get("job", {}))

    def test_rest_transport_uses_only_get_and_controls_failures(self):
        def transfer(status, body, **headers):
            metadata = json.dumps(headers, indent=2).encode()
            return subprocess.CompletedProcess([], 0, stdout=body + b"\x1e%d\n" % status + metadata)

        with patch.object(observer.subprocess, "run") as run:
            with self.assertRaisesRegex(observer.ObservationError, "^invalid_credential$"):
                observer.GitHubRead("fictional\r\nsecret")(ORG)
            run.assert_not_called()
            request = observer.GitHubRead("fictional-token")
            for status, reason in ((200, None), (401, "permission_denied"), (403, "permission_denied"),
                                   (429, "rate_limited"), (302, "api_failure"), (503, "api_failure")):
                with self.subTest(status=status):
                    run.return_value = transfer(status, b'{"login":"Example-Org"}')
                    if reason:
                        with self.assertRaisesRegex(observer.ObservationError, "^" + reason + "$"):
                            request(ORG)
                    else:
                        self.assertEqual(request(ORG)[0], {"login": "Example-Org"})
            links = [
                f'<https://api.github.com{page(REPOS, 3)}>; rel="last"',
                f'<https://api.github.com{page(REPOS, 2)}>; rel="next"',
            ]
            run.return_value = transfer(200, b'{"login":"Example-Org"}', link=links)
            self.assertEqual(request(ORG)[1], ", ".join(links))
            run.return_value = transfer(403, b"{}", **{"x-ratelimit-remaining": ["0"]})
            with self.assertRaisesRegex(observer.ObservationError, "^rate_limited$"):
                request(ORG)
            run.side_effect = OSError("private error")
            with self.assertRaisesRegex(observer.ObservationError, "^api_failure$"):
                request(ORG)
            for call in run.call_args_list:
                command = call.args[0]
                self.assertEqual(command[:2], ["curl", "--disable"])
                self.assertEqual(command[command.index("--request") + 1], "GET")
                self.assertEqual(command[-1], "https://api.github.com" + ORG)
                self.assertNotIn("fictional-token", " ".join(command))
                self.assertNotIn("--location", command)
                self.assertIn(b"fictional-token", call.kwargs["input"])

    def test_deadline_terminates_a_blocked_http_process(self):
        run = subprocess.run
        pids = []

        def block(_command, **kwargs):
            self.assertLessEqual(kwargs["timeout"], 1.0)
            fixture = "import os, signal; print(os.getpid(), flush=True); signal.pause()"
            try:
                run([sys.executable, "-c", fixture], **kwargs)
            except subprocess.TimeoutExpired as error:
                pids.append(int(error.stdout))
                raise

        request = observer.GitHubRead("fictional-token")
        request.deadline = time.monotonic() + 1
        with patch.object(observer.subprocess, "run", side_effect=block):
            report = observer.observe_policy(self.policy, request, clock=lambda: NOW)
        self.assertEqual(report["reasons"], ["api_timeout"])
        self.assertEqual(len(pids), 1)
        self.assertFalse(Path(f"/proc/{pids[0]}").exists())


if __name__ == "__main__":
    unittest.main()
