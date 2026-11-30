#!/usr/bin/env python3
import json
from http.client import HTTPConnection
from pathlib import Path
import tempfile
from threading import Thread
import unittest
from unittest.mock import patch

from test_status_receiver import status_auth, status_receiver, valid_report

import fleet_overview as overview


class FleetOverviewTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.now = 2_000
        self.grace = 900
        self.gateway_token = "test-gateway"
        self.receiver_token = "test-reader"
        self.key = b"test-controller"
        self.inventory = {"current-ci": "active", "overdue-ci": "active", "new-ci": "active",
                          "drained-ci": "drained", "disabled-ci": "disabled"}

    def start(self, server):
        worker = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
        worker.start()
        self.addCleanup(server.server_close)
        self.addCleanup(worker.join)
        self.addCleanup(server.shutdown)
        return server.server_port

    def start_overview(self, receiver_port, token=None):
        return self.start(overview.create_server(
            0, self.inventory, self.grace, self.gateway_token, receiver_port,
            token or self.receiver_token, clock=lambda: self.now,
        ))

    def request(self, port, *, token=None, method="GET", path="/", duplicate=False):
        connection = HTTPConnection("127.0.0.1", port, timeout=3)
        self.addCleanup(connection.close)
        connection.putrequest(method, path)
        if token is not None:
            connection.putheader("Authorization", f"Bearer {token}")
        if duplicate:
            connection.putheader("Authorization", "Bearer other")
        connection.putheader("X-Forwarded-User", "operator")
        connection.endheaders()
        with connection.getresponse() as response:
            return response.status, response.headers, response.read().decode()

    def test_inventory_requires_reviewable_ids_and_lifecycle(self):
        path = self.directory / "inventory.json"
        path.write_text(json.dumps({"report_grace_seconds": self.grace, "controllers": self.inventory}))
        self.assertEqual(overview.load_inventory(path), (self.grace, self.inventory))
        for body in (
            '{"report_grace_seconds":true,"controllers":{}}',
            '{"report_grace_seconds":900,"controllers":{"current-ci":"active","current-ci":"disabled"}}',
            '{"report_grace_seconds":900,"controllers":{"current-ci":{"state":"active","url":"https://example.invalid"}}}',
            '{"report_grace_seconds":900,"controllers":{"current/ci":"active"}}',
        ):
            path.write_text(body)
            with self.subTest(body=body), self.assertRaises(ValueError):
                overview.load_inventory(path)

    def test_only_authenticated_overview_requests_reach_the_receiver(self):
        with self.assertRaises(ValueError):
            self.start_overview(1, token=self.gateway_token)
        port = self.start_overview(1)
        with patch.object(overview, "read_latest", return_value={}) as read:
            for token, duplicate in ((None, False), (self.receiver_token, False), (self.gateway_token, True)):
                self.assertEqual(self.request(port, token=token, duplicate=duplicate)[0], 401)
            self.assertEqual(self.request(port, token=self.gateway_token, path="/?receiver=other")[0], 404)
            self.assertEqual(self.request(port, token=self.gateway_token, path="/v1/controllers")[0], 404)
            self.assertGreaterEqual(self.request(port, token=self.gateway_token, method="POST")[0], 400)
            read.assert_not_called()

            status, headers, body = self.request(port, token=self.gateway_token)
            self.assertEqual(status, 200)
            self.assertEqual(headers["Cache-Control"], "no-store")
            self.assertIn("default-src 'none'", headers["Content-Security-Policy"])
            for token in (self.receiver_token, self.gateway_token):
                self.assertNotIn(token, body + str(headers))
            read.assert_called_once_with(1, self.receiver_token)

    def test_retained_reports_and_inventory_survive_worker_outage(self):
        receiver = status_receiver.StatusReceiver(
            self.directory / "reports.db",
            {name: self.key + name.encode() for name in ("current-ci", "overdue-ci", "drained-ci", "unreviewed-ci")},
            read_token=self.receiver_token,
        )
        receiver._clock = lambda: self.now
        fixtures = (("current-ci", 1_900), ("overdue-ci", 1_100), ("drained-ci", 1_000), ("unreviewed-ci", 1_900))
        for controller, generated in fixtures:
            report = valid_report(controller, generated_at=generated)
            if controller == "overdue-ci":
                report["error"] = {"code": "docker_unavailable", "message": "docker unavailable"}
            body = json.dumps(report).encode()
            headers = status_auth.sign_headers(
                controller, body, receiver.controller_keys[controller], timestamp=generated, nonce="a" * 32,
            )
            receiver.submit(body, headers, now=generated)

        receiver_port = self.start(status_receiver.create_server("127.0.0.1", 0, receiver))
        port = self.start_overview(receiver_port)
        status, _, page = self.request(port, token=self.gateway_token)
        self.assertEqual(status, 200)
        for controller, snippets in (
            ("current-ci", ("Active", "Recent report", "100 seconds ago", "Desired commit", "Applied commit",
                            "running, 0 restarts", "0 busy / 0 current / 6 max", "25.0% used")),
            ("overdue-ci", ("Active", "Missed report grace period", "900 seconds ago", "docker_unavailable")),
            ("new-ci", ("Active", "No retained report for active controller")),
            ("drained-ci", ("Drained", "Report older than grace period")),
            ("disabled-ci", ("Disabled", "No retained report")),
        ):
            card = page.split(f"<h2>{controller}</h2>")[1].split("</article>")[0]
            for snippet in snippets:
                self.assertIn(snippet, card)
        self.assertNotIn("unreviewed-ci", page)
        self.assertIn("Reports outside reviewed inventory: 1", page)

        wrong_reader = self.start_overview(receiver_port, token="wrong-reader")
        self.assertEqual(self.request(wrong_reader, token=self.gateway_token)[0], 503)
        self.now = 1_850
        self.assertIn("Report timestamp is ahead of the overview clock",
                      self.request(port, token=self.gateway_token)[2])
        self.now += receiver.retention_seconds
        expired = self.request(port, token=self.gateway_token)[2]
        self.assertIn("No retained report for active controller", expired.split("<h2>overdue-ci</h2>")[1].split("</article>")[0])

    def test_receiver_failure_keeps_inventory_without_inventing_report_status(self):
        # Bind a socket without serving to reserve a local port, then close it before the read.
        with overview.create_server(0, {}, self.grace, self.gateway_token, 1, self.receiver_token) as receiver:
            port = self.start_overview(receiver.server_port)
        status, _, page = self.request(port, token=self.gateway_token)
        self.assertEqual(status, 503)
        self.assertIn("The status receiver is unavailable", page)
        self.assertIn("disabled-ci", page)
        self.assertIn("Drained", page)
        self.assertEqual(page.count("Report status unknown"), len(self.inventory))
        self.assertNotIn('class="freshness">No retained report', page)
        self.assertNotIn("Missed report grace period", page)


if __name__ == "__main__":
    unittest.main()
