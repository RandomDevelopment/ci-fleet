#!/usr/bin/env python3
"""Exercise ordinary CI job policy without evaluating any workflow code."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from check_project_workflow import check_workflow

ROOT = Path(__file__).resolve().parents[1]
EXAMPLE = ROOT / "examples/workflows/parallel-ci.yml.example"
CHECK = ROOT / "scripts/check_project_workflow.py"
READ_ONLY = "permissions: {contents: read}\n"
LOCAL = "./.github/workflows/ci.yml"
REMOTE = "example-org/example-app/.github/workflows/ci.yaml@"


class ProjectWorkflowTests(unittest.TestCase):
    def test_example_and_literal_job_names(self):
        check_workflow(EXAMPLE.read_bytes())
        check_workflow(EXAMPLE.with_name("experimental-smoke.yml.example").read_bytes())
        check_workflow(READ_ONLY + "on: push\njobs:\n  on: {timeout-minutes: 1}\n  yes: {timeout-minutes: 5}")
        with self.assertRaisesRegex(ValueError, "timeout-minutes"):
            check_workflow(READ_ONLY + "jobs:\n  on: {timeout-minutes: 6}\n  yes: {timeout-minutes: 5}")

    def test_permissions_cover_every_job(self):
        for job in ("timeout-minutes: 5", "uses: " + LOCAL):
            source = "jobs:\n  first: {permissions: {}, timeout-minutes: 1}\n  next:\n    " + job
            with self.subTest(job=job), self.assertRaisesRegex(ValueError, "next.*permissions"):
                check_workflow(source)
            for value in ("{}", "read-all", "{contents: read, packages: none}"):
                with self.subTest(job=job, permissions=value):
                    check_workflow("permissions: " + value + "\n" + source)
                    check_workflow(source + "\n    permissions: " + value)

    def test_reject_unsafe_permissions_even_when_overridden(self):
        for value in ("write-all", "{contents: read, id-token: write}", "null", "[]",
                      "${{ inputs.permissions }}", "{contents: [read]}", "{contents: true}",
                      "{contents: write, Contents: read}", "{<<: {contents: write}}"):
            with self.subTest(value=value, level="workflow"), self.assertRaisesRegex(ValueError, "permissions"):
                check_workflow(f"Permissions: {value}\njobs:\n  test:\n    permissions: {{}}\n    uses: {LOCAL}")
            with self.subTest(value=value, level="job"), self.assertRaisesRegex(ValueError, "permissions"):
                check_workflow(READ_ONLY + f"jobs:\n  test:\n    uses: {LOCAL}\n    Permissions: {value}")

    def test_only_named_secret_maps_on_calls(self):
        source = READ_ONLY + f"jobs:\n  test:\n    uses: {LOCAL}\n    Secrets: "
        check_workflow(source + "\n      API_KEY: ${{ secrets.PROJECT_KEY }}")
        for value in ("inherit", "'INHERIT'", "${{ inputs.secrets }}", "[]", "null",
                      "{<<: {KEY: value}}", "{KEY: a, key: b}", "{KEY: [a]}", "{KEY: {other: a}}",
                      "{KEY: null}", "{'${{ inputs.key }}': value}"):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "test.secrets"):
                check_workflow(source + value)
        with self.assertRaisesRegex(ValueError, "test.secrets"):
            check_workflow(READ_ONLY + "jobs: {test: {timeout-minutes: 5, secrets: {KEY: a}}}")

    def test_permission_and_secret_aliases_cannot_hide_grants(self):
        source = "permissions: &policy {contents: read}\njobs:\n  test:\n    permissions: *policy\n    uses: " + LOCAL
        check_workflow(source)
        for value in ("permissions: *grant", "secrets: *bulk"):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "test"):
                check_workflow("env: {P: &grant write-all, S: &bulk inherit}\n" + READ_ONLY
                               + f"jobs:\n  test:\n    uses: {LOCAL}\n    {value}")

    def test_matrix_shards_get_the_full_budget(self):
        source = READ_ONLY + "jobs:\n  test:\n    "
        for value in ("{task: [lint, unit]}", "{include: [{os: linux}, {task: lint}]}",
                      "${{ fromJSON(needs.plan.outputs.matrix) }}", "{include: '${{ inputs.rows }}'}"):
            matrix = "\n    strategy:\n      Matrix: " + value
            check_workflow(source + "timeout-minutes: 5" + matrix)
            check_workflow(source + "uses: " + LOCAL + matrix)
            with self.subTest(matrix=value), self.assertRaisesRegex(ValueError, "timeout-minutes"):
                check_workflow(source + "timeout-minutes: 4" + matrix)
        for value in ("{version: [1, 2]}", "{include: [{os: linux}]}"):
            check_workflow(source + "timeout-minutes: 2\n    strategy:\n      matrix: " + value)

    def test_timeout_must_be_literal(self):
        for value in ("0", "6", "true", "on", "1.0", "'5'", "null", "[]", "${{ inputs.timeout }}"):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "timeout-minutes"):
                check_workflow(READ_ONLY + "jobs:\n  build:\n    timeout-minutes: " + value)
        with self.assertRaisesRegex(ValueError, "timeout-minutes"):
            check_workflow(READ_ONLY + "jobs: {build: {runs-on: ubuntu-latest}}")

    def test_reusable_workflows(self):
        for ref in (LOCAL, REMOTE + "1" * 40):
            check_workflow(READ_ONLY + "jobs:\n  test:\n    uses: " + ref)
        for ref in ("./", "./ci.yml", LOCAL + "@main", "./.github/workflows/../ci.yml",
                    "./.github/workflows/${{ inputs.task }}.yaml", REMOTE + "0" * 40,
                    REMOTE + "A" * 40, REMOTE + "abcd", REMOTE + "main",
                    "owner/repo@" + "f" * 40, REMOTE + "${{ github.sha }}", "[]"):
            with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "uses"):
                check_workflow(READ_ONLY + "jobs:\n  test:\n    uses: " + ref)
        for key in ("runs-on: ubuntu-latest", "steps: []", "timeout-minutes: 6"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                check_workflow(READ_ONLY + f"jobs:\n  test:\n    uses: {LOCAL}\n    {key}")

    def test_reject_ambiguous_and_expression_keys(self):
        valid = "{build: {timeout-minutes: 5}}"
        for source in (
            "", "jobs: {}", "jobs: []", "jobs: {build: true}", "jobs: {1: {timeout-minutes: 1}}",
            "jobs: " + valid + "\n---\njobs: " + valid, "jobs: [",
            "jobs: {}\njobs: " + valid, "Jobs: {}\njobs: " + valid,
            "jobs: {x: {}, x: {timeout-minutes: 1}}", "jobs: {X: {}, x: {timeout-minutes: 1}}",
            "jobs: {\u212a: {timeout-minutes: 5}}",
            "jobs: {x: {timeout-minute\u017f: 5}}",
            "jobs:\n  x:\n    u\u017fes: " + LOCAL,
            "jobs: {x: {timeout-minutes: 5, strategy: {'max-parallel ': 2}}}",
            "jobs: {x: {timeout-minutes: 6, timeout-minutes: 5}}",
            "jobs: {x: {Timeout-Minutes: 6, timeout-minutes: 5}}",
            "jobs: {x: {timeout-minutes: 5, strategy: {matrix: [], Matrix: []}}}",
            "jobs: {x: {timeout-minutes: 5, strategy: {<<: {max-parallel: 3}}}}",
            "${{ 'jobs' }}: {}\njobs: " + valid, "jobs:\n  ${{ 'build' }}: {timeout-minutes: 5}",
            "jobs:\n  x:\n    timeout-minutes: 5\n    ${{ 'strategy' }}: {}",
            "jobs:\n  x:\n    timeout-minutes: 5\n    strategy:\n      ${{ 'max-parallel' }}: 2",
            "jobs:\n  x:\n    timeout-minutes: 5\n    strategy: ${{ fromJSON(inputs.strategy) }}",
        ):
            with self.subTest(source=source), self.assertRaises(ValueError):
                check_workflow(READ_ONLY + source)

    def test_pool_owns_concurrency_for_calls_and_jobs(self):
        for job in ("timeout-minutes: 5", "uses: " + LOCAL):
            for field in ("max-parallel", "Max-Parallel"):
                with self.subTest(job=job, field=field), self.assertRaisesRegex(ValueError, "max-parallel"):
                    check_workflow(READ_ONLY + f"jobs:\n  task:\n    {job}\n    Strategy:\n      {field}: 1")

    def test_cli_checks_every_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "another.yml"
            cmd = [sys.executable, "-I", str(CHECK), str(EXAMPLE), str(path)]
            path.write_text(READ_ONLY + "jobs: {test: {timeout-minutes: 3}}")
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            path.write_text(READ_ONLY + "jobs: {test: {timeout-minutes: 30}}")
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 1)
            self.assertIn(path.name, result.stderr)
            self.assertIn("timeout-minutes", result.stderr)
            path.write_text(READ_ONLY + f"jobs:\n  test:\n    uses: {LOCAL}\n    secrets: private-value")
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 1)
            self.assertIn("test.secrets", result.stderr)
            self.assertNotIn("private-value", result.stderr)


if __name__ == "__main__":
    unittest.main()
