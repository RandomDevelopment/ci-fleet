#!/usr/bin/env python3
"""Read GitHub runner-group policy and exact-attempt job evidence."""

import argparse
from dataclasses import dataclass
from datetime import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import time

from endpoint_snapshot_store import StoreError, decode_json


HOST = "api.github.com"
PAGE_SIZE = 100
MAX_PAGES = 100
MAX_BODY = 2 * 1024 * 1024
MAX_AGE = 300
SOURCE = "github_runner_groups_rest"
ORG = re.compile(r"[a-z0-9][a-z0-9-]{0,38}", re.IGNORECASE | re.ASCII)
SLUG = re.compile(r"[a-z0-9][a-z0-9-]{0,62}")
COMMIT = re.compile(r"[0-9a-f]{40}")
TOKEN = re.compile(r"[A-Za-z0-9_.-]+")
REPOSITORY = re.compile(ORG.pattern + r"/[A-Za-z0-9_.-]{1,100}", re.IGNORECASE | re.ASCII)
NEXT_LINK = re.compile(r'<([^<>]+)>;\s*rel\s*=\s*"next"\s*(?:,|$)')
MISMATCHES = {
    "organization_mismatch", "runner_group_mismatch", "visibility_not_selected",
    "public_repositories_allowed", "workflow_restriction_mismatch",
    "selected_public_repository", "repositories_missing", "repositories_extra",
}
FAILURES = {
    "credential_missing", "invalid_credential", "permission_denied", "rate_limited", "api_failure", "api_timeout",
    "not_found", "invalid_response", "incomplete_pagination", "policy_changed_during_read",
    "invalid_report", "invalid_clock",
}
JOB_STATES = {"queued", "in_progress", "completed", "waiting", "requested", "pending"}
CONCLUSIONS = {
    "success", "failure", "neutral", "cancelled", "skipped", "timed_out",
    "action_required", "stale", "startup_failure",
}


class ObservationError(ValueError):
    pass


def matches(pattern, value):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def positive(value):
    return type(value) is int and 0 < value < 2**63


def is_repository(value):
    return matches(REPOSITORY, value) and value.split("/")[1] not in {".", ".."}


def document(body, reason):
    try:
        return decode_json(body, max_bytes=MAX_BODY)
    except StoreError:
        raise ObservationError(reason) from None


class GitHubRead:
    def __init__(self, token):
        self.token = token
        self.deadline = time.monotonic() + 60

    def __call__(self, path):
        if not self.token:
            raise ObservationError("credential_missing")
        if not matches(TOKEN, self.token):
            raise ObservationError("invalid_credential")
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise ObservationError("api_timeout")
        # Bound the whole transfer, including a stalled native DNS resolver.
        command = [
            "curl", "--disable", "--silent", "--noproxy", "*", "--proto", "=https",
            "--request", "GET", "--connect-timeout", "10", "--max-filesize", str(MAX_BODY),
            "--header", "Accept: application/vnd.github+json",
            "--header", "X-GitHub-Api-Version: 2022-11-28",
            "--header", "Cache-Control: no-cache",
            "--user-agent", "ci-fleet-admission-observer",
            "--config", "-", "--write-out", "\x1e%{http_code}\\n%{header_json}",
            f"https://{HOST}{path}",
        ]
        try:
            result = subprocess.run(
                command, input=f'header = "Authorization: Bearer {self.token}"\n'.encode("ascii"),
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=remaining, env={"PATH": os.defpath},
            )
        except subprocess.TimeoutExpired:
            raise ObservationError("api_timeout") from None
        except OSError:
            raise ObservationError("api_failure") from None
        if result.returncode == 28 or time.monotonic() >= self.deadline:
            raise ObservationError("api_timeout")
        if result.returncode == 63:
            raise ObservationError("invalid_response")
        if result.returncode != 0:
            raise ObservationError("api_failure")
        try:
            body, metadata = result.stdout.rsplit(b"\x1e", 1)
            status, raw_headers = metadata.split(b"\n", 1)
        except ValueError:
            raise ObservationError("invalid_response") from None
        headers = document(raw_headers, "invalid_response")
        links, limits, retry = (headers.get(name, []) for name in ("link", "x-ratelimit-remaining", "retry-after"))
        if any(not isinstance(values, list) or any(not isinstance(value, str) for value in values)
               for values in (links, limits, retry)):
            raise ObservationError("invalid_response")
        if status == b"200":
            return document(body, "invalid_response"), ", ".join(links)
        if status == b"429" or status == b"403" and (
            "0" in limits or any(retry) or b"rate limit" in body[:4096].lower()
        ):
            raise ObservationError("rate_limited")
        if status in {b"401", b"403"}:
            raise ObservationError("permission_denied")
        if status == b"404":
            raise ObservationError("not_found")
        raise ObservationError("api_failure")


@dataclass(frozen=True)
class Policy:
    commit: str
    pool: str
    organization: str
    group: str
    group_id: int
    repositories: frozenset
    routing_labels: tuple

    def identity(self):
        return {"commit": self.commit, "pool": self.pool, "organization": self.organization,
                "group": self.group, "group_id": self.group_id}


def desired_policy(config, commit, pool, group_id):
    try:
        organization = config["organization"]["slug"]
        settings = config["runner_pools"][pool]
        group = settings["runner_group"]
        repositories = settings["allowed_repositories"]
        if (type(config["schema_version"]) is int and config["schema_version"] == 3
                and matches(COMMIT, commit) and commit != "0" * 40 and matches(SLUG, pool)
                and matches(ORG, organization) and matches(SLUG, group) and group != "default"
                and positive(group_id) and settings["public_repositories"] is False
                and isinstance(repositories, list) and repositories and all(map(is_repository, repositories))):
            names = frozenset(name.lower() for name in repositories)
            if len(names) == len(repositories):
                labels = settings.get("routing_labels")
                return Policy(commit, pool, organization.lower(), group, group_id, names,
                              tuple(labels) if isinstance(labels, list) else ())
    except (KeyError, TypeError):
        pass
    raise ObservationError("invalid_desired_policy")


def load_policy(repository, commit, pool, group_id):
    if not matches(COMMIT, commit) or commit == "0" * 40:
        raise ObservationError("invalid_desired_policy")
    git = ["git", "--no-replace-objects", "-C", str(repository)]
    env = {"PATH": os.defpath, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
           "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""}
    try:
        def read_git(*args):
            return subprocess.check_output(git + list(args), env=env, stderr=subprocess.DEVNULL, timeout=5)

        if read_git("cat-file", "-t", commit).strip() != b"commit":
            raise ObservationError("invalid_desired_policy")
        mode, kind, blob = read_git("ls-tree", commit, "--", "fleet.json").split()[:3]
        if mode not in (b"100644", b"100755") or kind != b"blob":
            raise ObservationError("invalid_desired_policy")
        path = blob.decode("ascii")
        if int(read_git("cat-file", "-s", path)) > MAX_BODY:
            raise ObservationError("invalid_desired_policy")
        config = read_git("cat-file", "blob", path)
    except (OSError, subprocess.SubprocessError, ValueError):
        raise ObservationError("invalid_desired_policy") from None
    return desired_policy(document(config, "invalid_desired_policy"), commit, pool, group_id)


def page_items(get, path, key):
    items = {}
    expected = None
    for page in range(1, MAX_PAGES + 1):
        data, link = get(f"{path}?per_page={PAGE_SIZE}&page={page}")
        total, values = data.get("total_count"), data.get(key)
        if (type(total) is not int or not 0 <= total <= PAGE_SIZE * MAX_PAGES
                or expected not in (None, total) or not isinstance(values, list) or len(values) > PAGE_SIZE):
            raise ObservationError("incomplete_pagination")
        expected = total
        for value in values:
            item_id = value.get("id") if isinstance(value, dict) else None
            if not positive(item_id):
                raise ObservationError("invalid_response")
            if item_id in items:
                raise ObservationError("incomplete_pagination")
            items[item_id] = value
        next_links = NEXT_LINK.findall(link)
        if re.search(r'\brel\s*=\s*"?next\b', link) and not next_links:
            break
        if len(items) == total and not next_links:
            return items
        if len(items) >= total or not values or len(next_links) != 1:
            break
        # Use our own org/repo-scoped path. Never follow a Link with credentials.
        next_page = re.search(r"[?&]page=([0-9]+)(?:&|$)", next_links[0])
        if not next_page or next_page[1] != str(page + 1):
            break
    raise ObservationError("incomplete_pagination")


def group_fields(value):
    fields = ("id", "name", "default", "inherited", "visibility", "allows_public_repositories",
              "restricted_to_workflows")
    if (not positive(value.get("id")) or not isinstance(value.get("name"), str)
            or not isinstance(value.get("visibility"), str)
            or any(type(value.get(key)) is not bool for key in fields if key not in ("id", "name", "visibility"))):
        raise ObservationError("invalid_response")
    return {key: value[key] for key in fields}


def compare_policy(policy, get):
    org_path = f"/orgs/{policy.organization}"
    organization, _ = get(org_path)
    login = organization.get("login")
    if not matches(ORG, login):
        raise ObservationError("invalid_response")
    if login.lower() != policy.organization:
        return ["organization_mismatch"], {}
    path = f"{org_path}/actions/runner-groups/{policy.group_id}"
    group = group_fields(get(path)[0])
    if group["id"] != policy.group_id or group["name"] != policy.group or group["default"] or group["inherited"]:
        return ["runner_group_mismatch"], {}

    reasons = []
    if group["allows_public_repositories"]:
        reasons.append("public_repositories_allowed")
    if group["restricted_to_workflows"]:
        reasons.append("workflow_restriction_mismatch")
    if group["visibility"] != "selected":
        return [*reasons, "visibility_not_selected"], {}

    repositories = set()
    selected = page_items(get, f"{path}/repositories", "repositories")
    for repository in selected.values():
        name = repository.get("full_name")
        if not is_repository(name) or type(repository.get("private")) is not bool:
            raise ObservationError("invalid_response")
        repositories.add(name.lower())
    if len(selected) != len(repositories):
        raise ObservationError("incomplete_pagination")
    if group != group_fields(get(path)[0]):
        raise ObservationError("policy_changed_during_read")

    missing = len(policy.repositories - repositories)
    extra = len(repositories - policy.repositories)
    if missing:
        reasons.append("repositories_missing")
    if extra:
        reasons.append("repositories_extra")
    if any(not repository["private"] for repository in selected.values()):
        reasons.append("selected_public_repository")
    return reasons, {"missing_count": missing, "extra_count": extra}


def admission_report(policy, observed_at, status, reasons, **counts):
    return {"schema_version": 1, "source": SOURCE, "desired": policy.identity() if policy else None,
            "observed_at": observed_at, "status": status, "reasons": reasons, **counts}


def observe_policy(policy, get, *, clock):
    started = clock()
    try:
        reasons, counts = compare_policy(policy, get)
    except ObservationError as error:
        return admission_report(policy, started, "unavailable", [str(error)])
    report = admission_report(policy, started, "mismatch" if reasons else "match", reasons, **counts)
    return replay_policy(policy, report, clock())


def replay_policy(policy, prior, now):
    fields = {"schema_version", "source", "desired", "observed_at", "status", "reasons"}
    count_fields = {"missing_count", "extra_count"}
    status, reasons, observed = prior.get("status"), prior.get("reasons"), prior.get("observed_at")
    if (not fields <= prior.keys() <= fields | count_fields or type(prior["schema_version"]) is not int
            or prior["schema_version"] != 1 or prior["source"] != SOURCE
            or prior["desired"] != policy.identity() or not positive(observed)
            or not isinstance(reasons, list) or any(not isinstance(reason, str) for reason in reasons)):
        return admission_report(policy, now, "unavailable", ["invalid_report"])
    counts = {key: prior[key] for key in prior.keys() & count_fields}
    if (status == "unavailable" and len(reasons) == 1 and reasons[0] in FAILURES and not counts
            or status == "stale" and reasons == ["observation_expired"] and not counts):
        return prior
    membership_unobserved = {"organization_mismatch", "runner_group_mismatch", "visibility_not_selected"}
    if (status != ("mismatch" if reasons else "match") or not set(reasons) <= MISMATCHES
            or counts.keys() != (set() if set(reasons) & membership_unobserved else count_fields)):
        return admission_report(policy, now, "unavailable", ["invalid_report"])
    for key, reason in (("missing_count", "repositories_missing"), ("extra_count", "repositories_extra")):
        count = counts.get(key, 0)
        if (type(count) is not int or not 0 <= count <= PAGE_SIZE * MAX_PAGES
                or bool(count) != (reason in reasons)):
            return admission_report(policy, now, "unavailable", ["invalid_report"])
    if observed > now:
        return admission_report(policy, observed, "unavailable", ["invalid_clock"])
    if now - observed >= MAX_AGE:
        return admission_report(policy, observed, "stale", ["observation_expired"])
    return prior


def job_time(value, now):
    try:
        timestamp = datetime.fromisoformat(value)
        seconds = int(timestamp.timestamp()) if timestamp.tzinfo is not None else 0
    except (TypeError, ValueError, OverflowError, OSError):
        seconds = 0
    if not 0 < seconds <= now:
        raise ObservationError("invalid_response")
    return seconds


def job_evidence(job, run, attempt, group_id, label, now):
    if (not positive(job.get("run_id")) or job["run_id"] != run
            or "run_attempt" in job and (not positive(job["run_attempt"]) or job["run_attempt"] != attempt)):
        raise ObservationError("job_identity_mismatch")
    status, conclusion = job.get("status"), job.get("conclusion")
    head, labels = job.get("head_sha"), job.get("labels")
    if (not isinstance(status, str) or status not in JOB_STATES or
            not matches(COMMIT, head) or head == "0" * 40 or not isinstance(labels, list)
            or any(not isinstance(value, str) for value in labels) or
            (status == "completed" and (not isinstance(conclusion, str) or conclusion not in CONCLUSIONS)) or
            (status != "completed" and conclusion is not None)):
        raise ObservationError("invalid_response")
    if not {"runner_id", "runner_group_id", "completed_at"} <= job.keys():
        raise ObservationError("invalid_response")
    runner, group = job["runner_id"], job["runner_group_id"]
    if any(value is not None and (type(value) is not int or value != 0 and not positive(value))
           for value in (runner, group)):
        raise ObservationError("invalid_response")
    result = {"status": status, "head_sha": head, "has_expected_label": any(value.lower() == label for value in labels),
              "only_expected_label": len(labels) == 1 and labels[0].lower() == label}
    if job.get("created_at") is not None:
        result["created_at"] = job_time(job["created_at"], now)
    created = result.get("created_at", 0)
    if runner and group:
        result["assignment"] = "expected_group" if group == group_id else "other_group"
    elif not runner and not group:
        result["assignment"] = "unassigned"
    else:
        result["assignment"] = "unknown"
    if status == "completed":
        completed = job_time(job["completed_at"], now)
        if completed < created:
            raise ObservationError("invalid_response")
        result.update(completed_at=completed, conclusion=conclusion)
    elif job["completed_at"] is not None:
        raise ObservationError("invalid_response")
    if result["assignment"] == "expected_group":
        result["runner_id"] = runner
        if status in {"in_progress", "completed"}:
            started = job_time(job.get("started_at"), now)
            if not created <= started <= result.get("completed_at", now):
                raise ObservationError("invalid_response")
            result["started_at"] = started
    return result


def observe_job(get, repository, run, attempt, job_id, group_id, label, *, clock):
    observed = clock()
    if (not is_repository(repository) or not matches(SLUG, label)
            or not all(map(positive, (run, attempt, job_id, group_id)))):
        return {"status": "unavailable", "reason": "invalid_job_target"}
    report = {"schema_version": 1, "source": "github_attempt_jobs_rest", "expected_group_id": group_id,
              "observed_at": observed, "repository": repository.lower(), "expected_label": label,
              "run_id": run, "run_attempt": attempt, "job_id": job_id}
    path = f"/repos/{repository.lower()}/actions/runs/{run}/attempts/{attempt}/jobs"
    try:
        jobs = page_items(get, path, "jobs")
        if job_id not in jobs:
            raise ObservationError("job_not_in_attempt")
        now = clock()
        if now < observed:
            raise ObservationError("invalid_clock")
        return {**report, "status": "observed", "job": job_evidence(jobs[job_id], run, attempt, group_id, label, now)}
    except ObservationError as error:
        return {**report, "status": "unavailable", "reason": str(error)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    admission = commands.add_parser("admission", help="compare a reviewed pool with GitHub")
    admission.add_argument("--config-repo", required=True, type=Path)
    admission.add_argument("--commit", required=True)
    admission.add_argument("--pool", required=True)
    admission.add_argument("--group-id", required=True, type=int)
    admission.add_argument("--report", type=Path, help="evaluate a previously saved trusted observation offline")
    job = commands.add_parser("job", help="read one exact GitHub run attempt job")
    job.add_argument("--repository", required=True)
    job.add_argument("--label", required=True)
    for arg in ("run", "attempt", "job-id", "group-id"):
        job.add_argument("--" + arg, required=True, type=int)

    args = parser.parse_args()
    clock = lambda: int(time.time())
    if args.command == "admission":
        policy = None
        try:
            policy = load_policy(args.config_repo, args.commit, args.pool, args.group_id)
            if args.report:
                with args.report.open("rb") as saved:
                    prior = document(saved.read(MAX_BODY + 1), "invalid_report")
                result = replay_policy(policy, prior, clock())
            else:
                result = observe_policy(policy, GitHubRead(os.environ.get("CI_FLEET_OBSERVATION_TOKEN")), clock=clock)
        except (ObservationError, OSError) as error:
            reason = str(error) if isinstance(error, ObservationError) else "invalid_report"
            result = admission_report(policy, clock(), "unavailable", [reason])
    else:
        result = observe_job(GitHubRead(os.environ.get("CI_FLEET_OBSERVATION_TOKEN")), args.repository, args.run,
                             args.attempt, args.job_id, args.group_id, args.label, clock=clock)
    print(json.dumps(result, sort_keys=True))
    return 0 if result["status"] in {"match", "observed"} else 1


if __name__ == "__main__":
    raise SystemExit(main())
