"""Exercise deployer observation with synthetic protected records and HTTP reads."""

from contextlib import closing, contextmanager
from datetime import datetime, timezone
import fcntl
from http.client import HTTPConnection
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
from threading import Thread
import unittest
from unittest.mock import patch

import deployer_observer as web
import deployer_snapshot as snapshot
import endpoint_snapshot_store as store
from observer_http import ObserverServer


NOW = 1786000000
RELEASE = "a" * 40
APPROVED = "b" * 40
DEPLOYED = "c" * 40
RETAINED = "d" * 40
SHA256 = "sha256:" + "e" * 64
BEARER = "z" * 43


def utc(value):
    return datetime.fromtimestamp(value, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class DeployerObserverTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.gid = os.getgid()
        self.enterContext(patch.object(store, "OWNER_UID", os.getuid()))
        self.enterContext(patch.object(store, "INITIAL_GID", self.gid))
        self.enterContext(patch.object(snapshot, "ROOT_GID", self.gid))
        self.state = self.directory("var/lib/ci-fleet-deployer")
        self.log = self.directory("var/log/ci-fleet-deployer")
        if os.getuid() == 0:
            lock_parent = self.directory("run/lock", 0o1777)
            (self.root / "var/lock").symlink_to("../run/lock")
            self.lock = self.directory(lock_parent / "ci-fleet-deployer")
        else:
            self.lock = self.directory("var/lock/ci-fleet-deployer")
        self.install = self.directory("opt/ci-fleet-deployer", 0o755)
        self.release = self.install / "releases" / RELEASE
        self.directory(self.release, 0o755)
        self.directory(self.release / "scripts", 0o755)
        self.directory(self.release / "deploy", 0o755)
        self.directory(self.release / "deploy/deployer", 0o755)
        for name in snapshot.CORE_SCRIPTS:
            self.write(self.release / name, "exit 101\n", 0o755)
        for name in snapshot.CORE_UNITS:
            self.write(self.release / "deploy/deployer" / name, "[Unit]\n", 0o644)
        inputs = subprocess.check_output(
            ["sha256sum", *snapshot.CORE_SCRIPTS, *sorted(f"deploy/deployer/{name}" for name in snapshot.CORE_UNITS)],
            cwd=self.release)
        self.write(self.release / ".ci-fleet-tree-sha256", hashlib.sha256(inputs).hexdigest() + "\n", 0o644)
        (self.install / "current").symlink_to("releases/" + RELEASE)
        self.journal = self.directory(self.install / ".installer-transactions")
        self.evidence = self.directory("etc/ci-fleet-deployer/evidence")
        self.directory(self.evidence.parent)
        self.base = self.directory("var/lib/ci-fleet-deployer-observer", 0o750)
        self.directory(self.base / "exports", 0o750)

        self.policy = self.policy_for(APPROVED)
        self.pair(self.state / "install-state.json", self.state / "active-policy.conf", self.policy)
        self.approval = self.approval_for(APPROVED)
        self.write_config(self.evidence / "approval.conf", self.approval)
        self.write_config(self.state / "request.conf", self.approval)
        self.write_config(self.evidence / "checkpoint.conf",
                          {"SCHEMA_VERSION": "1", "ENVIRONMENT": "staging", "TARGET_ID": "example-staging",
                           "CHECKPOINT_ID": "private-backup-id", "RECORDED_AT": utc(NOW - 3600)})
        self.deployed = self.directory(self.state / "deployed")
        self.deployed_pair = self.directory(self.deployed / ".snapshot.fixture")
        (self.deployed / "current").symlink_to(".snapshot.fixture")
        self.pair(self.deployed_pair / "state.json", self.deployed_pair / "policy.conf", self.policy_for(DEPLOYED))
        self.pair(self.state / "last-known-good.json", self.state / "last-known-good-policy.conf",
                  self.policy_for(RETAINED))

    def directory(self, path, mode=0o700):
        path = self.root / path
        path.mkdir(parents=True, exist_ok=True)
        path.chmod(mode)
        return path

    def write(self, path, value, mode=0o600):
        path.write_text(value)
        path.chmod(mode)

    def write_config(self, path, values):
        self.write(path, "".join(f"{key}={value}\n" for key, value in values.items()))

    def policy_for(self, source):
        return {
            "SCHEMA_VERSION": "1", "ENVIRONMENT": "staging", "TARGET_ID": "example-staging",
            "CORE_REF": RELEASE, "DEPLOYER_IDENTITY": "example-deployer", "SOURCE_COMMIT": source,
            "ARTIFACT_IMAGE": "private-registry.example.invalid/example@" + SHA256,
            "APPROVAL_PROVIDER": "manual-exact-head",
            "APPROVAL_EVIDENCE_PATH": "/etc/ci-fleet-deployer/evidence/approval.conf",
            "CHECKPOINT_EVIDENCE_PATH": "/etc/ci-fleet-deployer/evidence/checkpoint.conf",
            "CREDENTIAL_REF": "/etc/ci-fleet-deployer/credentials/private-credential",
            "CREDENTIAL_PROVIDER": "file", "CREDENTIAL_SCOPE": "staging",
            "ADAPTER_PATH": "/etc/ci-fleet-deployer/adapters/private-adapter", "ADAPTER_SHA256": "a" * 64,
            "DOCKER_SOCKET": "/path/to/private-socket", "NETWORK_HOST": "private-backend.example.invalid",
            "MIN_DISK_GIB": "1", "REQUIRE_COMPOSE": "1",
        }

    def approval_for(self, source):
        policy = self.policy_for(source)
        return {
            **{k: policy[k] for k in ("SCHEMA_VERSION", "ENVIRONMENT", "TARGET_ID", "SOURCE_COMMIT", "ARTIFACT_IMAGE")},
            "APPROVAL_ID": "private-replay-material", "APPROVAL_IDENTITY": "private-approver",
            "POLICY_IDENTITY": "private-policy-id", "APPROVED_AT": utc(NOW - 1800),
        }

    def pair(self, state, conf, policy):
        self.write_config(conf, policy)
        self.write(state, json.dumps({**{key: policy[field] for key, field in snapshot.PAIR_FIELDS.items()},
                                      "installed_at": utc(NOW - 86400)}))

    def completed_deploy(self):
        self.write_config(self.state / "last-request.conf", self.approval_for(DEPLOYED))
        self.write(self.log / "audit.log", f"time={utc(NOW - 900)} environment=staging target=example-staging "
                   f"source={DEPLOYED} artifact={SHA256} approval=private-replay-material approver=private-approver "
                   "policy=private-policy-id checkpoint=private-backup-id authorized_by=none gate=none result=success\n")

    def publish(self, sampled=NOW, services=None):
        value = snapshot.collect(self.root, sampled)
        value["services"] = services or dict.fromkeys(snapshot.SERVICES, "inactive")
        value["services_observed_at"] = sampled
        web.validate(value)
        store.publish_endpoint(self.base, value, self.gid)
        return value

    def start_web(self):
        with closing(socket.socket()) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            self.server = ObserverServer(listener.dup(), web.DeployerObserver(self.base, self.gid, BEARER))
        self.addCleanup(self.server.server_close)
        thread = Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)

    def request(self, path, method="GET", authenticated=True):
        headers = {"Authorization": "Bearer " + BEARER} if authenticated else {"Remote-User": "operator"}
        with closing(HTTPConnection(*self.server.server_address, timeout=5)) as connection:
            connection.request(method, path, headers=headers)
            response = connection.getresponse()
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            return response.status, response.read().decode()

    def test_baseline_requires_separate_completion_evidence(self):
        initial = self.publish()
        self.assertEqual(initial["deployed"], snapshot.evidence("unconfirmed"))
        self.assertEqual(initial["rollback_baseline"]["source_commit"], DEPLOYED)
        self.completed_deploy()
        value = self.publish()
        self.assertEqual(value["runtime_revision"], RELEASE)
        self.assertEqual(value["deployed"], snapshot.evidence("recorded", initial["rollback_baseline"], NOW - 900))
        self.assertEqual(value["last_known_good"]["identity"]["source_commit"], RETAINED)
        self.assertEqual(value["last_known_good"]["status"], "retained")
        self.assertIn("rollback_readiness_unverified", value["blockers"])

        # Matching digest alone cannot bridge a different approved image reference.
        candidate = self.policy_for(DEPLOYED)
        candidate["ARTIFACT_IMAGE"] = "other-registry.example.invalid/example@" + SHA256
        self.pair(self.deployed_pair / "state.json", self.deployed_pair / "policy.conf", candidate)
        self.assertEqual(self.publish()["deployed"], snapshot.evidence("unconfirmed"))

    def test_later_uncertain_deployment_invalidates_old_completion(self):
        self.completed_deploy()
        audit = self.log / "audit.log"
        original = audit.read_text()
        for suffix in ("target=example-staging result=failed phase=post-adapter status=unknown\n",
                       "target=example-staging result=consumed phase=pre-adapter status=none\n",
                       "target=example-staging result=succ", "result=consumed phase=pre-adapter status=none\n",
                       "target=??? result=consumed phase=pre-adapter status=none\n"):
            with self.subTest(suffix=suffix):
                self.write(audit, original + f"time={utc(NOW - 300)} environment=staging " + suffix)
                self.assertEqual(self.publish()["deployed"], snapshot.evidence("unconfirmed"))
        self.write(audit, original + f"time={utc(NOW - 300)} environment=staging target=separate-target result=consumed\n")
        self.assertEqual(self.publish()["deployed"]["status"], "recorded")
        self.write(audit, original + f"time={utc(NOW - 300)} environment=other target=??? result=consumed\n")
        self.assertEqual(self.publish()["deployed"], snapshot.evidence("unconfirmed"))

    def test_damaged_runtime_is_unverified(self):
        self.write(self.release / "scripts/deployer-runtime.sh", "exit 102\n", 0o755)
        self.assertIsNone(self.publish()["runtime_revision"])

    def test_checkpoint_requires_a_ledger_compatible_id(self):
        path = self.evidence / "checkpoint.conf"
        record = snapshot.config(path)
        for identity, expected in (("1" + "-" * 127, "matches"), ("-invalid", "invalid"), ("x" * 129, "invalid")):
            with self.subTest(identity=identity):
                self.write_config(path, dict(record, CHECKPOINT_ID=identity))
                result = self.publish()
                self.assertEqual(result["checkpoint"]["status"], expected)
                self.assertEqual("checkpoint_evidence_unverified" in result["blockers"], expected == "invalid")

    def test_unsupported_retained_policy_is_unverified(self):
        self.completed_deploy()
        self.assertEqual(self.publish()["last_known_good"]["status"], "retained")
        retained = self.policy_for(RETAINED)
        retained["UNSUPPORTED_POLICY_KEY"] = "private-unrecognized-value"
        self.pair(self.state / "last-known-good.json", self.state / "last-known-good-policy.conf", retained)
        result = self.publish()
        self.assertEqual(result["runtime_revision"], RELEASE)
        self.assertEqual(result["last_known_good"]["status"], "unconfirmed")
        self.assertEqual(result["last_known_good"]["identity"]["source_commit"], RETAINED)
        self.assertIn("last_known_good_unverified", result["blockers"])

    def test_terminated_service_and_commit_marker_do_not_retire_recovery(self):
        self.completed_deploy()
        runtime_guard = self.directory(self.state / ".adapter-recovery") / "pending-unit"
        self.write(runtime_guard, "ci-fleet-deployer-adapter-1-2.service\n")
        transaction = self.directory(self.journal / ".transaction.fixture")
        self.write(transaction / "kind", "rollback\n")
        self.write(transaction / "adapter-unit", "ci-fleet-deployer-adapter-1-2.service\n")
        self.write(transaction / "rollback-health-unit", "ci-fleet-deployer-adapter-1-3.service\n")
        self.write(transaction / "exclusive-stop.json", '{"outcome":"verified","private":"resource-name"}\n')
        commit = self.directory(transaction / "commit")
        files = {path: path.read_bytes() for path in [runtime_guard, *transaction.glob("*.*"), transaction / "adapter-unit"]}
        value = self.publish()
        self.assertEqual(value["transaction_phase"], "rollback_stop_recorded")
        self.assertEqual(value["guards"]["runtime_adapter"], "present")
        self.assertEqual(value["guards"]["transaction_adapter"], "present")
        self.assertIn("transaction_pending", value["blockers"])
        self.assertIn("transaction_adapter", value["blockers"])
        self.assertEqual(value["deployed"], snapshot.evidence("unconfirmed"))
        self.assertIsNone(value["runtime_revision"])
        marker = commit / "application-rollback-committed"
        self.write(marker, "wrong\n")
        self.assertEqual(self.publish()["transaction_phase"], "unknown")
        self.write(marker, "committed\n", 0o644)
        unverifiable = self.publish()
        self.assertEqual(unverifiable["transaction_phase"], "unknown")
        for key in ("transaction_adapter", "rollback_health"):
            self.assertEqual(unverifiable["guards"][key], "present")
            self.assertIn(key, unverifiable["blockers"])
        self.write(marker, "committed\n")
        self.assertEqual(self.publish()["transaction_phase"], "rollback_commit_recorded")
        self.write(marker.with_suffix(".pending"), "pending\n")
        self.assertEqual(self.publish()["transaction_phase"], "rollback_commit_pending")
        self.assertEqual(files, {path: path.read_bytes() for path in files})

    def test_busy_lock_reports_observed_guards_and_unknown_absence(self):
        active = self.state / "active-operation"
        self.write(active, "pid=1234\n")
        with closing_fd(self.lock) as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            value = self.publish()
        self.assertEqual(value["guards"]["active_operation"], "present")
        self.assertEqual(value["guards"]["runtime_adapter"], "unknown")
        self.assertIn("operation_lock_busy", value["blockers"])
        self.assertEqual(value["transaction_phase"], "unknown")
        self.assertTrue(active.exists())

    def test_collection_allows_exclusive_operation_and_rejects_changed_state(self):
        original = snapshot.observations
        ran = False

        def sample(*args):
            nonlocal ran
            value = original(*args)
            if not ran:
                ran = True
                with closing_fd(self.lock) as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    self.write(self.state / "drained", "")
            return value

        with patch.object(snapshot, "observations", side_effect=sample):
            value = self.publish()
        self.assertIn("operation_evidence_changed", value["blockers"])
        self.assertEqual(value["drain"], "unknown")
        self.assertEqual(self.publish()["drain"], "drained")

    def test_http_shows_ages_and_staleness_and_rejects_extra_fields(self):
        self.write_config(self.state / "request.conf", self.approval_for("f" * 40))
        value = self.publish()
        self.start_web()
        with patch.object(web.time, "time", return_value=NOW + 121):
            status, body = self.request("/api/v1/deployer")
            self.assertEqual(status, 200)
            result = json.loads(body)
            self.assertEqual(result["freshness"], "stale")
            self.assertEqual(result["request"]["status"], "mismatch")
            self.assertEqual(result["request"]["identity"]["source_commit"], "f" * 40)
            self.assertEqual(result["approval"]["age_seconds"], 1921)
            self.assertEqual(result["checkpoint"]["age_seconds"], 3721)
            self.assertIn("Current deployment and recovery state are unknown", self.request("/")[1])
            self.assertEqual(self.request("/", method="HEAD"), (200, ""))
            self.assertEqual(self.request("/api/v1/deployer", authenticated=False)[0], 401)
            self.assertEqual(self.request("/api/v1/deployer", method="POST")[0], 405)
            self.assertEqual(self.request("/api/v1/tester")[0], 404)
        for marker in ("private-registry", "private-replay-material", "private-approver", "private-policy-id",
                       "private-backup-id", "private-backend", "private-socket", "private-credential"):
            self.assertNotIn(marker, body)
        value["approval"]["path"] = "/private/approval"
        store.publish_endpoint(self.base, value, self.gid)
        self.assertEqual(self.request("/api/v1/deployer")[0], 503)
        self.assertIn("snapshot is unavailable", self.request("/")[1])

    def test_manager_failure_leaves_snapshot_and_guards_available(self):
        record = self.directory(self.state / ".adapter-recovery") / "pending-unit"
        self.write(record, "ci-fleet-deployer-adapter-20-30.service\n")
        with patch.object(snapshot.subprocess, "run", side_effect=subprocess.TimeoutExpired("systemctl", 2)):
            service_states = {name: snapshot.service_state(unit) for name, unit in snapshot.SERVICES.items()}
        value = self.publish(services=service_states)
        self.assertEqual(set(value["services"].values()), {"unknown"})
        self.assertEqual(value["guards"]["runtime_adapter"], "present")
        self.assertTrue(record.exists())
        self.start_web()
        self.assertEqual(self.request("/api/v1/deployer")[0], 200)
        (self.base / "exports/endpoint.json").unlink()
        self.assertEqual(self.request("/api/v1/deployer")[0], 503)
        self.assertTrue(record.exists())

    def test_web_identity_check_refuses_static_names_and_an_existing_dynamic_lease(self):
        def unassigned(name):
            self.assertEqual(name, "ci-fleet-deployer-web")
            raise KeyError(name)

        runtime = self.directory("run/systemd/dynamic-uid")
        with patch.object(snapshot.pwd, "getpwnam", unassigned), \
                patch.object(snapshot.grp, "getgrnam", unassigned):
            snapshot.check_web_identity(runtime)
            for module, lookup in ((snapshot.pwd, "getpwnam"), (snapshot.grp, "getgrnam")):
                with self.subTest(lookup=lookup), patch.object(module, lookup, return_value=object()), \
                        self.assertRaisesRegex(ValueError, "observer_web_identity_in_use"):
                    snapshot.check_web_identity(runtime)
            # A stale or negatively cached NSS lookup cannot hide an existing lease.
            (runtime / "direct:ci-fleet-deployer-web").symlink_to("61190")
            with self.assertRaisesRegex(ValueError, "observer_web_identity_in_use"):
                snapshot.check_web_identity(runtime)


@contextmanager
def closing_fd(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        yield descriptor
    finally:
        os.close(descriptor)


if __name__ == "__main__":
    unittest.main()
