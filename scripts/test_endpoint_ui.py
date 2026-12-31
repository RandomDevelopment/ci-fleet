"""Exercise the worker observer over HTTP against protected temporary exports."""

from contextlib import closing
import grp
from html import unescape
from http.client import HTTPConnection
import json
import os
import re
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
from threading import Thread
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
from urllib.parse import urlencode

import endpoint_jobs as jobs
import endpoint_snapshot as snapshot
import endpoint_snapshot_store as store
import endpoint_ui as ui
import observer_http as http
import install_worker_observer as installation
from endpoint_views import time_text
from test_endpoint_jobs import GEN, GEN2, HEADERS, SCALE, active, frame, state, terminal
from test_endpoint_snapshot import BEARER, CONTROLLER, NOW, documents


class PackagedWorkerObserverTests(unittest.TestCase):
    def test_port_conflict_rejects_activation_without_changing_a_listener(self):
        observer = installation.Installation(Path("/"))
        with patch.object(observer, "unit_ownership", return_value=False), \
                patch.object(observer, "boot_link", return_value=None), \
                patch.object(installation.socket, "socket") as socket_factory, \
                patch.object(installation, "systemctl") as systemctl:
            probe = socket_factory.return_value
            probe.bind.side_effect = OSError("occupied")
            with self.assertRaisesRegex(ValueError, "observer_loopback_port_unavailable"):
                observer.available_port()
            probe.bind.assert_called_once_with(("127.0.0.1", 80))
            probe.close.assert_called_once()
            systemctl.assert_not_called()

    def test_unprivileged_launcher_serves_existing_views_and_exports(self):
        with tempfile.TemporaryDirectory() as directory, closing(socket.socket()) as listener:
            root = Path(directory)
            root.chmod(0o755)
            gid = grp.getgrnam("nogroup").gr_gid
            package = root / "release/scripts"
            shutil.copytree(Path(ui.__file__).parent, package, ignore=shutil.ignore_patterns("__pycache__"))
            base = root / "observer"
            for path in (base, base / "exports"):
                path.mkdir(mode=0o750)
                os.chown(path, 0, gid)
                path.chmod(0o750)
            private = base / "private"
            private.mkdir(mode=0o700)
            (private / "records").write_text("fixture private data")
            store.publish_endpoint(base, snapshot.build_snapshot(CONTROLLER, documents(), {}, now=NOW), gid)
            now = int(time.time())
            job = dict(terminal(), last_observed_at=now - 2, completion_observed_at=now - 2, finished_at=now - 4)
            result = jobs.projection({**state(1, GEN), "record_count": 1}, frame(job), now)
            with store.publication_lock(base, gid) as fd:
                store.publish_jobs(base, result, gid, directory_fd=fd)

            credentials = root / "credentials"
            credentials.mkdir(mode=0o700)
            os.chown(credentials, 65534, gid)
            bearer = secrets.token_urlsafe(32)
            credential = credentials / "backend-bearer"
            credential.write_text(bearer, encoding="ascii")
            os.chown(credential, 65534, gid)
            credential.chmod(0o400)
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            address = listener.getsockname()
            child = """
import os
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
from run_worker_observer import main
os.dup2(int(sys.argv[2]), 3)
os.setgroups([int(sys.argv[3])])
os.setgid(65532)
os.setuid(65534)
os.environ.update(LISTEN_PID=str(os.getpid()), LISTEN_FDS="1", CREDENTIALS_DIRECTORY=sys.argv[6])
base = Path(sys.argv[4])
assert not os.access(base / "private/records", os.R_OK)
raise SystemExit(main(sys.argv[7], base=base, group="nogroup", port=int(sys.argv[5])))
"""
            with subprocess.Popen(
                [sys.executable, "-EsB", "-c", child, str(package), str(listener.fileno()), str(gid),
                 str(base), str(address[1]), str(credentials), CONTROLLER], pass_fds=(listener.fileno(),),
                stderr=subprocess.PIPE,
            ) as process:
                listener.close()
                try:
                    def request(path, headers, method="GET"):
                        with closing(HTTPConnection(*address, timeout=5)) as connection:
                            connection.request(method, path, headers=headers)
                            response = connection.getresponse()
                            return response.status, response.read()

                    self.assertEqual(request("/", {"X-Forwarded-User": "operator"})[0], 401)
                    headers = {"Authorization": "Bearer " + bearer}
                    for route, title in {"/": b"Overview", "/jobs": b"Jobs", "/health": b"Health",
                                         "/configuration": b"Configuration", "/enrollment": b"Enrollment"}.items():
                        status, page = request(route, headers)
                        self.assertEqual(status, 200)
                        self.assertIn(b"<h1>" + title + b"</h1>", page)
                    for asset in ("/worker.css", "/worker.js"):
                        self.assertEqual(request(asset, headers), (200, (package / "endpoint_ui_assets" / asset[1:]).read_bytes()))
                    self.assertEqual(json.loads(request("/api/v1/endpoint", headers)[1])["controller"], CONTROLLER)
                    self.assertEqual(len(json.loads(request("/api/v1/jobs", headers)[1])["records"]), 1)
                    self.assertEqual(request("/jobs", headers, "POST")[0], 405)
                    self.assertEqual(request("/private/records", headers)[0], 404)
                finally:
                    if process.poll() is None:
                        process.terminate()
                    _, errors = process.communicate(timeout=5)
                    self.assertEqual(errors, b"")


class WorkerObserverTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name) / "observer"
        self.gid = os.getegid()
        self.exports = self.base / "exports"
        self.base.mkdir(mode=0o750)
        self.exports.mkdir(mode=0o750)
        owner = patch.object(store, "OWNER_UID", os.geteuid())
        owner.start()
        self.addCleanup(owner.stop)
        self.now = NOW
        clock = patch.object(ui, "time", SimpleNamespace(time=lambda: self.now, monotonic=ui.time.monotonic))
        clock.start()
        self.addCleanup(clock.stop)
        self.reader = snapshot.SnapshotReader(self.base, observer_gid=self.gid, controller=CONTROLLER,
                                              backend_bearer=BEARER)
        with closing(socket.socket()) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            self.server = http.ObserverServer(listener.dup(), ui.WorkerObserver(self.reader))
        worker = Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def request(self, path="/", *, method="GET", headers=HEADERS):
        with closing(HTTPConnection(*self.server.server_address, timeout=5)) as connection:
            connection.request(method, path, headers=headers)
            response = connection.getresponse()
            return response.status, dict(response.getheaders()), response.read()

    def json(self, path, **kwargs):
        status, _, body = self.request(path, **kwargs)
        return status, json.loads(body)

    def write(self, name, value):
        staged = self.exports / f"{name}.tmp"
        staged.write_bytes(store.encode_json(value))
        staged.chmod(0o640)
        staged.replace(self.exports / name)

    def endpoint(self, docs=None, *, errors=None, previous=None, jobs_summary=None):
        value = snapshot.build_snapshot(CONTROLLER, docs or documents(), errors or {}, now=NOW, previous=previous)
        if jobs_summary:
            value["sources"]["jobs"] = snapshot.evidence(jobs_summary, observed_at=NOW)
        self.write("endpoint.json", value)
        return value

    def history(self, rows, *, generation=GEN):
        metadata = {**state(len(rows), generation), "record_count": len(rows)}
        value = jobs.projection(metadata, b"".join(map(frame, rows)), NOW)
        self.write("jobs.json", value)
        identity, _ = store.read_jobs(self.base, self.gid)
        return {"scale_set": SCALE, "pending": False, "source_available": True, "last_poll_at": NOW - 1,
                "generation": generation, "export_fingerprint": jobs.fingerprint(identity), "gaps": value["gaps"]}

    def test_authentication_precedes_access_and_routes_are_read_only(self):
        with patch.object(self.reader, "read", side_effect=AssertionError):
            for path in ("/", "/api/v1/jobs", "/api/v1/diagnostics", "/worker.css", "/worker.js", "/missing"):
                status, headers, body = self.request(path, headers={"X-Forwarded-User": "operator"})
                self.assertEqual((status, json.loads(body)), (401, {"error": "authentication_failed"}))
                self.assertEqual(headers["Cache-Control"], "no-store")
                self.assertNotIn("Access-Control-Allow-Origin", headers)
        status, headers, body = self.request("/worker.js", method="HEAD")
        self.assertEqual((status, body), (200, b""))
        self.assertGreater(int(headers["Content-Length"]), 0)
        self.assertIn("default-src 'none'", headers["Content-Security-Policy"])
        status, headers, body = self.request("/jobs", method="POST")
        self.assertEqual((status, headers["Allow"]), (405, "GET, HEAD"))
        self.assertEqual(self.json("/api/v1/diagnostics"), (503, {"error": "observation_unavailable"}))

        for _ in range(http.MAX_HANDLERS):
            self.assertTrue(self.server.handlers.acquire(timeout=5))
            self.addCleanup(self.server.handlers.release)
        self.assertEqual(self.request(headers={})[0], 401)
        self.assertEqual(self.json("/api/v1/endpoint"), (503, {"error": "observer_busy"}))

    def test_access_requires_the_exact_backend_credential_and_gateway_policy(self):
        examples = Path(__file__).resolve().parents[1] / "examples/observer"
        files = {name: (examples / name).read_bytes() for name in ("access.json", "gateway.json")}
        files["backend-bearer"] = BEARER.encode()
        with patch.object(installation, "access_file", side_effect=lambda path: files[path.name]):
            installation.check_access(self.base)
            for invalid in (BEARER + "\n", BEARER[:-1], BEARER + "=", "+" * 43):
                with patch.dict(files, {"backend-bearer": invalid.encode()}), self.assertRaisesRegex(
                        ValueError, "invalid_observer_credential"):
                    installation.check_access(self.base)
            for name, field in (("access.json", "backend_credential_file"),
                                ("gateway.json", "client_authentication_headers")):
                invalid_file = {name: json.dumps({**json.loads(files[name]), field: "untrusted"}).encode()}
                with patch.dict(files, invalid_file), self.assertRaisesRegex(ValueError, "invalid_observer_"):
                    installation.check_access(self.base)

    def test_read_version_and_freshness_are_independent_of_stored_evidence(self):
        stored = self.endpoint()
        self.assertNotIn("read_schema_version", stored)
        for age, state in ((120, "current"), (121, "stale")):
            self.now = stored["sources"]["controller"]["observed_at"] + age
            status, read = self.json("/api/v1/endpoint")
            self.assertEqual(status, 200)
            self.assertEqual(read["schema_version"], stored["schema_version"])
            self.assertEqual(read["read_schema_version"], 1)
            self.assertEqual(read["sources"]["controller"]["freshness"], state)
            self.assertEqual(read["sources"]["installation"]["freshness"], "recorded")
        self.assertEqual(json.loads((self.exports / "endpoint.json").read_bytes()), stored)

    def test_diagnostics_export_shares_only_the_preview_field_list(self):
        docs = documents()
        private = "fixture-secret-local.example"
        docs["reconciliation"].update(controller=CONTROLLER, status="failed", desired_commit="4" * 40,
                                      transaction_phase="pre_transaction", failure_reason="docker_disk_capacity",
                                      message=f"raw {private}", command_line=f"curl https://{private}")
        docs["reconcile_systemd"] = {"unit_result": "success", "timer_state": "active", "observed_at": NOW,
                                    "log": f"private runner log {private}"}
        docs["controller_diagnostics"] = {"version": 1, "controller": CONTROLLER,
                                          "environment": {"TOKEN": private}, "source": private,
                                          "failures": {"runner_exit": {"first_at": NOW - 1000, "last_at": NOW - 899}}}
        docs["cleanup_diagnostics"] = {"version": 1, "controller": CONTROLLER, "failures": {
            "cleanup_result_uncertain": {"first_at": NOW - 70, "last_at": NOW - 60},
            "storage_cleanup_deferred": {"first_at": NOW - 50, "last_at": NOW - 40},
        }}
        docs["runtime_container"] = {"revision": "4" * 40, "state": "restarting", "observed_at": NOW,
                                     "raw_inspect": f"private URL https://{private}"}
        docs["rendered"]["HTTPS_PROXY"] = f"https://{private}"
        history = self.history([dict(terminal(), display_name=private)])
        self.endpoint(docs, jobs_summary=history)
        status, _, payload = self.request("/api/v1/diagnostics")
        self.assertEqual(status, 200)
        self.assertLess(len(payload), 32 * 1024)
        export = json.loads(payload)
        self.assertEqual(set(export), {"schema_version", "published_at", "publisher_freshness", "clock_state",
                                       "observations", "evidence"})
        observations = {row["code"]: row for row in export["observations"]}
        self.assertEqual(set(observations["runner_exit"]),
                         {"code", "component", "summary", "runbook", "phase", "first_observed_at",
                          "last_observed_at", "evidence_at", "freshness", "recovery"})
        self.assertEqual(observations["runner_exit"]["freshness"], "current")
        self.now += 2
        aged = next(row for row in self.json("/api/v1/diagnostics")[1]["observations"] if row["code"] == "runner_exit")
        self.assertEqual(aged["freshness"], "stale")
        self.assertEqual(aged["evidence_at"], observations["runner_exit"]["evidence_at"])
        self.now = NOW
        self.assertEqual(observations["runner_exit"]["first_observed_at"], NOW - 1000)
        self.assertEqual(observations["docker_disk_capacity"]["phase"], "pre_transaction")
        self.assertEqual(observations["docker_disk_capacity"]["recovery"], "no_transaction")
        self.assertEqual(observations["cleanup_result_uncertain"]["recovery"], "unknown")
        self.assertEqual(observations["storage_cleanup_deferred"]["recovery"], "deferred")
        self.assertEqual(export["evidence"]["systemd"]["unit_result"], "success")
        self.assertEqual(export["evidence"]["reconciliation"]["state"], "failed")
        self.assertEqual(export["evidence"]["applied"]["engine_revision"], "2" * 40)
        self.assertEqual(export["evidence"]["controller_runtime"]["revision"], "4" * 40)
        self.assertNotIn(private.encode(), payload)
        self.assertNotIn(CONTROLLER.encode(), payload)
        self.assertNotIn(b"run_id", payload)
        _, _, page = self.request("/health")
        preview = re.search(r'id="diagnostic-preview" tabindex="0">(.*?)</pre>', page.decode(), re.S)
        self.assertEqual(json.loads(unescape(preview[1])), export)

    def test_reconciliation_outcomes_remain_distinct_with_successful_systemd_result(self):
        docs = documents()
        docs["reconcile_systemd"] = {"unit_result": "success", "timer_state": "active", "observed_at": NOW}
        for state, txn, code in (
            ("rolled_back", None, "reconcile_rollback_verified"),
            ("failed", "rollback_unverified", "reconcile_rollback_unverified"),
            ("reconciling", None, "reconcile_outcome_unknown"),
            ("failed", None, "reconcile_outcome_unknown"),
        ):
            with self.subTest(state=state, txn=txn):
                docs["reconciliation"].update(controller=CONTROLLER, status=state, desired_commit="4" * 40,
                                              transaction_outcome=txn, message="rollback complete")
                self.endpoint(docs)
                _, record = self.json("/api/v1/diagnostics")
                self.assertEqual([row["code"] for row in record["observations"]], [code])
                self.assertEqual(record["evidence"]["reconciliation"]["state"], state)
                self.now = NOW + 1000
                self.assertEqual(self.json("/api/v1/diagnostics")[1]["observations"][0]["freshness"], "stale")
                self.now = NOW
        docs["reconciliation"].update(status="failed", applied_commit="", transaction_outcome="rollback_unverified")
        for errors in ({}, {"installation": "source_unavailable"}):
            with self.subTest(errors=errors):
                self.endpoint(docs, errors=errors)
                _, export = self.json("/api/v1/diagnostics")
                self.assertEqual([row["code"] for row in export["observations"]], ["reconcile_rollback_unverified"])
                snapshot_sources = self.json("/api/v1/endpoint")[1]["sources"]
                self.assertNotIn("applied_commit", snapshot_sources["reconciliation"]["data"])
                self.assertEqual(export["evidence"]["applied"]["config_revision"], None if errors else "1" * 40)
        self.endpoint()
        record = self.json("/api/v1/diagnostics")[1]
        self.assertEqual(record["observations"], [])
        self.assertIsNone(record["evidence"]["transaction"]["outcome"])

    def test_request_and_response_bounds(self):
        self.assertLessEqual(http.MAX_HEADERS, 16 * 1024)
        self.assertLessEqual(http.MAX_RESPONSE, 1024 * 1024)
        self.assertLessEqual(http.HEADER_SECONDS, 5)
        self.assertLessEqual(http.IO_SECONDS, 30)
        self.assertLessEqual(ui.PAGE_SIZE, 100)
        self.assertLessEqual(store.MAX_ENDPOINT_BYTES, 64 * 1024)
        self.assertLessEqual(store.MAX_JOB_BYTES, 4 * 1024 * 1024)
        self.assertLessEqual(store.MAX_EXPORT_BYTES, 16 * 1024 * 1024)
        self.assertGreaterEqual(jobs.MIN_INTERVAL_NS, 60 * 10**9)
        self.assertLessEqual(jobs.AGE, 7 * 86400)
        with socket.create_connection(self.server.server_address, timeout=5) as connection:
            connection.sendall(b"GET / HTTP/1.1\r\nHost: observer\r\nX-Long: " + b"x" * http.MAX_HEADERS)
            response = connection.makefile("rb")
            with response:
                self.assertEqual(response.readline(), b"HTTP/1.1 431 Request Header Fields Too Large\r\n")
        self.assertEqual(self.request("/api/v1/jobs?result=success&result=failure")[0], 400)

        partial = Mock()
        partial.recv.return_value = b"GET /"
        with patch.object(http.time, "monotonic", side_effect=[0, http.HEADER_SECONDS]):
            with self.assertRaises(TimeoutError):
                http.receive_headers(partial, http.HEADER_SECONDS)
        partial.recv.assert_called_once()

        with patch.object(http, "MAX_RESPONSE", 1):
            self.assertEqual(self.json("/worker.css"), (503, {"error": "response_too_large"}))

    def test_refresh_controls_stay_outside_observations_during_outages(self):
        for route in ("/", "/jobs", "/health", "/configuration", "/enrollment"):
            with self.subTest(route=route):
                status, _, body = self.request(route)
                self.assertEqual(status, 200)
                controls, observations = body.split(b'id="observations"')
                self.assertIn(b'id="pause-refresh"', controls)
                self.assertIn(b'id="refresh-now"', controls)
                self.assertIn(b'data-available="false"', observations)

    def test_overview_meter_uses_only_fresh_runner_counts(self):
        self.endpoint()
        body = self.request()[2]
        meter = re.search(rb"<meter\b[^>]*>", body)
        self.assertIsNotNone(meter)
        self.assertIn(b'value="1"', meter[0])
        self.assertIn(b'max="2"', meter[0])
        self.assertIn(b'aria-label="Busy runners as a share of current runners"', meter[0])
        for now in (NOW - 1, NOW + 111):
            with self.subTest(now=now):
                self.now = now
                body = self.request()[2]
                self.assertIn(b"Busy runners", body)
                self.assertNotIn(b"<meter", body)

    def test_worker_views_use_source_times_and_keep_readiness_states_distinct(self):
        docs = documents()
        docs["rendered"]["CI_FLEET_POOL"] = "validation"
        docs["controller"].update(current=0, busy=0)
        sample = {"timestamp": NOW - 130, "pool": "validation",
                  "host": {"memory_used_bytes": 2**20, "swap_used_bytes": 0, "disk_used_bytes": {}, "inode_used": {},
                           "cpu_total_ticks": 20, "cpu_idle_ticks": 10},
                  "runners": [{"cpu_percent": 75, "memory_used_bytes": 2**20, "memory_limit_bytes": 2**21}]}
        docs["capacity"] = {"history": store.encode_json(sample)}
        previous = self.endpoint(docs)
        status, _, body = self.request()
        self.assertEqual(status, 200)
        for phrase in ("Readiness unknown", "Busy runners", "Configured maximum", time_text(NOW - 10)):
            self.assertIn(phrase.encode(), body)
        self.assertNotIn(b"<meter", body)
        body = self.request("/health")[2]
        for phrase in ("Last sample while active", time_text(NOW - 130), time_text(NOW - 20), "75.0%"):
            self.assertIn(phrase.encode(), body)
        self.assertIn(b"Owner confirmation required", self.request("/enrollment")[2])
        self.assertIn(b"3" * 40, self.request("/configuration")[2])
        self.now += 150
        self.assertIn(b"Stale evidence", self.request()[2])

        self.now = NOW
        docs.pop("controller")
        docs["health"].update(status="unhealthy")
        next(check for check in docs["health"]["checks"] if check["id"] == "docker")["status"] = "critical"
        self.endpoint(docs, errors={"controller": "source_unavailable"}, previous=previous)
        body = self.request()[2]
        self.assertIn(b"Controller evidence unavailable", body)
        self.assertIn(b"Last successful observation", body)
        self.assertNotIn(b"<meter", body)
        self.assertIn(b"Docker daemon", body)
        self.assertIn(b"Critical", body)
        total = len(previous["sources"]["health"]["data"]["checks"])
        self.assertIn(f"{total - 1} of {total} checks passed".encode(), body)
        self.assertIn(b'href="/health">View checks', body)
        self.assertIn(b'href="/configuration">View configuration', body)

        docs["installation"]["controller_state"] = "drained"
        docs["rendered"].update(CI_FLEET_CONTROLLER_STATE="drained", CI_FLEET_MAX_RUNNERS="0")
        docs["health"]["desired_state"] = "drained"
        self.endpoint(docs)
        self.assertIn(b"Intentionally drained", self.request()[2])

        (self.exports / "endpoint.json").unlink()
        self.assertEqual(self.request("/health")[0], 200)
        self.assertIn(b"Worker snapshot unavailable", self.request("/health")[2])
        self.assertEqual(self.json("/api/v1/capacity"), (503, {"error": "observation_unavailable"}))

    def test_overview_uses_one_snapshot_and_the_five_latest_observations(self):
        rows = [dict(terminal(str(age)), display_name=f"Build {age}", last_observed_at=NOW - age,
                     completion_observed_at=NOW - age, finished_at=NOW - 20 + age) for age in range(6)]
        self.endpoint(jobs_summary=self.history(rows))
        with patch.object(snapshot, "read_endpoint", wraps=snapshot.read_endpoint) as read:
            status, _, body = self.request()
            self.assertEqual(status, 200)
            read.assert_called_once()
        self.assertEqual(re.findall(rb"Build (\d)", body), [b"0", b"1", b"2", b"3", b"4"])
        self.assertIn(b"Current activity coverage unknown", body)
        self.assertIn(b"Gaps in job history", body)
        self.assertIn(b'href="/jobs">View all jobs', body)
        self.assertIn(b"Build 5", self.request("/jobs")[2])

    def test_overview_requires_history_for_the_installed_scale_set(self):
        self.endpoint()
        self.assertIn(b"Job history unavailable", self.request()[2])
        self.endpoint(jobs_summary=self.history([]))
        self.assertIn(b"No retained job records", self.request()[2])

        summary = self.history([dict(terminal(), display_name="Unrelated build")])
        previous = self.endpoint(jobs_summary=summary)
        self.endpoint(errors={"installation": "source_unavailable"}, previous=previous)
        with patch.object(snapshot, "read_jobs", side_effect=AssertionError):
            self.assertIn(b"Job history unavailable", self.request()[2])
        self.endpoint(jobs_summary=summary)
        _, history = store.read_jobs(self.base, self.gid)
        self.write("jobs.json", {**history, "scale_set": "another-scale-set"})
        status, _, body = self.request()
        self.assertEqual(status, 200)
        self.assertIn(b"Busy runners", body)
        self.assertIn(b"Job history unavailable", body)
        self.assertNotIn(b"Unrelated build", body)

    def test_missing_exports_directory_makes_cached_jobs_unavailable(self):
        self.history([terminal()])
        self.assertEqual(self.json("/api/v1/jobs")[0], 200)
        self.exports.rename(self.base / "previous")
        self.assertEqual(self.json("/api/v1/jobs"), (503, {"error": "observation_unavailable"}))
        status, _, body = self.request("/jobs")
        self.assertEqual(status, 200)
        self.assertIn(b"Job history unavailable", body)

    def test_job_rows_render_safely_and_keep_historical_results_during_outages(self):
        name = '<b>Build & verify</b>'
        running = {**active(), "display_name": name}
        ended = {**terminal(), "owner": "example", "repository": "build", "job_id": "12345"}
        summary = self.history([running, ended])
        self.endpoint(jobs_summary=summary)

        for path in ("/", "/jobs"):
            body = self.request(path)[2]
            self.assertNotIn(name.encode(), body)
            self.assertIn(b"&lt;b&gt;Build &amp; verify&lt;/b&gt;", body)
            self.assertIn(b'https://github.com/example/build/actions/runs/9007199254740993', body)
            self.assertNotIn(b"/jobs/12345", body)
            self.assertIn(b"Since locally observed start", body)

        for generation, now in ((GEN2, NOW), (GEN, NOW - 1), (GEN, NOW + 121)):
            with self.subTest(generation=generation, now=now):
                self.now = now
                self.endpoint(jobs_summary={**summary, "generation": generation})
                body = self.request()[2]
                self.assertIn(b"Current activity unknown", body)
                self.assertIn(b"Failure", body)
                self.assertNotIn(b"Since locally observed start", body)
        self.now = NOW

        self.endpoint(jobs_summary={**summary, "pending": True, "gaps": {**summary["gaps"], "event_loss": 3}})
        status, page = self.json("/api/v1/jobs")
        self.assertEqual(status, 200)
        self.assertEqual(page["records"][0]["current_activity"], "unknown")
        self.assertEqual(page["records"][1]["result"], "failure")
        pending = self.request("/jobs")[2]
        self.assertIn(b"Job or coverage changes pending", pending)
        with self.subTest("publisher gaps during pending publication"):
            self.assertIn(b"Publisher coverage gaps", pending)
            self.assertIn(b"Event loss (3)", pending)

        (self.exports / "endpoint.json").unlink()
        self.assertIn(b"Endpoint snapshot unavailable", self.request("/jobs")[2])
        self.assertEqual(self.json("/api/v1/jobs?result=failure")[1]["records"][0]["result"], "failure")
        self.now = NOW - 600
        with self.subTest("clock rollback during snapshot outage"):
            rolled_back = self.request("/jobs")[2]
            self.assertIn(b"Clock uncertain", rolled_back)
            self.assertIn(b"Failure", rolled_back)
        self.now = NOW

        _, history = store.read_jobs(self.base, self.gid)
        history["records"][0]["run_url"] = "javascript:invalid"
        self.write("jobs.json", history)
        self.assertNotIn(b"javascript:", self.request("/jobs")[2])
        self.assertEqual(self.json("/api/v1/jobs"), (503, {"error": "observation_unavailable"}))

    def test_pagination_is_bound_to_the_export_and_filters(self):
        rows = [{**terminal(f"job-{index:03}"), "owner": "example", "repository": "build"}
                for index in range(ui.PAGE_SIZE + 1)]
        self.history(rows)
        path = "/api/v1/jobs?"
        status, first = self.json(path + "repository=example%2Fbuild")
        self.assertEqual(status, 200)
        self.assertEqual(len(first["records"]), ui.PAGE_SIZE)
        cursor = first["next_cursor"]
        query = urlencode({"repository": "example/build", "cursor": cursor})
        status, more = self.json(path + query)
        self.assertEqual((status, len(more["records"]), more["next_cursor"]), (200, 1, None))
        self.assertNotIn(more["records"][0], first["records"])
        self.assertEqual(self.json(path + urlencode({"cursor": cursor}))[0], 409)

        self.history(rows, generation=GEN2)
        status, _, body = self.request("/jobs?" + query)
        self.assertEqual(status, 409)
        self.assertIn(b"Job page expired", body)


if __name__ == "__main__":
    unittest.main(verbosity=2)
