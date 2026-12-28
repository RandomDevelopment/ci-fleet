#!/usr/bin/env python3
"""Check ordinary CI permissions, secrets, timeouts, matrix concurrency and workflow pins."""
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
        if (not isinstance(key, yaml.ScalarNode)
                or key.tag not in ("tag:yaml.org,2002:str", "tag:yaml.org,2002:bool")
                or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", key.value)):
            raise ValueError(f"{path} requires literal ASCII keys")
        name = key.value.lower()
        if name in result:
            raise ValueError(f"{path} has duplicate or ambiguous keys")
        result[name] = value
    return result


def check_permissions(node, path: str) -> None:
    if isinstance(node, yaml.ScalarNode):
        if node.tag != "tag:yaml.org,2002:str" or node.value != "read-all":
            raise ValueError(f"{path} must be read-all or a mapping of read or none")
        return
    for scope, grant in fields(node, path).items():
        if (not isinstance(grant, yaml.ScalarNode) or grant.tag != "tag:yaml.org,2002:str"
                or grant.value not in ("read", "none")):
            raise ValueError(f"{path}.{scope} must be read or none")


def task_matrix(matrix, path: str) -> bool:
    # A planner expression hides the task and shard fields until dispatch.
    if not isinstance(matrix, yaml.MappingNode):
        return True
    axes = fields(matrix, path)
    if "task" in axes or "include" not in axes:
        return "task" in axes
    rows = axes["include"]
    return not isinstance(rows, yaml.SequenceNode) or any(
        "task" in fields(row, f"{path}.include") for row in rows.value
    )


def check_workflow(source: str | bytes) -> None:
    try:
        workflow = yaml.compose(source, Loader=yaml.SafeLoader)
    except (yaml.YAMLError, RecursionError) as exc:
        raise ValueError("expected a single valid YAML workflow") from exc
    root = fields(workflow, "workflow")
    if "permissions" in root:
        check_permissions(root["permissions"], "workflow.permissions")
    jobs = fields(root.get("jobs"), "jobs")
    if not jobs:
        raise ValueError("expected at least one job")
    for name, node in jobs.items():
        job = fields(node, name)
        if "permissions" in job:
            check_permissions(job["permissions"], f"{name}.permissions")
        elif "permissions" not in root:
            raise ValueError(f"{name}: set explicit permissions on the workflow or job")
        if "secrets" in job:
            if "uses" not in job:
                raise ValueError(f"{name}.secrets requires a reusable workflow call")
            for value in fields(job["secrets"], f"{name}.secrets").values():
                if not isinstance(value, yaml.ScalarNode) or value.tag != "tag:yaml.org,2002:str":
                    raise ValueError(f"{name}.secrets requires named string values")
        strategy = fields(job["strategy"], f"{name}.strategy") if "strategy" in job else {}
        if "max-parallel" in strategy:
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
        if "matrix" in strategy and limit.value != "5" and task_matrix(strategy["matrix"], f"{name}.strategy.matrix"):
            raise ValueError(f"{name}.timeout-minutes must be 5 for task or generated matrices")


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
