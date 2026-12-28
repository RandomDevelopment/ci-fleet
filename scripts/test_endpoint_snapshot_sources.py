#!/usr/bin/env python3
"""Exercise protected sources and bounded readers using local fixtures only."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

import endpoint_snapshot_sources as sources
import endpoint_snapshot_store as store


REAL_POPEN = subprocess.Popen
CONTROLLER_STATUS = {
    "controller": "example-ci", "software_version": "a" * 40,
    "current": 1, "busy": 1, "maximum": 2, "generated_at": 123,
}


class SnapshotSourceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        owner = patch.object(store, "OWNER_UID", os.geteuid())
        owner.start()
        self.addCleanup(owner.stop)
        self.children = []
        self.addCleanup(self.stop_children)
        self.write("installation", {"schema_version": 1, "controller": "example-ci"})
        self.write("rendered", b"CI_FLEET_INSTANCE=example-ci\n")
        self.write("health", {"schema_version": 1, "controller": "example-ci", "timestamp": 121})
        self.write("reconciliation", {"status": "failed", "checked_at": 122})
        self.write_path("proc/stat", b"cpu 1 2 3 4\nbtime 100\n", 0o444)
        self.write_path(sources.CAPACITY_PATH, b"", 0o600)
        for base in ("opt/ci-fleet", "opt/ci-fleet/manager"):
            marker = self.write_path(f"{base}/releases/{'a' * 40}/.ci-fleet-engine-ref", b"a" * 40 + b"\n", 0o644)
            (self.root / base / "current").symlink_to(marker.parent)

    def stop_children(self) -> None:
        for child in self.children:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=2)
            if child.stdout is not None:
                child.stdout.close()

    def write(self, name: str, value) -> Path:
        relative, mode = sources.SOURCE_PATHS[name]
        return self.write_path(relative, value if isinstance(value, bytes) else json.dumps(value).encode(), mode)

    def write_path(self, relative: str, value: bytes, mode: int) -> Path:
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        path.write_bytes(value)
        path.chmod(mode)
        return path

    def reader(self, program: str):
        def launch(command, **kwargs):
            self.assertEqual(command, [
                "docker", "--host", "unix:///var/run/docker.sock", "exec",
                "ci-fleet-controller-1", "cat", "/run/ci-fleet/status.json",
            ])
            self.assertEqual(kwargs["env"], {"PATH": "/usr/bin:/bin"})
            self.assertEqual(kwargs["stdin"], subprocess.DEVNULL)
            self.assertEqual(kwargs["stdout"], subprocess.PIPE)
            self.assertEqual(kwargs["stderr"], subprocess.DEVNULL)
            self.assertTrue(kwargs["close_fds"])
            self.assertNotIn("shell", kwargs)
            child = REAL_POPEN([sys.executable, "-c", program], **kwargs)
            self.children.append(child)
            return child
        return patch.object(sources.subprocess, "Popen", side_effect=launch)

    def test_runtime_metadata_matches_installed_worker_and_stays_separate_from_the_process(self):
        container = {"id": "1" * 64, "image": "sha256:" + "2" * 64, "state": "restarting",
                     "project": "ci-fleet", "service": "controller", "instance_matches": "yes"}
        with patch.object(sources, "_docker", side_effect=[container, {"revision": "a" * 40}, container]) as docker:
            observed = sources._runtime_container("example-ci", 5)
            self.assertEqual(observed["revision"], "a" * 40)
            self.assertEqual(observed["state"], "restarting")
            self.assertEqual(docker.call_args_list[1].args[-1], container["image"])
            self.assertEqual(set(observed), {"revision", "state", "observed_at"})
        with patch.object(sources, "_docker", side_effect=[container, {"revision": "a" * 40},
                                                           {**container, "id": "3" * 64}]):
            with self.assertRaisesRegex(sources.SourceError, "revision_unverified"):
                sources._runtime_container("example-ci", 5)
        with patch.object(sources, "_docker", return_value={**container, "instance_matches": ""}) as docker:
            with self.assertRaisesRegex(sources.SourceError, "identity_mismatch"):
                sources._runtime_container("example-ci", 5)
            docker.assert_called_once()

    def test_restarting_container_shows_proxy_observation_without_controller_exec(self):
        container = {"id": "1" * 64, "image": "sha256:" + "2" * 64, "state": "restarting",
                     "project": "ci-fleet", "service": "controller", "instance_matches": "yes", "proxy_required": "yes"}
        for listed, proxy, expected in (
            (b"", None, "absent"),
            (b"3" * 64, {"state": "running", "health": "healthy"}, "healthy"),
            (sources.SourceError("source_timeout"), None, "unknown"),
        ):
            with self.subTest(expected=expected), \
                    patch.object(sources, "_command_output", side_effect=[listed]), \
                    patch.object(sources, "_docker", side_effect=[container, {"revision": "a" * 40}, container, proxy]) as docker:
                observed = sources._runtime_container("example-ci", 5)
                self.assertEqual((observed["state"], observed["proxy_state"]), ("restarting", expected))
                self.assertFalse(any(call.args[0] == "exec" for call in docker.call_args_list))

    def test_systemd_is_collected_without_a_valid_reconciliation_record(self):
        self.write("reconciliation", b"{")
        systemd = {"unit_result": "success", "timer_state": "active", "observed_at": 123}
        with patch.object(sources, "_docker_status", return_value={}), \
                patch.object(sources, "_runtime_container", return_value={}), \
                patch.object(sources, "_reconcile_systemd", return_value=systemd):
            observed, errors = sources.collect_documents("example-ci", root=self.root, observer_gid=0)
        self.assertEqual(errors["reconciliation"], "source_invalid")
        self.assertEqual(observed["reconcile_systemd"], systemd)

    def test_systemd_properties_are_allowlisted_independently(self):
        with patch.object(sources, "_command_output", side_effect=[b"LoadState=loaded\nResult=success\nExecMainExitTimestampMonotonic=123\n",
                                                                      b"LoadState=loaded\nActiveState=active\n"]):
            values = sources._reconcile_systemd(5)
        self.assertEqual((values["unit_result"], values["timer_state"]), ("success", "active"))
        with patch.object(sources, "_command_output", side_effect=[b"LoadState=loaded\nResult=success\nExecMainExitTimestampMonotonic=0\n",
                                                                      b"LoadState=loaded\nActiveState=active\n"]):
            values = sources._reconcile_systemd(5)
        self.assertNotIn("unit_result", values)
        self.assertEqual(values["timer_state"], "active")

    def assert_reader_error(self, code: str, program: str, *, timeout: float = 2.0) -> None:
        started = time.monotonic()
        with self.reader(program):
            with self.assertRaises(sources.SourceError) as caught:
                sources._docker_status(timeout_seconds=timeout)
        self.assertEqual(caught.exception.code, code)
        self.assertEqual(str(caught.exception), code)
        self.assertLess(time.monotonic() - started, timeout + 0.5)
        self.assertIsNotNone(self.children[-1].poll())
        self.assertTrue(self.children[-1].stdout.closed)

    def test_collects_real_protected_files_and_actual_reader_protocol(self) -> None:
        program = f"print({json.dumps(CONTROLLER_STATUS)!r})"
        with self.reader(program) as launched:
            documents, errors = sources.collect_documents("example-ci", root=self.root)
        self.assertEqual(errors, {})
        self.assertEqual(documents["boot"], {"boot_at": 100})
        self.assertEqual(documents["runtime_revision"]["revision"], "a" * 40)
        self.assertEqual(documents["manager_revision"]["revision"], "a" * 40)
        self.assertEqual(documents["installation"]["controller"], "example-ci")
        self.assertEqual(documents["rendered"]["CI_FLEET_INSTANCE"], "example-ci")
        self.assertEqual(documents["health"]["timestamp"], 121)
        self.assertEqual(documents["reconciliation"]["checked_at"], 122)
        self.assertEqual(documents["controller"], CONTROLLER_STATUS)
        launched.assert_called_once()

    def test_selection_rejects_noncanonical_pointer_and_wrong_marker(self):
        release = self.root / "opt/ci-fleet/releases" / ("a" * 40)
        (release / ".ci-fleet-engine-ref").write_bytes(b"b" * 40 + b"\n")
        manager = self.root / "opt/ci-fleet/manager/current"
        manager.unlink()
        manager.symlink_to(release)
        with self.reader("print('{}')"):
            _, errors = sources.collect_documents("example-ci", root=self.root)
        self.assertEqual(errors, {"runtime_revision": "revision_unverified", "manager_revision": "source_unsafe"})

    def test_identity_checks_key_metadata_without_reading_it(self):
        key = self.write_path("etc/ci-fleet/secrets/test-key", b"fixture bytes", 0o600)
        values = {"CI_FLEET_GITHUB_APP_CLIENT_ID": "Iv1.EXAMPLE",
                  "CI_FLEET_GITHUB_APP_INSTALLATION_ID": "123",
                  "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE": "/etc/ci-fleet/secrets/test-key"}
        with patch.object(sources.store, "read_bytes", side_effect=AssertionError("key read")):
            self.assertEqual(sources._enrollment_identity(self.root, values)["state"], "present")
            key.unlink()
            self.assertEqual(sources._enrollment_identity(self.root, values)["state"], "absent")
            key.symlink_to(self.root / "proc/stat")
            with self.assertRaises(sources.store.StoreError) as caught:
                sources._enrollment_identity(self.root, values)
            self.assertEqual(caught.exception.code, "unsafe_file")

    def test_measured_image_binding_requires_the_live_reviewed_objects(self):
        engine = "a" * 40
        daemon = {"id": "fixture-id", "root": "/fixture", "driver": "overlay2",
                  "server_version": "29.0", "version": "29.0", "api_version": "1.52",
                  "git_commit": "abc", "driver_status": [],
                  "components": [{"name": "Engine", "version": "29.0", "details": {}}]}
        inspection = {"Os": "linux", "Architecture": "amd64",
                      "Config": {"Labels": {sources.images.REVISION_LABEL: engine}}}
        binding = {"schema_version": 1, "mode": sources.images.CAPABILITY, "engine": engine,
                   "architecture": "amd64", "daemon": daemon, "roles": {}}
        values = {"CI_FLEET_ENGINE_REF": engine}
        for name, digit in (("controller", "1"), ("runner", "2")):
            identifier = "sha256:" + digit * 64
            binding["roles"][name] = {
                "config_digest": identifier, "runtime_image_id": identifier, "manifest_digest": None,
                "config_size": 42, "source_revision": engine, "os": "linux", "architecture": "amd64",
                "kind": "classic-config", "root_descriptor": None, "descriptors": {},
            }
            values[f"CI_FLEET_{name.upper()}_IMAGE_DIGEST"] = identifier
            values[f"CI_FLEET_{name.upper()}_RUNTIME_IMAGE_ID"] = identifier
        state = {"engine_ref": engine, "architecture": "amd64", "managed_image_bindings": binding}
        with patch.object(sources.images, "Docker") as docker, patch.object(sources.time, "time", return_value=123):
            docker.return_value.inspect.side_effect = lambda reference: {"Id": reference, **inspection}
            docker.return_value.identity.return_value = daemon
            self.assertEqual(sources._image_verification(state, values, 2),
                             {"observed_at": 123, "revision": engine, "architecture": "amd64"})
            with patch.object(time, "monotonic", side_effect=[100, 105]), \
                    self.assertRaisesRegex(sources.SourceError, "source_timeout"):
                sources._image_verification(state, values, 5)
            docker.assert_called_with(deadline=105)
            docker.return_value.identity.return_value = {**daemon, "id": "replaced-daemon"}
            with self.assertRaises(sources.SourceError) as caught:
                sources._image_verification(state, values, 2)
            self.assertEqual(caught.exception.code, "source_unavailable")

    def test_source_failures_are_independent_and_redacted(self) -> None:
        self.write("rendered", b"A=first\nA=second\n")
        self.write("reconciliation", {"status": "failed"}).chmod(0o644)
        with self.reader("print('{}')"):
            documents, errors = sources.collect_documents("example-ci", root=self.root)
        self.assertEqual(errors, {"rendered": "source_invalid", "reconciliation": "source_unsafe"})
        self.assertIsNone(documents["rendered"])
        self.assertIsNone(documents["reconciliation"])
        self.assertEqual(documents["health"]["timestamp"], 121)
        self.assertEqual(documents["controller"], {})

    def test_rendered_values_are_plain_text_and_never_execute(self) -> None:
        marker = self.root / "must-not-exist"
        text = (f"# An ordinary comment\n\nCI_FLEET_INSTANCE=example-ci\n"
                f"COMMAND=$(touch {marker})\nBACKTICKS=`touch {marker}`\n")
        self.write("rendered", text.encode())
        with self.reader("print('{}')"):
            documents, errors = sources.collect_documents("example-ci", root=self.root)
        self.assertEqual(errors, {})
        self.assertEqual(documents["rendered"]["COMMAND"], f"$(touch {marker})")
        self.assertEqual(documents["rendered"]["BACKTICKS"], f"`touch {marker}`")
        self.assertFalse(marker.exists())

    def test_rendered_rejects_ambiguous_or_invalid_text(self) -> None:
        for value in (b"lower=value\n", b"A=1\nA=2\n", b"A=1\r\n", b"A=1\0", b"A=\xff", b"export A=1\n"):
            with self.subTest(value=value):
                self.write("rendered", value)
                with self.reader("print('{}')"):
                    documents, errors = sources.collect_documents("example-ci", root=self.root)
                self.assertIsNone(documents["rendered"])
                self.assertEqual(errors, {"rendered": "source_invalid"})
                self.assertEqual(documents["health"]["timestamp"], 121)

    def test_missing_installation_prevents_docker_read(self) -> None:
        (self.root / sources.SOURCE_PATHS["installation"][0]).unlink()
        with patch.object(sources.subprocess, "Popen") as launched:
            documents, errors = sources.collect_documents("example-ci", root=self.root)
        launched.assert_not_called()
        self.assertEqual(errors, {"installation": "not_found", "controller": "unsupported"})
        self.assertIsNone(documents["controller"])
        self.assertEqual(documents["health"]["timestamp"], 121)

    def test_untrusted_installation_prevents_docker_read(self) -> None:
        for value in (
            {"schema_version": 2, "controller": "example-ci"},
            {"schema_version": True, "controller": "example-ci"},
            {"schema_version": 1, "controller": "another-ci"},
            b'{"schema_version":1,"schema_version":2,"controller":"example-ci"}',
        ):
            with self.subTest(value=value):
                self.write("installation", value)
                with patch.object(sources.subprocess, "Popen") as launched:
                    documents, errors = sources.collect_documents("example-ci", root=self.root)
                launched.assert_not_called()
                self.assertEqual(errors["controller"], "unsupported")
                self.assertIsNone(documents["controller"])
        self.write("installation", {"schema_version": 1, "controller": "example-ci"}).chmod(0o644)
        with patch.object(sources.subprocess, "Popen") as launched:
            _, errors = sources.collect_documents("example-ci", root=self.root)
        launched.assert_not_called()
        self.assertEqual(errors, {"installation": "source_unsafe", "controller": "unsupported"})

    def test_invalid_requested_identity_prevents_docker_read(self) -> None:
        for controller in ("EXAMPLE", "../example-ci", "example_ci", "example-ci;true", "a" * 64):
            with self.subTest(controller=controller):
                self.write("installation", {"schema_version": 1, "controller": controller})
                with patch.object(sources.subprocess, "Popen") as launched:
                    _, errors = sources.collect_documents(controller, root=self.root)
                launched.assert_not_called()
                self.assertEqual(errors["controller"], "unsupported")

    def test_reader_ignores_inherited_remote_endpoint_and_proxy_settings(self) -> None:
        environment = {
            "DOCKER_HOST": "tcp://must-not-contact.invalid:2375", "DOCKER_CONTEXT": "remote",
            "HTTP_PROXY": "http://must-not-contact.invalid", "DOCKER_CONFIG": "/must-not-read",
        }
        with patch.dict(os.environ, environment), self.reader("print('{}')"):
            self.assertEqual(sources._docker_status(timeout_seconds=2), {})

    def test_exact_output_limit_is_accepted_and_excess_is_rejected(self) -> None:
        count = 65536 - len('{"x":""}')
        program = f"import sys; sys.stdout.write('{{\"x\":\"' + 'a' * {count} + '\"}}')"
        with self.reader(program):
            result = sources._docker_status(timeout_seconds=2)
        self.assertEqual(len(result["x"]), count)
        self.assert_reader_error("source_too_large", "print('a' * 65536)")
        with patch.object(subprocess, "Popen") as launch:
            with self.assertRaisesRegex(sources.SourceError, "source_invalid"):
                sources._docker_status(timeout_seconds=5.01)
            launch.assert_not_called()

    def test_capacity_history_limits_and_deadline(self) -> None:
        self.assertEqual(sources.MAX_HISTORY_BYTES, 128 << 20)
        for count, error in ((26000, "not_found"), (26001, "source_too_large")):
            with self.subTest(count=count), self.assertRaisesRegex(sources.SourceError, error):
                sources.capacity_aggregate(b"{}\n" * count, "example", 100)
        for elapsed, error in ((14.99, "not_found"), (15, "source_timeout")):
            with self.subTest(elapsed=elapsed), patch.object(time, "monotonic", side_effect=[0, elapsed]):
                with self.assertRaisesRegex(sources.SourceError, error):
                    sources.capacity_aggregate(b"{}\n", "example", 100)

    def test_invalid_stdout_json_is_rejected_without_details(self) -> None:
        for output in ('{"x":1,"x":2}', '{"x":NaN}', '{"x":Infinity}', '{"x":1e999}', '[]', 'private error text'):
            with self.subTest(output=output):
                self.assert_reader_error("source_invalid", f"print({output!r})")

    def test_reader_nonzero_exit_and_spawn_failure_are_controlled(self) -> None:
        self.assert_reader_error("source_unavailable", "import sys; sys.stderr.write('private error text'); sys.exit(2)")
        with patch.object(sources.subprocess, "Popen", side_effect=OSError("private process error")):
            with self.assertRaises(sources.SourceError) as caught:
                sources._docker_status()
        self.assertEqual(str(caught.exception), "source_unavailable")

    def test_stalled_stdout_times_out_and_reaps_child(self) -> None:
        self.assert_reader_error("source_timeout", "import time; time.sleep(10)", timeout=1)

    def test_closed_stdout_does_not_allow_unbounded_process_wait(self) -> None:
        marker = self.root / "stdout-closed"
        program = (f"import os,time; from pathlib import Path; Path({str(marker)!r}).touch(); "
                   "os.close(1); time.sleep(10)")
        self.assert_reader_error("source_timeout", program, timeout=1)
        self.assertTrue(marker.exists())


if __name__ == "__main__":
    unittest.main()
