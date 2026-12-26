#!/usr/bin/env python3
"""Fail when tracked files contain high-confidence credential material."""

from __future__ import annotations

import argparse
import os
import re
import stat
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATTERN = re.compile(
    rb"BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY|"
    rb"github_pat_[A-Za-z0-9_]{20,}|"
    rb"gh[opusr]_[A-Za-z0-9]{20,}|"
    rb"AKIA[0-9A-Z]{16}|"
    rb"(?:postgres|mysql|mongodb(?:\+srv)?|redis)://[^\s/:]+:[^\s/@]+@"
)
FORBIDDEN_FILENAMES = re.compile(r"(?:^|/)(?:\.env(?:\..+)?|host\.env|ci-fleet\.env)$|\.(?:key|pem|p12|pfx)$|\.keystore\Z", re.IGNORECASE)
FORBIDDEN_DIRECTORIES = {"credentials", "private", "secrets"}
assert all(PATTERN.search(b"BEGIN " + kind + b"PRIVATE KEY") for kind in (b"", b"RSA ", b"DSA ", b"EC ", b"OPENSSH ", b"ENCRYPTED "))
assert all(PATTERN.search(prefix + b"x" * 20) for prefix in (b"gho_", b"ghp_", b"ghr_", b"ghs_", b"ghu_"))
assert PATTERN.search(b"AKIA" + b"A" * 16)
assert PATTERN.search(b"mysql" + b"://fixture-user:***@example.invalid/database")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", type=Path, default=ROOT)
    revision = parser.add_mutually_exclusive_group()
    revision.add_argument("--commit", help="immutable commit whose blobs should be scanned")
    revision.add_argument("--commit-range", help="immutable base..head range whose commit trees should be scanned")
    return parser.parse_args()


def scan_blob(batch: subprocess.Popen, oid: bytes) -> list[int]:
    # Only object IDs cross the line-based protocol. Filenames can contain newlines.
    batch.stdin.write(oid + b"\n")
    batch.stdin.flush()
    header = batch.stdout.readline().split()
    if len(header) != 3 or header[:2] != [oid, b"blob"] or not header[2].isdigit():
        raise ValueError("missing or invalid Git blob")
    size = int(header[2])
    data = batch.stdout.read(size)
    if len(data) != size or batch.stdout.read(1) != b"\n":
        raise ValueError("incomplete Git blob")
    return [data.count(b"\n", 0, match.start()) + 1 for match in PATTERN.finditer(data)]


def main() -> int:
    args = parse_args()
    repository = args.repository.resolve()
    git_root = Path(
        subprocess.run(
            ["git", "-C", str(repository), "rev-parse", "--show-toplevel"],
            check=True,
            stdout=subprocess.PIPE,
            text=True,
        ).stdout.strip()
    ).resolve()
    if not repository.is_relative_to(git_root):
        raise ValueError("scan directory is outside the Git worktree")
    if args.commit is not None and not re.fullmatch(r"[0-9a-f]{40}", args.commit):
        print("--commit must be a full lowercase commit SHA", file=sys.stderr)
        return 2
    if args.commit_range is not None and not re.fullmatch(r"[0-9a-f]{40}(?:\.\.[0-9a-f]{40})?", args.commit_range):
        print("--commit-range must be a full lowercase head SHA or two full SHAs separated by ..", file=sys.stderr)
        return 2
    commits: list[str | None] = [args.commit]
    if args.commit_range:
        commits = subprocess.run(
            ["git", "-C", str(repository), "rev-list", "--reverse", args.commit_range],
            check=True,
            stdout=subprocess.PIPE,
            text=True,
        ).stdout.splitlines()
        selected_head = args.commit_range.rsplit("..", 1)[-1]
        if selected_head not in commits:
            commits.append(selected_head)
    findings: set[str] = set()
    git = ["git", "-C", str(repository)]
    matches: dict[bytes, list[int]] = {}
    with subprocess.Popen([*git, "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as batch:
        for commit in commits:
            listing = ["ls-tree", "-rz", commit] if commit else ["ls-files", "-sz"]
            tracked = subprocess.check_output([*git, *listing]).split(b"\0")
            prefix = f"{commit}:" if args.commit_range else ""
            for entry in tracked:
                if not entry:
                    continue
                metadata, raw = entry.split(b"\t", 1)
                if commit:
                    _, kind, oid = metadata.split()
                    if kind != b"blob":
                        raise ValueError("cannot scan non-blob entry")
                else:
                    _, oid, stage = metadata.split()
                    if stage != b"0":
                        raise ValueError("cannot scan unmerged entry")
                relative = raw.decode("utf-8")
                if FORBIDDEN_FILENAMES.search(relative) or any(
                    part.lower() in FORBIDDEN_DIRECTORIES for part in Path(relative).parts[:-1]
                ):
                    findings.add(f"{prefix}{relative}: forbidden secret-bearing path")
                if oid not in matches:
                    matches[oid] = scan_blob(batch, oid)
                for line in matches[oid]:
                    findings.add(f"{prefix}{relative}:{line}")
                if commit is None:
                    working_path = repository / relative
                    try:
                        metadata = working_path.lstat()
                    except FileNotFoundError:
                        continue
                    if stat.S_ISLNK(metadata.st_mode):
                        working_data = os.readlink(working_path).encode("utf-8")
                    elif stat.S_ISREG(metadata.st_mode):
                        working_data = working_path.read_bytes()
                    else:
                        continue
                    for match in PATTERN.finditer(working_data):
                        line = working_data.count(b"\n", 0, match.start()) + 1
                        findings.add(f"{relative}:{line}")
    if batch.returncode:
        raise subprocess.CalledProcessError(batch.returncode, batch.args)
    if findings:
        print("possible committed secret detected:", file=sys.stderr)
        print("\n".join(sorted(findings)), file=sys.stderr)
        return 1
    print("OK: no high-confidence secret material in tracked files")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
