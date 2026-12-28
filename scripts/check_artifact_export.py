#!/usr/bin/env python3
"""Exercise the pinned upload action against a local artifact service."""
from __future__ import annotations

import argparse
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
from threading import Thread
import unittest
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree
import zipfile

import yaml

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/build.yml"
ACTION = "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9"
BUNDLE_SHA256 = "c0e58b240360573e6d6c82ea1bb22deff4f85883e00211a52bd27822c3a22617"


class ArtifactHandler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, status, value):
        raw = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        operation = self.path.rsplit("/", 1)[-1]
        if operation == "CreateArtifact":
            self.server.creates.append(body)
            self.respond(200, {"ok": self.server.refuse != "create",
                               "signed_upload_url": self.server.url + "/fixture/container/evidence.zip"})
        elif operation == "FinalizeArtifact":
            self.server.finalizes.append(body)
            self.respond(200, {"ok": self.server.refuse != "finalize", "artifact_id": "42"})
        else:
            self.respond(404, {"error": "unexpected operation"})

    def do_PUT(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.server.refuse == "upload":
            self.respond(403, {"error": "fixture upload refused"})
            return
        query = parse_qs(urlsplit(self.path).query)
        if query.get("comp") == ["block"]:
            self.server.blocks[query["blockid"][0]] = body
        elif query.get("comp") == ["blocklist"]:
            self.server.upload = b"".join(self.server.blocks[item.text] for item in ElementTree.fromstring(body))
        else:
            self.respond(400, {"error": "unexpected blob operation"})
            return
        self.respond(201, {})


class ArtifactService(ThreadingHTTPServer):
    def __init__(self, refuse=None):
        super().__init__(("localhost", 0), ArtifactHandler)
        self.url = f"http://localhost:{self.server_port}"
        self.creates, self.finalizes, self.blocks = [], [], {}
        self.upload = b""
        self.refuse = refuse


class ArtifactExportTests(unittest.TestCase):
    def workflow_inputs(self):
        workflow = yaml.load(WORKFLOW.read_text(), Loader=yaml.BaseLoader)
        steps = workflow["jobs"]["validate"]["steps"]
        exports = [step for step in steps if step.get("uses", "").startswith("actions/upload-artifact@")]
        self.assertEqual(len(exports), 1)
        step = exports[0]
        self.assertEqual(step["uses"], ACTION)
        self.assertEqual(step["if"], "${{ always() }}")
        # The runner supplies these defaults from the pinned action.yml.
        inputs = {"archive": "true", "overwrite": "false", "compression-level": "6", **step["with"]}
        self.assertEqual(inputs["path"], "${{ runner.temp }}/local-validation/")
        self.assertEqual(inputs["retention-days"], "7")
        inputs["name"] = inputs["name"].replace("${{ github.run_id }}", "7").replace("${{ github.run_attempt }}", "2")
        return inputs

    def run_action(self, files, *, refuse=None, **overrides):
        inputs = self.workflow_inputs()
        inputs.update(overrides)
        with tempfile.TemporaryDirectory() as directory, ArtifactService(refuse) as service:
            self.service = service
            root = Path(directory)
            for name, raw in files.items():
                target = root / "local-validation" / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(raw)
            inputs["path"] = inputs["path"].replace("${{ runner.temp }}", directory)
            output = root / "outputs"
            output.touch()
            claims = base64.urlsafe_b64encode(b'{"scp":"Actions.Results:fixture-run:fixture-job"}').decode().rstrip("=")
            env = {
                "PATH": os.environ["PATH"], "ACTIONS_RESULTS_URL": service.url,
                "ACTIONS_RUNTIME_TOKEN": f"e30.{claims}.fixture", "GITHUB_REPOSITORY": "fixture/engine",
                "GITHUB_RUN_ID": "7", "GITHUB_OUTPUT": str(output), "GITHUB_WORKSPACE": directory,
            }
            env.update({"INPUT_" + key.upper(): value for key, value in inputs.items()})
            worker = Thread(target=service.serve_forever, daemon=True)
            worker.start()
            try:
                result = subprocess.run(["node", str(self.bundle)], cwd=root, env=env,
                                        capture_output=True, text=True, timeout=30)
            finally:
                service.shutdown()
                worker.join()
            self.outputs = output.read_text()
            return result

    def test_complete_zip_for_success_and_failed_stage(self):
        for state in ("success", "failure"):
            with self.subTest(state=state):
                files = {"result.json": json.dumps({"status": state}).encode(),
                         ".receipt": b"fixture", "logs/.metadata/index": b"index\n",
                         "logs/stage.log": bytes(range(256))}
                result = self.run_action(files)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                upload = self.service.upload
                with zipfile.ZipFile(io.BytesIO(upload)) as archive:
                    self.assertCountEqual([item.filename for item in archive.infolist() if not item.is_dir()], files)
                    for name, raw in files.items():
                        self.assertEqual(archive.read(name), raw)
                created, = self.service.creates
                finalized, = self.service.finalizes
                self.assertEqual(created["name"], "local-validation-7-2")
                self.assertEqual(finalized["name"], created["name"])
                digest = hashlib.sha256(upload).hexdigest()
                self.assertEqual(finalized["hash"], "sha256:" + digest)
                self.assertEqual(int(finalized["size"]), len(upload))
                self.assertRegex(self.outputs, r"artifact-id<<\S+\n42\n")
                self.assertRegex(self.outputs, rf"artifact-digest<<\S+\n{digest}\n")
                self.assertRegex(self.outputs, r"artifact-url<<\S+\n\S+/artifacts/42\n")

    def test_missing_evidence_fails_before_create(self):
        result = self.run_action({})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No files were found", result.stdout)
        self.assertEqual(self.service.creates, [])
        self.assertEqual(self.service.finalizes, [])

    def test_service_refusal_does_not_report_success(self):
        for operation, message in (
            ("create", "CreateArtifact: response from backend was not ok"),
            ("upload", "fixture upload refused"),
            ("finalize", "FinalizeArtifact: response from backend was not ok"),
        ):
            with self.subTest(operation=operation):
                result = self.run_action({"result.json": b"{}"}, refuse=operation)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stdout)
                self.assertEqual(len(self.service.creates), 1)
                self.assertEqual(len(self.service.finalizes), 1 if operation == "finalize" else 0)
                self.assertEqual(self.outputs, "")

    def test_direct_upload_refuses_multiple_files(self):
        result = self.run_action({"result.json": b"{}", "stage.log": b"fixture"}, archive="false")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("only a single file", result.stdout)
        self.assertEqual(self.service.creates, [])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True, help="local v7.0.2 dist/upload/index.js")
    args = parser.parse_args()
    try:
        raw = args.bundle.read_bytes()
        if hashlib.sha256(raw).hexdigest() != BUNDLE_SHA256:
            parser.error("bundle does not match the pinned upload-artifact SHA-256")
        version = subprocess.check_output(["node", "--version"], env={"PATH": os.environ["PATH"]}, text=True)
    except OSError as error:
        parser.error(str(error))
    if int(version.removeprefix("v").split(".")[0]) < 24:
        parser.error("the pinned action requires Node.js 24 or newer")
    with tempfile.TemporaryDirectory() as directory:
        ArtifactExportTests.bundle = Path(directory) / "upload-artifact.mjs"
        ArtifactExportTests.bundle.write_bytes(raw)
        unittest.main(argv=[__file__], verbosity=2)
