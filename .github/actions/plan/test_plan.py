#!/usr/bin/env python3
"""Regression tests for ci-fleet task-plan expansion."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from compare import compare
from plan import load_plan, validate_and_expand


ROOT = Path(__file__).resolve().parents[3]


def sample_plan() -> dict:
    return json.loads((ROOT / "examples/project/scripts/ci/plan.json").read_text(encoding="utf-8"))


class PlanTests(unittest.TestCase):
    def assert_rejected(self, plan: dict, expected: str) -> None:
        with self.assertRaisesRegex(ValueError, expected):
            validate_and_expand(plan, "full")

    def test_example_expands_to_independent_shards(self) -> None:
        matrix, total = validate_and_expand(sample_plan(), "full")
        self.assertEqual(len(matrix["include"]), 13)
        self.assertEqual(total, 45)

    def test_fast_is_a_smaller_group(self) -> None:
        matrix, total = validate_and_expand(sample_plan(), "fast")
        self.assertEqual(len(matrix["include"]), 6)
        self.assertEqual(total, 20)

    def test_five_minute_job_ceiling_is_mandatory(self) -> None:
        plan = sample_plan()
        plan["max_job_minutes"] = 6
        self.assert_rejected(plan, "must equal 5")

    def test_shard_estimate_cannot_consume_startup_reserve(self) -> None:
        plan = sample_plan()
        plan["tasks"][0]["estimated_minutes_per_shard"] = 5
        self.assert_rejected(plan, "at most 4")

    def test_duplicate_task_ids_are_rejected(self) -> None:
        plan = sample_plan()
        plan["tasks"][1]["id"] = plan["tasks"][0]["id"]
        self.assert_rejected(plan, "duplicates")

    def test_aggregate_names_cannot_be_individual_tasks(self) -> None:
        for name in ("fast", "full"):
            with self.subTest(name=name):
                plan = sample_plan()
                plan["tasks"][0]["id"] = name
                self.assert_rejected(plan, "reserved aggregate name")

    def test_fast_tasks_must_also_run_in_full(self) -> None:
        plan = sample_plan()
        plan["tasks"][0]["groups"] = ["fast"]
        self.assert_rejected(plan, "whenever it includes fast")

    def test_action_runs_planner_in_pinned_runtime_container(self) -> None:
        action = (ROOT / ".github/actions/plan/action.yml").read_text(encoding="utf-8")
        self.assertIn(
            "python:3.12.16-slim-bookworm@sha256:44cf1793efa7c7a476bb0f2cff81443f4a072c90c1cb127e2924933daa3e8c64",
            action,
        )
        self.assertIn("--network none", action)
        self.assertIn("--read-only", action)
        self.assertIn("--cap-drop all", action)
        self.assertNotIn('python3 "${GITHUB_ACTION_PATH}/plan.py"', action)

    def test_cli_can_emit_github_outputs_to_stdout(self) -> None:
        result = subprocess.run(
            [
                sys.executable,
                str(ROOT / ".github/actions/plan/plan.py"),
                "--plan",
                str(ROOT / "examples/project/scripts/ci/plan.json"),
                "--group",
                "fast",
                "--github-output",
                "-",
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.stdout.count("matrix="), 1)
        self.assertIn("job-count=6\n", result.stdout)
        self.assertIn("estimated-test-minutes=20\n", result.stdout)
        self.assertNotIn("\n{", result.stdout)

    def test_matrix_limit_is_enforced(self) -> None:
        plan = sample_plan()
        plan["tasks"] = [dict(plan["tasks"][0], shards=256)]
        for group in ("fast", "full"):
            with self.subTest(group=group):
                self.assertEqual(len(validate_and_expand(plan, group)[0]["include"]), 256)
                for shards in (257, 10**100):
                    with patch.dict(plan["tasks"][0], shards=shards):
                        self.assert_oversized_before_expansion(plan, group)

    def assert_oversized_before_expansion(self, plan, group):
        with patch("plan.range", create=True) as expand:
            with self.assertRaisesRegex(ValueError, "at most 256"):
                validate_and_expand(plan, group)
            expand.assert_not_called()

    def test_fast_cannot_hide_an_oversized_full_plan(self) -> None:
        plan = sample_plan()
        plan["tasks"][-1]["shards"] = 244
        self.assertEqual(len(validate_and_expand(plan, "full")[0]["include"]), 256)
        for shards in (245, 10**100):
            plan["tasks"][-1]["shards"] = shards
            with self.subTest(shards=shards):
                self.assert_oversized_before_expansion(plan, "fast")

    def test_untrusted_plan_types_fail_validation(self) -> None:
        plan = sample_plan()
        plan["schema_version"] = True
        self.assert_rejected(plan, "schema_version")
        for key, value in (("groups", [[]]), ("estimated_minutes_per_shard", float("nan"))):
            with self.subTest(key=key):
                plan = sample_plan()
                plan["tasks"][0][key] = value
                self.assert_rejected(plan, key)

    def test_plan_file_rejects_ambiguous_fields(self) -> None:
        source = json.dumps(sample_plan())
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "plan.json"
            for invalid in (json.dumps(sample_plan() | {"$schema": False}),
                            source.replace('"tasks":', '"tasks": [], "tasks":'),
                            source.replace('"shards":', '"shards": 99, "shards":')):
                path.write_text(invalid)
                with self.assertRaises(ValueError):
                    load_plan(path)


class ParallelEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.plan = sample_plan()
        self.plan["tasks"] = [dict(self.plan["tasks"][0], shards=2)]
        job = dict(run_id=10, run_attempt=1, head_sha="a" * 40, status="completed", conclusion="success",
                   started_at="2025-01-01T00:00:00Z", completed_at="2025-01-01T00:05:00Z")
        self.old = {"total_count": 1, "jobs": [dict(job, id=1, name="previous")]}
        self.new = {"total_count": 3, "jobs": [
            dict(job, id=i, run_id=11, name=name) for i, name in enumerate(("plan", "lint 1/2", "lint 2/2"), 2)
        ]}

    def test_wall_time_is_distinct_from_job_minutes(self):
        self.new["jobs"][0]["started_at"] = "2024-12-31T23:59:55Z"
        self.new["jobs"][0]["completed_at"] = "2025-01-01T00:00:00Z"
        result = compare(self.plan, self.old, self.new)["parallel"]
        self.assertEqual(result["wall_seconds"], 305)
        self.assertEqual(result["job_minutes"], 605 / 60)
        self.assertEqual(result["shard_seconds"], {"lint 1/2": 300, "lint 2/2": 300})

    def test_cli_rejects_overwritten_failure_in_either_export(self):
        with tempfile.TemporaryDirectory() as directory:
            paths = [Path(directory) / name for name in ("plan", "old", "parallel")]
            paths[0].write_text(json.dumps(self.plan))
            for bad in (1, 2):
                with self.subTest(export=bad):
                    for index, export in enumerate((self.old, self.new), 1):
                        body = json.dumps(export)
                        if index == bad:
                            body = body.replace('"conclusion":', '"conclusion": "failure", "conclusion":', 1)
                        paths[index].write_text(body)
                    result = subprocess.run([sys.executable, Path(__file__).with_name("compare.py"), *paths],
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stdout, "")
                    self.assertIn("duplicate field", result.stderr)

    def test_incomplete_duplicate_mixed_or_slow_attempts_fail(self):
        first, second, last = self.new["jobs"]
        for change in (dict(id=first["id"]), dict(run_id=12), dict(run_attempt=2), dict(head_sha="b" * 40),
                       dict(name=second["name"]), dict(conclusion="skipped"), dict(conclusion="failure"),
                       dict(status="in_progress"), dict(completed_at=None), dict(completed_at="2025-01-01T00:05:01Z"),
                       dict(started_at="2025-01-01T00:06:00Z")):
            with self.subTest(change=change), self.assertRaises((ValueError, TypeError)):
                compare(self.plan, self.old, dict(self.new, jobs=[first, second, last | change]))
        for change in (dict(head_sha="b" * 40), dict(run_id=11), dict(id=last["id"]), dict(conclusion="cancelled")):
            with self.subTest(change=change), self.assertRaises(ValueError):
                compare(self.plan, dict(self.old, jobs=[self.old["jobs"][0] | change]), self.new)
        for count in (2, 3):
            with self.assertRaises(ValueError):
                compare(self.plan, self.old, dict(total_count=count, jobs=[first, second]))

    def test_matching_null_revisions_do_not_prove_parallel_execution(self):
        for job in self.old["jobs"] + self.new["jobs"]:
            job["head_sha"] = "0" * 40
        with self.assertRaisesRegex(ValueError, "invalid revision"):
            compare(self.plan, self.old, self.new)


class ProjectExampleTests(unittest.TestCase):
    project = ROOT / "examples/project"

    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        docker = Path(directory.name) / "docker"
        docker.write_text("""#!/bin/bash
set -eu
[[ $1 == compose && $2 == -f && $3 == compose.ci.yaml ]] || exit 99
shift 3
echo "$COMPOSE_PROJECT_NAME $*"
if [[ $1 == "$FAIL_AT" ]]; then exit 42; fi
if [[ $1 == run && -n $SIGNAL ]]; then kill -s "$SIGNAL" "$PPID"; fi
""")
        docker.chmod(0o755)
        self.env = dict(PATH=f"{directory.name}:{os.defpath}", FAIL_AT="", SIGNAL="",
                        GITHUB_REPOSITORY="example/project", GITHUB_RUN_ID="123", GITHUB_RUN_ATTEMPT="1")

    def invoke(self, *args, expected=0, **env):
        result = subprocess.run(["./scripts/ci/run.sh", *args], cwd=self.project, env=self.env | env,
                                timeout=15, capture_output=True, text=True)
        self.assertEqual(result.returncode, expected, result.stderr)
        return [line.split(" ", 1) for line in result.stdout.splitlines()]

    def test_aggregates_run_every_planned_shard_once(self) -> None:
        for group in ("fast", "full"):
            matrix, _ = validate_and_expand(sample_plan(), group)
            calls = self.invoke(group)
            runs = [(name, command.split()[-3:]) for name, command in calls if command.startswith("run --rm ")]
            self.assertCountEqual([argv for _, argv in runs], [
                [f"./scripts/test-{row['task']}.sh", str(row["shard"]), str(row["shards"])]
                for row in matrix["include"]
            ])
            self.assertEqual(len({name for name, _ in runs}), len(runs))
            self.assertCountEqual([name for name, cmd in calls if cmd == "down --remove-orphans --volumes"],
                                  [name for name, _ in runs])

    def test_distinct_run_owners_never_share_cleanup(self) -> None:
        def name(**env):
            return self.invoke("lint", "--shard", "1/1", **env)[0][0]

        owner = name()
        self.assertRegex(owner, r"^[a-z0-9][a-z0-9_-]{0,62}$")
        self.assertEqual(owner, name())
        self.assertEqual(len({owner, name(GITHUB_REPOSITORY="other/project"),
                              name(GITHUB_RUN_ID="124"), name(GITHUB_RUN_ATTEMPT="2")}), 4)
        self.assertNotEqual(name(GITHUB_RUN_ID=""), name(GITHUB_RUN_ID=""))

    def test_direct_shards_match_aggregate_and_pass_coordinates(self) -> None:
        aggregate = self.invoke("full")
        for row in validate_and_expand(sample_plan(), "full")[0]["include"]:
            task, index, total = row["task"], row["shard"], row["shards"]
            with self.subTest(task=task, index=index):
                calls = self.invoke(task, "--shard", f"{index}/{total}")
                self.assertEqual(calls, [call for call in aggregate if call[0] == calls[0][0]])
                self.assertEqual(calls[-2][1], f"run --rm -e CI_FLEET_TASK={task} -e CI_FLEET_SHARD_INDEX={index} "
                                 f"-e CI_FLEET_SHARD_TOTAL={total} test ./scripts/test-{task}.sh {index} {total}")
                self.assertEqual(self.invoke(task, "--shard", f"1/{total+1}", expected=64), [])

    def test_invalid_coordinates_never_start_docker(self) -> None:
        for args in (("fast", "extra"), ("full", "--shard", "1/1"), ("lint", "--shard", "1/1", ""),
                     ("unit", "--shard", "0/4"), ("unit", "--shard", "5/4"),
                     ("unit", "--shard", "18446744073709551617/4")):
            with self.subTest(args=args):
                self.assertEqual(self.invoke(*args, expected=64), [])

    def test_failed_service_start_stops_the_aggregate_and_cleans_up(self) -> None:
        calls = self.invoke("full", FAIL_AT="up", expected=42)
        self.assertEqual([cmd.split()[0] for _, cmd in calls[-3:]], ["build", "up", "down"])
        self.assertEqual(len({owner for owner, _ in calls[-3:]}), 1)
        self.assertEqual(calls[-1][1], "down --remove-orphans --volumes")

    def test_cleanup_preserves_failure_and_cancellation(self) -> None:
        for stage, signal, status in (("", "", 0), ("build", "", 42), ("run", "", 42),
                                      ("down", "", 42), ("", "INT", 130), ("", "TERM", 143)):
            with self.subTest(stage=stage, signal=signal):
                calls = self.invoke("lint", "--shard", "1/1", expected=status, FAIL_AT=stage, SIGNAL=signal)
                self.assertEqual(len({name for name, _ in calls}), 1)
                self.assertEqual([cmd.split()[0] for _, cmd in calls],
                                 ["build", "down"] if stage == "build" else ["build", "run", "down"])
                self.assertEqual(calls[-1][1], "down --remove-orphans --volumes")

    def test_compose_uses_only_internal_service_networks(self) -> None:
        import yaml

        compose = yaml.safe_load((self.project / "compose.ci.yaml").read_text())
        self.assertTrue(compose["name"].startswith("${COMPOSE_PROJECT_NAME:?"))
        self.assertEqual(set(compose), {"name", "services", "networks", "x-run-labels"})
        self.assertEqual(compose["services"]["test"]["build"], {"context": ".", "dockerfile": "Dockerfile.test"})
        images = [s["image"] for s in compose["services"].values() if "image" in s]
        self.assertIn("image", compose["services"]["database"])
        dockerfile = (self.project / "Dockerfile.test").read_text()
        stages = re.findall(r"(?im)^[ \t]*FROM\s+(\S+)", dockerfile)
        self.assertTrue(stages)
        images.extend(stages)
        self.assertNotRegex(dockerfile, r"(?im)^[ \t]*(?:COPY|ADD)\s+\./?\s")
        for reference in images:
            self.assertRegex(reference, r"@sha256:[0-9a-f]{64}\Z")
        for name, service in compose["services"].items():
            with self.subTest(service=name):
                self.assertEqual(service["labels"], {
                    "io.randomdevelopment.ci-fleet.repository": "${GITHUB_REPOSITORY:-}",
                    "io.randomdevelopment.ci-fleet.run-id": "${GITHUB_RUN_ID:-}",
                    "io.randomdevelopment.ci-fleet.run-attempt": "${GITHUB_RUN_ATTEMPT:-}",
                })
                self.assertLessEqual(set(service), {"build", "image", "environment", "depends_on", "labels", "healthcheck",
                                                     "networks", "tmpfs"})
                self.assertTrue(service["networks"])
                for network in service["networks"]:
                    self.assertEqual(compose["networks"][network], {"internal": True})


if __name__ == "__main__":
    unittest.main()
