#!/usr/bin/env python3
"""Conventional Commits 1.0.0 + Semantic Versioning 2.0.0 enforcement for ci-fleet.

This validator covers the contributor-facing commit/PR-title contract. It is
intentionally dependency-free (stdlib only) and deterministic so it can run in
any environment that has Python 3.7+.

Responsibilities:
  * validate one or more commit messages against Conventional Commits 1.0.0
  * validate a PR title as a single conventional commit subject
  * validate SemVer 2.0.0 version strings (with optional leading "v")
  * suggest the next SemVer bump from a commit range (release gate helper)

It does NOT write or publish versions. The project is pre-1.0 (0.y.z); see
docs/CONTRIBUTING.md for the release gate and the meaning of 0.y.z.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from typing import Iterable

# ---------------------------------------------------------------------------
# Conventional Commits 1.0.0 grammar
#
#   <type>[optional scope][!]: <description>
#
#   body?  (blank line separator)
#   footer*  (token: value, or "BREAKING CHANGE: ...")
#
# The project-approved type set (lowercase, as used across the existing history):
ALLOWED_TYPES = frozenset({
    "build",
    "chore",
    "ci",
    "docs",
    "feat",
    "fix",
    "perf",
    "refactor",
    "revert",
    "style",
    "test",
})

# A scope is optional and nested in parentheses. docs/CONTRIBUTING.md requires
# lowercase ASCII scope components; allow hyphens, underscores, and digits
# inside a component but never uppercase letters or spaces.
SCOPE = r"[a-z0-9_-]+(?:/[a-z0-9_-]+)*"
SUBJECT = r"^(.{1,100})$"
FOOTER_TOKEN = r"[A-Z][A-Z0-9_]+"
FOOTER_VALUE = r"[^\n]+"
# "BREAKING CHANGE:" and "BREAKING-CHANGE:" must be exactly uppercase (CC 1.0.0).
BREAKING_HEADER = "BREAKING CHANGE:"
BREAKING_HEADER_ALT = "BREAKING-CHANGE:"
# Trailers use the "Token: value" form.
FOOTER_LINE = re.compile(rf"^{FOOTER_TOKEN}: {FOOTER_VALUE}$")

# Full conventional-commit header regex (not multiline; applied per message).
# Requires exactly one space after the colon and a description beginning with
# a lowercase letter, per CC 1.0.0 and docs/CONTRIBUTING.md.
CONVENTIONAL_HEADER = re.compile(
    r"^(" + "|".join(sorted(ALLOWED_TYPES)) + r")(?:\(" + SCOPE + r"\))?" + r"(!)?: [a-z].*$",
    re.UNICODE,
)

# Git trailers (e.g. "Reviewed-by: ...", "Signed-off-by: ...") and the
# BREAKING CHANGE / BREAKING-CHANGE trailer. Trailers are optional.
#
# Trailer tokens contain one or more alphanumerics, with inner hyphens permitted.
# This accepts conventional trailers like "Reviewed-by" and "Co-authored-by"
# that the uppercase-only FOOTER_TOKEN class would reject, so a footer block
# beginning with them is still recognized as footers by has_breaking_change().
TRAILER_TOKEN_RE = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?")
TRAILER_RE = re.compile(
    r"^(?:" + TRAILER_TOKEN_RE.pattern + r"(?:: | #)" + FOOTER_VALUE + r"|"
    + re.escape(BREAKING_HEADER) + r" " + FOOTER_VALUE + r"|"
    + re.escape(BREAKING_HEADER_ALT) + r" " + FOOTER_VALUE + r")$"
)

# Only real merge commits are exempt; reverts use the conventional grammar.
MERGE_RE = re.compile(r"^Merge ", re.IGNORECASE)


def is_true_merge_commit(sha: str, workspace: str = ".") -> bool:
    """Return True if the commit is a true merge commit (has 2+ parents)."""
    result = subprocess.run(
        ["git", "-C", workspace, "rev-list", "--parents", "-n", "1", sha],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    if result.returncode != 0:
        return False
    parts = result.stdout.strip().split()
    # First part is the commit SHA, rest are parents
    return len(parts) >= 3  # commit SHA + at least 2 parents

# ---------------------------------------------------------------------------
# Semantic Versioning 2.0.0
#
#   <major>.<minor>.<patch>[-<prerelease>][+<build>]
#   major, minor, patch are non-negative integers without leading zeroes.
#   prerelease: dot-separated identifiers of [0-9A-Za-z-].
#   build:      dot-separated identifiers of [0-9A-Za-z-].
#
# An optional leading "v" is permitted as a tag decoration; the version payload
# itself must be valid SemVer.
SEMVER_RE = re.compile(
    r"^v?"
    r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-((?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?"
    r"(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)


def is_semver(value: str) -> bool:
    """Return True when `value` is a valid SemVer 2.0.0 string."""
    return SEMVER_RE.fullmatch(value) is not None


def parse_version(value: str) -> tuple[int, int, int] | None:
    """Return (major, minor, patch) for a valid SemVer string, else None."""
    match = SEMVER_RE.fullmatch(value)
    if match is None:
        return None
    major, minor, patch = match.group(1), match.group(2), match.group(3)
    return int(major), int(minor), int(patch)


def is_zero_major(version: str) -> bool:
    """0.y.z means initial development with an unstable API."""
    parsed = parse_version(version)
    if parsed is None:
        return False
    return parsed[0] == 0


def bump_kind(message: str) -> str | None:
    """Classify a single conventional commit for SemVer bump selection.

    Returns "MAJOR", "MINOR", or "PATCH", or None when the commit is not a
    conventional change (e.g. a merge commit carries no bump).
    """
    header = message.splitlines()[0] if message else ""
    if not is_conventional_header(header):
        return None
    # Check for explicit breaking marker "!" after type/scope (e.g., "feat!: ...")
    match = CONVENTIONAL_HEADER.match(header)
    if match and match.group(2):  # group(2) is the breaking marker "!"
        return "MAJOR"
    if has_breaking_change(message):
        return "MAJOR"
    if header.split(":", 1)[0].split("(")[0] == "feat":
        return "MINOR"
    return "PATCH"


def suggest_bump(messages: Iterable[str]) -> str:
    """Recommend a SemVer bump from a list of conventional commit messages."""
    kinds = []
    for message in messages:
        k = bump_kind(message)
        if k:
            kinds.append(k)
    if not kinds:
        return "PATCH"
    if "MAJOR" in kinds:
        return "MAJOR"
    if "MINOR" in kinds:
        return "MINOR"
    return "PATCH"


def is_conventional_header(header: str) -> bool:
    """Validate a single commit subject line against the conventional grammar."""
    if not header or len(header) > 100:
        return False
    return bool(CONVENTIONAL_HEADER.match(header))


def has_breaking_change(message: str) -> bool:
    """Detect a BREAKING CHANGE or BREAKING-CHANGE footer (case-sensitive per spec)."""
    if not message:
        return False
    lines = message.splitlines()
    # The footer block is separated from the subject/body by a blank line and
    # begins with a trailer ("Token: value"); footer values may span
    # continuation lines until the next trailer. A "BREAKING CHANGE:"-shaped
    # line glued to body text without that separator is body prose, not a
    # footer.
    for index, line in enumerate(lines[1:], 1):
        if line.strip() == "" and index + 1 < len(lines) and TRAILER_RE.match(lines[index + 1]):
            return any(
                candidate.startswith(BREAKING_HEADER)
                or candidate.startswith(BREAKING_HEADER_ALT)
                for candidate in lines[index + 1:]
                if TRAILER_RE.match(candidate)
            )
    return False


def validate_message(message: str, *, skip_merge: bool = True, sha: str | None = None, workspace: str = ".") -> list[str]:
    """Validate one commit message against Conventional Commits 1.0.0.

    Returns a list of human-readable error strings (empty == valid).
    """
    errors: list[str] = []
    if not message or not message.strip():
        errors.append("message is empty")
        return errors

    lines = message.splitlines()
    header = lines[0]

    if skip_merge:
        if MERGE_RE.match(header):
            # "Merge " prefix alone is not proof: a single-parent commit can be
            # named anything. Only true merges (2+ parents, verified via sha)
            # are exempt. Without a sha we cannot verify, so do not exempt.
            if sha and is_true_merge_commit(sha, workspace):
                return errors

    if not header or not is_conventional_header(header):
        errors.append(
            f"header is not conventional: '{header}'. "
            f"Expected '<type>[scope][!]: <description>' from {sorted(ALLOWED_TYPES)}"
        )
        return errors

    # Body, if present, must follow the header after exactly one blank line.
    if len(lines) > 1 and lines[1].strip() != "":
        errors.append("header must be followed by a blank line before the body")
    elif len(lines) > 2 and lines[2].strip() == "":
        # lines[1] is blank and so is lines[2]: more than one separator line.
        errors.append("exactly one blank line must separate the header from the body")

    return errors


def validate_title(title: str, pr_number: int | None = None) -> list[str]:
    """Validate a PR title (treated as a single conventional subject).

    GitHub's squash merge appends `` (#{pr_number})``. The stored subject must
    still fit in 100 characters.
    """
    if not title:
        return ["PR title is empty"]
    if MERGE_RE.match(title):
        return ["PR title must be a conventional commit subject, not a merge/plumbing title"]
    if not is_conventional_header(title):
        return [f"PR title is not conventional: '{title}'"]
    if pr_number is not None:
        if pr_number < 1:
            return ["PR number must be a positive integer"]
        suffix = f" (#{pr_number})"
        subject = title + suffix
        if not is_conventional_header(subject):
            limit = 100 - len(suffix)
            return [
                f"PR title becomes {len(subject)} characters after GitHub squash appends '{suffix}'; "
                f"shorten it to at most {limit} characters so the squash subject stays within 100"
            ]
    return []


def is_ancestor(commit: str, ancestor: str, workspace: str = ".") -> bool:
    """Return True when `commit` is reachable from `ancestor` (or equal to it)."""
    result = subprocess.run(
        ["git", "-C", workspace, "merge-base", "--is-ancestor", commit, ancestor],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    if result.returncode not in (0, 1):
        raise RuntimeError(f"unable to evaluate ancestry: {result.stderr.strip()}")
    return result.returncode == 0


def validate_version(value: str) -> list[str]:
    """Validate a SemVer 2.0.0 version string (optional leading 'v')."""
    if is_semver(value):
        return []
    return [f"not a valid SemVer 2.0.0 version: '{value}'"]


def check_required_bump(
    version: str, base: str, head: str, workspace: str = ".",
    *, main_ref: str = "origin/main", exclude_tag: str | None = None,
) -> list[str]:
    """Reject `version` when it does not implement the required SemVer bump.

    The required bump is computed from the conventional classification of the
    release range base..head (docs/CONTRIBUTING.md release gate: "the SemVer
    bump matches the Conventional Commits classification"). Operators select
    the initial nonzero version without classifying legacy history.
    ponytail: compares only major.minor.patch; prerelease/build metadata of
    the candidate is ignored, upgrade if tag-vs-range metadata ever matters.
    """
    parsed = parse_version(version)
    if parsed is None:
        return []
    released = latest_release(workspace, main_ref, exclude_tag or version)
    latest = released[0] if released else None
    if released and not is_ancestor(released[1], head, workspace):
        return [f"release target must follow latest released commit '{released[1]}'"]
    if latest is None and parsed == (0, 0, 0):
        return ["initial release version must exceed '0.0.0'"]
    if latest is not None and parsed <= latest:
        return [
            f"version '{version}' does not exceed the latest released "
            f"'{latest[0]}.{latest[1]}.{latest[2]}' on '{main_ref}'"
        ]
    prior = latest_release_tag(workspace, base) if base else None
    if prior is None:
        if latest is not None:
            return ["release base must include a prior stable release"]
        return []
    messages = commit_messages(base, head, workspace=workspace)
    if not messages:
        return [f"release range {base}..{head} contains no commits"]
    required = suggest_bump(msg for _, msg in messages)
    candidate = parse_version(version)
    assert candidate is not None and prior is not None
    old_major, old_minor, old_patch = prior
    new_major, new_minor, new_patch = candidate

    def _bumped(level: str) -> bool:
        """True when the candidate implements exactly `level` over prior."""
        if level == "MAJOR":
            return new_major > old_major and (new_minor, new_patch) == (0, 0)
        if level == "MINOR":
            # MINOR keeps major and increases minor.
            return new_major == old_major and new_minor > old_minor and new_patch == 0
        # PATCH: same major.minor, higher patch.
        return (new_major, new_minor) == (old_major, old_minor) and new_patch > old_patch

    satisfied = _bumped(required)
    if not satisfied:
        return [
            f"version '{version}' does not implement the required {required} "
            f"bump over released '{prior[0]}.{prior[1]}.{prior[2]}' for range "
            f"{base}..{head}"
        ]
    return []


def git_revision_list(base: str | None, head: str, *, workspace: str = ".") -> list[str]:
    """Return commit SHAs in the range base..head (shallow-clone safe).

    An unavailable explicit range fails closed. With no base, validate only
    HEAD, including single-commit histories without a parent.
    """
    if base and base.strip():
        spec = f"{base}..{head}"
    else:
        # Empty base (workflow_dispatch): validate only HEAD
        spec = f"{head}^..{head}"
    result = subprocess.run(
        ["git", "-C", workspace, "rev-list", "--reverse", spec],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    commits = [line for line in result.stdout.splitlines() if line.strip()]
    if result.returncode == 0:
        return commits
    if base and base.strip():
        raise RuntimeError(f"unable to evaluate commit range '{spec}': {result.stderr.strip()}")
    if not commits:
        # Shallow clone or unavailable range: resolve the head alone.
        resolved = subprocess.run(
            ["git", "-C", workspace, "rev-parse", head],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        sha = resolved.stdout.strip()
        if sha and re.fullmatch(r"[0-9a-f]{40}", sha):
            commits = [sha]
    return commits


def commit_message(workspace: str, sha: str) -> str:
    """Return the raw commit message for `sha` (subject on line 0)."""
    result = subprocess.run(
        ["git", "-C", workspace, "log", "-1", "--format=%B", sha],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    # git log --format=%B ends with a newline; strip the trailing newline.
    return result.stdout.rstrip("\n")


def commit_messages(
    base: str | None,
    head: str,
    *,
    workspace: str = ".",
) -> list[tuple[str, str]]:
    """Return the full commit messages for every commit in base..head.

    Returns a list of (sha, message) tuples.

    An unavailable explicit range fails closed. With no base, the head alone
    is resolved for single-commit histories.
    """
    commits = git_revision_list(base, head, workspace=workspace)
    return [(sha, commit_message(workspace, sha)) for sha in commits]


def latest_release(
    workspace: str = ".", main_ref: str = "origin/main", exclude_tag: str | None = None,
) -> tuple[tuple[int, int, int], str] | None:
    """Return the highest stable SemVer and tag reachable from main_ref.

    Stable means no prerelease component (prereleases are branch-local and
    never releases per docs/CONTRIBUTING.md). Returns None when no release
    tag exists yet.
    """
    result = subprocess.run(
        ["git", "-C", workspace, "tag", "--list", "--merged", main_ref],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(f"unable to inspect release tags at '{main_ref}': {result.stderr.strip()}")
    best: tuple[tuple[int, int, int], str] | None = None
    for tag in result.stdout.split():
        if tag == exclude_tag:
            continue
        match = SEMVER_RE.match(tag)
        if match is not None and match.group(4) is None:
            parsed = parse_version(tag)
            assert parsed is not None
            key = (parsed, tag)
            if best is None or key[0] > best[0]:
                best = (parsed, tag)
    return best


def latest_release_tag(
    workspace: str = ".", main_ref: str = "origin/main", exclude_tag: str | None = None,
) -> tuple[int, int, int] | None:
    """Return the highest released stable SemVer reachable from main_ref."""
    release = latest_release(workspace, main_ref, exclude_tag)
    return release[0] if release else None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--base", default=os.environ.get("BASE_SHA"),
        help="base SHA or ref (the commits already on the target branch). "
        "Commits in base..head are validated; base commits are not re-checked.",
    )
    parser.add_argument(
        "--head", default=os.environ.get("HEAD_SHA", "HEAD"),
        help="head SHA or ref to validate (default: HEAD).",
    )
    parser.add_argument(
        "--pr-title", default=os.environ.get("PR_TITLE"),
        help="validate a PR title as a single conventional commit subject",
    )
    parser.add_argument(
        "--pr-number", type=int, default=None,
        help="pull request number GitHub appends as ' (#N)' when squash-merging",
    )
    parser.add_argument(
        "--message", default=None,
        help="validate a single explicit commit message (read from file when '-' is given)",
    )
    parser.add_argument(
        "--version", default=None,
        help="validate a SemVer 2.0.0 version string (optional leading v)",
    )
    parser.add_argument(
        "--tag-commit", default=os.environ.get("TAG_COMMIT"),
        help="commit the version tag points at; with --version, a stable "
        "(non-prerelease) tag must point into the main line (MAIN_REF, "
        "default 'origin/main')",
    )
    parser.add_argument(
        "--main-ref", default=os.environ.get("MAIN_REF", "origin/main"),
        help="ref representing the main line for stable-tag reachability",
    )
    parser.add_argument(
        "--release-base-for", default=None,
        help="print the highest stable SemVer tag reachable from this ref",
    )
    parser.add_argument(
        "--exclude-tag", default=None,
        help="exclude this tag when selecting --release-base-for",
    )
    parser.add_argument(
        "--suggest-bump", action="store_true",
        help="print the recommended SemVer bump from the base..head range",
    )
    args = parser.parse_args()

    failures: list[str] = []

    if args.release_base_for is not None:
        release = latest_release(".", args.release_base_for, args.exclude_tag)
        if release:
            print(release[1])
        return 0

    if args.version is not None:
        failures.extend(validate_version(args.version))
        if not failures and args.tag_commit is not None:
            match = SEMVER_RE.match(args.version)
            assert match is not None
            on_main = is_ancestor(args.tag_commit, args.main_ref)
            if match.group(4) is not None:
                # docs/CONTRIBUTING.md reserves prerelease identifiers for
                # branch-local tags; they are never main-sourced.
                if on_main:
                    failures.append(
                        f"prerelease tag '{args.version}' points at a commit "
                        f"reachable from '{args.main_ref}'; prereleases are "
                        "branch-local only (docs/CONTRIBUTING.md)"
                    )
            elif not on_main:
                # Stable tags must point into the main line.
                failures.append(
                    f"stable tag '{args.version}' points at a commit that is "
                    f"not reachable from '{args.main_ref}'; stable versions "
                    "are tagged on main (prereleases may stay branch-local)"
                )
        if (
            not failures
            and args.tag_commit is not None
            and args.base is not None
            and args.head
        ):
            failures.extend(check_required_bump(
                args.version, args.base, args.head,
                main_ref=args.main_ref, exclude_tag=args.exclude_tag,
            ))
        if failures:
            for failure in failures:
                print(f"version: {failure}", file=sys.stderr)
            return 1
        print(f"OK: '{args.version}' is a valid SemVer 2.0.0 version")
        return 0

    if args.message is not None:
        message = sys.stdin.read() if args.message == "-" else open(args.message, encoding="utf-8").read()
        failures.extend(validate_message(message))
        if failures:
            for failure in failures:
                print(f"commit: {failure}", file=sys.stderr)
            return 1
        print("OK: conventional commit message")
        return 0

    if args.pr_title is not None:
        failures.extend(validate_title(args.pr_title, args.pr_number))
        if failures:
            for failure in failures:
                print(f"pr title: {failure}", file=sys.stderr)
            return 1
        print("OK: conventional PR title")
        return 0

    if args.suggest_bump:
        messages = [msg for _, msg in commit_messages(args.base, args.head)]
        print(f"bump: {suggest_bump(messages)}")
        return 0

    # Default: validate every commit in base..head.
    commits = commit_messages(args.base, args.head)
    if not commits:
        try:
            empty_range = (
                bool(args.base)
                and is_ancestor(args.base, args.head)
                and is_ancestor(args.head, args.base)
            )
        except RuntimeError:
            empty_range = False
        if empty_range:
            print("OK: no commits to validate")
            return 0
        print("no commits found to validate; pass --base/--head or --message", file=sys.stderr)
        return 1

    for sha, message in commits:
        errors = validate_message(message, sha=sha, workspace=".")
        for error in errors:
            print(f"{sha[:8]}: {error}", file=sys.stderr)
            failures.append(error)

    if failures:
        return 1
    print(f"OK: {len(commits)} commits conform to Conventional Commits 1.0.0")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
