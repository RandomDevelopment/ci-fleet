#!/usr/bin/env python3
from contextlib import closing
import json
import sqlite3
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch
import urllib.error
import urllib.request
from pathlib import Path

import status_auth
import status_receiver


def valid_report(controller: str = "example-ci-01", generated_at: int = 1_000) -> dict:
    return {
        "schema_version": 1,
        "controller": {
            "id": controller,
            "software_version": "1" * 40,
            "boot_time": 900,
            "ssh": "disabled",
        },
        "configuration": {"desired_commit": "2" * 40, "applied_commit": "2" * 40},
        "reconciliation": {"state": "converged", "last_success_at": 990},
        "drift": {"state": "ok"},
        "process": {"state": "running", "restart_count": 0},
        "timers": {name: "ok" for name in ("reconciliation", "drift", "health", "cleanup")},
        "runners": {"current": 0, "busy": 0, "maximum": 6},
        "metrics": {
            "cpu": {"logical": 8, "used_percent": 25.0},
            "memory": {"total_bytes": 1024, "available_bytes": 768},
            "swap": {"total_bytes": 512, "used_bytes": 0},
            "disk": {name: {"total_bytes": 4096, "used_bytes": 1024} for name in ("root", "docker")},
            "inodes": {name: {"total": 1000, "used": 100} for name in ("root", "docker")},
            "load": {"one": 0.1, "five": 0.2, "fifteen": 0.3},
        },
        "docker": {"healthy": True, "oom": False},
        "error": None,
        "generated_at": generated_at,
    }


class StatusReceiverTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.key = b"controller-key"
        self.receiver = status_receiver.StatusReceiver(
            Path(self.temporary.name) / "status.db",
            {"example-ci-01": self.key, "other-ci-01": b"other-key"},
            read_token="reader-token",
            history_limit=3,
            retention_seconds=3_600,
            min_interval_seconds=0,
        )
        self.receiver._clock = lambda: 1_000
        self.assertEqual(self.receiver.database.stat().st_mode & 0o777, 0o600)

    def signed(self, report: dict, *, timestamp: int = 1_000, nonce: str = "a" * 32,
               controller: str = "example-ci-01", key: bytes | None = None) -> tuple[bytes, dict[str, str]]:
        body = json.dumps(report, separators=(",", ":"), sort_keys=True).encode()
        return body, status_auth.sign_headers(controller, body, key or self.key, timestamp=timestamp, nonce=nonce)

    def submit(self, report: dict, **kwargs) -> None:
        body, headers = self.signed(report, **kwargs)
        self.receiver.submit(body, headers, now=kwargs.get("timestamp", 1_000))

    def assert_status_error(self, status: int, code: str, call) -> None:
        with self.assertRaises(status_receiver.StatusError) as caught:
            call()
        self.assertEqual((caught.exception.status, caught.exception.code), (status, code))

    def test_authenticated_report_is_stored_and_read_as_latest(self) -> None:
        report = valid_report()
        self.submit(report)
        self.assertEqual(self.receiver.latest("example-ci-01", "reader-token"), report)

    def test_ambiguous_status_cannot_replace_a_measurement(self) -> None:
        body, _ = self.signed(valid_report())
        ambiguous = body.replace(b'"busy":0', b'"busy":1,"busy":0')
        self.assertNotEqual(body, ambiguous)
        headers = status_auth.sign_headers("example-ci-01", ambiguous, self.key, timestamp=1000, nonce="a" * 32)
        self.assert_status_error(400, "invalid_json", lambda: self.receiver.submit(ambiguous, headers, now=1000))
        self.assertIsNone(self.receiver.latest("example-ci-01", "reader-token"))

    def test_every_report_object_matches_the_closed_public_schema(self) -> None:
        schema = json.loads((Path(__file__).resolve().parents[1] / "schemas/status-report-v1.json").read_text())
        report = valid_report()
        report["docker"]["network"] = {"configured": 16, "used": 2, "free": 14, "legacy": 0}
        report["error"] = {"code": "probe_failed", "message": "probe failed"}
        validate = self.receiver.validate_report
        validate(report, "example-ci-01")

        def check(value, spec, path):
            if "$ref" in spec:
                spec = schema["$defs"][spec["$ref"].split("/")[-1]]
            if "oneOf" in spec:
                spec, = (item for item in spec["oneOf"] if item["type"] == "object")
            if not isinstance(value, dict):
                return
            self.assertIs(spec["additionalProperties"], False, path)
            self.assertEqual(set(value), set(spec["properties"]), path)
            with self.subTest(path=path, field="unknown"), patch.dict(value):
                value["private_data"] = "unexpected"
                with self.assertRaises(status_receiver.StatusError):
                    validate(report, "example-ci-01")
            for name, field in spec["properties"].items():
                with self.subTest(path=path, field=name), patch.dict(value):
                    original = value.pop(name)
                    if name in spec["required"]:
                        with self.assertRaises(status_receiver.StatusError):
                            validate(report, "example-ci-01")
                    else:
                        validate(report, "example-ci-01")
                    value[name] = original
                    check(original, field, f"{path}.{name}")

        check(report, schema, "$")

    def test_default_reporting_limits(self) -> None:
        receiver = status_receiver.StatusReceiver(Path(self.temporary.name) / "defaults.db",
                                                 {"example-ci-01": self.key}, read_token="reader-token")
        self.assertEqual(receiver.history_limit, 288)
        self.assertEqual(receiver.retention_seconds, 7 * 86400)
        self.assertEqual(receiver.max_payload_bytes, 32 * 1024)
        self.assertEqual(receiver.min_interval_seconds, 30)
        self.assertEqual(receiver.max_clock_skew_seconds, 300)

    def test_network_aggregates_are_optional_but_strict_when_present(self) -> None:
        current = valid_report()
        current["docker"]["network"] = {"configured": 16, "used": 2, "free": 14, "legacy": 0}
        self.submit(current)
        self.assertEqual(self.receiver.latest("example-ci-01", "reader-token"), current)

        for malformed in (
            {"configured": 16, "used": 2, "free": 14},
            {"configured": 16, "used": -1, "free": 17, "legacy": 0},
            {"configured": 16, "used": 2, "free": 15, "legacy": 0},
            {"configured": 16, "used": True, "free": 15, "legacy": 0},
        ):
            report = valid_report(generated_at=1_001)
            report["docker"]["network"] = malformed
            self.assert_status_error(400, "invalid_report", lambda report=report: self.submit(report, timestamp=1_001, nonce="b" * 32))

    def test_present_null_network_is_rejected(self) -> None:
        report = valid_report()
        report["docker"]["network"] = None
        self.assert_status_error(400, "invalid_report", lambda: self.submit(report))

    def test_non_object_docker_sections_are_rejected_cleanly(self) -> None:
        for index, malformed in enumerate((None, [], "docker", 1)):
            report = valid_report(generated_at=1_010 + index)
            report["docker"] = malformed
            self.assert_status_error(
                400,
                "invalid_report",
                lambda report=report, index=index: self.submit(report, timestamp=1_010 + index, nonce=f"{index:032x}"),
            )

    def test_concurrent_report_writes_are_serialized(self) -> None:
        body, headers = self.signed(
            valid_report("other-ci-01"), controller="other-ci-01", key=b"other-key"
        )
        finished = threading.Event()
        errors = []

        def submit() -> None:
            try:
                self.receiver.submit(body, headers, now=1_000)
            except Exception as error:
                errors.append(error)
            finally:
                finished.set()

        entered = threading.Event()
        lock = self.receiver._write_lock

        class ObservedLock:
            def __enter__(self):
                entered.set()
                lock.acquire()

            def __exit__(self, *args):
                lock.release()

        self.receiver._write_lock = ObservedLock()
        lock.acquire()
        thread = threading.Thread(target=submit)
        thread.start()
        try:
            self.assertTrue(entered.wait(2))
            self.assertFalse(finished.is_set())
        finally:
            lock.release()
            thread.join()
        self.assertEqual(errors, [])

    def test_concurrent_duplicate_reports_allow_one_success(self) -> None:
        body, headers = self.signed(valid_report())
        barrier = threading.Barrier(3)
        outcomes = []

        def submit() -> None:
            barrier.wait()
            try:
                self.receiver.submit(body, headers, now=1_000)
                outcomes.append("accepted")
            except status_receiver.StatusError as error:
                outcomes.append((error.status, error.code))

        threads = [threading.Thread(target=submit) for _ in range(2)]
        for thread in threads:
            thread.start()
        barrier.wait()
        for thread in threads:
            thread.join()
        self.assertCountEqual(outcomes, ["accepted", (409, "replayed_report")])

    def test_read_token_cannot_reuse_controller_key(self) -> None:
        with self.assertRaisesRegex(ValueError, "read token"):
            status_receiver.StatusReceiver(
                Path(self.temporary.name) / "shared-secret.db",
                {"example-ci-01": b"shared-secret"},
                read_token="shared-secret",
            )

    def test_duplicate_controller_keys_are_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "unique"):
            status_receiver.StatusReceiver(
                Path(self.temporary.name) / "duplicate.db",
                {"example-ci-01": self.key, "other-ci-01": self.key},
                read_token="reader-token",
            )

    def test_retention_bounds_must_be_positive(self) -> None:
        for values in ({"history_limit": 0}, {"retention_seconds": -1}):
            with self.assertRaisesRegex(ValueError, "positive"):
                status_receiver.StatusReceiver(
                    Path(self.temporary.name) / "invalid.db", {"example-ci-01": self.key},
                    read_token="reader-token", **values,
                )

    def test_authentication_rejects_tampering_and_unknown_controller(self) -> None:
        body, headers = self.signed(valid_report())
        self.assert_status_error(401, "authentication_failed", lambda: self.receiver.submit(body + b" ", headers, now=1_000))
        headers["X-CI-Fleet-Controller"] = "missing"
        self.assert_status_error(401, "authentication_failed", lambda: self.receiver.submit(body, headers, now=1_000))

    def test_controller_identity_isolation(self) -> None:
        report = valid_report("other-ci-01")
        body, headers = self.signed(report)
        self.assert_status_error(403, "controller_identity_mismatch", lambda: self.receiver.submit(body, headers, now=1_000))

    def test_replay_stale_authentication_and_stale_report_are_rejected(self) -> None:
        report = valid_report()
        body, headers = self.signed(report)
        self.receiver.submit(body, headers, now=1_000)
        self.assert_status_error(409, "replayed_report", lambda: self.receiver.submit(body, headers, now=1_000))
        old_body, old_headers = self.signed(valid_report(generated_at=1_001), timestamp=1_000, nonce="b" * 32)
        self.assert_status_error(401, "authentication_stale", lambda: self.receiver.submit(old_body, old_headers, now=1_301))
        delayed = valid_report(generated_at=600)
        delayed["controller"]["boot_time"] = 500
        delayed["reconciliation"]["last_success_at"] = 590
        delayed_body, delayed_headers = self.signed(delayed, timestamp=1_000, nonce="d" * 32)
        self.assert_status_error(409, "report_time_stale", lambda: self.receiver.submit(delayed_body, delayed_headers, now=1_000))
        stale_body, stale_headers = self.signed(valid_report(), timestamp=1_001, nonce="c" * 32)
        self.assert_status_error(409, "stale_report", lambda: self.receiver.submit(stale_body, stale_headers, now=1_001))

    def test_persistence_failure_rolls_back_nonce_and_allows_retry(self) -> None:
        body, headers = self.signed(valid_report())
        with closing(sqlite3.connect(self.receiver.database)) as connection, connection:
            connection.execute("""
                CREATE TRIGGER fail_report BEFORE INSERT ON reports
                BEGIN SELECT RAISE(ABORT, 'test persistence failure'); END
            """)
        with self.assertRaises(sqlite3.Error):
            self.receiver.submit(body, headers, now=1_000)
        with closing(sqlite3.connect(self.receiver.database)) as connection, connection:
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM nonces").fetchone()[0], 0)
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM reports").fetchone()[0], 0)
            connection.execute("DROP TRIGGER fail_report")
        self.receiver.submit(body, headers, now=1_000)
        self.assertEqual(self.receiver.latest("example-ci-01", "reader-token"), valid_report())

    def start_signed_request(self):
        server = status_receiver.create_server("127.0.0.1", 0, self.receiver)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        base = f"http://127.0.0.1:{server.server_port}"
        now = int(time.time())
        report = valid_report(generated_at=now)
        report["controller"]["boot_time"] = now - 100
        report["reconciliation"]["last_success_at"] = now - 10
        body, headers = self.signed(report, timestamp=now)
        request = urllib.request.Request(base + "/v1/status", data=body, headers=headers, method="POST")
        return base, report, request

    def test_http_503_can_retry_the_same_signed_report(self) -> None:
        _, _, request = self.start_signed_request()
        with closing(sqlite3.connect(self.receiver.database)) as connection, connection:
            connection.execute("""
                CREATE TRIGGER fail_report BEFORE INSERT ON reports
                BEGIN SELECT RAISE(ABORT, 'test persistence failure'); END
            """)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(request)
        self.assertEqual(caught.exception.code, 503)
        self.assertEqual(json.load(caught.exception), {"error": "unavailable"})
        with closing(sqlite3.connect(self.receiver.database)) as connection, connection:
            connection.execute("DROP TRIGGER fail_report")
        with urllib.request.urlopen(request) as response:
            self.assertEqual(response.status, 202)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(request)
        self.assertEqual(caught.exception.code, 409)

    def test_rejected_submissions_close_database_connections(self) -> None:
        connections = []

        class TrackingConnection(sqlite3.Connection):
            closed = False

            def close(self) -> None:
                self.closed = True
                super().close()

        def connect() -> sqlite3.Connection:
            connection = sqlite3.connect(self.receiver.database, factory=TrackingConnection)
            connections.append(connection)
            return connection

        self.receiver._connect = connect
        body, headers = self.signed(valid_report())
        self.receiver.submit(body, headers, now=1_000)
        self.assert_status_error(409, "replayed_report", lambda: self.receiver.submit(body, headers, now=1_000))
        self.assertEqual(len(connections), 2)
        self.assertTrue(all(connection.closed for connection in connections))

    def test_payload_and_submission_frequency_are_bounded(self) -> None:
        small = status_receiver.StatusReceiver(
            Path(self.temporary.name) / "small.db", {"example-ci-01": self.key},
            read_token="reader-token", max_payload_bytes=16, min_interval_seconds=0,
        )
        body, headers = self.signed(valid_report())
        self.assert_status_error(413, "payload_too_large", lambda: small.submit(body, headers, now=1_000))

        limited = status_receiver.StatusReceiver(
            Path(self.temporary.name) / "limited.db", {"example-ci-01": self.key},
            read_token="reader-token", min_interval_seconds=30,
        )
        limited.submit(body, headers, now=1_000)
        second_body, second_headers = self.signed(valid_report(generated_at=1_001), timestamp=1_001, nonce="b" * 32)
        self.assert_status_error(429, "submission_too_frequent", lambda: limited.submit(second_body, second_headers, now=1_001))
        third_body, third_headers = self.signed(valid_report(generated_at=1_002), timestamp=1_002, nonce="c" * 32)
        self.assert_status_error(429, "submission_too_frequent", lambda: limited.submit(third_body, third_headers, now=1_001))
        with closing(sqlite3.connect(limited.database)) as connection, connection:
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM nonces").fetchone()[0], 1)
        limited.submit(second_body, second_headers, now=1_031)
        with closing(sqlite3.connect(limited.database)) as connection, connection:
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM nonces").fetchone()[0], 2)

    def test_schema_compatibility_and_malformed_metrics(self) -> None:
        future = valid_report()
        future["schema_version"] = 2
        body, headers = self.signed(future)
        self.assert_status_error(400, "unsupported_schema", lambda: self.receiver.submit(body, headers, now=1_000))

        boolean = valid_report()
        boolean["schema_version"] = True
        body, headers = self.signed(boolean, nonce="f" * 32)
        self.assert_status_error(400, "unsupported_schema", lambda: self.receiver.submit(body, headers, now=1_000))

        for mutate in (
            lambda report: report["controller"].update(ssh={}),
            lambda report: report["reconciliation"].update(state=[]),
            lambda report: report["drift"].update(state={}),
            lambda report: report["process"].update(state=[]),
            lambda report: report["timers"].update(health={}),
        ):
            malformed = valid_report()
            mutate(malformed)
            body, headers = self.signed(malformed, nonce="e" * 32)
            self.assert_status_error(400, "invalid_report", lambda body=body, headers=headers: self.receiver.submit(body, headers, now=1_000))

        malformed = valid_report()
        malformed["metrics"]["memory"]["available_bytes"] = -1
        body, headers = self.signed(malformed, nonce="b" * 32)
        self.assert_status_error(400, "invalid_report", lambda: self.receiver.submit(body, headers, now=1_000))

        extra = valid_report()
        extra["secret"] = "must not be accepted"
        body, headers = self.signed(extra, nonce="c" * 32)
        self.assert_status_error(400, "invalid_report", lambda: self.receiver.submit(body, headers, now=1_000))

    def test_history_and_retention_are_bounded(self) -> None:
        for offset, nonce in enumerate(("a", "b", "c", "d")):
            generated = 1_000 + offset
            self.submit(valid_report(generated_at=generated), timestamp=generated, nonce=nonce * 32)
        self.assertEqual([item["generated_at"] for item in self.receiver.history("example-ci-01", "reader-token")], [1_003, 1_002, 1_001])

        self.submit(valid_report(generated_at=5_000), timestamp=5_000, nonce="e" * 32)
        self.assertEqual([item["generated_at"] for item in self.receiver.history("example-ci-01", "reader-token")], [5_000])
        latest, history = self.receiver.latest_and_history("example-ci-01", "reader-token")
        self.assertEqual(latest, history[0])

    def test_smaller_history_limit_is_applied_on_restart(self) -> None:
        database = Path(self.temporary.name) / "smaller-history.db"
        receiver = status_receiver.StatusReceiver(
            database, {"example-ci-01": self.key}, read_token="reader-token",
            history_limit=3, retention_seconds=3_600, min_interval_seconds=0,
        )
        now = int(time.time())
        for offset, nonce in enumerate(("a", "b", "c")):
            body, headers = self.signed(valid_report(generated_at=now + offset), timestamp=now + offset, nonce=nonce * 32)
            receiver.submit(body, headers, now=now + offset)
        status_receiver.StatusReceiver(
            database, {"example-ci-01": self.key}, read_token="reader-token",
            history_limit=1, retention_seconds=3_600, min_interval_seconds=0,
        )
        with closing(sqlite3.connect(database)) as connection, connection:
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM reports").fetchone()[0], 1)

    def test_time_retention_is_enforced_without_traffic(self) -> None:
        receiver = status_receiver.StatusReceiver(
            Path(self.temporary.name) / "expiry.db", {"example-ci-01": self.key},
            read_token="reader-token", retention_seconds=10, min_interval_seconds=0,
        )
        body, headers = self.signed(valid_report())
        receiver.submit(body, headers, now=1_000)
        receiver._clock = lambda: 1_011
        stop = threading.Event()
        thread = threading.Thread(target=status_receiver._expiration_loop, args=(receiver, stop, 0.01))
        thread.start()
        try:
            deadline = time.time() + 1
            while time.time() < deadline:
                with closing(sqlite3.connect(receiver.database)) as connection, connection:
                    if connection.execute("SELECT COUNT(*) FROM reports").fetchone()[0] == 0:
                        break
                time.sleep(0.01)
            else:
                self.fail("expired report remained without request traffic")
        finally:
            stop.set()
            thread.join()

    def test_retention_worker_retries_transient_database_errors(self) -> None:
        stop = threading.Event()

        class FlakyReceiver:
            calls = 0

            def expire(self) -> None:
                self.calls += 1
                if self.calls == 1:
                    raise sqlite3.OperationalError("locked")
                stop.set()

        receiver = FlakyReceiver()
        status_receiver._expiration_loop(receiver, stop, 0.001)
        self.assertEqual(receiver.calls, 2)

    def test_read_token_must_be_http_header_safe(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key_file, token_file, config_file = root / "key", root / "token", root / "auth.json"
            key_file.write_bytes(b"k" * 32)
            config_file.write_text(json.dumps({"controllers": {"example-ci-01": "key"}, "read_token_file": "token"}))
            for path in (key_file, token_file, config_file):
                path.touch(exist_ok=True)
                path.chmod(0o600)
            for value in ("€" * 32, "a" * 32 + "\n" + "b" * 32):
                token_file.write_text(value)
                with self.assertRaisesRegex(ValueError, "visible ASCII"):
                    status_receiver.load_auth_config(config_file)

    def test_receiver_config_and_read_tokens_require_private_regular_files(self):
        root = Path(self.temporary.name)
        config, token = root / "auth.json", root / "read-api.token"
        key = root / "controller-keys/example-ci-01.key"
        key.parent.mkdir()
        token.write_bytes(b"t" * 32)
        key.write_bytes(b"k" * 32)
        example = Path(__file__).resolve().parents[1] / "examples/status-auth.json"
        config.write_bytes(example.read_bytes())
        self.assertEqual(json.loads(config.read_bytes()), {
            "controllers": {"example-ci-01": str(key.relative_to(root))}, "read_token_file": token.name,
        })
        for path in (config, token, key):
            path.chmod(0o600)
        self.assertEqual(status_receiver.load_auth_config(config), ({"example-ci-01": b"k" * 32}, "t" * 32))
        for path in (config, token):
            for mode in (0o400, 0o640, 0o700):
                path.chmod(mode)
                with self.subTest(path=path.name, mode=mode), self.assertRaisesRegex(ValueError, "0600"):
                    status_receiver.load_auth_config(config)
            path.chmod(0o600)
            original = path.rename(root / "original")
            path.symlink_to(original)
            with self.subTest(path=path.name), self.assertRaises(OSError):
                status_receiver.load_auth_config(config)
            original.replace(path)
        config.write_text('{"controllers":{"example-ci-01":"missing","example-ci-01":"key"},"read_token_file":"token"}')
        with self.assertRaisesRegex(ValueError, "duplicate"):
            status_receiver.load_auth_config(config)

    def test_controller_key_size_owner_and_mode(self):
        path = Path(self.temporary.name) / "status.key"
        for length in (31, 32, 128, 129):
            with self.subTest(length=length):
                path.write_bytes(b"k" * length)
                path.chmod(0o600)
                if length in (32, 128):
                    self.assertEqual(status_receiver.read_secret(path), b"k" * length)
                else:
                    with self.assertRaises(ValueError):
                        status_receiver.read_secret(path)
        path.write_bytes(b"k" * 32)
        for mode in (0o400, 0o640, 0o700):
            path.chmod(mode)
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                status_receiver.read_secret(path)
        path.chmod(0o600)
        with patch.object(status_receiver.os, "getuid", return_value=path.stat().st_uid + 1), self.assertRaises(ValueError):
            status_receiver.read_secret(path)
        alias = path.with_name("alias")
        alias.symlink_to(path)
        with self.assertRaises(OSError):
            status_receiver.read_secret(alias)

    def test_receiver_restart_reloads_rotated_key(self) -> None:
        directory = Path(self.temporary.name)
        key_file, token_file, config_file = directory / "key", directory / "token", directory / "auth.json"
        raw_key = b"\n" + b"a" * 30 + b" "
        key_file.write_bytes(raw_key)
        token_file.write_bytes(b"r" * 32)
        config_file.write_text(json.dumps({"controllers": {"example-ci-01": "key"}, "read_token_file": "token"}))
        for path in (key_file, token_file, config_file):
            path.chmod(0o600)
        first, _ = status_receiver.load_auth_config(config_file)
        key_file.write_bytes(b"b" * 32)
        second, _ = status_receiver.load_auth_config(config_file)
        self.assertEqual((first["example-ci-01"], second["example-ci-01"]), (raw_key, b"b" * 32))

    def test_receiver_rejects_public_bind_before_opening_credentials(self):
        args = ["receiver", "--bind", "0.0.0.0", "--auth-config", "missing", "--database", "missing"]
        with patch("sys.argv", args), patch("sys.stderr"), patch.object(status_receiver, "load_auth_config") as load:
            with self.assertRaises(SystemExit) as exit_status:
                status_receiver.main()
            self.assertEqual(exit_status.exception.code, 2)
            load.assert_not_called()

    def test_unrecognized_api_paths_cannot_read_or_mutate(self):
        base, _, _ = self.start_signed_request()
        for path in ("config", "shell", "logs", "docker", "runners", "secrets", "controllers"):
            for method in ("GET", "POST"):
                if path == "controllers" and method == "GET":
                    continue
                request = urllib.request.Request(f"{base}/v1/{path}", method=method,
                                                 headers={"Authorization": "Bearer reader-token"})
                with self.subTest(path=path, method=method), self.assertRaises(urllib.error.HTTPError) as error:
                    urllib.request.urlopen(request, timeout=3)
                self.assertEqual(error.exception.code, 404)
                error.exception.close()

    def test_http_post_and_read_only_api(self) -> None:
        base, report, request = self.start_signed_request()
        with urllib.request.urlopen(request) as response:
            self.assertEqual(response.status, 202)
        request = urllib.request.Request(base + "/healthz")
        with urllib.request.urlopen(request) as response:
            self.assertEqual(json.load(response), {"status": "ok"})
        health = self.receiver.health
        self.receiver.health = lambda: (_ for _ in ()).throw(sqlite3.OperationalError("unavailable"))
        try:
            with self.assertRaises(urllib.error.HTTPError) as caught:
                urllib.request.urlopen(request)
            self.assertEqual(caught.exception.code, 503)
            self.assertEqual(json.load(caught.exception), {"error": "unavailable"})
        finally:
            self.receiver.health = health
        request = urllib.request.Request(base + "/v1/controllers", headers={"Authorization": "Bearer reader-token"})
        with urllib.request.urlopen(request) as response:
            payload = json.load(response)
        self.assertEqual(payload, {"schema_version": 1, "controllers": [report]})
        request = urllib.request.Request(base + "/v1/controllers/example-ci-01", headers={"Authorization": "Bearer reader-token"})
        with urllib.request.urlopen(request) as response:
            payload = json.load(response)
        self.assertEqual(payload["latest"], report)
        self.assertEqual(payload["history"], [report])

    def test_health_requires_receiver_schema(self) -> None:
        queries: list[str] = []
        now = [0.0]
        connect = self.receiver._connect

        def traced_connect() -> sqlite3.Connection:
            connection = connect()
            connection.set_trace_callback(queries.append)
            return connection

        self.receiver._connect = traced_connect
        self.receiver._monotonic = lambda: now[0]
        self.receiver.health()
        self.receiver.health()
        self.assertEqual(sum("quick_check" in query.lower() for query in queries), 1)
        with closing(sqlite3.connect(self.receiver.database)) as connection, connection:
            connection.execute("DROP TABLE nonces")
        now[0] = 60.0
        with self.assertRaises(sqlite3.Error):
            self.receiver.health()

    def test_health_write_probe_leaves_no_application_rows(self) -> None:
        with closing(sqlite3.connect(self.receiver.database)) as connection, connection:
            before = tuple(connection.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] for table in ("reports", "nonces"))
        self.receiver.health()
        with closing(sqlite3.connect(self.receiver.database)) as connection, connection:
            after = tuple(connection.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] for table in ("reports", "nonces"))
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM health_write_probe").fetchone()[0], 0)
        self.assertEqual(after, before)

    def test_health_rejects_commit_failure(self) -> None:
        class FailingCommit(sqlite3.Connection):
            def commit(self) -> None:
                raise sqlite3.OperationalError("test commit failure")

        self.receiver._connect = lambda: sqlite3.connect(self.receiver.database, factory=FailingCommit)
        with self.assertRaisesRegex(sqlite3.DatabaseError, "health check failed"):
            self.receiver.health()

    def test_health_rejects_read_only_storage_and_caches_failure(self) -> None:
        queries: list[str] = []

        def read_only_connect() -> sqlite3.Connection:
            connection = sqlite3.connect(f"file:{self.receiver.database}?mode=ro", uri=True)
            connection.set_trace_callback(queries.append)
            return connection

        self.receiver._connect = read_only_connect
        for _ in range(2):
            with self.assertRaisesRegex(sqlite3.DatabaseError, "health check failed"):
                self.receiver.health()
        self.assertEqual(sum("insert" in query.lower() and "health_write_probe" in query.lower() for query in queries), 1)

    def test_health_caches_failure_then_rechecks_and_recovers(self) -> None:
        checks = 0
        results = iter([("corrupt",), ("ok",)])

        class Connection:
            def execute(self, query: str, parameters=()):
                nonlocal checks
                if "quick_check" in query.lower():
                    checks += 1
                    result = next(results)
                    return type("Result", (), {"fetchone": lambda self: result})()
                return self

            def commit(self) -> None:
                pass

            def close(self) -> None:
                pass

        now = 0.0
        self.receiver._connect = Connection
        self.receiver._monotonic = lambda: now
        with self.assertRaises(sqlite3.DatabaseError):
            self.receiver.health()
        now = 59.0
        with self.assertRaises(sqlite3.DatabaseError):
            self.receiver.health()
        self.assertEqual(checks, 1)
        now = 60.0
        self.receiver.health()
        now = 119.0
        self.receiver.health()
        self.assertEqual(checks, 2)

    def test_read_api_authentication_and_controller_listing(self) -> None:
        self.submit(valid_report())
        self.assert_status_error(401, "read_authentication_failed", lambda: self.receiver.latest("example-ci-01", "wrong"))
        self.assert_status_error(401, "read_authentication_failed", lambda: self.receiver.latest("example-ci-01", "tök"))
        self.assertEqual(self.receiver.list_latest("reader-token"), [valid_report()])

    def test_http_server_bounds_slow_clients(self) -> None:
        server = status_receiver.create_server("127.0.0.1", 0, self.receiver)
        self.addCleanup(server.server_close)
        self.assertEqual((server.max_requests, server.request_timeout), (32, 15))
        # Hold dispatched requests at the thread boundary until the server is full.
        requests = [Mock() for _ in range(server.max_requests)]
        timers = [Mock() for _ in range(server.max_requests + 1)]
        address = ("127.0.0.1", 1)
        with patch.object(status_receiver.http.server.ThreadingHTTPServer, "process_request") as dispatch, \
             patch.object(threading, "Timer", side_effect=timers) as timer, patch.object(server, "finish_request"):
            for index, request in enumerate(requests):
                server.process_request(request, address)
                request.settimeout.assert_called_once_with(server.request_timeout)
                timers[index].start.assert_called_once_with()
            self.assertEqual(dispatch.call_count, server.max_requests)
            overflow = Mock()
            server.process_request(overflow, address)
            overflow.close.assert_called_once_with()
            self.assertEqual(dispatch.call_count, server.max_requests)

            interval, expire, args = timer.call_args.args
            self.assertEqual(interval, server.request_timeout)
            expire(*args)
            requests[-1].shutdown.assert_called_once_with(status_receiver.socket.SHUT_RDWR)
            for index in reversed(range(len(requests))):
                timers[index].cancel.assert_not_called()
                server.process_request_thread(requests[index], address)
                timers[index].cancel.assert_called_once_with()
            server.process_request(overflow, address)
            dispatch.assert_called_with(overflow, address)
            server.process_request_thread(overflow, address)
            timers[-1].cancel.assert_called_once_with()

        if status_receiver.socket.has_ipv6:
            ipv6 = status_receiver.create_server("::1", 0, self.receiver)
            self.addCleanup(ipv6.server_close)
            self.assertEqual(ipv6.address_family, status_receiver.socket.AF_INET6)


if __name__ == "__main__":
    unittest.main()
