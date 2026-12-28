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
LOCAL = "./.github/workflows/ci.yml"
REMOTE = "example-org/example-app/.github/workflows/ci.yaml@"


class ProjectWorkflowTests(unittest.TestCase):
    def test_example_and_literal_job_names(self):
        check_workflow(EXAMPLE.read_bytes())
        check_workflow("on: push\njobs:\n  on: {timeout-minutes: 1}\n  yes: {timeout-minutes: 5}")
        with self.assertRaisesRegex(ValueError, "timeout-minutes"):
            check_workflow("jobs:\n  on: {timeout-minutes: 6}\n  yes: {timeout-minutes: 5}")

    def test_timeout_must_be_literal(self):
        for value in ("0", "6", "true", "on", "1.0", "'5'", "null", "[]", "${{ inputs.timeout }}"):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "timeout-minutes"):
                check_workflow("jobs:\n  build:\n    timeout-minutes: " + value)
        with self.assertRaisesRegex(ValueError, "timeout-minutes"):
            check_workflow("jobs: {build: {runs-on: ubuntu-latest}}")

    def test_reusable_workflows(self):
        for ref in (LOCAL, REMOTE + "1" * 40):
            check_workflow("jobs:\n  test:\n    uses: " + ref)
        for ref in ("./", "./ci.yml", LOCAL + "@main", "./.github/workflows/../ci.yml",
                    "./.github/workflows/${{ inputs.task }}.yaml", REMOTE + "0" * 40,
                    REMOTE + "A" * 40, REMOTE + "abcd", REMOTE + "main",
                    "owner/repo@" + "f" * 40, REMOTE + "${{ github.sha }}", "[]"):
            with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "uses"):
                check_workflow("jobs:\n  test:\n    uses: " + ref)
        for key in ("runs-on: ubuntu-latest", "steps: []", "timeout-minutes: 6"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                check_workflow(f"jobs:\n  test:\n    uses: {LOCAL}\n    {key}")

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
                check_workflow(source)

    def test_pool_owns_concurrency_for_calls_and_jobs(self):
        for job in ("timeout-minutes: 5", "uses: " + LOCAL):
            for field in ("max-parallel", "Max-Parallel"):
                with self.subTest(job=job, field=field), self.assertRaisesRegex(ValueError, "max-parallel"):
                    check_workflow(f"jobs:\n  task:\n    {job}\n    Strategy:\n      {field}: 1")

    def test_cli_checks_every_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "another.yml"
            cmd = [sys.executable, "-I", str(CHECK), str(EXAMPLE), str(path)]
            path.write_text("jobs: {test: {timeout-minutes: 3}}")
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            path.write_text("jobs: {test: {timeout-minutes: 30}}")
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 1)
            self.assertIn(path.name, result.stderr)
            self.assertIn("timeout-minutes", result.stderr)


if __name__ == "__main__":
    unittest.main()
