#!/usr/bin/env python3
"""Exercise configuration packaging with real Git and an offline Compose stub."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

import yaml

from local_validate import git, git_environment

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "examples/configuration-ci"
PACKAGE = ROOT / "scripts/configuration_bundle.py"
FILES = ("fleet.schema.json", "scripts/check_selective_adopter.py", "scripts/local_validate.py", "scripts/validate.py")


def commit(repo, text):
    (repo / "fleet.json").write_text(text)
    git(repo, "add", ".")
    git(repo, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "commit", "-qm", text)
    return git(repo, "rev-parse", "HEAD")


class BundleTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.tmp = Path(directory.name)
        self.repo = self.tmp / "candidate"
        self.template = self.tmp / "template"
        self.output = self.tmp / "package"
        for path in (self.repo, self.template):
            git(self.tmp, "init", "-q", "--template=", "--initial-branch=main", str(path))
        for name in FILES:
            path = self.template / name
            path.parent.mkdir(exist_ok=True)
            path.write_text("reviewed " + name)
        self.suite = commit(self.template, "suite")
        self.base = commit(self.repo, "base")
        self.source = commit(self.repo, "source")

    def package(self, **values):
        args = dict(repository=self.repo, template=self.template, output=self.output,
                    source=self.source, base=self.base, suite=self.suite)
        args.update(values)
        command = [sys.executable, "-IB", str(PACKAGE)]
        for key, value in args.items():
            command.extend(["--" + key, str(value)])
        env = dict(os.environ, GIT_DIR=str(self.template / ".git"), GIT_NAMESPACE="unexpected")
        return subprocess.run(command, capture_output=True, text=True, env=env, timeout=15)

    def test_exact_history_and_suite_without_mutating_refs(self):
        unrelated = commit(self.repo, "newer")
        git(self.repo, "replace", self.source, unrelated)
        (self.repo / "fleet.json").write_text("dirty")
        (self.template / FILES[0]).write_text("modified")
        commit(self.template, "newer-suite")
        refs = git(self.repo, "show-ref")
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(refs, git(self.repo, "show-ref"))
        inputs = self.output / "input"
        suite = inputs / "suite"
        self.assertEqual({p.relative_to(suite).as_posix() for p in suite.rglob("*") if p.is_file()}, set(FILES))
        for name in FILES:
            self.assertEqual((suite / name).read_text(), "reviewed " + name)
        clone = self.tmp / "check.git"
        git(self.tmp, "clone", "-q", "--bare", "--branch", "source", str(inputs / "source.bundle"), str(clone))
        self.assertEqual(git(clone, "show-ref"), self.source + " refs/heads/source")
        self.assertEqual(git(clone, "rev-list", "HEAD").splitlines(), [self.source, self.base])
        self.assertEqual(git(clone, "show", "HEAD:fleet.json"), "source")
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o700)

    def test_reject_bad_identities_and_unsafe_outputs(self):
        tip = commit(self.repo, "newer")
        shallow = self.tmp / "shallow"
        git(self.tmp, "clone", "--quiet", "--depth=1", self.repo.as_uri(), str(shallow))
        for options in (dict(source="0" * 40), dict(source="HEAD"), dict(source="a" * 40), dict(base=""),
                        dict(base=tip), dict(suite="main"), dict(suite="0" * 40), dict(repository=shallow, source=tip),
                        dict(output=self.repo / "input"), dict(output=self.template / ".git" / "package"),
                        dict(output=self.repo)):
            with self.subTest(options=options):
                self.assertEqual(self.package(**options).returncode, 1)
                self.assertFalse(self.output.exists())
        self.assertTrue((self.repo / "fleet.json").exists())

    def test_reject_missing_or_symlinked_suite_files(self):
        path = self.template / FILES[1]
        path.unlink()
        for kind in ("missing", "symlink"):
            if kind == "symlink":
                path.symlink_to("validate.py")
            self.assertEqual(self.package(suite=commit(self.template, kind)).returncode, 1)
            self.assertFalse(self.output.exists())

    def test_entrypoint_runs_pinned_checker_on_bare_clone(self):
        (self.template / FILES[1]).write_text("import sys\nprint(*sys.argv[1:])\n")
        suite = commit(self.template, "trusted")
        (self.repo / "scripts").mkdir()
        (self.repo / FILES[1]).write_text("raise SystemExit(9)\n")
        source = commit(self.repo, "candidate")
        result = self.package(source=source, suite=suite)
        self.assertEqual(result.returncode, 0, result.stderr)
        work = self.tmp / "work"
        work.mkdir()
        command = ["sh", str(RUNNER / "check.sh"), str(self.output / "input")]
        args = subprocess.check_output(command, cwd=work, text=True, timeout=15, env=git_environment())
        self.assertEqual(args.strip(), f"--repository {work}/config.git --source {source} --base {self.base}")
        self.assertEqual(git(work / "config.git", "rev-parse", "--is-bare-repository"), "true")

    def test_compose_isolation(self):
        job = yaml.safe_load((RUNNER / "compose.yaml").read_text())["services"]["check"]
        self.assertEqual(job["network_mode"], "none")
        self.assertTrue(job["read_only"])
        self.assertEqual(job["user"], "1000:1000")
        self.assertEqual(job["cap_drop"], ["ALL"])
        self.assertEqual(job["security_opt"], ["no-new-privileges:true"])
        self.assertEqual(job["cpus"], 1)
        self.assertEqual(job["mem_limit"], "1g")
        self.assertEqual(job["pids_limit"], 128)
        self.assertCountEqual(job["tmpfs"], [
            "/work:rw,noexec,nosuid,nodev,uid=1000,gid=1000,size=512m",
            "/tmp:rw,noexec,nosuid,nodev,size=128m",
        ])
        mount, = job["volumes"]
        self.assertEqual(mount["type"], "bind")
        self.assertEqual(mount["source"], "${CONFIGURATION_INPUT:?use run.sh}")
        self.assertEqual(mount["target"], "/input")
        self.assertTrue(mount["read_only"])
        self.assertFalse(mount["bind"]["create_host_path"])

    def test_cancel_before_recording_compose_pid(self):
        self.assertEqual(self.package().returncode, 0)
        docker = self.tmp / "docker"
        docker.write_text("""#!/bin/bash
[[ " $* " == *" down "* ]] || exec sleep 6
if kill -0 "$(cat "$LOG.pid")" 2>/dev/null; then echo running; else echo stopped; fi > "$LOG"
""")
        docker.chmod(0o755)
        log = self.tmp / "cleanup"
        env = dict(os.environ, PATH=str(self.tmp) + os.pathsep + os.defpath, LOG=str(log))
        # Deliver TERM exactly between starting the background client and saving $!.
        script = r"""set -T
trap 'if [[ $BASH_COMMAND == "pid=\$!" ]]; then echo "$!" > "$LOG.pid"; kill -TERM "$BASHPID"; fi' DEBUG
source "$@"
"""
        command = ["bash", "-c", script, "bash", RUNNER / "run.sh", self.output]
        result = subprocess.run(command, cwd=self.repo, env=env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 143, result.stderr)
        self.assertEqual(log.read_text().strip(), "stopped")

    def test_compose_cleanup_on_success_and_failure(self):
        result = self.package(base="0" * 40)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.output / "input/base").read_text().strip(), "0" * 40)
        docker = self.tmp / "docker"
        log = self.tmp / "commands"
        docker.write_text("""#!/bin/bash
set -eu
[[ -r $CONFIGURATION_INPUT/source.bundle ]] || exit 10
for op in build run down; do
  if [[ " $* " == *" $op "* ]]; then
    echo "$COMPOSE_PROJECT_NAME $op" >> "$LOG"
    case "$op" in
      build) exit "$BUILD_STATUS" ;;
      run)
        [[ " $* " != *" --rm "* ]] || exit 12
        if [[ $RUN_STATUS == cancel ]]; then
          trap '' TERM
          kill -TERM "$WRAPPER_PID"
          sleep 6
          echo "$COMPOSE_PROJECT_NAME stuck" >> "$LOG"
        fi
        exit "$RUN_STATUS" ;;
      down) [[ "$*" == *"--remove-orphans"* && "$*" == *"--volumes"* && "$*" == *"--rmi local"* ]] && exit "$DOWN_STATUS" ;;
    esac
  fi
done
exit 11
""")
        docker.chmod(0o755)
        seen = set()
        for build, run, down, expected in ((0, 0, 0, 0), (3, 0, 0, 3), (0, 4, 5, 4), (0, 0, 7, 7),
                                           (0, "cancel", 5, 143)):
            log.write_text("")
            env = dict(os.environ, PATH=str(self.tmp) + os.pathsep + os.defpath, LOG=str(log),
                       BUILD_STATUS=str(build), RUN_STATUS=str(run), DOWN_STATUS=str(down))
            command = ["bash", "-c", 'export WRAPPER_PID=$$; exec "$@"', "bash", RUNNER / "run.sh", self.output]
            result = subprocess.run(command, cwd=self.repo, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, expected, result.stderr)
            commands = [line.split() for line in log.read_text().splitlines()]
            self.assertEqual([op for _, op in commands], ["build", "down"] if build else ["build", "run", "down"])
            project, = {project for project, _ in commands}
            self.assertRegex(project, r"^ci-[0-9a-f]{32}$")
            self.assertNotIn(project, seen)
            seen.add(project)


if __name__ == "__main__":
    unittest.main()
