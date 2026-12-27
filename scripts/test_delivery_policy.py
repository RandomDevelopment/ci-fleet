#!/usr/bin/env python3
"""Offline tests of the opt-in delivery companion and the public fleet example."""
import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from validate_delivery_policy import validate

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts/validate_delivery_policy.py"
FLEET = ROOT / "templates/config-repository/fleet.json"
POLICY = ROOT / "examples/delivery-policy.json"


class DeliveryChecks(unittest.TestCase):
    def setUp(self):
        self.fleet = json.loads(FLEET.read_bytes())
        self.policy = json.loads(POLICY.read_bytes())
        self.roles = self.policy["roles"]
        self.project = self.policy["projects"]["example-app"]

    def run_cli(self, path):
        return subprocess.run([sys.executable, "-I", str(CHECK), "--fleet", str(FLEET),
                               "--policy", str(path)], capture_output=True, text=True, timeout=10)

    def test_public_example(self):
        result = self.run_cli(POLICY)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_invalid_json_and_symlinks(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "policy.json"
            for raw in ("null", "[]", "{", '{"schema_version":2,' + POLICY.read_text()[1:]):
                path.write_text(raw)
                result = self.run_cli(path)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
            path.unlink()
            path.symlink_to(POLICY)
            self.assertEqual(self.run_cli(path).returncode, 1)

    def test_malformed_fleet_input_and_sensitive_values(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "fleet.json"
            for raw in ("null", "[]", "{", '{"schema_version":3,' + FLEET.read_text()[1:]):
                path.write_text(raw)
                result = subprocess.run([sys.executable, "-I", str(CHECK), "--fleet", str(path),
                                         "--policy", str(POLICY)], capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
            path.write_text('{"token": "sensitive-fixture"}')
            result = self.run_cli(path)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertNotIn("sensitive-fixture", result.stderr)

    def test_invalid_policy(self):
        for key, bad in (
            ("schema_version", 2.0), ("deployment_boundary.version", True),
            ("deployment_boundary.execution", "supported"), ("deployment_boundary.approval_evidence", "supported"),
            ("manifest_model", "mutable"), ("controller_engines.source_repository", "other/repo"),
            ("controller_engines.source_branch", "feature"), ("controller_engines.approved_refs", ["0" * 40]),
            ("controller_engines.approved_refs", ["f" * 40]), ("controller_engines.approved_refs", [{}]),
            ("controller_engines.approved_refs", self.policy["controller_engines"]["approved_refs"] * 2),
            ("roles.example-build.required_secret_names", ["BUILD_AUTH"]),
            ("roles.example-build.permissions.contents", "write"), ("roles.example-dev.kind", []),
            ("roles.example-prod.runner_group", "example-trusted-ci"), ("roles.example-prod.routing_label", "docker-ci"),
            ("roles.example-prod.routing_label", "deploy-dev"), ("roles.example-prod.runner_group", "example-builders"),
            ("roles.example-prod.github_environment", "production"), ("roles.example-dev.activation_status", "ready"),
            ("roles.example-prod.requires_approval", 1), ("roles.example-prod.requires_approval", False),
            ("roles.example-prod.allowed_repository", "example-org/other"),
            ("roles.example-prod.required_secret_names", ["ANOTHER_NAME"]),
            ("roles.example-prod.required_secret_names", ["DEPLOY_AUTH", "DEPLOY_AUTH"]),
            ("roles.example-prod.permissions.packages", "write"), ("roles.example-prod.token", "fixture"),
            ("projects.example-app.repository", "example-org/other"), ("projects.example-app.production_role", []),
            ("projects.example-app.development_role", None), ("projects.example-app.builder_role", "example-dev"),
            ("projects.example-app.manifest.schema_version", True), ("projects.example-app.manifest.promotion", "rebuild"),
            ("projects.example-app.release_images.app", "ghcr.io/example-org/other"),
            ("projects.example-app.release_images.web", "ghcr.io/example-org/web:latest"),
            ("projects.example-app.release_images.web", "ghcr.io/other-org/web"),
            ("projects.example-app.release_images.extra", "ghcr.io/example-org/../other"),
            ("projects.example-app.release_images", {}), ("projects", {}), ("roles", {}), ("unknown", True),
        ):
            with self.subTest(field=key, value=bad):
                copy_policy = copy.deepcopy(self.policy)
                parts = key.split(".")
                item = copy_policy
                for part in parts[:-1]:
                    item = item[part]
                item[parts[-1]] = bad
                with self.assertRaises(ValueError):
                    validate(self.fleet, copy_policy)

    def test_one_project_per_repository_and_one_use_per_role(self):
        for document in (self.fleet, self.policy):
            document["projects"]["another"] = copy.deepcopy(document["projects"]["example-app"])
            with self.assertRaises(ValueError):
                validate(self.fleet, self.policy)
            del document["projects"]["another"]
        self.roles["unused"] = copy.deepcopy(self.roles["example-prod"])
        with self.assertRaises(ValueError):
            validate(self.fleet, self.policy)

    def test_fleet_project_cannot_bypass_policy(self):
        other = copy.deepcopy(self.fleet["projects"]["example-app"])
        other["repository"] = "example-org/another"
        self.fleet["projects"]["another"] = other
        self.fleet["runner_pools"]["trusted-ci"]["allowed_repositories"].append(other["repository"])
        with self.assertRaisesRegex(ValueError, "coverage"):
            validate(self.fleet, self.policy)

    def test_production_must_keep_class_and_approval(self):
        for key, value in (("host_group", "development-apps"), ("automatic", True),
                           ("requires_approval", False), ("host_group", [])):
            with self.subTest(field=key), self.assertRaises(ValueError):
                fleet = copy.deepcopy(self.fleet)
                fleet["environments"]["production"][key] = value
                validate(fleet, self.policy)

    def test_optional_development_and_multiple_images(self):
        self.fleet["projects"]["example-app"]["deployments"] = ["production"]
        self.project["development_role"] = None
        self.project["release_images"]["web"] = "ghcr.io/example-org/web"
        del self.roles["example-dev"]
        validate(self.fleet, self.policy)

    def test_writer_requires_independent_exact_contract(self):
        writer = dict(self.roles["example-build"], kind="deploy-ref-writer", runner_group="writers",
                      routing_label="write-ref", replacement_status="hard-disabled",
                      permissions={"contents": "write", "packages": "none", "id-token": "none", "attestations": "none"},
                      checkout=False)
        trusted = {"example-writer": copy.deepcopy(writer)}
        with self.assertRaises(ValueError):
            validate(self.fleet, self.policy, trusted_writers=trusted)
        self.roles["example-writer"] = writer
        with self.assertRaises(ValueError):
            validate(self.fleet, self.policy)
        validate(self.fleet, self.policy, trusted_writers=trusted)
        writer["allowed_workflows"] = [{"enabled": False}]
        trusted["example-writer"] = copy.deepcopy(writer)
        writer["allowed_workflows"][0]["enabled"] = 0
        with self.assertRaises(ValueError):
            validate(self.fleet, self.policy, trusted_writers=trusted)
        writer["checkout"] = True
        trusted["example-writer"] = copy.deepcopy(writer)
        with self.assertRaises(ValueError):
            validate(self.fleet, self.policy, trusted_writers=trusted)


if __name__ == "__main__":
    unittest.main()
