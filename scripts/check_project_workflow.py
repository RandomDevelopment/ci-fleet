#!/usr/bin/env python3
"""Check ordinary CI job timeouts, matrix concurrency and reusable workflow pins."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys

import yaml

WORKFLOW = r"\.github/workflows/[a-zA-Z0-9_.-]+\.ya?ml"
LOCAL = re.compile(r"\./" + WORKFLOW)
REMOTE = re.compile(r"[a-zA-Z0-9-]+/(?!\.{1,2}/)[a-zA-Z0-9_.-]+/" + WORKFLOW + r"@(?!0{40}$)[0-9a-f]{40}")


def fields(node, path: str) -> dict:
    # Inspect YAML nodes before a loader can merge duplicate keys or turn
    # distinct job IDs such as "on" and "yes" into the same boolean key.
    if not isinstance(node, yaml.MappingNode) or node.tag != "tag:yaml.org,2002:map":
        raise ValueError(f"{path} must be a mapping")
    result = {}
    for key, value in node.value:
        if (not isinstance(key, yaml.ScalarNode) or key.tag not in ("tag:yaml.org,2002:str", "tag:yaml.org,2002:bool")
                or not key.value or "${{" in key.value or key.value == "<<"):
            raise ValueError(f"{path} requires literal keys")
        name = key.value.casefold()
        if name in result:
            raise ValueError(f"{path} has duplicate or ambiguous keys")
        result[name] = value
    return result


def check_workflow(source: str | bytes) -> None:
    try:
        workflow = yaml.compose(source, Loader=yaml.SafeLoader)
    except (yaml.YAMLError, RecursionError) as exc:
        raise ValueError("expected a single valid YAML workflow") from exc
    jobs = fields(fields(workflow, "workflow").get("jobs"), "jobs")
    if not jobs:
        raise ValueError("expected at least one job")
    for name, node in jobs.items():
        if not re.fullmatch(r"[a-z_][a-z0-9_-]*", name):
            raise ValueError("invalid job ID")
        job = fields(node, name)
        if "strategy" in job and "max-parallel" in fields(job["strategy"], f"{name}.strategy"):
            raise ValueError(f"{name}: omit strategy.max-parallel so the pool controls concurrency")
        if "uses" in job:
            ref = job["uses"]
            if (not isinstance(ref, yaml.ScalarNode) or ref.tag != "tag:yaml.org,2002:str"
                    or not (LOCAL.fullmatch(ref.value) or REMOTE.fullmatch(ref.value))):
                raise ValueError(f"{name}.uses requires a local workflow or a full nonzero commit pin")
            if job.keys() & {"steps", "runs-on", "timeout-minutes"}:
                raise ValueError(f"{name}: cannot mix a workflow call with execution fields")
            continue
        limit = job.get("timeout-minutes")
        if (not isinstance(limit, yaml.ScalarNode) or limit.tag != "tag:yaml.org,2002:int"
                or not re.fullmatch("[1-5]", limit.value)):
            raise ValueError(f"{name}.timeout-minutes must be a literal integer from 1 to 5")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workflows", type=Path, nargs="+")
    args = parser.parse_args()
    for path in args.workflows:
        try:
            if not path.is_file() or path.is_symlink():
                raise ValueError("expected a regular workflow file")
            check_workflow(path.read_bytes())
        except (OSError, ValueError) as exc:
            print(f"ERROR: {path}: {exc}", file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
