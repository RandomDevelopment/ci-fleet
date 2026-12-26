#!/usr/bin/env python3
"""Regression tests for ci-fleet's non-negotiable configuration policies."""

from __future__ import annotations

import copy
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from validate import MAX_DOCKER_ADDRESS_POOLS, Validation, load_json, scan_secret_material, scan_tree_path_list, validate_config, validate_rollout_evidence, validate_transition


ROOT = Path(__file__).resolve().parents[1]


def reference_config() -> dict:
    value = json.loads((ROOT / "fleet.json").read_text(encoding="utf-8"))
    for architectures in value.get("managed_images", {}).values():
        for images in architectures.values():
            images["controller"] = "sha256:" + "3" * 64
            images["runner"] = "sha256:" + "4" * 64
    return value


def contract_schema() -> dict:
    return json.loads((ROOT / "fleet.schema.json").read_text(encoding="utf-8"))


def schema_accepts_engine_ref(value: str) -> bool:
    pattern = contract_schema()["$defs"]["controller"]["properties"]["engine_ref"]["pattern"]
    return re.fullmatch(pattern, value) is not None


def schema_accepts_delivery_engine(value: str) -> bool:
    contract = contract_schema()["properties"]["organization"]["properties"]["delivery_engine"]
    return contract.get("const") == value


def errors_for(config: dict, *, strict: bool = False) -> list[str]:
    validation = Validation()
    scan_secret_material(config, validation)
    validate_config(config, validation, strict)
    return validation.errors


def first_project(config: dict) -> dict:
    return next(iter(config["projects"].values()))


def first_controller(config: dict) -> dict:
    return next(iter(config["controllers"].values()))


def docker_network_policy() -> dict:
    return {
        "networks_per_runner": 1,
        "reserve_subnets": 1,
        "default_address_pools": [
            {"base": "198.51.100.0/24", "size": 28},
        ],
    }


class PolicyTests(unittest.TestCase):
    def pending_rollout(self):
        previous = reference_config()
        previous["organization"].update(slug="sample-org", registry="ghcr.io/sample-org")
        project = first_project(previous)
        previous["runner_pools"][project["ci_pool"]]["allowed_repositories"] = ["sample-org/sample-app"]
        project.update(repository="sample-org/sample-app", image="ghcr.io/sample-org/sample-app")
        name = next(iter(previous["controllers"]))
        first_controller(previous)["docker_network_policy"]["default_address_pools"][0]["base"] = "10.64.0.0/24"
        incumbent = first_controller(previous)["engine_ref"]
        record = dict(engine_ref=incumbent, status_reporting_config=True, required_status_reporting=True,
                      docker_network_policy_config=True, docker_default_bridge_cidr_config=True)
        active = {name: record}
        pending = {name: {**record, "engine_ref": "a" * 40, "portable_managed_image_ids": True}}
        return previous, name, active, pending

    def rollout_cli(self, previous, current, active, current_active, pending=None, current_pending=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            command = [sys.executable, str(ROOT / "scripts/validate.py"), "--strict", "--skip-path-scan"]
            for option, value in (("previous-config", previous), ("config", current),
                                  ("previous-rollout-evidence", {"schema_version": 1, "status_reporting_engine_capabilities": active}),
                                  ("rollout-evidence", {"schema_version": 1, "status_reporting_engine_capabilities": current_active})):
                path = root / option
                path.write_text(json.dumps(value))
                command.extend(("--" + option, str(path)))
            for option, value in (("previous-next-engine-rollout-evidence", pending), ("next-engine-rollout-evidence", current_pending)):
                if value is not None:
                    path = root / option
                    path.write_text(json.dumps({"schema_version": 1, "status_reporting_engine_capabilities": value}))
                    command.extend(("--" + option, str(path)))
            return subprocess.run(command, capture_output=True, text=True)

    def test_pending_record_must_be_integrated_before_ordinary_selection(self):
        previous, name, active, pending = self.pending_rollout()
        current = copy.deepcopy(previous)
        current["controllers"][name]["engine_ref"] = "a" * 40
        current["managed_images"]["a" * 40] = copy.deepcopy(next(iter(current["managed_images"].values())))
        result = self.rollout_cli(previous, current, active, pending, pending)
        self.assertEqual(result.returncode, 0, result.stderr)
        for prior in (None, {name: {**pending[name], "engine_ref": "b" * 40}},
                      {name: {**pending[name], "required_status_reporting": False}}):
            result = self.rollout_cli(previous, current, active, pending, prior, pending)
            self.assertNotEqual(result.returncode, 0)

    def test_manager_bootstrap_retains_active_and_pending_through_image_introduction(self):
        previous, name, active, pending = self.pending_rollout()
        images = previous.pop("managed_images")
        staged = copy.deepcopy(previous)
        staged["controllers"][name]["engine_ref"] = "a" * 40
        result = self.rollout_cli(previous, staged, active, active, pending, pending)
        self.assertEqual(result.returncode, 0, result.stderr)
        for prior, next_record, evidence in ((None, pending, active), (pending, None, active),
                                             (pending, {name: {**pending[name], "required_status_reporting": False}}, active),
                                             (pending, None, pending)):
            result = self.rollout_cli(previous, staged, active, evidence, prior, next_record)
            self.assertNotEqual(result.returncode, 0)
        introduced = copy.deepcopy(staged)
        introduced["managed_images"] = {"a" * 40: next(iter(images.values()))}
        result = self.rollout_cli(staged, introduced, active, active, pending, pending)
        self.assertEqual(result.returncode, 0, result.stderr)
        promoted = self.rollout_cli(introduced, introduced, active, pending, pending)
        self.assertEqual(promoted.returncode, 0, promoted.stderr)
        changed = copy.deepcopy(introduced)
        changed["controllers"][name]["state"] = "drained"
        result = self.rollout_cli(introduced, changed, active, pending, pending)
        self.assertNotEqual(result.returncode, 0)
        result = self.rollout_cli(staged, introduced, active, pending, pending)
        self.assertNotEqual(result.returncode, 0)

    def test_pending_contract_preserves_no_change_image_free_rejection(self):
        previous, _, active, pending = self.pending_rollout()
        previous.pop("managed_images")
        result = self.rollout_cli(previous, previous, active, active, pending, pending)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("at least one engine_ref change", result.stderr)

    def test_cli_pending_contract_with_and_without_optional_features(self):
        for optional in (False, True):
            with self.subTest(optional=optional):
                previous, name, active, pending = self.pending_rollout()
                if optional:
                    previous["controllers"][name]["status_reporting"] = {
                        "enabled": True, "config_file": "/etc/ci-fleet/monitoring.env"}
                else:
                    previous["controllers"][name].pop("docker_network_policy")
                    previous["controllers"][name].pop("status_reporting", None)
                    for records in (active, pending):
                        for key in records[name]:
                            if key != "engine_ref":
                                records[name][key] = False
                ordinary = copy.deepcopy(previous)
                ordinary["controllers"][name]["engine_ref"] = "a" * 40
                ordinary["managed_images"]["a" * 40] = copy.deepcopy(next(iter(previous["managed_images"].values())))
                result = self.rollout_cli(previous, ordinary, active, pending, pending)
                self.assertEqual(result.returncode, 0, result.stderr)
                wrong = {name: {**pending[name], "engine_ref": "b" * 40}}
                changed = {name: {**pending[name], "required_status_reporting": not pending[name]["required_status_reporting"]}}
                for prior, selected, current_pending in ((None, pending, pending), (wrong, pending, None),
                                                          (pending, changed, None)):
                    self.assertNotEqual(self.rollout_cli(previous, ordinary, active, selected, prior, current_pending).returncode, 0)
                images = previous.pop("managed_images")
                staged = copy.deepcopy(previous)
                staged["controllers"][name]["engine_ref"] = "a" * 40
                introduced = copy.deepcopy(staged)
                introduced["managed_images"] = {"a" * 40: next(iter(images.values()))}
                for before, after in ((previous, staged), (staged, introduced)):
                    result = self.rollout_cli(before, after, active, active, pending, pending)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for prior, current in ((None, None), (None, pending), (wrong, wrong), (pending, changed)):
                        self.assertNotEqual(self.rollout_cli(before, after, active, active, prior, current).returncode, 0)
                    self.assertNotEqual(self.rollout_cli(before, after, active, pending, pending).returncode, 0)
                result = self.rollout_cli(introduced, introduced, active, pending, pending)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_cli_image_free_evidence_preparation_uses_each_immediate_predecessor(self):
        for missing_incumbent in (False, True):
            for portable in (False, True):
                with self.subTest(missing_incumbent=missing_incumbent, portable=portable):
                    fleet, name, active, pending = self.pending_rollout()
                    images = fleet.pop("managed_images")
                    fleet["controllers"][name].pop("docker_network_policy")
                    for records in (active, pending):
                        for key in records[name]:
                            if key != "engine_ref":
                                records[name][key] = False
                    pending[name]["portable_managed_image_ids"] = portable
                    before_active = {} if missing_incumbent else active
                    if missing_incumbent:
                        result = self.rollout_cli(fleet, fleet, {}, active)
                        self.assertEqual(result.returncode, 0, result.stderr)
                    result = self.rollout_cli(fleet, fleet, active, active, None, pending)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    staged = copy.deepcopy(fleet)
                    staged["controllers"][name]["engine_ref"] = pending[name]["engine_ref"]
                    result = self.rollout_cli(fleet, staged, active, active, pending, pending)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    introduced = copy.deepcopy(staged)
                    introduced["managed_images"] = {pending[name]["engine_ref"]: next(iter(images.values()))}
                    result = self.rollout_cli(staged, introduced, active, active, pending, pending)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    # Configuration-only proof of the final transition. Real activation is external.
                    result = self.rollout_cli(introduced, introduced, active, pending, pending)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    changed = copy.deepcopy(fleet)
                    changed["controllers"][name]["state"] = "drained"
                    wrong = {name: {**pending[name], "engine_ref": "b" * 40}}
                    cases = (
                        (fleet, fleet, active, active, None, None),  # true no-op
                        (fleet, changed, active, active, None, pending),
                        (fleet, staged, before_active, active, None, pending),
                        (fleet, staged, active, pending, pending, None),
                        (fleet, fleet, before_active, pending, None, pending),
                        (fleet, staged, active, active, wrong, pending),
                        (staged, staged, active, pending, pending, None),
                        (staged, introduced, active, pending, pending, None),
                        (introduced, staged, pending, pending, None, None),
                    )
                    for case in cases:
                        result = self.rollout_cli(*case)
                        self.assertNotEqual(result.returncode, 0, result.stdout)
                    empty = copy.deepcopy(fleet)
                    empty["controllers"] = {}
                    self.assertNotEqual(self.rollout_cli(empty, fleet, {}, active, None, pending).returncode, 0)

    def test_cli_unused_image_free_pending_evidence_can_be_canceled_or_retargeted(self):
        fleet, name, active, pending = self.pending_rollout()
        images = fleet.pop("managed_images")
        replacement = {name: {**pending[name], "engine_ref": "b" * 40}}
        for selected in (None, replacement):
            result = self.rollout_cli(fleet, fleet, active, active, pending, selected)
            self.assertEqual(result.returncode, 0, result.stderr)
        result = self.rollout_cli(fleet, fleet, active, active, None, replacement)
        self.assertEqual(result.returncode, 0, result.stderr)
        selected = copy.deepcopy(fleet)
        selected["controllers"][name]["engine_ref"] = replacement[name]["engine_ref"]
        result = self.rollout_cli(fleet, selected, active, active, replacement, replacement)
        self.assertEqual(result.returncode, 0, result.stderr)

        changed = copy.deepcopy(fleet)
        changed["controllers"][name]["state"] = "drained"
        staged = copy.deepcopy(fleet)
        staged["controllers"][name]["engine_ref"] = pending[name]["engine_ref"]
        introduced = copy.deepcopy(staged)
        introduced["managed_images"] = {pending[name]["engine_ref"]: next(iter(images.values()))}
        changed_active = {name: {**active[name], "required_status_reporting": False}}
        for before, after, old_active, new_active, target in (
            (fleet, changed, active, active, replacement),
            (fleet, fleet, active, changed_active, replacement),
            (fleet, fleet, {}, {}, replacement),
            (staged, staged, active, active, replacement),
            (staged, introduced, active, active, replacement),
            (fleet, staged, active, active, replacement),
            (fleet, fleet, active, active, {name: {**replacement[name], "engine_ref": active[name]["engine_ref"]}}),
            (fleet, fleet, active, active, {name: {**replacement[name], "portable_managed_image_ids": "true"}}),
            ({}, fleet, active, active, replacement),
        ):
            result = self.rollout_cli(before, after, old_active, new_active, pending, target)
            self.assertNotEqual(result.returncode, 0, result.stdout)
        unknown = copy.deepcopy(fleet)
        unknown["controllers"]["sample-ci-02"] = {**unknown["controllers"][name], "scale_set_name": "sample-ci-02"}
        first_pool = next(iter(unknown["runner_pools"].values()))
        first_pool["capacity_budget"] += unknown["controllers"][name]["max_runners"]
        result = self.rollout_cli(unknown, unknown, active, active, pending, replacement)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        all_active = {**active, "sample-ci-02": {**active[name]}}
        result = self.rollout_cli(unknown, unknown, all_active, all_active, pending, replacement)
        self.assertEqual(result.returncode, 0, result.stderr)
        fleet["controllers"][name].pop("docker_network_policy")
        inactive = {name: {key: value if key == "engine_ref" else False for key, value in active[name].items()}}
        result = self.rollout_cli(fleet, fleet, inactive, inactive, pending, replacement)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_empty_pending_sidecar_is_rejected(self):
        validation = Validation()
        validate_rollout_evidence({"schema_version": 1, "status_reporting_engine_capabilities": {}},
                                  validation, "next-engine-rollout-evidence.json")
        self.assertTrue(any("remove the sidecar" in error for error in validation.errors))

    def test_cli_image_free_bootstrap_requires_explicit_incumbent_records(self):
        for portable in (False, True):
            previous, name, _, pending = self.pending_rollout()
            previous["controllers"][name].pop("docker_network_policy")
            previous["controllers"][name].pop("status_reporting", None)
            for key in pending[name]:
                if key != "engine_ref":
                    pending[name][key] = False
            pending[name]["portable_managed_image_ids"] = portable
            images = previous.pop("managed_images")
            staged = copy.deepcopy(previous)
            staged["controllers"][name]["engine_ref"] = "a" * 40
            introduced = copy.deepcopy(staged)
            introduced["managed_images"] = {"a" * 40: next(iter(images.values()))}
            wrong = {name: {**pending[name], "engine_ref": "b" * 40}}
            changed = {name: {**pending[name], "status_reporting_config": True}}
            for before, after in ((previous, staged), (staged, introduced)):
                for prior, current in ((pending, pending), (None, None), (wrong, wrong), (pending, changed)):
                    with self.subTest(portable=portable, introducing=after is introduced, pending=prior):
                        result = self.rollout_cli(before, after, {}, {}, prior, current)
                        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertIn("requires explicit incumbent runtime capability evidence", result.stderr)

    def test_cli_all_false_incumbent_bootstrap_retains_pending_until_promotion(self):
        for portable in (False, True):
            previous, name, active, pending = self.pending_rollout()
            previous["controllers"][name].pop("docker_network_policy")
            previous["controllers"][name].pop("status_reporting", None)
            for records in (active, pending):
                for key in records[name]:
                    if key != "engine_ref":
                        records[name][key] = False
            pending[name]["portable_managed_image_ids"] = portable
            images = previous.pop("managed_images")
            staged = copy.deepcopy(previous)
            staged["controllers"][name]["engine_ref"] = "a" * 40
            introduced = copy.deepcopy(staged)
            introduced["managed_images"] = {"a" * 40: next(iter(images.values()))}
            wrong = {name: {**pending[name], "engine_ref": "b" * 40}}
            changed = {name: {**pending[name], "status_reporting_config": True}}
            for before, after in ((previous, staged), (staged, introduced)):
                with self.subTest(portable=portable, introducing=after is introduced):
                    result = self.rollout_cli(before, after, active, active, pending, pending)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for prior, current in ((None, None), (None, pending), (wrong, wrong),
                                           (pending, changed), (pending, None)):
                        self.assertNotEqual(self.rollout_cli(before, after, active, active, prior, current).returncode, 0)
                    self.assertNotEqual(self.rollout_cli(before, after, active, pending, pending).returncode, 0)
            result = self.rollout_cli(introduced, introduced, active, pending, pending)
            self.assertEqual(result.returncode, 0, result.stderr)
            for selected, prior, current in ((pending, None, None), (pending, wrong, None),
                                              (changed, pending, None), (pending, pending, pending)):
                self.assertNotEqual(self.rollout_cli(introduced, introduced, active, selected, prior, current).returncode, 0)

    def test_cli_first_install_integrates_runtime_evidence_before_network_policy(self):
        previous = reference_config()
        engine_ref = first_controller(previous)["engine_ref"]
        name = "new-ci-01"
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "fleet.json"
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts/init.py"),
                "--organization", "sample-org", "--project", "sample-app", "--controller", name,
                "--engine-ref", engine_ref, "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--default-bridge-cidr", "192.0.2.1/24", "--output", str(output),
            ], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            initial = json.loads(output.read_text())
        self.assertIn("remove generated docker_network_policy", result.stdout)
        self.assertIn("CHECK_OK", result.stdout)
        self.assertIn("evidence-only commit", result.stdout)
        initial["controllers"][name].pop("docker_network_policy")
        self.assertIn("managed_images", initial)
        self.assertNotIn("status_reporting", initial["controllers"][name])
        self.assertNotIn("docker_storage_retention", initial["controllers"][name])
        result = self.rollout_cli(previous, initial, {}, {})
        self.assertEqual(result.returncode, 0, result.stderr)
        # This synthetic record models evidence after separately verified runtime activation.
        active = {name: dict(engine_ref=engine_ref, status_reporting_config=False, required_status_reporting=False,
                             docker_network_policy_config=True, docker_default_bridge_cidr_config=True)}
        result = self.rollout_cli(previous, initial, {}, active)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must already be selected", result.stderr)
        result = self.rollout_cli(initial, initial, {}, active)
        self.assertEqual(result.returncode, 0, result.stderr)
        policy = copy.deepcopy(initial)
        policy["controllers"][name]["docker_network_policy"] = docker_network_policy()
        policy["controllers"][name]["docker_network_policy"]["default_address_pools"][0]["base"] = "10.64.0.0/24"
        policy["controllers"][name]["docker_network_policy"]["default_bridge_cidr"] = "10.65.0.1/24"
        result = self.rollout_cli(initial, policy, active, active)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.rollout_cli(initial, policy, {}, active)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("previous integrated state", result.stderr)
        result = self.rollout_cli(previous, policy, {}, active)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must be omitted from a new controller", result.stderr)

    def assert_rejected(self, config: dict, expected: str, *, strict: bool = False) -> None:
        errors = errors_for(config, strict=strict)
        self.assertTrue(any(expected in error for error in errors), errors)

    def assert_engine_ref_contract(self, value: str, accepted: bool) -> None:
        config = copy.deepcopy(reference_config())
        images = next(iter(config["managed_images"].values()))
        config["managed_images"] = {value: images}
        first_controller(config)["engine_ref"] = value
        self.assertEqual(schema_accepts_engine_ref(value), accepted)
        self.assertEqual(errors_for(config) == [], accepted)

    def assert_delivery_engine_contract(self, value: str, accepted: bool) -> None:
        config = copy.deepcopy(reference_config())
        config["organization"]["delivery_engine"] = value
        self.assertEqual(schema_accepts_delivery_engine(value), accepted)
        self.assertEqual(errors_for(config) == [], accepted)

    def test_reference_configuration_is_valid(self) -> None:
        self.assertEqual(errors_for(reference_config()), [])

    def test_explicit_null_image_policy_is_rejected(self) -> None:
        config = reference_config()
        config["managed_images"] = None
        self.assert_rejected(config, "null is not", strict=True)

    def test_staging_retains_live_feature_evidence(self) -> None:
        previous = reference_config()
        previous.pop("managed_images")
        controller = first_controller(previous)
        controller["status_reporting"] = {"enabled": True, "config_file": "/etc/ci-fleet/monitoring.env"}
        name = next(iter(previous["controllers"]))
        evidence = {name: {"engine_ref": controller["engine_ref"], "status_reporting_config": True,
                           "required_status_reporting": True, "docker_network_policy_config": True,
                           "docker_default_bridge_cidr_config": True}}
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "3" * 40
        pending = {name: {**evidence[name], "engine_ref": "3" * 40}}
        validation = Validation()
        validate_transition(previous, current, evidence, validation, evidence, pending)
        self.assertEqual(validation.errors, [])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            old = root / "previous.json"
            new = root / "current.json"
            proof = root / "evidence.json"
            old.write_text(json.dumps(previous))
            new.write_text(json.dumps(current))
            proof.write_text(json.dumps({"schema_version": 1, "status_reporting_engine_capabilities": evidence}))
            next_proof = root / "next.json"
            next_proof.write_text(json.dumps({"schema_version": 1, "status_reporting_engine_capabilities": pending}))
            result = subprocess.run([sys.executable, str(ROOT / "scripts/validate.py"), "--config", str(new),
                                     "--previous-config", str(old), "--rollout-evidence", str(proof),
                                     "--previous-rollout-evidence", str(proof), "--next-engine-rollout-evidence", str(next_proof),
                                     "--previous-next-engine-rollout-evidence", str(next_proof), "--skip-path-scan"], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            # Reverting the staged manager keeps the same runtime and evidence.
            old.write_text(json.dumps(current))
            new.write_text(json.dumps(previous))
            result = subprocess.run([sys.executable, str(ROOT / "scripts/validate.py"), "--config", str(new),
                                     "--previous-config", str(old), "--rollout-evidence", str(proof),
                                     "--previous-rollout-evidence", str(proof), "--next-engine-rollout-evidence", str(next_proof),
                                     "--previous-next-engine-rollout-evidence", str(next_proof), "--skip-path-scan"], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_managed_images_may_be_omitted_for_staged_engine_upgrade(self) -> None:
        config = copy.deepcopy(reference_config())
        config.pop("managed_images")
        self.assertEqual(errors_for(config), [])
        self.assertNotIn("managed_images", contract_schema()["required"])

    def test_manager_only_staging_transition_is_engine_ref_only(self) -> None:
        previous = copy.deepcopy(reference_config())
        previous.pop("managed_images")
        for controller in previous["controllers"].values():
            controller.pop("docker_network_policy", None)
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "3" * 40
        pending = {next(iter(current["controllers"])): {"engine_ref": "3" * 40,
                   "status_reporting_config": False, "required_status_reporting": False}}
        active = {name: {"engine_ref": record["engine_ref"], "status_reporting_config": False,
                         "required_status_reporting": False} for name, record in previous["controllers"].items()}
        validation = Validation()
        validate_transition(previous, current, active, validation, previous_next_engine_refs=pending)
        self.assertEqual(validation.errors, [])

        current["organization"]["slug"] = "other-org"
        validation = Validation()
        validate_transition(previous, current, active, validation, previous_next_engine_refs=pending)
        self.assertTrue(any("may change only" in error for error in validation.errors), validation.errors)

        enforced = copy.deepcopy(reference_config())
        validation = Validation()
        validate_transition(enforced, previous, {}, validation)
        self.assertTrue(any("cannot be removed" in error for error in validation.errors), validation.errors)

    def test_image_policy_introduction_retains_activated_engine(self) -> None:
        current = reference_config()
        for controller in current["controllers"].values():
            controller.pop("docker_network_policy", None)
        previous = copy.deepcopy(current)
        previous.pop("managed_images")
        active = {name: {"engine_ref": record["engine_ref"], "status_reporting_config": False,
                         "required_status_reporting": False} for name, record in previous["controllers"].items()}
        validation = Validation()
        validate_transition(previous, current, active, validation)
        self.assertEqual(validation.errors, [])
        first_controller(current)["engine_ref"] = "3" * 40
        validation = Validation()
        validate_transition(previous, current, active, validation)
        self.assertTrue(any("same compatible engine_ref" in error for error in validation.errors), validation.errors)
        current = reference_config()
        current["controllers"]["another-controller"] = copy.deepcopy(first_controller(current))
        validation = Validation()
        validate_transition(previous, current, active, validation)
        self.assertTrue(any("cannot add or remove" in error for error in validation.errors), validation.errors)

    def test_staging_rollback_can_change_one_controller(self) -> None:
        previous = reference_config()
        previous.pop("managed_images")
        for controller in previous["controllers"].values():
            controller.pop("docker_network_policy", None)
        second = copy.deepcopy(first_controller(previous))
        second["scale_set_name"] = "other-ci-01"
        previous["controllers"]["other-ci-01"] = second
        previous["runner_pools"][second["pool"]]["capacity_budget"] = 2
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "3" * 40
        self.assertEqual(errors_for(current), [])
        active = {name: {"engine_ref": record["engine_ref"], "status_reporting_config": False,
                         "required_status_reporting": False} for name, record in previous["controllers"].items()}
        pending = {next(iter(current["controllers"])): {"engine_ref": "3" * 40,
                   "status_reporting_config": False, "required_status_reporting": False}}
        validation = Validation()
        validate_transition(previous, current, active, validation, active, pending)
        self.assertEqual(validation.errors, [])
        validation = Validation()
        validate_transition(current, previous, active, validation, active, pending)
        self.assertEqual(validation.errors, [])
        validation = Validation()
        validate_transition(current, current, active, validation, active, pending)
        self.assertTrue(any("at least one engine_ref" in error for error in validation.errors))

    def test_strict_validation_rejects_fixture_image_ids(self) -> None:
        config = json.loads((ROOT / "fleet.json").read_text())
        self.assert_rejected(config, "replace the fixture image digest", strict=True)

    def test_strict_image_omission_requires_staging_transition(self) -> None:
        current = reference_config()
        project = first_project(current)
        current["organization"].update(slug="sample-org", registry="ghcr.io/sample-org")
        current["runner_pools"][project["ci_pool"]]["allowed_repositories"] = ["sample-org/sample-app"]
        project.update(repository="sample-org/sample-app", image="ghcr.io/sample-org/sample-app")
        current.pop("managed_images")
        for controller in current["controllers"].values():
            controller.pop("docker_network_policy", None)
        previous = copy.deepcopy(current)
        for controller in current["controllers"].values():
            controller["engine_ref"] = "3" * 40
        self.assert_rejected(current, "initial strict configuration requires reviewed image IDs", strict=True)
        with tempfile.TemporaryDirectory() as directory:
            candidate, baseline = (Path(directory) / name for name in ("current.json", "previous.json"))
            candidate.write_text(json.dumps(current))
            baseline.write_text(json.dumps(previous))
            pending = {name: {"engine_ref": record["engine_ref"], "status_reporting_config": False,
                              "required_status_reporting": False} for name, record in current["controllers"].items()}
            sidecar = Path(directory) / "pending.json"
            sidecar.write_text(json.dumps({"schema_version": 1, "status_reporting_engine_capabilities": pending}))
            command = [sys.executable, str(ROOT / "scripts/validate.py"), "--strict", "--skip-path-scan", "--config", str(candidate)]
            result = subprocess.run(command, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("initial strict configuration requires reviewed image IDs", result.stderr)
            active = {name: {"engine_ref": record["engine_ref"], "status_reporting_config": False,
                             "required_status_reporting": False} for name, record in previous["controllers"].items()}
            evidence = Path(directory) / "active.json"
            evidence.write_text(json.dumps({"schema_version": 1, "status_reporting_engine_capabilities": active}))
            command += ["--rollout-evidence", str(evidence), "--previous-rollout-evidence", str(evidence)]
            result = subprocess.run(command + ["--previous-config", str(baseline), "--next-engine-rollout-evidence", str(sidecar), "--previous-next-engine-rollout-evidence", str(sidecar)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            for invalid_previous in ({}, None, current):
                baseline.write_text(json.dumps(invalid_previous))
                result = subprocess.run(command + ["--previous-config", str(baseline), "--next-engine-rollout-evidence", str(sidecar), "--previous-next-engine-rollout-evidence", str(sidecar)], capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0, (invalid_previous, result.stdout, result.stderr))
            candidate.write_text("null")
            result = subprocess.run(command, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
    def test_storage_retention_schema_requires_explicit_exclusive_admission(self) -> None:
        controller = contract_schema()["$defs"]["controller"]
        self.assertNotIn("docker_storage_retention", controller["required"])
        self.assertEqual(controller["properties"]["docker_storage_retention"], {
            "type": "object", "additionalProperties": False,
            "required": ["exclusive_fleet_daemon"],
            "properties": {"exclusive_fleet_daemon": {"const": True}},
        })

    def test_reference_configurations_keep_storage_retention_opt_in(self) -> None:
        for path in (ROOT / "fleet.json", ROOT / "examples/multi-host/fleet.json"):
            with self.subTest(path=path):
                config = json.loads(path.read_text())
                self.assertEqual(errors_for(config), [])
                for controller in config["controllers"].values():
                    self.assertNotIn("docker_storage_retention", controller)
                    controller["docker_storage_retention"] = {"exclusive_fleet_daemon": True}
                self.assertEqual(errors_for(config), [])

    def test_storage_retention_rejects_invalid_admissions(self) -> None:
        for policy in (None, False, [], {}, {"exclusive_fleet_daemon": False},
                       {"exclusive_fleet_daemon": 1}, {"exclusive_fleet_daemon": "true"},
                       {"exclusive_fleet_daemon": True, "extra": True}):
            with self.subTest(policy=policy):
                config = reference_config()
                first_controller(config)["docker_storage_retention"] = policy
                self.assert_rejected(config, "docker_storage_retention")

    def test_initializer_keeps_storage_retention_disabled_for_staged_adoption(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "fleet.json"
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts/init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--engine-ref", "1" * 40, "--output", str(output),
            ], check=True, text=True, capture_output=True)
            config = json.loads(output.read_text())
        self.assertEqual(errors_for(config), [])
        self.assertNotIn("docker_storage_retention", first_controller(config))
        self.assertIn("Storage retention remains disabled", result.stdout)

    def test_schema_defines_docker_network_policy_contract(self) -> None:
        controller_schema = contract_schema()["$defs"]["controller"]
        self.assertNotIn("docker_network_policy", controller_schema["required"])
        controller = controller_schema["properties"]["docker_network_policy"]
        self.assertEqual(set(controller), {"type", "additionalProperties", "required", "properties"})
        self.assertEqual(controller["required"], ["default_address_pools", "networks_per_runner", "reserve_subnets"])
        self.assertEqual(controller["properties"]["networks_per_runner"], {"type": "integer", "minimum": 1})
        self.assertEqual(controller["properties"]["default_bridge_cidr"], {"type": "string"})
        pools = controller["properties"]["default_address_pools"]
        self.assertEqual(pools["maxItems"], MAX_DOCKER_ADDRESS_POOLS)
        pool = pools["items"]
        self.assertEqual(set(pool["properties"]), {"base", "size"})
        self.assertEqual(pool["properties"]["size"]["maximum"], 29)

    def test_docker_network_policy_is_optional_and_capacity_checked_when_present(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config).pop("docker_network_policy")
        self.assertEqual(errors_for(config), [])
        first_controller(config)["docker_network_policy"] = docker_network_policy()
        self.assertEqual(errors_for(config), [])

        first_controller(config)["docker_network_policy"] = {
            "networks_per_runner": 1,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/29", "size": 29}],
        }
        self.assert_rejected(config, "capacity")

    def test_default_bridge_cidr_validation(self) -> None:
        config = copy.deepcopy(reference_config())
        policy = first_controller(config)["docker_network_policy"]
        policy["default_bridge_cidr"] = "192.0.2.1/28"
        self.assertEqual(errors_for(config), [])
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
                self.assert_rejected(config, message)
        policy["default_bridge_cidr"] = "192.0.2.1/29"
        controller = first_controller(config)
        controller["max_runners"] = 5
        config["runner_pools"][controller["pool"]]["capacity_budget"] = 5
        self.assert_rejected(config, "max_runners + reserve_subnets")

    def test_present_null_docker_network_policy_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["docker_network_policy"] = None
        self.assert_rejected(config, "must be an object")

    def test_docker_network_policy_reserves_controller_compose_subnet(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["docker_network_policy"] = {
            "networks_per_runner": 1,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/28", "size": 29}],
        }
        self.assert_rejected(config, "controller Compose network")

    def test_docker_network_policy_accepts_29_and_rejects_smaller_allocations(self) -> None:
        config = copy.deepcopy(reference_config())
        pool = first_controller(config)["docker_network_policy"]["default_address_pools"][0]
        pool["size"] = 29
        self.assertEqual(errors_for(config), [])
        for size in (30, 31, 32):
            with self.subTest(size=size):
                pool["size"] = size
                self.assert_rejected(config, "between 0 and 29")

    def test_docker_network_policy_accounts_for_every_runner_network(self) -> None:
        config = copy.deepcopy(reference_config())
        controller = first_controller(config)
        controller["max_runners"] = 2
        config["runner_pools"][controller["pool"]]["capacity_budget"] = 2
        controller["docker_network_policy"] = {
            "networks_per_runner": 2,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/27", "size": 29}],
        }
        self.assert_rejected(config, "max_runners * networks_per_runner")
        controller["docker_network_policy"]["default_address_pools"].append(
            {"base": "203.0.113.0/28", "size": 29}
        )
        self.assertEqual(errors_for(config), [])

    def test_docker_network_policy_rejects_more_than_64_pools_before_overlap_checks(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["docker_network_policy"]["default_address_pools"] = [
            {"base": "198.51.100.0/24", "size": 29}
        ] * 65

        self.assert_rejected(config, "must not exceed 64")

    def test_disabled_docker_network_policy_keeps_reserve_and_controller_capacity(self) -> None:
        config = copy.deepcopy(reference_config())
        controller = first_controller(config)
        controller["state"] = "disabled"
        controller["docker_network_policy"] = {
            "networks_per_runner": 100,
            "reserve_subnets": 1,
            "default_address_pools": [{"base": "198.51.100.0/28", "size": 29}],
        }
        self.assertEqual(errors_for(config), [])

    def test_docker_network_policy_rejects_overlapping_or_malformed_pools(self) -> None:
        config = copy.deepcopy(reference_config())
        policy = docker_network_policy()
        policy["default_address_pools"] = [
            {"base": "198.51.100.0/24", "size": 28},
            {"base": "198.51.100.128/25", "size": 28},
        ]
        first_controller(config)["docker_network_policy"] = policy
        self.assert_rejected(config, "overlap")
        policy["default_address_pools"] = [{"base": "not-a-subnet", "size": 28}]
        self.assert_rejected(config, "address pool")

    def test_status_reporting_null_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["status_reporting"] = None
        self.assert_rejected(config, "must be an object")

    def test_initializer_omits_status_reporting_for_staged_adoption(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "fleet.json"
            subprocess.run([
                sys.executable, str(ROOT / "scripts" / "init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--engine-ref", "1" * 40,
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--output", str(output),
            ], check=True, stdout=subprocess.DEVNULL)
            controller = first_controller(json.loads(output.read_text()))
        self.assertNotIn("status_reporting", controller)

    def test_managed_image_ids_reject_identical_controller_and_runner(self) -> None:
        config = reference_config()
        for architecture in ("amd64", "arm64"):
            images = next(iter(config["managed_images"].values()))
            images[architecture] = {"controller": "sha256:" + "3" * 64, "runner": "sha256:" + "3" * 64}
            self.assert_rejected(config, "image IDs must differ", strict=True)

    def test_managed_image_ids_require_an_architecture_key(self) -> None:
        config = copy.deepcopy(reference_config())
        engine_ref = first_controller(config)["engine_ref"]
        config["managed_images"][engine_ref] = {
            "controller": "sha256:" + "1" * 64,
            "runner": "sha256:" + "2" * 64,
        }
        self.assert_rejected(config, "architecture")
    def test_initializer_includes_default_bridge_cidr_when_requested(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "fleet.json"
            subprocess.run([
                sys.executable, str(ROOT / "scripts" / "init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--engine-ref", "1" * 40,
                "--default-bridge-cidr", "192.0.2.1/24",
                "--output", str(output),
            ], check=True, stdout=subprocess.DEVNULL)
            policy = first_controller(json.loads(output.read_text()))["docker_network_policy"]
        self.assertEqual(policy["default_bridge_cidr"], "192.0.2.1/24")

    def test_initializer_sizes_policy_for_sixteen_runners(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "fleet.json"
            subprocess.run([
                sys.executable, str(ROOT / "scripts" / "init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--engine-ref", "1" * 40, "--max-runners", "16",
                "--capacity-budget", "16", "--output", str(output),
            ], check=True, stdout=subprocess.DEVNULL)
            config = json.loads(output.read_text())
        self.assertEqual(errors_for(config), [])
        policy = first_controller(config)["docker_network_policy"]
        self.assertGreaterEqual(1 << (policy["default_address_pools"][0]["size"] - 24), 18)

    def test_initializer_sizes_policy_for_networks_per_runner(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "fleet.json"
            subprocess.run([
                sys.executable, str(ROOT / "scripts" / "init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--engine-ref", "1" * 40, "--max-runners", "2",
                "--capacity-budget", "2", "--networks-per-runner", "2",
                "--output", str(output),
            ], check=True, stdout=subprocess.DEVNULL)
            config = json.loads(output.read_text())
        policy = first_controller(config)["docker_network_policy"]
        self.assertEqual(policy["networks_per_runner"], 2)
        self.assertGreaterEqual(1 << (policy["default_address_pools"][0]["size"] - 24), 6)

    def test_initializer_accepts_largest_practical_network_allocation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "fleet.json"
            subprocess.run([
                sys.executable, str(ROOT / "scripts" / "init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--engine-ref", "1" * 40, "--max-runners", "30",
                "--capacity-budget", "30", "--output", str(output),
            ], check=True, stdout=subprocess.DEVNULL)
            config = json.loads(output.read_text())
        self.assertEqual(first_controller(config)["docker_network_policy"]["default_address_pools"][0]["size"], 29)

    def test_initializer_rejects_impractically_small_network_allocations(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts" / "init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--engine-ref", "1" * 40, "--max-runners", "31",
                "--capacity-budget", "31", "--output", str(Path(directory) / "fleet.json"),
            ], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("generated Docker networks stay at /29 or larger with reserved capacity", result.stderr)

    def test_initializer_rejects_more_than_documentation_pool_can_hold(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts" / "init.py"),
                "--organization", "sample-org", "--project", "sample-app",
                "--architecture", "amd64",
                "--controller-image-digest", "sha256:" + "3" * 64,
                "--runner-image-digest", "sha256:" + "4" * 64,
                "--engine-ref", "1" * 40, "--max-runners", "256",
                "--capacity-budget", "256", "--output", str(Path(directory) / "fleet.json"),
            ], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must not exceed 30", result.stderr)

    def test_status_reporting_requires_a_separate_engine_rollout(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "2" * 40
        first_controller(current)["status_reporting"] = {
            "enabled": False,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        validation = Validation()
        validate_transition(previous, current, {}, validation)
        self.assertTrue(any("later commit" in error for error in validation.errors), validation.errors)

        staged = copy.deepcopy(current)
        first_controller(staged).pop("status_reporting")
        validation = Validation()
        validate_transition(staged, current, {}, validation)
        self.assertTrue(any("rollout evidence" in error for error in validation.errors), validation.errors)
        validation = Validation()
        controller_name = next(iter(staged["controllers"]))
        validate_transition(staged, current, {
            controller_name: {
                "engine_ref": first_controller(staged)["engine_ref"],
                "status_reporting_config": True,
                "required_status_reporting": False,
                "docker_network_policy_config": True,
            },
        }, validation)
        self.assertEqual(validation.errors, [])
        validation = Validation()
        validate_transition(staged, current, {
            controller_name: {
                "engine_ref": first_controller(staged)["engine_ref"],
                "status_reporting_config": True,
                "required_status_reporting": False,
                "docker_network_policy_config": True,
            },
        }, validation, {})
        self.assertTrue(any("capability evidence" in error for error in validation.errors), validation.errors)

    def test_docker_network_policy_requires_a_separate_engine_rollout(self) -> None:
        previous = reference_config()
        first_controller(previous).pop("docker_network_policy")
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "2" * 40
        first_controller(current)["docker_network_policy"] = docker_network_policy()
        validation = Validation()
        validate_transition(previous, current, {}, validation)
        self.assertTrue(any("docker_network_policy" in error and "later commit" in error for error in validation.errors), validation.errors)

    def test_docker_network_policy_requires_previous_applied_engine_evidence(self) -> None:
        previous = reference_config()
        first_controller(previous).pop("docker_network_policy")
        current = copy.deepcopy(previous)
        first_controller(current)["docker_network_policy"] = docker_network_policy()
        controller = next(iter(current["controllers"]))
        evidence = {
            controller: {
                "engine_ref": first_controller(current)["engine_ref"],
                "status_reporting_config": False,
                "required_status_reporting": False,
                "docker_network_policy_config": True,
            }
        }

        validation = Validation()
        validate_transition(previous, current, evidence, validation, {})
        self.assertTrue(any("previous integrated" in error for error in validation.errors), validation.errors)

        validation = Validation()
        validate_transition(previous, current, evidence, validation, evidence)
        self.assertEqual(validation.errors, [])

    def test_default_bridge_cidr_requires_previous_engine_evidence(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        first_controller(current)["docker_network_policy"]["default_bridge_cidr"] = "192.0.2.1/28"
        controller = next(iter(current["controllers"]))
        evidence = {
            controller: {
                "engine_ref": first_controller(current)["engine_ref"],
                "status_reporting_config": False,
                "required_status_reporting": False,
                "docker_network_policy_config": True,
                "docker_default_bridge_cidr_config": True,
            }
        }
        validation = Validation()
        validate_transition(previous, current, evidence, validation, {})
        self.assertTrue(any("default bridge CIDR" in error for error in validation.errors), validation.errors)
        validation = Validation()
        validate_transition(previous, current, evidence, validation, evidence)
        self.assertEqual(validation.errors, [])

    def test_default_bridge_cidr_removal_requires_same_engine(self) -> None:
        previous = reference_config()
        first_controller(previous)["docker_network_policy"]["default_bridge_cidr"] = "192.0.2.1/28"
        current = copy.deepcopy(previous)
        first_controller(current)["docker_network_policy"].pop("default_bridge_cidr")
        first_controller(current)["engine_ref"] = "2" * 40
        controller = next(iter(current["controllers"]))
        evidence = {
            controller: {
                "engine_ref": "2" * 40,
                "status_reporting_config": False,
                "required_status_reporting": False,
                "docker_network_policy_config": True,
            }
        }

        validation = Validation()
        validate_transition(previous, current, evidence, validation)
        self.assertTrue(any("must be removed before changing engine_ref" in error for error in validation.errors), validation.errors)

        first_controller(current)["engine_ref"] = first_controller(previous)["engine_ref"]
        evidence[controller]["engine_ref"] = first_controller(current)["engine_ref"]
        validation = Validation()
        validate_transition(previous, current, evidence, validation)
        self.assertEqual(validation.errors, [])

    def test_rollout_evidence_accepts_network_policy_capability(self) -> None:
        evidence = {
            "engine_ref": "1" * 40,
            "status_reporting_config": False,
            "required_status_reporting": False,
            "docker_network_policy_config": True,
        }
        validation = Validation()
        refs = validate_rollout_evidence({
            "schema_version": 1,
            "status_reporting_engine_capabilities": {"example-ci-01": evidence},
        }, validation)
        self.assertEqual(refs, {"example-ci-01": evidence})
        self.assertEqual(validation.errors, [])

    def test_retained_reporting_requires_target_engine_capabilities(self) -> None:
        previous = reference_config()
        first_controller(previous)["status_reporting"] = {
            "enabled": False,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "2" * 40
        controller = next(iter(current["controllers"]))
        compatible = {
            controller: {
                "engine_ref": "2" * 40,
                "status_reporting_config": True,
                "required_status_reporting": False,
                "docker_network_policy_config": True,
            }
        }
        validation = Validation()
        validate_transition(previous, current, compatible, validation, previous_next_engine_refs=compatible)
        self.assertEqual(validation.errors, [])

        for evidence in (
            {},
            {controller: {**compatible[controller], "engine_ref": "3" * 40}},
            {controller: {**compatible[controller], "status_reporting_config": False}},
        ):
            validation = Validation()
            validate_transition(previous, current, evidence, validation, previous_next_engine_refs=evidence)
            self.assertTrue(any("configuration capability evidence" in error for error in validation.errors), validation.errors)

        first_controller(previous)["status_reporting"]["enabled"] = True
        first_controller(current)["status_reporting"]["enabled"] = True
        validation = Validation()
        validate_transition(previous, current, compatible, validation, previous_next_engine_refs=compatible)
        self.assertTrue(any("required status-reporting" in error for error in validation.errors), validation.errors)
        compatible[controller]["required_status_reporting"] = True
        validation = Validation()
        validate_transition(previous, current, compatible, validation, previous_next_engine_refs=compatible)
        self.assertEqual(validation.errors, [])

    def test_retained_network_policy_requires_target_engine_capability(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "2" * 40
        controller = next(iter(current["controllers"]))
        compatible = {
            controller: {
                "engine_ref": "2" * 40,
                "status_reporting_config": False,
                "required_status_reporting": False,
                "docker_network_policy_config": True,
            }
        }

        validation = Validation()
        validate_transition(previous, current, compatible, validation, previous_next_engine_refs=compatible)
        self.assertEqual(validation.errors, [])

        for evidence in (
            {},
            {controller: {**compatible[controller], "engine_ref": "3" * 40}},
            {controller: {**compatible[controller], "docker_network_policy_config": False}},
        ):
            with self.subTest(evidence=evidence):
                validation = Validation()
                validate_transition(previous, current, evidence, validation, previous_next_engine_refs=evidence)
                self.assertTrue(any("Docker network policy configuration capability" in error for error in validation.errors), validation.errors)

    def test_network_policy_removal_needs_no_capability_evidence(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        first_controller(current).pop("docker_network_policy")
        first_controller(current)["engine_ref"] = "2" * 40
        validation = Validation()
        pending = {next(iter(current["controllers"])): {"engine_ref": "2" * 40,
                   "status_reporting_config": False, "required_status_reporting": False}}
        validate_transition(previous, current, pending, validation, previous_next_engine_refs=pending)
        self.assertEqual(validation.errors, [])

    def test_cli_retained_network_policy_uses_current_rollout_evidence(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        controller = next(iter(current["controllers"]))
        engine_ref = first_controller(current)["engine_ref"]
        previous_evidence = {
            "schema_version": 1,
            "status_reporting_engine_capabilities": {
                controller: {
                    "engine_ref": engine_ref,
                    "status_reporting_config": False,
                    "required_status_reporting": False,
                    "docker_network_policy_config": True,
                },
            },
        }
        current_evidence = copy.deepcopy(previous_evidence)
        current_evidence["status_reporting_engine_capabilities"][controller]["docker_network_policy_config"] = False
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, value in (
                ("previous.json", previous),
                ("current.json", current),
                ("previous-evidence.json", previous_evidence),
                ("evidence.json", current_evidence),
            ):
                (root / name).write_text(json.dumps(value), encoding="utf-8")
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts" / "validate.py"),
                "--config", str(root / "current.json"),
                "--previous-config", str(root / "previous.json"),
                "--rollout-evidence", str(root / "evidence.json"),
                "--previous-rollout-evidence", str(root / "previous-evidence.json"),
                "--skip-path-scan",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Docker network policy configuration capability", result.stderr)

    def test_reporting_removal_before_engine_change_needs_no_evidence(self) -> None:
        previous = reference_config()
        first_controller(previous).pop("docker_network_policy")
        first_controller(previous)["status_reporting"] = {
            "enabled": True,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        removed = copy.deepcopy(previous)
        first_controller(removed).pop("status_reporting")
        validation = Validation()
        validate_transition(previous, removed, {}, validation)
        self.assertEqual(validation.errors, [])

        changed = copy.deepcopy(removed)
        first_controller(changed)["engine_ref"] = "2" * 40
        validation = Validation()
        pending = {next(iter(changed["controllers"])): {"engine_ref": "2" * 40,
                   "status_reporting_config": False, "required_status_reporting": False}}
        validate_transition(removed, changed, pending, validation, previous_next_engine_refs=pending)
        self.assertEqual(validation.errors, [])

    def test_rollout_evidence_requires_explicit_capability_booleans(self) -> None:
        base = {"engine_ref": "1" * 40, "status_reporting_config": True, "required_status_reporting": False}
        for evidence in (
            {key: value for key, value in base.items() if key != "status_reporting_config"},
            {**base, "status_reporting_config": None},
            {**base, "required_status_reporting": None},
        ):
            validation = Validation()
            self.assertEqual(validate_rollout_evidence({
                "schema_version": 1,
                "status_reporting_engine_capabilities": {"example-ci-01": evidence},
            }, validation), {})
            self.assertTrue(validation.errors)

    def test_new_controller_cannot_introduce_status_reporting(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        controller = copy.deepcopy(first_controller(current))
        controller["scale_set_name"] = "example-ci-02-scale"
        controller["status_reporting"] = {
            "enabled": False,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        current["controllers"]["example-ci-02"] = controller
        validation = Validation()
        validate_transition(previous, current, {}, validation)
        self.assertTrue(any("new controller" in error for error in validation.errors), validation.errors)

    def test_rollout_evidence_is_scoped_to_its_controller(self) -> None:
        previous = reference_config()
        second = copy.deepcopy(first_controller(previous))
        second["scale_set_name"] = "example-ci-02-scale"
        previous["controllers"]["example-ci-02"] = second
        current = copy.deepcopy(previous)
        current["controllers"]["example-ci-02"]["status_reporting"] = {
            "enabled": False,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        validation = Validation()
        validate_transition(previous, current, {
            "example-ci-01": {
                "engine_ref": second["engine_ref"],
                "status_reporting_config": True,
                "required_status_reporting": False,
            },
        }, validation)
        self.assertTrue(any("for this controller" in error for error in validation.errors), validation.errors)

    def test_rollout_evidence_requires_controller_mapping(self) -> None:
        validation = Validation()
        evidence = {
            "engine_ref": "1" * 40,
            "status_reporting_config": True,
            "required_status_reporting": False,
        }
        refs = validate_rollout_evidence({
            "schema_version": 1,
            "status_reporting_engine_capabilities": {"example-ci-01": evidence},
        }, validation)
        self.assertEqual(refs, {"example-ci-01": evidence})
        self.assertEqual(validation.errors, [])

    def test_rollout_evidence_requires_previous_engine_selection(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        first_controller(current)["engine_ref"] = "2" * 40
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "previous.json").write_text(json.dumps(previous), encoding="utf-8")
            (root / "current.json").write_text(json.dumps(current), encoding="utf-8")
            (root / "previous-evidence.json").write_text(json.dumps({
                "schema_version": 1,
                "status_reporting_engine_capabilities": {},
            }), encoding="utf-8")
            (root / "evidence.json").write_text(json.dumps({
                "schema_version": 1,
                "status_reporting_engine_capabilities": {
                    next(iter(current["controllers"])): {
                        "engine_ref": "2" * 40,
                        "status_reporting_config": True,
                        "required_status_reporting": False,
                    },
                },
            }), encoding="utf-8")
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts" / "validate.py"),
                "--config", str(root / "current.json"),
                "--previous-config", str(root / "previous.json"),
                "--rollout-evidence", str(root / "evidence.json"),
                "--previous-rollout-evidence", str(root / "previous-evidence.json"),
                "--skip-path-scan",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must already be selected", result.stderr)

    def test_rollout_evidence_must_match_current_controller_ref(self) -> None:
        previous = reference_config()
        current = copy.deepcopy(previous)
        controller_name = next(iter(current["controllers"]))
        proven_ref = first_controller(previous)["engine_ref"]
        first_controller(current)["engine_ref"] = "2" * 40
        evidence = {
            "schema_version": 1,
            "status_reporting_engine_capabilities": {
                controller_name: {
                    "engine_ref": proven_ref,
                    "status_reporting_config": True,
                    "required_status_reporting": False,
                },
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, value in (
                ("previous.json", previous),
                ("current.json", current),
                ("previous-evidence.json", evidence),
                ("evidence.json", evidence),
            ):
                (root / name).write_text(json.dumps(value), encoding="utf-8")
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts" / "validate.py"),
                "--config", str(root / "current.json"),
                "--previous-config", str(root / "previous.json"),
                "--rollout-evidence", str(root / "evidence.json"),
                "--previous-rollout-evidence", str(root / "previous-evidence.json"),
                "--skip-path-scan",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must match the current controller engine_ref", result.stderr)

    def test_enabling_required_reporting_needs_required_capability_evidence(self) -> None:
        previous = reference_config()
        controller_name = next(iter(previous["controllers"]))
        first_controller(previous)["status_reporting"] = {
            "enabled": False,
            "config_file": "/etc/ci-fleet/monitoring.env",
        }
        current = copy.deepcopy(previous)
        first_controller(current)["status_reporting"]["enabled"] = True
        evidence = {
            "schema_version": 1,
            "status_reporting_engine_capabilities": {
                controller_name: {
                    "engine_ref": first_controller(previous)["engine_ref"],
                    "status_reporting_config": True,
                    "required_status_reporting": False,
                    "docker_network_policy_config": True,
                },
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, value in (
                ("previous.json", previous),
                ("current.json", current),
                ("previous-evidence.json", evidence),
                ("evidence.json", evidence),
            ):
                (root / name).write_text(json.dumps(value), encoding="utf-8")
            result = subprocess.run([
                sys.executable, str(ROOT / "scripts" / "validate.py"),
                "--config", str(root / "current.json"),
                "--previous-config", str(root / "previous.json"),
                "--rollout-evidence", str(root / "evidence.json"),
                "--previous-rollout-evidence", str(root / "previous-evidence.json"),
                "--skip-path-scan",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires required status-reporting rollout evidence", result.stderr)
        validation = Validation()
        validate_transition(previous, current, {
            controller_name: {
                "engine_ref": first_controller(previous)["engine_ref"],
                "status_reporting_config": True,
                "required_status_reporting": True,
                "docker_network_policy_config": True,
            },
        }, validation)
        self.assertEqual(validation.errors, [])

    def test_alternate_config_does_not_use_fleet_rollout_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            template = Path(directory) / "template"
            shutil.copytree(ROOT, template)
            (template / "engine-rollout-evidence.json").write_text(json.dumps({
                "schema_version": 1,
                "status_reporting_engine_capabilities": {
                    "private-ci-01": {
                        "engine_ref": "1" * 40,
                        "status_reporting_config": True,
                        "required_status_reporting": False,
                    },
                },
            }), encoding="utf-8")
            result = subprocess.run([
                sys.executable, str(template / "scripts" / "validate.py"),
                "--config", str(template / "examples" / "multi-host" / "fleet.json"),
                "--skip-path-scan",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_default_fleet_config_cannot_be_a_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            template = Path(directory) / "template"
            shutil.copytree(ROOT, template)
            fleet = template / "fleet.json"
            fleet.rename(template / "fleet-target.json")
            fleet.symlink_to("fleet-target.json")
            result = subprocess.run([
                sys.executable, str(template / "scripts" / "validate.py"),
                "--skip-path-scan",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlinked JSON files are forbidden", result.stderr)

    def test_rollout_evidence_cannot_be_a_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            template = Path(directory) / "template"
            shutil.copytree(ROOT, template)
            evidence = template / "engine-rollout-evidence.json"
            evidence.rename(template / "evidence-target.json")
            evidence.symlink_to("evidence-target.json")
            result = subprocess.run([
                sys.executable, str(template / "scripts" / "validate.py"),
                "--skip-path-scan",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlinked JSON files are forbidden", result.stderr)

    def test_multi_host_multi_location_configuration_is_valid(self) -> None:
        config = json.loads((ROOT / "examples" / "multi-host" / "fleet.json").read_text(encoding="utf-8"))
        self.assertEqual(errors_for(config), [])

    def test_schema_version_two_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        config["schema_version"] = 2
        self.assert_rejected(config, "must equal 3")

    def test_public_repository_access_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        config["runner_pools"]["trusted-ci"]["public_repositories"] = True
        self.assert_rejected(config, "trusted private repositories")

    def test_duplicate_runner_group_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        duplicate = copy.deepcopy(config["runner_pools"]["trusted-ci"])
        duplicate["routing_labels"] = ["other-ci"]
        config["runner_pools"]["other-ci"] = duplicate
        self.assert_rejected(config, "runner_group: must be unique")

    def test_capacity_overcommit_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        overcommit = config["runner_pools"]["trusted-ci"]["capacity_budget"] + 1
        first_controller(config)["max_runners"] = overcommit
        self.assert_rejected(config, f"must cover {overcommit} runners")

    def test_drained_capacity_remains_reserved(self) -> None:
        config = copy.deepcopy(reference_config())
        overcommit = config["runner_pools"]["trusted-ci"]["capacity_budget"] + 1
        first_controller(config)["state"] = "drained"
        first_controller(config)["max_runners"] = overcommit
        self.assert_rejected(config, f"must cover {overcommit} runners")

    def test_disabled_capacity_is_not_reserved(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["state"] = "disabled"
        first_controller(config)["max_runners"] = 100
        self.assertEqual(errors_for(config), [])

    def test_duplicate_scale_set_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        duplicate = copy.deepcopy(first_controller(config))
        duplicate["location"] = "example-site-b"
        config["controllers"]["example-ci-02"] = duplicate
        config["runner_pools"]["trusted-ci"]["capacity_budget"] = 2
        self.assert_rejected(config, "scale_set_name: must be unique")

    def test_scale_set_must_include_controller_id(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["scale_set_name"] = "other-scale"
        self.assert_rejected(config, "must include the controller ID")

    def test_routing_label_must_not_equal_scale_set(self) -> None:
        config = copy.deepcopy(reference_config())
        config["runner_pools"]["trusted-ci"]["routing_labels"] = [first_controller(config)["scale_set_name"]]
        self.assert_rejected(config, "must not equal a controller scale-set name")

    def test_controller_pool_must_exist(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["pool"] = "missing"
        self.assert_rejected(config, "must reference a declared runner pool")

    def test_controller_pool_must_be_a_string(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["pool"] = ["trusted-ci"]
        self.assert_rejected(config, "must reference a declared runner pool")

    def test_delivery_engine_repository_is_fixed_in_schema_and_semantics(self) -> None:
        self.assert_delivery_engine_contract("RandomDevelopment/ci-fleet", True)

    def test_delivery_engine_rejects_another_repository(self) -> None:
        self.assert_delivery_engine_contract("attacker/engine", False)

    def test_delivery_engine_rejects_url_form(self) -> None:
        self.assert_delivery_engine_contract("https://github.com/RandomDevelopment/ci-fleet", False)

    def test_delivery_engine_rejects_credential_form(self) -> None:
        self.assert_delivery_engine_contract("user:password@RandomDevelopment/ci-fleet", False)

    def test_controller_address_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["ip_address"] = "192.0.2.10"
        self.assert_rejected(config, "host-local infrastructure details are forbidden")

    def test_full_lowercase_engine_ref_passes_schema_and_semantics(self) -> None:
        self.assert_engine_ref_contract("1" * 40, True)

    def test_uppercase_engine_ref_fails_schema_and_semantics(self) -> None:
        self.assert_engine_ref_contract("A" * 40, False)

    def test_short_engine_ref_fails_schema_and_semantics(self) -> None:
        self.assert_engine_ref_contract("1" * 39, False)

    def test_malformed_engine_ref_fails_schema_and_semantics(self) -> None:
        self.assert_engine_ref_contract("g" * 40, False)

    def test_zero_engine_ref_fails_schema_and_semantics(self) -> None:
        self.assert_engine_ref_contract("0" * 40, False)

    def test_active_controller_minimum_must_be_zero(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["min_runners"] = 1
        self.assert_rejected(config, "managed prewarmed runners are not supported")

    def test_drained_controller_minimum_must_be_zero(self) -> None:
        config = copy.deepcopy(reference_config())
        first_controller(config)["state"] = "drained"
        first_controller(config)["min_runners"] = 1
        self.assert_rejected(config, "managed prewarmed runners are not supported")

    def test_application_capacity_control_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        first_project(config)["ci_contract"]["max_parallel"] = 1
        self.assert_rejected(config, "unknown keys: max_parallel")

    def test_pool_must_submit_all_independent_jobs(self) -> None:
        config = copy.deepcopy(reference_config())
        config["runner_pools"]["trusted-ci"]["job_submission_policy"] = "max-parallel"
        self.assert_rejected(config, "leave capacity control to infrastructure")

    def test_automatic_production_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        config["environments"]["production"]["automatic"] = True
        self.assert_rejected(config, "production deployment must not be automatic")

    def test_unapproved_production_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        config["environments"]["production"]["requires_approval"] = False
        self.assert_rejected(config, "production deployment must require approval")

    def test_repository_must_be_in_pool_allowlist(self) -> None:
        config = copy.deepcopy(reference_config())
        config["runner_pools"]["trusted-ci"]["allowed_repositories"] = ["example-org/other-app"]
        self.assert_rejected(config, "explicitly allowed by its CI pool")

    def test_embedded_credential_url_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        config["organization"]["database_url"] = "post" + "gres://user:***@db.example.invalid/app"
        self.assert_rejected(config, "probable secret material")

    def test_secret_value_key_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        config["environments"]["development"]["token"] = "not-a-real-token"
        self.assert_rejected(config, "secret values are forbidden")

    def test_secret_bearing_tree_paths_are_rejected(self) -> None:
        validation = Validation()
        with tempfile.TemporaryDirectory() as directory:
            path_list = Path(directory) / "paths"
            path_list.write_bytes(
                b"host.env\0ci-fleet.env\0nested/host.env\0nested/ci-fleet.env\0"
                b"nested/app.KEYSTORE\0app.keystore.txt\0app.keystore\n\0"
            )
            scan_tree_path_list(path_list, validation)
        self.assertEqual(len(validation.errors), 5, validation.errors)
        self.assertIn("nested/app.KEYSTORE", "\n".join(validation.errors))
        self.assertTrue(all("secret-bearing files are forbidden" in error for error in validation.errors), validation.errors)

    def test_template_ci_scans_committed_file_contents(self) -> None:
        scanner = ROOT / "scripts" / "scan_committed_secrets.py"
        self.assertTrue(scanner.is_file())
        workflow = (ROOT / ".github" / "workflows" / "validate.yml").read_text(encoding="utf-8")
        self.assertIn("--kind configuration", workflow)
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory)
            subprocess.run(["git", "init", "-q", str(repository)], check=True)
            for relative in ("scripts/scan_committed_secrets.py", "scripts/validate.sh"):
                path = repository / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("ghp_" + "x" * 20 + "\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            result = subprocess.run(
                [sys.executable, str(scanner), "--repository", str(repository)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("scripts/scan_committed_secrets.py:1", result.stderr)
        self.assertIn("scripts/validate.sh:1", result.stderr)

    def test_scanner_batches_blob_reads_without_losing_paths(self) -> None:
        scanner = ROOT / "scripts" / "scan_committed_secrets.py"
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory)
            subprocess.run(["git", "init", "-q", str(repository)], check=True)
            names = ["first", "second", "tab\tand\nnewline"]
            for name in names:
                (repository / name).write_bytes(b"binary\x00\n" + b"ghp_" + b"x" * 20)
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            for name in names:
                (repository / name).unlink()
            trace = repository / "trace"
            result = subprocess.run([sys.executable, str(scanner), "--repository", str(repository)],
                                    capture_output=True, text=True, env={**os.environ, "GIT_TRACE": str(trace)})
            self.assertEqual(result.returncode, 1, result.stderr)
            for name in names:
                self.assertIn(f"{name}:2", result.stderr)
            self.assertEqual(trace.read_text().count("git cat-file"), 1)
            subprocess.run(["git", "-C", str(repository), "update-index", "--add", "--cacheinfo",
                            "100644", "f" * 40, "missing"], check=True)
            result = subprocess.run([sys.executable, str(scanner), "--repository", str(repository)],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("missing or invalid Git blob", result.stderr)

    def test_committed_secret_scanner_reads_symlink_blobs(self) -> None:
        scanner = ROOT / "scripts" / "scan_committed_secrets.py"
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory)
            subprocess.run(["git", "init", "-q", str(repository)], check=True)
            target = "ghp_" + "x" * 20
            (repository / target).write_text("clean\n", encoding="utf-8")
            (repository / "secret-link").symlink_to(target)
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            result = subprocess.run(
                [sys.executable, str(scanner), "--repository", str(repository)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("secret-link:1", result.stderr)

    def test_committed_secret_scanner_reads_every_commit_in_range(self) -> None:
        scanner = ROOT / "scripts" / "scan_committed_secrets.py"
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory)
            subprocess.run(["git", "init", "-q", str(repository)], check=True)
            subprocess.run(["git", "-C", str(repository), "config", "user.name", "Policy Test"], check=True)
            subprocess.run(["git", "-C", str(repository), "config", "user.email", "policy@example.invalid"], check=True)
            (repository / "README.md").write_text("clean\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repository), "commit", "-qm", "base"], check=True)
            base = subprocess.check_output(["git", "-C", str(repository), "rev-parse", "HEAD"], text=True).strip()
            leak = repository / "temporary-leak.txt"
            leak.write_text("ghp_" + "x" * 20 + "\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repository), "commit", "-qm", "add leak"], check=True)
            leaked = subprocess.check_output(["git", "-C", str(repository), "rev-parse", "HEAD"], text=True).strip()
            leak.unlink()
            subprocess.run(["git", "-C", str(repository), "add", "-u"], check=True)
            subprocess.run(["git", "-C", str(repository), "commit", "-qm", "remove leak"], check=True)
            head = subprocess.check_output(["git", "-C", str(repository), "rev-parse", "HEAD"], text=True).strip()
            for revision in (f"{base}..{head}", head, f"{head}..{leaked}"):
                with self.subTest(revision=revision):
                    result = subprocess.run(
                        [sys.executable, str(scanner), "--repository", str(repository), "--commit-range", revision],
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        text=True,
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("temporary-leak.txt:1", result.stderr)

    def test_committed_secret_scanner_rejects_historical_forbidden_paths(self) -> None:
        scanner = ROOT / "scripts" / "scan_committed_secrets.py"
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory)
            subprocess.run(["git", "init", "-q", str(repository)], check=True)
            subprocess.run(["git", "-C", str(repository), "config", "user.name", "Policy Test"], check=True)
            subprocess.run(["git", "-C", str(repository), "config", "user.email", "policy@example.invalid"], check=True)
            (repository / "README.md").write_text("clean\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repository), "commit", "-qm", "base"], check=True)
            base = subprocess.check_output(["git", "-C", str(repository), "rev-parse", "HEAD"], text=True).strip()
            keystore = repository / "app.keystore"
            keystore.write_bytes(b"fixture")
            forbidden = repository / ".env"
            forbidden.write_text("MODE=test\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repository), "commit", "-qm", "add forbidden path"], check=True)
            forbidden.unlink()
            keystore.unlink()
            subprocess.run(["git", "-C", str(repository), "add", "-u"], check=True)
            subprocess.run(["git", "-C", str(repository), "commit", "-qm", "remove forbidden path"], check=True)
            head = subprocess.check_output(["git", "-C", str(repository), "rev-parse", "HEAD"], text=True).strip()
            result = subprocess.run(
                [sys.executable, str(scanner), "--repository", str(repository), "--commit-range", f"{base}..{head}"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env: forbidden secret-bearing path", result.stderr)
        self.assertIn("app.keystore: forbidden secret-bearing path", result.stderr)

    def test_committed_secret_scanner_reads_nested_repository_prefix(self) -> None:
        scanner = ROOT / "scripts" / "scan_committed_secrets.py"
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory)
            nested = repository / "config"
            nested.mkdir()
            subprocess.run(["git", "init", "-q", str(repository)], check=True)
            (nested / "fleet.json").write_text("ghp_" + "x" * 20 + "\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            result = subprocess.run(
                [sys.executable, str(scanner), "--repository", str(nested)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fleet.json:1", result.stderr)

    def test_committed_secret_scanner_reads_unstaged_tracked_edits(self) -> None:
        scanner = ROOT / "scripts" / "scan_committed_secrets.py"
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory)
            subprocess.run(["git", "init", "-q", str(repository)], check=True)
            tracked = repository / "fleet.json"
            tracked.write_text("clean\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repository), "add", "."], check=True)
            tracked.write_text("ghp_" + "x" * 20 + "\n", encoding="utf-8")
            result = subprocess.run(
                [sys.executable, str(scanner), "--repository", str(repository)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fleet.json:1", result.stderr)

    def test_workflow_uses_trusted_scanner_for_complete_history(self) -> None:
        workflow = (ROOT / ".github" / "workflows" / "validate.yml").read_text(encoding="utf-8")
        for required in (
            "vars.CI_FLEET_HOSTED_VALIDATION == 'true'",
            "vars.CI_FLEET_VALIDATOR_REVISION",
            "--kind configuration", '--source "$SOURCE" --base "$BASE"',
            '--policy-repository "$PWD/.ci-fleet-validator" --policy "$VALIDATOR"',
            "contents: read", "persist-credentials: false",
        ):
            self.assertIn(required, workflow)
        self.assertNotIn("self-hosted", workflow)


    def test_duplicate_json_controller_id_is_rejected(self) -> None:
        validation = Validation()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "duplicate.json"
            path.write_text('{"controllers":{"ci-01":{},"ci-01":{}}}', encoding="utf-8")
            self.assertIsNone(load_json(path, validation))
        self.assertTrue(any("duplicate object key: ci-01" in error for error in validation.errors), validation.errors)

    def test_strict_mode_rejects_unchanged_example(self) -> None:
        config = copy.deepcopy(reference_config())
        project = first_project(config)
        config["organization"]["slug"] = "example-org"
        config["runner_pools"][project["ci_pool"]]["allowed_repositories"] = ["example-org/example-app"]
        project["repository"] = "example-org/example-app"
        self.assert_rejected(config, "replace the example organization", strict=True)

    def test_strict_mode_requires_replacing_documentation_address_pools(self) -> None:
        config = copy.deepcopy(reference_config())
        project = first_project(config)
        config["organization"].update(slug="sample-org", registry="ghcr.io/sample-org")
        config["runner_pools"][project["ci_pool"]]["allowed_repositories"] = ["sample-org/sample-app"]
        project.update(repository="sample-org/sample-app", image="ghcr.io/sample-org/sample-app")
        for base in ("192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24"):
            with self.subTest(base=base):
                first_controller(config)["docker_network_policy"]["default_address_pools"][0]["base"] = base
                self.assert_rejected(config, "reviewed operational Docker pool CIDR", strict=True)
        first_controller(config)["docker_network_policy"]["default_address_pools"][0]["base"] = "10.64.0.0/24"
        self.assertEqual(errors_for(config, strict=True), [])

    def test_private_address_pool_exception_is_narrow_and_documented(self) -> None:
        repository_root = ROOT.parents[1]
        for path in (
            repository_root / "AGENTS.md",
            repository_root / "README.md",
            repository_root / "docs" / "DESIRED-STATE.md",
            ROOT / "AGENTS.md",
            ROOT / "README.md",
        ):
            with self.subTest(path=path):
                text = path.read_text(encoding="utf-8")
                self.assertIn("default_address_pools[].base", text)
                self.assertIn("host addresses", text.lower())

        config = copy.deepcopy(reference_config())
        config["host_address"] = "10.0.0.1"
        self.assert_rejected(config, "host-local infrastructure details are forbidden", strict=True)

    def test_nonstandard_ci_entrypoint_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        first_project(config)["ci_contract"]["aggregate_entrypoints"]["fast"] = "npm test"
        self.assert_rejected(config, "standard aggregate fast entrypoint")

    def test_job_ceiling_above_five_minutes_is_rejected(self) -> None:
        config = copy.deepcopy(reference_config())
        first_project(config)["ci_contract"]["max_job_minutes"] = 10
        self.assert_rejected(config, "five-minute hard job ceiling")

    def test_shard_target_must_reserve_startup_time(self) -> None:
        config = copy.deepcopy(reference_config())
        first_project(config)["ci_contract"]["shard_target_minutes"] = 5
        self.assert_rejected(config, "reserve startup time")

    def test_standard_task_plan_path_is_required(self) -> None:
        config = copy.deepcopy(reference_config())
        first_project(config)["ci_contract"]["task_plan"] = "ci/custom.json"
        self.assert_rejected(config, "standard task-plan path")


if __name__ == "__main__":
    unittest.main()
