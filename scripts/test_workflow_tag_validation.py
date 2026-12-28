#!/usr/bin/env python3
"""Regression tests for event admission and tag policy in the validation workflow.

Finding 3861004945: the release-tag step must run the validator extracted from
current trusted main, never the tagged-tree
copy, so a branch-local commit cannot weaken its own tag policy.
"""

from __future__ import annotations

import json
from itertools import takewhile
import os
import re
import shlex
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "build.yml"


class WorkflowActionTests(unittest.TestCase):
    def test_experimental_first_shard(self) -> None:
        import yaml

        path = ROOT / "examples/workflows/experimental-smoke.yml.example"
        workflow = yaml.safe_load(path.read_text())
        self.assertEqual(workflow.get("on", workflow.get(True)), {"workflow_dispatch": None})
        self.assertEqual(len(workflow["jobs"]), 1)
        job, = workflow["jobs"].values()
        environment = (ROOT / "deploy/ci-fleet.env.example").read_text().splitlines()
        label, = (line.split("=", 1)[1] for line in environment if line.startswith("CI_FLEET_LABELS="))
        plan = json.loads((ROOT / "examples/project/scripts/ci/plan.json").read_text())
        with self.subTest("routing"):
            self.assertEqual(job["runs-on"], label)
        with self.subTest("budget"):
            self.assertEqual(job["timeout-minutes"], plan["max_job_minutes"])
        self.assertLessEqual(set(job), {"name", "if", "runs-on", "timeout-minutes", "steps", "permissions"})
        self.assertEqual(len(job["steps"]), 2)
        _, run = job["steps"]
        self.assertLessEqual(set(run), {"name", "run"})
        with self.subTest("one fast shard"):
            self.assertIn(run["run"].strip(), {
                f"./scripts/ci/run.sh {task['id']} --shard {index}/{task['shards']}"
                for task in plan["tasks"] if "fast" in task["groups"]
                for index in range(1, task["shards"] + 1)
            })

    def test_project_workflows_are_read_only(self) -> None:
        import yaml

        examples = ROOT / "examples/workflows"
        for path in [WORKFLOW, ROOT / "templates/config-repository/.github/workflows/validate.yml",
                     *examples.glob("*.y*ml.example")]:
            workflow = yaml.safe_load(path.read_text())
            triggers = workflow.get("on", workflow.get(True))
            self.assertLessEqual(set(triggers), {"pull_request", "push", "workflow_dispatch"}, path.name)
            self.assertEqual(workflow["permissions"], {"contents": "read"})
            self.assertNotRegex(json.dumps(workflow), r"(?i)\$\{\{[^}]*\b(?:secrets|github\.token)\b", path.name)
            for name, job in workflow["jobs"].items():
                with self.subTest(workflow=path.name, job=name):
                    self.assertEqual(job.get("permissions", workflow.get("permissions")), {"contents": "read"})
                    self.assertNotIn("secrets", job)
                    self.assertNotIn("environment", job)
                    self.assertNotIn("continue-on-error", job)
                    checkouts = [step for step in job["steps"] if step.get("uses", "").lower().startswith("actions/checkout@")]
                    self.assertTrue(checkouts)
                    for step in checkouts:
                        self.assertIs(step["with"]["persist-credentials"], False)
                    if path.parent != examples:
                        continue
                    self.assertNotIn("if", job)
                    for step in job["steps"]:
                        self.assertNotIn("if", step)
                        self.assertNotIn("continue-on-error", step)
                    checkout = job["steps"][0]
                    self.assertLessEqual(set(checkout), {"name", "uses", "with"})
                    self.assertTrue(checkout["uses"].startswith("actions/checkout@"))
                    self.assertEqual(checkout["with"], {"persist-credentials": False})

    def test_live_pilot_cannot_run_automatically_or_on_a_privileged_group(self) -> None:
        import yaml

        workflow = yaml.safe_load((ROOT / "examples/workflows/live-pilot.yml.example").read_text())
        self.assertEqual(workflow.get("on", workflow.get(True)), {"workflow_dispatch": None})
        job, = workflow["jobs"].values()
        self.assertEqual(job["runs-on"], "docker-ci-experimental")
        self.assertNotIn("strategy", job)
        self.assertIs(workflow["concurrency"]["cancel-in-progress"], False)

    def test_parallel_ci_example(self) -> None:
        import yaml

        path = ROOT / "examples/workflows/parallel-ci.yml.example"
        workflow = yaml.safe_load(path.read_text(encoding="utf-8"))
        jobs = workflow["jobs"]
        self.assertEqual(set(jobs), {"plan", "test"})
        plan = jobs["plan"]
        self.assertEqual(plan["runs-on"], "ubuntu-latest")
        self.assertEqual(plan["timeout-minutes"], 5)
        _, planner = plan["steps"]
        self.assertEqual(planner["id"], "plan")
        self.assertRegex(planner["uses"],
                         r"^RandomDevelopment/ci-fleet/\.github/actions/plan@(?:CI_FLEET_COMMIT_SHA|[0-9a-f]{40})$")
        self.assertEqual(planner["with"], {"group": "full"})
        self.assertEqual(plan["outputs"]["matrix"], "${{ steps.plan.outputs.matrix }}")

        job = jobs["test"]
        self.assertEqual(plan.get("name", "plan"), "plan")
        self.assertEqual(job["name"], "${{ matrix.task }} ${{ matrix.shard }}/${{ matrix.shards }}")
        self.assertEqual(job["needs"], "plan")
        self.assertIsInstance(job["runs-on"], list)
        self.assertCountEqual(job["runs-on"], ["self-hosted", "linux", "x64", "docker-ci"])
        self.assertEqual(job["timeout-minutes"], 5)
        strategy = job["strategy"]
        self.assertEqual(strategy["matrix"], "${{ fromJSON(needs.plan.outputs.matrix) }}")
        self.assertNotIn("max-parallel", strategy)
        self.assertIs(strategy.get("fail-fast"), False)
        _, run = job["steps"]
        self.assertLessEqual(set(run), {"name", "run"})
        self.assertEqual(run["run"].strip(),
                         './scripts/ci/run.sh "${{ matrix.task }}" --shard "${{ matrix.shard }}/${{ matrix.shards }}"')

    def test_one_sha_per_action_across_tracked_workflows(self) -> None:
        import yaml

        paths = subprocess.check_output(
            ["git", "ls-files", "-z", "--", ":(glob)**/.github/workflows/*.y*ml", "examples/workflows/*.y*ml.example"],
            cwd=ROOT, text=True
        )
        pins: dict[str, set[str]] = {}
        for path in paths.rstrip("\0").split("\0"):
            workflow = yaml.safe_load((ROOT / path).read_text(encoding="utf-8"))
            for job in workflow["jobs"].values():
                for step in [job, *job.get("steps", [])]:
                    action, _, sha = step.get("uses", "").lower().partition("@")
                    if not action or action.startswith("./"):
                        continue
                    if (path == "examples/workflows/parallel-ci.yml.example" and
                            action == "randomdevelopment/ci-fleet/.github/actions/plan" and sha == "ci_fleet_commit_sha"):
                        continue
                    self.assertRegex(sha, r"\A[0-9a-f]{40}\Z", f"{path} must pin {action} to a full SHA")
                    repository = "/".join(action.split("/")[:2])
                    pins.setdefault(repository, set()).add(sha)
        for name, shas in pins.items():
            self.assertEqual(len(shas), 1, f"{name} has conflicting pins: {sorted(shas)}")


class TrustedTagValidatorTests(unittest.TestCase):
    def setUp(self) -> None:
        self.text = WORKFLOW.read_text(encoding="utf-8")

    def _tag_step(self) -> str:
        match = re.search(
            r"- name: Validate release tags are SemVer 2\.0\.0\n(.*?)(?=\n  [a-z-]+:|\Z)",
            self.text,
            re.DOTALL,
        )
        self.assertIsNotNone(match, "release-tag validation step not found")
        return match.group(0)

    def test_tag_step_does_not_run_the_tagged_tree_validator(self) -> None:
        step = self._tag_step()
        self.assertNotIn(
            "python3 scripts/validate_commits.py",
            step,
            "the tag step must not execute the tagged-tree copy of the validator",
        )
        self.assertNotIn(
            "cp scripts/validate_commits.py",
            step,
            "a tag push must fail when the trusted revision lacks the validator",
        )

    def test_policy_is_loaded_once_from_current_main(self) -> None:
        loader = step_script("Load current main commit validator")
        self.assertIn('git rev-parse origin/main', loader)
        self.assertIn('git show "$TRUSTED_SHA:scripts/validate_commits.py"', loader)
        self.assertNotIn("merge-base", loader)
        self.assertIn("trusted commit validator unavailable", loader)
        self.assertIn('"$RUNNER_TEMP/trusted-validator.py"', self._tag_step())

    def test_tag_step_passes_the_release_range(self) -> None:
        step = self._tag_step()
        self.assertIn(
            'RELEASE_BASE="$(python3 "$validator" --release-base-for "$TAG_COMMIT" '
            '--exclude-tag "$TAG_NAME")"',
            step,
        )
        self.assertIn('--base "$RELEASE_BASE" --head "$TAG_COMMIT"', step)


    def test_tag_secret_scan_uses_the_trusted_scanner(self) -> None:
        scanner = self.text.split("- name: Scan every proposed commit for secrets", 1)[1]
        self.assertNotIn('[[ "$EVENT_NAME" == pull_request ]] && git cat-file', scanner)
        self.assertIn('git show "$TRUSTED_SHA:scripts/scan_committed_secrets.py"', scanner)
        self.assertIn("trusted secret scanner unavailable", scanner)

    def test_validation_runs_after_failure_but_stops_on_cancellation(self) -> None:
        validate_job = self.text.split("\n  validate:\n", 1)[1]
        condition = validate_job.split("    steps:", 1)[0]
        self.assertIn("!cancelled()", condition)
        self.assertNotIn("always()", condition)


    def test_updated_tags_are_rejected_before_validation(self) -> None:
        convention = self.text.split("\n  commit-convention:\n", 1)[1]
        reject = convention.split("- name: Check out repository", 1)[0]
        self.assertIn("Reject updates to published tags", reject)
        self.assertIn("github.event.created == false", reject)
        self.assertIn("startsWith(github.ref, 'refs/tags/')", reject)

    def test_repository_validation_runs_this_suite(self) -> None:
        from validation_tasks import TASKS
        self.assertIn(('workflow-policy', ['python3', 'scripts/test_workflow_tag_validation.py'], False), TASKS)


class WorkflowEventTests(unittest.TestCase):
    def setUp(self) -> None:
        self.text = WORKFLOW.read_text(encoding="utf-8")

    def test_runner_override_routes_both_required_jobs_with_bounded_budgets(self) -> None:
        import yaml
        from verify_dependabot_patch import BUILD_CHECK

        workflow = yaml.safe_load(self.text)
        verifier = yaml.safe_load(WORKFLOW.with_name("verify-dependabot.yml").read_text())
        triggers = verifier.get("on", verifier.get(True))
        self.assertEqual(workflow["name"], "ci-fleet tests, image builds and cleanup")
        self.assertEqual(triggers["workflow_run"]["workflows"], [workflow["name"]])
        self.assertEqual(BUILD_CHECK, "Run the full ci-fleet validation suite")
        for name in ("commit-convention", "validate"):
            job = workflow["jobs"][name]
            selector = job["runs-on"]
            self.assertTrue(selector.startswith("${{ ") and selector.endswith(" }}"))
            for label in ("", "approved-disposable-worker"):
                expression = selector[4:-3].replace("vars.CI_FLEET_VALIDATION_RUNNER", repr(label))
                expression = expression.replace("||", "or")
                with self.subTest(job=name, label=label):
                    self.assertEqual(eval(expression, {"__builtins__": {}}, {}), label or "ubuntu-latest")
        self.assertEqual(workflow["jobs"]["commit-convention"]["timeout-minutes"], 5)
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        self.assertEqual(workflow["jobs"]["validate"]["name"], BUILD_CHECK)

        validate = workflow["jobs"]["validate"]
        minutes = validate["timeout-minutes"]
        self.assertIs(type(minutes), int)
        self.assertGreater(minutes, 0)
        step = next(step for step in validate["steps"]
                    if step["name"] == "Run the complete local suite")
        invocation = re.search(r"^[ \t]*(?:sudo[ \t]+)?python3[ \t]+scripts/local_validate\.py[ \t]+(.*)",
                               step["run"].replace("\\\n", ""), re.MULTILINE)
        self.assertIsNotNone(invocation, "The complete local suite must invoke scripts/local_validate.py")
        shell = shlex.shlex(invocation.group(1), posix=True, punctuation_chars=";&|")
        shell.whitespace_split = True
        args = list(takewhile(lambda token: not token.startswith((";", "&", "|")), shell))
        self.assertEqual(args.count("--timeout"), 1, "Set one --timeout for scripts/local_validate.py")
        seconds = args[args.index("--timeout") + 1]
        self.assertRegex(seconds, r"\A[1-9][0-9]*\Z")
        self.assertEqual(minutes, 240)
        self.assertEqual(int(seconds), 10_800)

    def assert_jobs_enabled(self, expected: bool, *, event: str = "pull_request",
                            state: str = "open", deleted: bool = False,
                            cancelled: bool = False) -> None:
        for job in ("commit-convention", "validate"):
            header = self.text.split(f"\n  {job}:\n", 1)[1].split("    steps:", 1)[0]
            expression = header.split("if: ${{ ", 1)[1].split(" }}", 1)[0]
            for name, value in (("github.event_name", event),
                                ("github.event.pull_request.state", state),
                                ("github.event.deleted", deleted),
                                ("cancelled()", cancelled)):
                expression = expression.replace(name, repr(value))
            expression = expression.replace("false", "False")
            expression = expression.replace("&&", " and ").replace("||", " or ")
            expression = re.sub(r"!(?!=)", "not ", expression).strip()
            with self.subTest(job=job, event=event, state=state, deleted=deleted):
                self.assertEqual(eval(expression, {"__builtins__": {}}, {}), expected)

    def test_open_prs_validate_and_closed_pr_edits_skip_both_jobs(self) -> None:
        triggers = self.text.split("  pull_request:\n", 1)[1].split("  push:\n", 1)[0]
        types = re.search(r"types: \[(.*?)\]", triggers).group(1).split(", ")
        self.assertEqual(set(types), {"opened", "synchronize", "reopened", "edited"})
        self.assert_jobs_enabled(True)
        # Both merged and unmerged closed PRs have state "closed" on edits.
        self.assert_jobs_enabled(False, state="closed")
        self.assert_jobs_enabled(False, state="")

    def test_push_and_manual_events_keep_validation_except_deleted_pushes(self) -> None:
        for event in ("push", "workflow_dispatch"):
            with self.subTest(event=event):
                self.assert_jobs_enabled(True, event=event, state="")
        self.assert_jobs_enabled(False, event="push", state="", deleted=True)

    def test_pr_concurrency_never_collides_with_main_after_merge(self) -> None:
        group = re.search(r"  group: (.+)", self.text).group(1)
        template = re.search(r"\$\{\{ (.*?) \}\}", group).group(1)
        cases = ((137, "refs/pull/137/merge", "validate-137"),
                 (137, "refs/heads/main", "validate-137"),
                 (138, "refs/heads/main", "validate-138"),
                 (None, "refs/heads/main", "validate-refs/heads/main"),
                 (None, "refs/tags/v0.1.0", "validate-refs/tags/v0.1.0"))
        for number, ref, expected in cases:
            with self.subTest(number=number, ref=ref):
                expression = template.replace("github.event.pull_request.number", repr(number))
                expression = expression.replace("github.ref", repr(ref)).replace("||", " or ")
                identity = eval(expression, {"__builtins__": {}}, {})
                self.assertEqual(re.sub(r"\$\{\{ .*? \}\}", str(identity), group), expected)


def step_script(name: str) -> str:
    step = WORKFLOW.read_text().split(f"      - name: {name}\n", 1)[1]
    step = step.split("\n      - name:", 1)[0].split("\n  validate:", 1)[0]
    return textwrap.dedent(step.split("        run: |\n", 1)[1])


class WorkflowExecutionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / "repo"
        self.repo.mkdir()
        self.runtime = Path(self.temp.name) / "runtime"
        self.runtime.mkdir()
        self.env = {**os.environ, "RUNNER_TEMP": str(self.runtime),
                    "GITHUB_WORKSPACE": str(self.repo), "BASE_REF": "main",
                    "REF_TYPE": "tag", "TAG_NAME": "v0.1.0-rc.1"}
        self.git("init", "-b", "main")
        self.git("config", "user.name", "CI test")
        self.git("config", "user.email", "ci@example.invalid")
        self.git("remote", "add", "origin", str(self.repo))
        # Both the branch's merge base and tagged tree carry obsolete policy.
        self.write("scripts/validate_commits.py", "raise SystemExit(0)\n")
        self.write("scripts/scan_committed_secrets.py", "raise SystemExit(0)\n")
        self.base = self.commit("feat: introduce old policy")
        self.git("checkout", "-b", "prerelease")
        self.write("payload.txt", "ordinary test payload\n")
        self.head = self.commit("fix: prepare prerelease")
        self.git("checkout", "main")
        for script in ("validate_commits.py", "scan_committed_secrets.py"):
            self.write("scripts/" + script, (ROOT / "scripts" / script).read_text())
        self.main = self.commit("fix: harden validation policy")
        self.git("checkout", "prerelease")

    def git(self, *args: str) -> str:
        result = subprocess.run(["git", *args], cwd=self.repo, env=self.env,
                                capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def write(self, name: str, content: str) -> None:
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    def commit(self, message: str) -> str:
        self.git("add", "--all")
        self.git("commit", "-m", message)
        return self.git("rev-parse", "HEAD")

    def run_step(self, name: str, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["bash", "-euo", "pipefail", "-c", step_script(name)],
                              cwd=self.repo, env={**self.env, **env},
                              capture_output=True, text=True)

    def load_validator(self, event: str = "push", head: str | None = None):
        return self.run_step("Load current main commit validator",
                             EVENT_NAME=event, HEAD_SHA=head or self.head)

    def test_required_build_reflects_convention_result(self) -> None:
        step = WORKFLOW.read_text().split("- name: Require successful convention validation", 1)[1]
        self.assertIn("${{ needs.commit-convention.result }}", step)
        for result in ("success", "failure", "skipped", "cancelled", ""):
            with self.subTest(result=result):
                checked = self.run_step("Require successful convention validation",
                                        CONVENTION_RESULT=result)
                self.assertEqual(checked.returncode == 0, result == "success")

    def test_manual_existing_prerelease_tag_runs_current_main_policy(self) -> None:
        self.git("tag", "v0.1.0-rc.1")
        # Evaluate the workflow guard with GitHub's missing-created coercion.
        guard = WORKFLOW.read_text().split("- name: Reject updates to published tags", 1)[1]
        guard = guard.split("if: ${{ ", 1)[1].split(" }}", 1)[0]
        for event, created, expected in (("workflow_dispatch", False, False),
                                          ("push", False, True), ("push", True, False)):
            expression = guard.replace("github.event_name", repr(event))
            expression = expression.replace("startsWith(github.ref, 'refs/tags/')", "True")
            expression = expression.replace("github.event.created", repr(created))
            expression = expression.replace("false", "False").replace("&&", " and ")
            self.assertEqual(eval(expression, {"__builtins__": {}}, {}), expected)
        result = self.load_validator("workflow_dispatch")
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.run_step("Validate proposed commit messages",
                               EVENT_NAME="workflow_dispatch", BASE_SHA="", HEAD_SHA=self.head)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.run_step("Validate release tags are SemVer 2.0.0",
                               TAG_NAME="v0.1.0-rc.1", TAG_COMMIT=self.head)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_old_merge_base_does_not_supply_commit_or_tag_policy(self) -> None:
        self.assertEqual(self.load_validator().returncode, 0)
        self.assertEqual(self.git("merge-base", self.head, "origin/main"), self.base)
        self.write("payload.txt", "changed\n")
        bad_head = self.commit("invalid commit message")
        result = self.run_step("Validate proposed commit messages", EVENT_NAME="push",
                               BASE_SHA="0" * 40, HEAD_SHA=bad_head)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("header is not conventional", result.stderr)
        for tag in ("v0.1.0-01", "v0.1.0"):
            result = self.run_step("Validate release tags are SemVer 2.0.0",
                                   TAG_NAME=tag, TAG_COMMIT=self.head)
            self.assertNotEqual(result.returncode, 0, tag)

    def test_current_scanner_inspects_intermediate_prerelease_commits(self) -> None:
        # No real secret: the current scanner forbids this filename itself.
        self.write(".env", "EXAMPLE=placeholder\n")
        self.commit("fix: add forbidden environment file")
        (self.repo / ".env").unlink()
        head = self.commit("fix: remove forbidden environment file")
        result = self.run_step("Scan every proposed commit for secrets",
                               EVENT_NAME="push", BASE_SHA="0" * 40, HEAD_SHA=head)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env", result.stdout + result.stderr)

    def test_extracted_scanner_ignores_git_overrides_replacements_and_grafts(self) -> None:
        self.write("temporary.keystore", "fictional\n")
        intermediate = self.commit("test: add forbidden path")
        (self.repo / "temporary.keystore").unlink()
        head = self.commit("test: remove forbidden path")
        self.git("replace", intermediate, self.head)
        (self.repo / ".git/info/grafts").write_text(f"{head} {self.head}\n")
        scanner = self.runtime / "scanner.py"
        scanner.write_text(self.git("show", self.main + ":scripts/scan_committed_secrets.py"))
        result = subprocess.run(
            ["python3", "-I", str(scanner), "--repository", str(self.repo),
             "--commit-range", f"{self.head}..{head}"],
            capture_output=True, text=True,
            env={**self.env, "GIT_DIR": str(self.runtime / "missing"), "GIT_NO_REPLACE_OBJECTS": "0",
                 "GIT_GRAFT_FILE": str(self.repo / ".git/info/grafts"), "GIT_CONFIG_COUNT": "99"},
        )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(f"{intermediate}:temporary.keystore: forbidden secret-bearing path", result.stderr)

    def test_manual_branch_uses_integrated_base_and_checks_all_proposed_messages(self) -> None:
        self.main = self.stable_history_with_removed_environment()
        self.git("checkout", "-b", "manual-branch")
        self.write("payload.txt", "manual branch payload\n")
        head = self.commit("fix: prepare manual validation")
        self.assertEqual(self.load_validator("workflow_dispatch", head).returncode, 0)
        env = dict(EVENT_NAME="workflow_dispatch", REF_TYPE="branch", TAG_NAME="manual-branch",
                   BASE_SHA="", HEAD_SHA=head)
        result = self.run_step("Scan every proposed commit for secrets", **env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # An empty range must still check the selected head.
        self.write(".env", "EXAMPLE=placeholder\n")
        forbidden = self.commit("fix: add a forbidden path")
        result = self.run_step("Scan every proposed commit for secrets", **{**env, "BASE_SHA": forbidden, "HEAD_SHA": forbidden})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env", result.stderr)
        self.write("payload.txt", "invalid intermediate message\n")
        self.commit("not conventional")
        self.write("payload.txt", "final branch payload\n")
        env["HEAD_SHA"] = self.commit("fix: finish manual validation")
        result = self.run_step("Validate proposed commit messages", **env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("header is not conventional", result.stderr)

    def test_manual_branch_scans_removed_secrets_in_the_proposed_range(self) -> None:
        self.git("checkout", "-b", "manual-secret", self.main)
        self.write(".env", "EXAMPLE=placeholder\n")
        self.commit("fix: add forbidden environment fixture")
        (self.repo / ".env").unlink()
        head = self.commit("fix: remove forbidden environment fixture")
        result = self.run_step("Scan every proposed commit for secrets", EVENT_NAME="workflow_dispatch",
                               REF_TYPE="branch", TAG_NAME="manual-secret", BASE_SHA="", HEAD_SHA=head)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env", result.stdout + result.stderr)

    def test_tag_scans_removed_secrets_since_previous_release(self) -> None:
        head = self.stable_history_with_removed_environment()
        self.git("tag", "v0.1.0", self.base)
        self.git("tag", "v0.1.1", head)
        for event, base in (("workflow_dispatch", ""), ("push", "0" * 40)):
            with self.subTest(event=event):
                result = self.run_step("Scan every proposed commit for secrets", EVENT_NAME=event,
                                       BASE_SHA=base, HEAD_SHA=head, TAG_NAME="v0.1.1")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(".env", result.stdout + result.stderr)

    def test_missing_policy_fails_closed_even_when_tagged_copy_exists(self) -> None:
        self.git("checkout", "main")
        self.git("rm", "scripts/validate_commits.py", "scripts/scan_committed_secrets.py")
        self.commit("fix: remove policy")
        self.git("checkout", "prerelease")
        for event in ("push", "workflow_dispatch", "pull_request"):
            result = self.load_validator(event)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("trusted commit validator unavailable", result.stderr)
        result = self.run_step("Scan every proposed commit for secrets", EVENT_NAME="push",
                               BASE_SHA=self.base, HEAD_SHA=self.head)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("trusted secret scanner unavailable", result.stderr)

    def test_initial_validator_introduction_and_first_main_push(self) -> None:
        # Use the fixture's scanner history but a new validator path history.
        self.git("checkout", "--orphan", "bootstrap-main")
        self.git("rm", "-rf", ".")
        self.write("README.md", "bootstrap fixture\n")
        before = self.commit("docs: prepare bootstrap")
        self.git("branch", "-f", "main", before)
        self.git("checkout", "-b", "bootstrap-pr")
        self.write("scripts/validate_commits.py", (ROOT / "scripts/validate_commits.py").read_text())
        head = self.commit("feat: introduce validator")
        result = self.load_validator("pull_request", head)
        self.assertEqual(result.returncode, 0, result.stderr)
        for event in ("push", "workflow_dispatch"):
            result = self.load_validator(event, head)
            self.assertNotEqual(result.returncode, 0)
        self.git("branch", "-f", "main", head)
        result = self.load_validator("push", head)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.run_step("Validate proposed commit messages", EVENT_NAME="push",
                               BASE_SHA=before, HEAD_SHA=head)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_new_stable_tag_allows_empty_proposed_commit_range(self) -> None:
        self.assertEqual(self.load_validator().returncode, 0)
        result = self.run_step("Validate proposed commit messages", EVENT_NAME="push",
                               BASE_SHA="0" * 40, HEAD_SHA=self.main)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no commits to validate", result.stdout)

    def stable_history_with_removed_environment(self) -> str:
        self.git("checkout", "main")
        self.write(".env", "EXAMPLE=placeholder\n")
        self.commit("fix: add forbidden environment file")
        (self.repo / ".env").unlink()
        return self.commit("fix: remove forbidden environment file")


    def test_initial_release_scans_removed_secrets_in_history(self) -> None:
        self.main = self.stable_history_with_removed_environment()
        result = self.run_step("Scan every proposed commit for secrets", EVENT_NAME="push",
                               BASE_SHA="0" * 40, HEAD_SHA=self.main, TAG_NAME="v0.1.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env", result.stdout + result.stderr)
        self.assertNotIn("v0.1.1", self.git("tag", "--list").splitlines())

    def test_stable_tag_proposed_range_rejects_intermediate_invalid_commit(self) -> None:
        self.git("checkout", "main")
        self.git("tag", "v0.1.0", self.main)
        self.write("payload.txt", "invalid intermediate fixture\n")
        self.commit("not conventional")
        self.write("payload.txt", "valid final fixture\n")
        head = self.commit("fix: finish release")
        self.git("tag", "v0.1.1", head)
        self.assertEqual(self.load_validator().returncode, 0)
        result = self.run_step("Validate proposed commit messages", EVENT_NAME="push",
                               BASE_SHA="0" * 40, HEAD_SHA=head, TAG_NAME="v0.1.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("header is not conventional", result.stderr)

    def test_initial_tag_rejects_nonconventional_target(self) -> None:
        self.git("checkout", "main")
        self.write("payload.txt", "first release fixture\n")
        head = self.commit("not conventional")
        self.assertEqual(self.load_validator().returncode, 0)
        result = self.run_step("Validate release tags are SemVer 2.0.0",
                               TAG_NAME="v0.1.0", TAG_COMMIT=head)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("header is not conventional", result.stderr)

    def test_tag_rejects_nonconventional_release_commits(self) -> None:
        self.git("checkout", "main")
        self.write("payload.txt", "invalid release message fixture\n")
        head = self.commit("not conventional")
        self.git("tag", "v0.1.0", self.main)
        self.assertEqual(self.load_validator().returncode, 0)
        result = self.run_step("Validate release tags are SemVer 2.0.0",
                               TAG_NAME="v0.1.1", TAG_COMMIT=head)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("header is not conventional", result.stderr)

    def test_updated_tag_missing_old_object_scans_new_target(self) -> None:
        self.write(".env", "EXAMPLE=placeholder\n")
        head = self.commit("fix: prepare moved prerelease")
        result = self.run_step("Scan every proposed commit for secrets", EVENT_NAME="push",
                               BASE_SHA="f" * 40, HEAD_SHA=head)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env", result.stdout + result.stderr)

    def test_secret_scan_rejects_an_unresolvable_pull_request_range(self) -> None:
        result = self.run_step("Scan every proposed commit for secrets", EVENT_NAME="pull_request",
                               BASE_SHA="not-a-commit", HEAD_SHA=self.head)
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
