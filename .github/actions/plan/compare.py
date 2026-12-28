#!/usr/bin/env python3
"""Compare complete GitHub jobs exports for successful old and parallel CI attempts."""
import argparse
from collections import Counter
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import sys

from plan import load_json, load_plan, validate_and_expand


def summarize(export, ceiling=None):
    jobs = export["jobs"]
    if not isinstance(jobs, list) or not jobs or type(export["total_count"]) is not int or export["total_count"] != len(jobs):
        raise ValueError("need every job for one attempt")
    first = jobs[0]
    identity = first["run_id"], first["run_attempt"], first["head_sha"]
    if not re.fullmatch("[0-9a-f]{40}", identity[2]) or identity[2] == "0" * 40:
        raise ValueError("invalid revision")
    ids = set()
    starts, ends = [], []
    durations = []
    now = datetime.now(timezone.utc)
    for job in jobs:
        if any(type(job[key]) is not int or job[key] <= 0 for key in ("id", "run_id", "run_attempt")):
            raise ValueError("invalid job identity")
        if job["id"] in ids or (job["run_id"], job["run_attempt"], job["head_sha"]) != identity:
            raise ValueError("duplicate job or mixed run, attempt or revision")
        ids.add(job["id"])
        if job["status"] != "completed" or job["conclusion"] != "success":
            raise ValueError("expected completed successful jobs")
        start, end = (datetime.fromisoformat(job[key]) for key in ("started_at", "completed_at"))
        if not start.tzinfo or not end.tzinfo or not start <= end <= now:
            raise ValueError("invalid execution interval")
        seconds = (end - start).total_seconds()
        if ceiling is not None and seconds > ceiling:
            raise ValueError("job exceeded the plan timeout")
        starts.append(start)
        ends.append(end)
        durations.append(seconds)
    result = {"job_count": len(jobs), "job_minutes": sum(durations) / 60,
              "wall_seconds": (max(ends) - min(starts)).total_seconds(), "longest_seconds": max(durations)}
    if ceiling is not None:
        result["shard_seconds"] = {job["name"]: seconds for job, seconds in zip(jobs, durations)
                                   if job["name"] != "plan"}
    return result


def compare(plan, previous, parallel):
    matrix, _ = validate_and_expand(plan, "full")
    old = summarize(previous)
    new = summarize(parallel, plan["max_job_minutes"] * 60)
    before, after = previous["jobs"][0], parallel["jobs"][0]
    if before["run_id"] == after["run_id"] or before["head_sha"] != after["head_sha"]:
        raise ValueError("need two distinct runs of the same revision")
    if not {job["id"] for job in previous["jobs"]}.isdisjoint(job["id"] for job in parallel["jobs"]):
        raise ValueError("a job cannot belong to both runs")
    expected = ["plan", *(f"{r['task']} {r['shard']}/{r['shards']}" for r in matrix["include"])]
    if Counter(job["name"] for job in parallel["jobs"]) != Counter(expected):
        raise ValueError("parallel jobs must cover the planner and each full shard exactly once")
    return {"previous": old, "parallel": new}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("previous", type=Path)
    parser.add_argument("parallel", type=Path)
    args = parser.parse_args()
    try:
        result = compare(load_plan(args.plan), load_json(args.previous), load_json(args.parallel))
        print(json.dumps(result, sort_keys=True))
    except (OSError, ValueError, KeyError, TypeError, OverflowError) as error:
        print(f"Invalid CI evidence: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
