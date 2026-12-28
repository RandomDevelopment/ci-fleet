#!/usr/bin/env python3
"""Verify selected ci-fleet commits and manifests against independent policy, offline."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

# Import the pinned verifier's siblings even under isolated Python.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from desired_state import COMMIT_SHA, parse_engine_capabilities, parse_unique_json
from local_validate import git_environment


ORIGIN = re.compile(
    rb"(?:https://|ssh://git@)github\.com/RandomDevelopment/ci-fleet(?:\.git)?/?"
    rb"|git@github\.com:RandomDevelopment/ci-fleet\.git"
)
MANIFEST = "engine-capabilities.json"


def _git(repository: Path, *args: str) -> bytes:
    env = git_environment({"PATH": os.defpath})
    env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="")
    try:
        return subprocess.check_output(
            ["git", "-C", str(repository), "-c", "core.commitGraph=false", *args],
            env=env, stderr=subprocess.DEVNULL,
        )
    except (OSError, subprocess.CalledProcessError):
        raise ValueError("engine Git history or object lookup failed") from None


def _oid(value: object) -> bool:
    return isinstance(value, str) and bool(COMMIT_SHA.fullmatch(value)) and value != "0" * 40


def verify_ancestry(repository: Path, approved_refs: list[str]) -> str:
    """Require every approved object to be a commit in the complete origin/main history."""
    if (not isinstance(approved_refs, list) or not approved_refs or not all(map(_oid, approved_refs))
            or len(set(approved_refs)) != len(approved_refs)):
        raise ValueError("approved_refs must contain distinct nonzero full commit SHAs")
    origin = _git(repository, "config", "--local", "-z", "--get-all", "remote.origin.url").removesuffix(b"\0")
    if not ORIGIN.fullmatch(origin) or _git(repository, "remote", "get-url", "--all", "origin") != origin + b"\n":
        raise ValueError("expected the canonical ci-fleet origin")
    if (_git(repository, "rev-parse", "--is-shallow-repository") != b"false\n"
            or _git(repository, "rev-parse", "--show-prefix") != b"\n"):
        raise ValueError("expected the root of a complete engine repository")
    head = _git(repository, "show-ref", "--verify", "--hash", "refs/remotes/origin/main").decode("ascii").strip()
    if not _oid(head) or _git(repository, "cat-file", "-t", head) != b"commit\n":
        raise ValueError("invalid origin/main commit")
    # A partial clone can be non-shallow. Require the reachable objects without fetching.
    _git(repository, "rev-list", "--objects", "--quiet", "--missing=error", head, "--")
    merged = set(_git(repository, "rev-list", head, "--").decode("ascii").splitlines())
    if not merged.issuperset(approved_refs):
        raise ValueError("approved engine commit is missing from origin/main history")
    return head


def _object(repository: Path, kind: str, oid: str) -> bytes:
    raw = _git(repository, "cat-file", kind, oid)
    if hashlib.sha1(f"{kind} {len(raw)}\0".encode() + raw).hexdigest() != oid:
        raise ValueError(f"engine {kind} identity mismatch")
    return raw


def _manifest(repository: Path, ref: str, pins: dict) -> dict:
    tree, blob = pins["tree"], pins["manifest_blob"]
    if not _object(repository, "commit", ref).startswith(f"tree {tree}\n".encode()):
        raise ValueError("engine tree does not match the approved commit")
    _object(repository, "tree", tree)
    entry = _git(repository, "ls-tree", "-z", tree, "--", MANIFEST)
    if entry != f"100644 blob {blob}\t{MANIFEST}\0".encode():
        raise ValueError("missing or substituted engine manifest entry")
    raw = _object(repository, "blob", blob)
    if hashlib.sha256(raw).hexdigest() != pins["manifest_sha256"]:
        raise ValueError("engine manifest SHA-256 mismatch")
    return {**pins, "manifest_mode": "100644", "capabilities": parse_engine_capabilities(raw)}


def selected_engines(fleet: dict) -> set[str]:
    """Extract requests only. The caller still validates the full desired state."""
    if (not isinstance(fleet, dict) or type(fleet.get("schema_version")) is not int or fleet["schema_version"] != 3
            or not isinstance(fleet.get("organization"), dict)
            or fleet["organization"].get("delivery_engine") != "RandomDevelopment/ci-fleet"
            or not isinstance(fleet.get("controllers"), dict) or not fleet["controllers"]):
        raise ValueError("expected schema-v3 controllers for the fixed ci-fleet repository")
    selected = set()
    for controller in fleet["controllers"].values():
        if not isinstance(controller, dict) or not _oid(controller.get("engine_ref")):
            raise ValueError("controller engine_ref must be a nonzero full commit SHA")
        selected.add(controller["engine_ref"])
    return selected


def resolve(repository: Path, fleet: dict, *, trusted_policy: dict) -> dict:
    """Read policy from the trusted caller, never from a controller or selected commit."""
    if (not isinstance(trusted_policy, dict) or set(trusted_policy) != {"schema_version", "approved_refs", "contracts"}
            or type(trusted_policy["schema_version"]) is not int or trusted_policy["schema_version"] != 1
            or not isinstance(trusted_policy["contracts"], dict)):
        raise ValueError("invalid engine verification policy")
    contracts = trusted_policy["contracts"]
    for ref, pins in contracts.items():
        if (not _oid(ref) or not isinstance(pins, dict) or set(pins) != {"tree", "manifest_blob", "manifest_sha256"}
                or not _oid(pins["tree"]) or not _oid(pins["manifest_blob"])
                or not isinstance(pins["manifest_sha256"], str)
                or not re.fullmatch("[0-9a-f]{64}", pins["manifest_sha256"])):
            raise ValueError("invalid engine contract pins")
    selected = selected_engines(fleet)
    head = verify_ancestry(repository, trusted_policy["approved_refs"])
    if not selected.issubset(trusted_policy["approved_refs"]) or not selected.issubset(contracts):
        raise ValueError("each selected engine needs independent approval and an exact contract")
    records = {ref: _manifest(repository, ref, contracts[ref]) for ref in sorted(selected)}
    return {"merged_head": head, "selected": records}


def _document(path: Path, name: str) -> dict:
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
            if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                raise ValueError
            return parse_unique_json(source.read())
    except (OSError, ValueError, RecursionError):
        raise ValueError(f"expected a regular {name} file with valid JSON and unique keys") from None


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--repository", type=Path, required=True, help="independently provisioned ci-fleet Git repository")
    parser.add_argument("--trusted-policy", type=Path, required=True, help="protected approval and contract JSON")
    parser.add_argument("--fleet", type=Path, required=True, help="candidate fleet.json")
    args = parser.parse_args()
    try:
        policy = _document(args.trusted_policy, "policy")
        result = resolve(args.repository, _document(args.fleet, "fleet"), trusted_policy=policy)
    except ValueError as error:
        parser.exit(1, f"error: {error}\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
