#!/usr/bin/env python3
"""Package committed configuration and an independently selected template check."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from local_validate import NO_PRIOR, SHA, git, git_environment, output_directory

SUITE_FILES = ("fleet.schema.json", "scripts/check_selective_adopter.py", "scripts/local_validate.py", "scripts/validate.py")


def read_git(repo: Path, *args: str, **extra: str) -> bytes:
    env = git_environment({"PATH": os.defpath})
    env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", **extra)
    return subprocess.check_output(["git", "-C", str(repo), "-c", "core.commitGraph=false", *args],
                                   env=env, stderr=subprocess.DEVNULL)


def require_commit(repo: Path, oid: str) -> None:
    if not SHA.fullmatch(oid) or oid == NO_PRIOR or read_git(repo, "cat-file", "-t", oid) != b"commit\n":
        raise ValueError("expected an available, full nonzero commit SHA")


def export_suite(repo: Path, suite: str, target: Path) -> None:
    (target / "scripts").mkdir(parents=True)
    for name in SUITE_FILES:
        entry = read_git(repo, "ls-tree", suite, "--", name)
        if not entry.startswith((b"100644 blob ", b"100755 blob ")):
            raise ValueError(f"missing or non-regular suite file: {name}")
        (target / name).write_bytes(read_git(repo, "cat-file", "blob", f"{suite}:{name}"))


def package(repository: Path, source: str, base: str, template: Path, suite: str, output: Path) -> None:
    for repo in (repository, template):
        if git(repo, "rev-parse", "--is-shallow-repository") != "false" or git(repo, "rev-parse", "--show-prefix"):
            raise ValueError("expected the root of a complete Git repository")
    require_commit(repository, source)
    require_commit(template, suite)
    if base != NO_PRIOR:
        require_commit(repository, base)
        if read_git(repository, "merge-base", base, source).strip() != base.encode():
            raise ValueError("base must be an ancestor of source")

    if output.is_symlink():
        raise ValueError("expected a new output directory")
    output = output_directory(output, repository, template)
    output.mkdir(mode=0o700)
    try:
        inputs = output / "input"
        export_suite(template, suite, inputs / "suite")
        for name, oid in (("source", source), ("base", base), ("suite-commit", suite)):
            (inputs / name).write_text(oid + "\n")
        # Only temporary refs name the requested commit. The caller's branch,
        # worktree, replacements and other refs never enter the bundle.
        objects = git(repository, "rev-parse", "--path-format=absolute", "--git-path", "objects")
        with tempfile.TemporaryDirectory(dir=output) as directory:
            scratch = Path(directory)
            read_git(scratch, "init", "--quiet", "--bare", "--template=", "--initial-branch=source")
            read_git(scratch, "update-ref", "refs/heads/source", source, GIT_OBJECT_DIRECTORY=objects)
            read_git(scratch, "bundle", "create", str(inputs / "source.bundle"), "refs/heads/source",
                     GIT_OBJECT_DIRECTORY=objects)
        # The protected parent stays private. Only its inner directory is mounted.
        for path in [inputs, *inputs.rglob("*")]:
            path.chmod(0o755 if path.is_dir() else 0o644)
    except BaseException:
        shutil.rmtree(output)
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    for name in ("repository", "template", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    for name in ("source", "base", "suite"):
        parser.add_argument("--" + name, required=True)
    try:
        package(**vars(parser.parse_args()))
    except subprocess.CalledProcessError:
        parser.exit(1, "ERROR: unable to verify or export the requested Git history\n")
    except (OSError, ValueError) as exc:
        parser.exit(1, f"ERROR: {exc}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
