#!/usr/bin/env python3
"""Deterministic tests for schema-v3 controller selection and rendering."""

from __future__ import annotations

import copy
import json
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from desired_state import (
    DesiredStateError,
    SAFE_IDENTIFIER,
    build_rendered_env,
    load_engine_capabilities,
    load_and_validate_config,
    parse_env,
    validate_docker_network_policy,
    validate_host_values,
)
from endpoint_snapshot_sources import _enrollment_identity


ROOT = Path(__file__).resolve().parents[1]
CONFIG_COMMIT = "1" * 40


def config() -> dict:
    return json.loads((ROOT / "templates" / "config-repository" / "fleet.json").read_text(encoding="utf-8"))


def host_values() -> dict[str, str]:
    return {
        "CI_FLEET_GITHUB_APP_CLIENT_ID": "Iv1.EXAMPLE",
        "CI_FLEET_GITHUB_APP_INSTALLATION_ID": "123456",
        "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE": "/etc/ci-fleet/secrets/github-app.pem",
        "CI_FLEET_RUNNER_TTL": "6h",
    }


def docker_network_policy() -> dict:
    return {
        "networks_per_runner": 1,
        "reserve_subnets": 1,
        "default_address_pools": [
            {"base": "198.51.100.0/24", "size": 28},
        ],
    }


class DesiredStateTests(unittest.TestCase):
    def test_worker_observation_needs_reviewed_policy_and_engine_support(self):
        value = config()
        controller = value["controllers"]["example-ci-01"]
        flag = "CI_FLEET_ENDPOINT_UI_ENABLED"
        capabilities = load_engine_capabilities(ROOT / "engine-capabilities.json")
        self.assertNotIn(flag, self.render(value, capabilities)[0])
        controller["endpoint_ui"] = {"enabled": True, "access_file": "/etc/ci-fleet/observer/access.json"}
        with self.assertRaisesRegex(DesiredStateError, "observation capability"):
            self.render(value, capabilities - {"endpoint_observation_ui"})
        environment, _ = self.render(value, capabilities)
        self.assertEqual(environment[flag], "1")
        self.assertNotIn(controller["endpoint_ui"]["access_file"], environment.values())
        controller["endpoint_ui"]["enabled"] = 1
        with self.assertRaisesRegex(DesiredStateError, "explicit enablement"):
            self.render(value, capabilities)

    def test_storage_retention_requires_exclusive_admission_and_engine_support(self):
        value = config()
        controller = value["controllers"]["example-ci-01"]
        controller["docker_storage_retention"] = {"exclusive_fleet_daemon": True}
        with self.assertRaisesRegex(DesiredStateError, "does not support Docker storage retention"):
            self.render(value)
        capabilities = load_engine_capabilities(ROOT / "engine-capabilities.json")
        environment, _ = self.render(value, capabilities)
        self.assertEqual(environment["CI_FLEET_DOCKER_STORAGE_RETENTION"], "exclusive-fleet-daemon-v1")
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value))
            load_and_validate_config(path)
            for invalid in (None, False, {"exclusive_fleet_daemon": False}, {"exclusive_fleet_daemon": 1},
                            {"exclusive_fleet_daemon": True, "allow_global_prune": True}):
                controller["docker_storage_retention"] = invalid
                path.write_text(json.dumps(value))
                with self.assertRaises(DesiredStateError):
                    load_and_validate_config(path)
                with self.assertRaises(DesiredStateError):
                    self.render(value, capabilities)

    def render(self, value: dict | None = None, capabilities: set[str] | None = None):
        return build_rendered_env(
            value or config(),
            "example-ci-01",
            host_values(),
            config_repository="example-org/example-fleet-config",
            config_ref=CONFIG_COMMIT,
            docker_gid=998,
            machine="x86_64",
            engine_capabilities={
                "status_reporting_config",
                "capacity_telemetry",
                "docker_network_policy_config",
                "docker_network_policy_adapter",
                "docker_default_bridge_cidr_config",
            }
            if capabilities is None
            else capabilities,
        )

    def test_active_controller_renders_configured_capacity(self) -> None:
        environment, metadata = self.render()
        self.assertEqual(environment["CI_FLEET_MAX_RUNNERS"], "1")
        self.assertEqual(environment["CI_FLEET_CONFIGURED_MAX_RUNNERS"], "1")
        self.assertEqual(environment["CI_FLEET_LABELS"], "docker-ci")
        self.assertEqual(environment["CI_FLEET_POOL"], "trusted-ci")
        self.assertEqual(environment["CI_FLEET_COMMIT"], environment["CI_FLEET_ENGINE_REF"])
        self.assertEqual(environment["CI_FLEET_CONTROLLER_IMAGE_DIGEST"], "sha256:" + "1" * 64)
        self.assertEqual(environment["CI_FLEET_RUNNER_IMAGE_DIGEST"], "sha256:" + "2" * 64)
        self.assertEqual(metadata["controller_state"], "active")

    def test_managed_image_ids_are_selected_for_the_host_architecture(self) -> None:
        value = config()
        images = next(iter(value["managed_images"].values()))
        images["arm64"] = {
            "controller": "sha256:" + "3" * 64,
            "runner": "sha256:" + "4" * 64,
        }
        environment, _ = build_rendered_env(
            value,
            "example-ci-01",
            host_values(),
            config_repository="example-org/example-fleet-config",
            config_ref=CONFIG_COMMIT,
            docker_gid=998,
            machine="aarch64",
            engine_capabilities={"status_reporting_config", "docker_network_policy_config", "docker_network_policy_adapter", "docker_default_bridge_cidr_config"},
        )
        self.assertEqual(environment["CI_FLEET_CONTROLLER_IMAGE_DIGEST"], "sha256:" + "3" * 64)
        self.assertEqual(environment["CI_FLEET_RUNNER_IMAGE_DIGEST"], "sha256:" + "4" * 64)

    def test_staged_engine_upgrade_omits_image_digest_enforcement(self) -> None:
        value = config()
        value.pop("managed_images")
        environment, _ = self.render(value)
        self.assertNotIn("CI_FLEET_CONTROLLER_IMAGE_DIGEST", environment)
        self.assertNotIn("CI_FLEET_RUNNER_IMAGE_DIGEST", environment)

    def test_requires_reviewed_image_digests_for_engine(self) -> None:
        value = config()
        value["managed_images"].clear()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "non-empty"):
                load_and_validate_config(path)

    def test_legacy_engine_does_not_receive_capacity_pool_variable(self) -> None:
        environment, _ = self.render(capabilities={"status_reporting_config", "docker_network_policy_config", "docker_network_policy_adapter", "docker_default_bridge_cidr_config"})
        self.assertNotIn("CI_FLEET_POOL", environment)

    def test_status_reporting_requires_fixed_host_local_configuration(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["status_reporting"] = {
            "enabled": True,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        environment, _ = self.render(
            value,
            {
                "status_reporting_config",
                "required_status_reporting",
                "docker_network_policy_config",
                "docker_network_policy_adapter",
            },
        )
        self.assertEqual(environment["CI_FLEET_STATUS_REPORTING_REQUIRED"], "1")
        value["controllers"]["example-ci-01"]["status_reporting"]["config_file"] = "https://example.invalid/v1/status"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "fixed host-local monitoring"):
                load_and_validate_config(path)
        value["controllers"]["example-ci-01"]["status_reporting"] = None
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "must be an object"):
                load_and_validate_config(path)

    def test_status_reporting_requires_engine_capability(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["status_reporting"] = {
            "enabled": True,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        with self.assertRaisesRegex(DesiredStateError, "does not advertise"):
            self.render(value, {"docker_network_policy_config", "docker_network_policy_adapter"})
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "engine-capabilities.json"
            manifest.write_text("not json", encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "malformed"):
                load_engine_capabilities(manifest)
            manifest.write_text('{"schema_version":1,"schema_version":1,"capabilities":{}}', encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "malformed"):
                load_engine_capabilities(manifest)
            manifest.unlink()
            with self.assertRaisesRegex(DesiredStateError, "missing"):
                load_engine_capabilities(manifest)

    def test_omitted_status_reporting_accepts_older_engine(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"].pop("status_reporting", None)
        environment, metadata = self.render(
            value,
            {"docker_network_policy_config", "docker_network_policy_adapter"},
        )
        self.assertNotIn("CI_FLEET_STATUS_REPORTING_REQUIRED", environment)
        self.assertFalse(metadata["status_reporting_configured"])
        self.assertFalse(metadata["status_reporting_required"])

    def test_disabled_status_reporting_requires_schema_capability(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["status_reporting"] = {
            "enabled": False,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        with self.assertRaisesRegex(DesiredStateError, "does not support status reporting configuration"):
            self.render(value, {"docker_network_policy_config", "docker_network_policy_adapter"})
        environment, metadata = self.render(
            value,
            {"status_reporting_config", "docker_network_policy_config", "docker_network_policy_adapter"},
        )
        self.assertNotIn("CI_FLEET_STATUS_REPORTING_REQUIRED", environment)
        self.assertTrue(metadata["status_reporting_configured"])
        self.assertFalse(metadata["status_reporting_required"])

    def test_docker_network_policy_renders_read_only_inspection_values(self) -> None:
        value = config()
        policy = docker_network_policy()
        policy["networks_per_runner"] = 2
        value["controllers"]["example-ci-01"]["docker_network_policy"] = policy
        environment, metadata = self.render(value)
        self.assertEqual(environment["CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT"], "1")
        self.assertEqual(environment["CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_BASE"], "198.51.100.0/24")
        self.assertEqual(environment["CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_SIZE"], "28")
        self.assertEqual(environment["CI_FLEET_DOCKER_NETWORKS_PER_RUNNER"], "2")
        self.assertEqual(environment["CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS"], "1")
        self.assertTrue(metadata["docker_network_policy_configured"])
        self.assertEqual(metadata["docker_network_default_address_pools"], 1)
        self.assertEqual(metadata["docker_networks_per_runner"], 2)
        self.assertEqual(metadata["docker_network_reserve_subnets"], 1)

    def test_default_bridge_cidr_renders_bip_and_requires_capability(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["docker_network_policy"]["default_bridge_cidr"] = "192.0.2.1/28"
        environment, metadata = self.render(value)
        self.assertEqual(environment["CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR"], "192.0.2.1/28")
        self.assertTrue(metadata["docker_default_bridge_cidr_configured"])
        with self.assertRaisesRegex(DesiredStateError, "default bridge CIDR"):
            self.render(value, {"status_reporting_config", "docker_network_policy_config", "docker_network_policy_adapter"})

    def test_default_bridge_cidr_validation(self) -> None:
        policy = docker_network_policy()
        policy["default_bridge_cidr"] = "192.0.2.1/28"
        validate_docker_network_policy(policy, path="policy", max_runners=1)
        invalid = (
            (42, "IPv4 interface"),
            ("bad", "malformed"),
            ("2001:db8::1/64", "IPv4 interface"),
            ("192.0.2.0/28", "usable host"),
            ("192.0.2.15/28", "usable host"),
            ("192.0.2.1/30", "at least six usable"),
            ("198.51.100.1/28", "must not overlap"),
        )
        for cidr, message in invalid:
            with self.subTest(cidr=cidr):
                policy["default_bridge_cidr"] = cidr
                with self.assertRaisesRegex(DesiredStateError, message):
                    validate_docker_network_policy(policy, path="policy", max_runners=1)
        policy["default_bridge_cidr"] = "192.0.2.1/29"
        with self.assertRaisesRegex(DesiredStateError, "max_runners.*reserve_subnets"):
            validate_docker_network_policy(policy, path="policy", max_runners=5)

    def test_docker_network_policy_can_be_staged_after_engine_upgrade(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"].pop("docker_network_policy", None)
        environment, metadata = self.render(value, set())
        self.assertNotIn("CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT", environment)
        self.assertFalse(metadata["docker_network_policy_configured"])

    def test_docker_network_policy_requires_engine_capability(self) -> None:
        with self.assertRaisesRegex(DesiredStateError, "network policy configuration"):
            self.render(config(), {"status_reporting_config"})

    def test_docker_network_policy_requires_engine_adapter(self) -> None:
        with self.assertRaisesRegex(DesiredStateError, "network policy adapter"):
            self.render(config(), {"status_reporting_config", "docker_network_policy_config"})

    def test_render_rejects_present_null_docker_network_policy(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["docker_network_policy"] = None
        with self.assertRaisesRegex(DesiredStateError, "must be an object"):
            self.render(value)

    def test_guides_document_the_private_address_exception(self):
        for path in (ROOT / "README.md", ROOT / "docs/DESIRED-STATE.md"):
            with self.subTest(path=path):
                text = path.read_text(encoding="utf-8")
                self.assertIn("default_address_pools[].base", text)
                self.assertIn("host addresses", text.lower())

    def test_private_address_pool_does_not_allow_host_inventory(self):
        value = config()
        policy = value["controllers"]["example-ci-01"]["docker_network_policy"]
        policy["default_address_pools"][0]["base"] = "10.64.0.0/24"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value))
            self.assertEqual(load_and_validate_config(path), value)
            policy["host_address"] = "10.64.0.2"
            path.write_text(json.dumps(value))
            with self.assertRaisesRegex(DesiredStateError, "host-local infrastructure details are forbidden"):
                load_and_validate_config(path)

    def test_docker_network_policy_requires_capacity_for_reserve(self) -> None:
        value = config()
        value["runner_pools"]["trusted-ci"]["capacity_budget"] = 2
        value["controllers"]["example-ci-01"]["max_runners"] = 2
        value["controllers"]["example-ci-01"]["docker_network_policy"] = {
            "networks_per_runner": 1,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/29", "size": 29}],
        }
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "network capacity cannot satisfy"):
                load_and_validate_config(path)
            policy = value["controllers"]["example-ci-01"]["docker_network_policy"]
            policy["default_address_pools"][0]["base"] = "198.51.100.0/27"
            path.write_text(json.dumps(value), encoding="utf-8")
            self.assertEqual(load_and_validate_config(path), value)

    def test_docker_network_policy_reserves_controller_compose_subnet(self) -> None:
        with self.assertRaisesRegex(DesiredStateError, "controller Compose network"):
            validate_docker_network_policy(
                {
                    "networks_per_runner": 1,
                    "reserve_subnets": 1,
                    "default_address_pools": [{"base": "198.51.100.0/28", "size": 29}],
                },
                path="$.controllers.example-ci-01.docker_network_policy",
                max_runners=1,
            )

    def test_docker_network_policy_accepts_29_and_rejects_smaller_allocations(self) -> None:
        policy = {
            "networks_per_runner": 1,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/24", "size": 29}],
        }
        validate_docker_network_policy(
            policy,
            path="$.controllers.example-ci-01.docker_network_policy",
            max_runners=1,
        )
        for size in (30, 31, 32):
            with self.subTest(size=size):
                policy["default_address_pools"][0]["size"] = size
                with self.assertRaisesRegex(DesiredStateError, "between 0 and 29"):
                    validate_docker_network_policy(
                        policy,
                        path="$.controllers.example-ci-01.docker_network_policy",
                        max_runners=1,
                    )

    def test_docker_network_policy_accounts_for_every_runner_network(self) -> None:
        policy = {
            "networks_per_runner": 2,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/27", "size": 29}],
        }
        with self.assertRaisesRegex(DesiredStateError, r"max_runners \* networks_per_runner"):
            validate_docker_network_policy(
                policy,
                path="$.controllers.example-ci-01.docker_network_policy",
                max_runners=2,
            )
        policy["default_address_pools"].append({"base": "203.0.113.0/28", "size": 29})
        configured, reserve, networks_per_runner, _ = validate_docker_network_policy(
            policy,
            path="$.controllers.example-ci-01.docker_network_policy",
            max_runners=2,
        )
        self.assertEqual((configured, reserve, networks_per_runner), (6, 1, 2))

    def test_docker_network_policy_rejects_more_than_64_pools_before_overlap_checks(self) -> None:
        policy = {
            "networks_per_runner": 1,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/24", "size": 29}] * 65,
        }

        with self.assertRaisesRegex(DesiredStateError, "must not exceed 64"):
            validate_docker_network_policy(
                policy,
                path="$.controllers.example-ci-01.docker_network_policy",
                max_runners=1,
            )

    def test_disabled_docker_network_policy_keeps_reserve_and_controller_capacity(self) -> None:
        configured, _, _, _ = validate_docker_network_policy(
            {
                "networks_per_runner": 100,
                "reserve_subnets": 1,
                "default_address_pools": [{"base": "198.51.100.0/28", "size": 29}],
            },
            path="$.controllers.example-ci-01.docker_network_policy",
            max_runners=0,
        )
        self.assertEqual(configured, 2)

    def test_drained_controller_renders_zero_effective_capacity(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["state"] = "drained"
        environment, metadata = self.render(value)
        self.assertEqual(environment["CI_FLEET_MAX_RUNNERS"], "0")
        self.assertEqual(environment["CI_FLEET_CONFIGURED_MAX_RUNNERS"], "1")
        self.assertEqual(metadata["effective_max_runners"], 0)

    def test_disabled_controller_renders_zero_effective_capacity(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["state"] = "disabled"
        environment, _ = self.render(value)
        self.assertEqual(environment["CI_FLEET_MAX_RUNNERS"], "0")

    def test_missing_controller_fails_closed(self) -> None:
        with self.assertRaisesRegex(DesiredStateError, "is not declared"):
            build_rendered_env(
                config(),
                "missing-ci-01",
                host_values(),
                config_repository="example-org/example-fleet-config",
                config_ref=CONFIG_COMMIT,
                docker_gid=998,
            )

    def test_capacity_overcommit_is_rejected_by_public_contract(self) -> None:
        value = config()
        value["controllers"]["example-ci-01"]["max_runners"] = 2
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "capacity_budget"):
                load_and_validate_config(path)

    def test_project_max_parallel_is_rejected(self) -> None:
        value = config()
        value["projects"]["example-app"]["ci_contract"]["max_parallel"] = 1
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fleet.json"
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaisesRegex(DesiredStateError, "max_parallel"):
                load_and_validate_config(path)

    def test_unknown_host_local_variable_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "host.env"
            path.write_text(
                "CI_FLEET_GITHUB_APP_CLIENT_ID=Iv1.EXAMPLE\n"
                "CI_FLEET_GITHUB_APP_INSTALLATION_ID=123\n"
                "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE=/safe/key.pem\n"
                "PROJECT_SECRET=forbidden\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(DesiredStateError, "unsupported host-local variable"):
                parse_env(path, allow_unknown=False)

    def test_duplicate_host_local_variable_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "host.env"
            path.write_text(
                "CI_FLEET_GITHUB_APP_CLIENT_ID=first\n"
                "CI_FLEET_GITHUB_APP_CLIENT_ID=second\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(DesiredStateError, "duplicate variable"):
                parse_env(path, allow_unknown=False)

    def test_github_app_client_id_patterns(self) -> None:
        for client_id in ("Iv1.EXAMPLE", "Iv23.EXAMPLE"):
            with self.subTest(client_id=client_id), patch("endpoint_snapshot_sources.store.check_file"):
                self.assertIsNotNone(SAFE_IDENTIFIER.fullmatch(client_id))
                values = host_values()
                values["CI_FLEET_GITHUB_APP_CLIENT_ID"] = client_id
                self.assertEqual(_enrollment_identity(ROOT, values)["state"], "present")

        bootstrap = (ROOT / "scripts/bootstrap-github.sh").read_text(encoding="utf-8")
        for language, pattern in (
            ("bash", r"CI_FLEET_GITHUB_APP_CLIENT_ID:-\} =~ (\S+)"),
            ("python", r"re\.fullmatch\(r'([^']+)',str\(value\.get\('client_id'"),
        ):
            with self.subTest(bootstrap=language):
                self.assertEqual(re.findall(pattern, bootstrap), [SAFE_IDENTIFIER.pattern])

    def test_host_values_require_absolute_key_path(self) -> None:
        values = copy.deepcopy(host_values())
        values["CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE"] = "relative.pem"
        with self.assertRaisesRegex(DesiredStateError, "absolute shell-safe"):
            validate_host_values(values)

    def test_host_values_reject_sub_hour_ttl(self) -> None:
        values = copy.deepcopy(host_values())
        values["CI_FLEET_RUNNER_TTL"] = "30m"
        with self.assertRaisesRegex(DesiredStateError, "at least one hour"):
            validate_host_values(values)

    def test_shell_metacharacter_in_config_identity_is_rejected(self) -> None:
        with self.assertRaisesRegex(DesiredStateError, "must be shell-safe"):
            build_rendered_env(
                config(),
                "example-ci-01",
                host_values(),
                config_repository="/tmp/config$(id)",
                config_ref=CONFIG_COMMIT,
                docker_gid=998,
            )


if __name__ == "__main__":
    unittest.main()
