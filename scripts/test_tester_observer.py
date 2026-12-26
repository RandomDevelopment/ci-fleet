"""Exercise the tester observer with protected state and a loopback HTTP socket."""

from contextlib import closing
import fcntl
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
from threading import Thread
import time
import unittest
from unittest.mock import patch

import endpoint_snapshot_store as store
from observer_http import ObserverServer
import tester_observer as web
import tester_snapshot as snapshot


REVISION = "a" * 40
OLD_REVISION = "b" * 40
DIGEST = "sha256:" + "c" * 64
BOOT = "12345678-1234-4567-9876-123456789abc"
INVOCATION = "12" * 16
BEARER = "x" * 43


class TesterObserverTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.now = int(time.time())
        self.gid = os.getgid()
        owner = patch.object(store, "OWNER_UID", os.getuid())
        owner.start()
        self.addCleanup(owner.stop)
        self.state = self.root / snapshot.STATE.relative_to("/")
        self.evidence = self.state / "observation"
        self.environments = self.state / "environments"
        self.locks = self.directory(snapshot.LOCKS.relative_to("/"), 0o755)
        if os.getuid() == 0:
            self.locks.parent.chmod(0o1777)
        for name in ("runtime.lock", "lifecycle.lock"):
            self.write(self.locks / name, "")
        for path in (self.state, self.evidence, self.environments):
            self.directory(path.relative_to(self.root), 0o700)
        release = self.directory(snapshot.RELEASES.relative_to("/") / REVISION, 0o755)
        self.write(release / ".ci-fleet-source-revision", REVISION + "\n", mode=0o444)
        release.chmod(0o555)
        self.addCleanup(release.chmod, 0o755)
        (release.parent.parent / "current").symlink_to(release)
        boot = self.root / "proc/sys/kernel/random/boot_id"
        boot.parent.mkdir(parents=True)
        self.write(boot, BOOT + "\n")
        self.base = self.root / snapshot.BASE.relative_to("/")
        for path in (self.base, self.base / "exports"):
            self.directory(path.relative_to(self.root), 0o750)
        self.docker = {"ActiveState": "active", "InvocationID": INVOCATION}
        self.last_health = {"ActiveState": "inactive", "Result": "success",
                            "ExecMainExitTimestamp": str(self.now - 10)}
        self.env = self.environments / "preview.state"
        self.write_environment(self.now + 60)
        self.write_health("running", "reachable")

    def directory(self, relative, mode):
        path = self.root / relative
        path.mkdir(parents=True, mode=mode)
        path.chmod(mode)
        return path

    def write(self, path, content, mode=0o600):
        path.write_text(content, encoding="utf-8")
        path.chmod(mode)

    def write_environment(self, expires):
        self.write(self.env, "\n".join((
            "ENVIRONMENT=preview", "PROJECT=sample-project", "OWNER=private-user@example.invalid",
            f"COMPOSE_FILE={self.env.with_suffix('.compose.json')}", "ROUTE_SERVICE=web",
            "ROUTE_PORT=18080", f"EXPIRES_AT={expires}", f"SOURCE_REVISION={OLD_REVISION}",
            f"IMAGE_DIGESTS={DIGEST}", f"UPDATED_AT={self.now - 30}",
        )) + "\n")

    def write_health(self, status, route, invocation=INVOCATION):
        identity = subprocess.check_output(["stat", "-c", "%d:%i:%y:%z", self.env], text=True,
                                           env={"LC_ALL": "C", "TZ": "UTC"}).strip()
        self.write(self.evidence / "health.preview", "\n".join((
            str(self.now - 10), BOOT, invocation, REVISION, identity, status, route,
        )) + "\n")

    def unit_properties(self, unit, *_):
        if unit == "docker.service":
            return self.docker
        if unit == "ci-fleet-tester-health.service":
            return self.last_health
        if unit.endswith(".timer"):
            return {"ActiveState": "active"}
        return {}

    def publish(self):
        with patch.object(snapshot, "unit_properties", self.unit_properties):
            value = snapshot.collect(self.root, self.now)
        web.validate(value)
        store.publish_endpoint(self.base, value, self.gid)
        return value

    def start_web(self):
        with closing(socket.socket()) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            self.server = ObserverServer(listener.dup(), web.TesterObserver(self.base, self.gid, BEARER))
        self.addCleanup(self.server.server_close)
        server = Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        server.start()
        self.addCleanup(server.join)
        self.addCleanup(self.server.shutdown)

    def request(self, path="/", *, method="GET", authenticated=True):
        headers = {"Authorization": "Bearer " + BEARER} if authenticated else {"X-Forwarded-User": "operator"}
        connection = HTTPConnection(*self.server.server_address, timeout=5)
        try:
            connection.request(method, path, headers=headers)
            response = connection.getresponse()
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            return response.status, response.read().decode("utf-8")
        finally:
            connection.close()

    def test_http_accepts_only_authenticated_reads_of_the_allowlist(self):
        original = self.env.read_bytes()
        value = self.publish()
        with closing(socket.socket()) as application:
            application.bind(("127.0.0.1", 0))
            application.listen()
            with closing(socket.socket()) as contender, self.assertRaises(OSError):
                contender.bind(application.getsockname())
            self.start_web()
            with closing(socket.create_connection(application.getsockname(), timeout=2)):
                with closing(application.accept()[0]):
                    pass
        for path in ("/", "/tester.css", "/api/v1/tester"):
            self.assertEqual(self.request(path, authenticated=False)[0], 401)
            self.assertEqual(self.request(path, method="HEAD"), (200, ""))
            self.assertEqual(self.request(path, method="POST")[0], 405)
        for path in ("/jobs", "/api/v1/jobs", "/reset", "/remove", "/?environment=preview"):
            self.assertEqual(self.request(path)[0], 404)
        status, body = self.request("/api/v1/tester")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["tester_revision"], REVISION)
        self.assertEqual(value["environments"][0]["recorded_by_tester_revision"], OLD_REVISION)
        self.assertEqual(value["environments"][0]["image_digests"], [DIGEST])
        self.assertEqual(value["environments"][0]["observation"]["reachability"], "reachable")
        page = self.request()[1]
        for excluded in ("private-user", "example.invalid", "18080", ".compose.json", BEARER):
            self.assertNotIn(excluded, body + page)
        self.assertIn("Application source revision</dt><dd>Unknown", page)
        self.assertEqual(self.env.read_bytes(), original)

    def test_failure_and_malformed_state_do_not_reuse_health(self):
        self.start_web()
        self.write_health("unhealthy", "unreachable")
        self.assertEqual(self.publish()["environments"][0]["observation"]["health"], "unhealthy")
        self.docker["InvocationID"] = "34" * 16
        self.assertIsNone(self.publish()["environments"][0]["observation"])
        self.docker["InvocationID"] = INVOCATION
        finished = time.strftime("Mon %Y-%m-%d %H:%M:%S UTC", time.gmtime(self.now - 10))
        self.last_health["ExecMainExitTimestamp"] = finished
        result = self.publish()["maintenance"]["health"]
        self.assertEqual((result["last_result"], result["last_finished_at"]), ("succeeded", self.now - 10))
        started = time.strftime("Mon %Y-%m-%d %H:%M:%S UTC", time.gmtime(self.now - 2))
        with patch.object(snapshot.subprocess, "run") as systemctl:
            systemctl.return_value.stdout = f"ActiveState=failed\nResult=exit-code\nExecMainStartTimestamp={started}\n"
            self.last_health = snapshot.unit_properties("ci-fleet-tester-health.service", "ExecMainStartTimestamp")
            self.assertEqual(systemctl.call_args.kwargs["env"], {"LC_ALL": "C", "TZ": "UTC"})
        self.assertIsNone(self.publish()["environments"][0]["observation"])
        self.last_health["ExecMainStartTimestamp"] = "invalid"
        self.assertIsNone(self.publish()["environments"][0]["observation"])
        self.docker = {"ActiveState": "failed"}
        self.last_health = {"ActiveState": "failed", "Result": "exit-code", "StatusText": "raw.probe.internal"}
        self.publish()
        status, body = self.request("/api/v1/tester")
        self.assertEqual(status, 200)
        value = json.loads(body)
        self.assertEqual(value["maintenance"]["health"]["last_result"], "failed")
        self.assertEqual(value["environments"][0]["declared_route"], "approved_loopback")
        self.assertIsNone(value["environments"][0]["observation"])
        self.assertNotIn("raw.probe.internal", body)
        with self.env.open("a") as stream:
            stream.write("ENVIRONMENT=private.internal\n")
        broken = self.env.read_bytes()
        value = self.publish()
        self.assertEqual(value["inventory"], "incomplete")
        self.assertFalse(value["environments"])
        self.assertEqual(self.env.read_bytes(), broken)
        value["private"] = "never rendered"
        store.publish_endpoint(self.base, value, self.gid)
        self.assertEqual(self.request("/api/v1/tester")[0], 503)
        self.assertIn("health and recovery are unknown", self.request()[1])
        self.env.unlink()
        self.environments.rmdir()
        value = self.publish()
        self.assertEqual(value["inventory"], "unavailable")
        self.assertEqual(value["tester_revision"], REVISION)
        self.assertEqual(self.request("/api/v1/tester")[0], 200)

    def test_docker_restart_during_collection_invalidates_health(self):
        properties = self.unit_properties
        for after in ({"ActiveState": "active", "InvocationID": "34" * 16}, {}):
            with self.subTest(after=after):
                samples = iter((self.docker, after))

                def during_restart(unit, *names):
                    return next(samples) if unit == "docker.service" else properties(unit, *names)

                with patch.object(self, "unit_properties", side_effect=during_restart):
                    value = self.publish()
                self.assertIsNone(value["environments"][0]["observation"])
                self.assertEqual(value["docker"], after.get("ActiveState", "unknown"))

    def test_interrupted_activation_and_rollback_never_claim_current_revision(self):
        journal = self.state / "activation-pending"
        for flag, recovery in (("1", "activation_pending"), ("0", "rollback_pending")):
            content = f"{OLD_REVISION} {REVISION} {flag} probes 1 2 {BOOT}\n"
            self.write(journal, content)
            value = self.publish()
            self.assertEqual(value["recovery"], recovery)
            self.assertIsNone(value["tester_revision"])
            self.assertIsNone(value["environments"][0]["observation"])
            self.assertEqual(journal.read_text(), content)
        with (self.locks / "lifecycle.lock").open() as locked:
            fcntl.flock(locked, fcntl.LOCK_EX)
            value = self.publish()
            self.assertEqual(value["recovery"], "rollback_pending")
            self.assertEqual(value["inventory"], "unavailable")
        self.write(journal, "interrupted")
        self.assertEqual(self.publish()["recovery"], "unknown")
        journal.unlink()
        self.assertEqual(self.publish()["tester_revision"], REVISION)

    def test_expiry_and_cleanup_have_separate_evidence(self):
        expiry = self.evidence / "cleanup"
        self.write_environment(self.now - 1)
        self.write(expiry, f"{self.now - 1}\npreview\nunknown\n")
        value = web.current_view(self.publish(), self.now)
        self.assertEqual(value["environments"][0]["expiry_status"], "expired")
        self.assertEqual(value["operations"]["cleanup"]["outcome"], "unknown")
        self.assertTrue(self.env.exists())
        self.env.unlink()
        self.assertEqual(self.publish()["operations"]["cleanup"]["outcome"], "unknown")
        self.write(expiry, f"{self.now}\npreview\nsucceeded\n")
        value = self.publish()
        self.assertFalse(value["environments"])
        self.assertEqual(value["operations"]["cleanup"]["outcome"], "succeeded")
        self.assertEqual(web.current_view(value, self.now + 121)["freshness"], "stale")


if __name__ == "__main__":
    unittest.main()
