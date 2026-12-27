#!/usr/bin/env python3
"""Check an inert delivery-policy companion against a schema-v3 fleet."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import runpy
import sys

# Always use the validator beside this reviewed engine, even for a private fleet.
CORE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "templates/config-repository/scripts/validate.py"))
BOUNDARY = {"version": 1, "execution": "unsupported", "approval_evidence": "unsupported"}
MANIFEST = {"schema_version": 1, "identity": "source-commit", "artifacts": "image-digests", "promotion": "build-once"}
BUILD = "image-builder"
WRITER = "deploy-ref-writer"
KINDS = {"builder_role": BUILD, "development_role": "development-deployment", "production_role": "production-deployment"}
ROLE_KEYS = {"kind", "allowed_repository", "runner_group", "routing_label", "github_environment",
             "requires_approval", "required_secret_names", "permissions"}
DEPLOY_KEYS = {"repository_visibility", "github_plan", "environment_capability", "activation_status"}
BUILD_PERMISSIONS = {"contents": "read", "packages": "write", "id-token": "write", "attestations": "write"}
DEPLOY_PERMISSIONS = {"contents": "read", "packages": "read", "id-token": "none", "attestations": "none"}
WRITER_PERMISSIONS = {"contents": "write", "packages": "none", "id-token": "none", "attestations": "none"}


def require(ok, reason: str) -> None:
    if not ok:
        raise ValueError(reason)


def keys(value, expected: set, path: str) -> None:
    require(isinstance(value, dict) and value.keys() == expected, f"{path}: missing or unexpected fields")


def slug(value) -> bool:
    return isinstance(value, str) and CORE["SLUG"].fullmatch(value) is not None


def check_roles(fleet: dict, roles: dict, trusted_writers: dict) -> None:
    groups = {pool["runner_group"]: "ci" for pool in fleet["runner_pools"].values()}
    labels = {label: "ci" for pool in fleet["runner_pools"].values() for label in pool["routing_labels"]}
    labels.update({controller["scale_set_name"]: "ci" for controller in fleet["controllers"].values()})
    writers = set()
    for name, role in roles.items():
        require(slug(name) and isinstance(role, dict), "roles: expected named role objects")
        kind = role.get("kind")
        if name in trusted_writers:
            # Compare JSON types as well as values, including nested booleans.
            require(kind == WRITER and ROLE_KEYS <= role.keys() and role.get("replacement_status") == "hard-disabled"
                    and role.get("checkout") is False
                    and json.dumps(role, sort_keys=True) == json.dumps(trusted_writers[name], sort_keys=True),
                    "writer must match the independently pinned disabled role")
            permissions = WRITER_PERMISSIONS
        else:
            require(kind in KINDS.values(), f"roles.{name}: unsupported role")
            keys(role, ROLE_KEYS if kind == BUILD else ROLE_KEYS | DEPLOY_KEYS, f"roles.{name}")
            permissions = BUILD_PERMISSIONS if kind == BUILD else DEPLOY_PERMISSIONS
        require(role["permissions"] == permissions and role["github_environment"] is None,
                f"roles.{name}: invalid permissions or environment")
        require(role["requires_approval"] is (kind == "production-deployment"), f"roles.{name}: invalid approval rule")
        for field, owners in (("runner_group", groups), ("routing_label", labels)):
            value = role[field]
            require(slug(value) and value not in ("default", "self-hosted") and owners.setdefault(value, kind) == kind,
                    f"roles.{name}.{field}: require isolated routing by role kind")
        if kind in (BUILD, WRITER):
            require(role["required_secret_names"] == [], f"roles.{name}: cannot request secrets")
        else:
            require(role["activation_status"] == "hard-disabled" and role["repository_visibility"] == "private"
                    and slug(role["github_plan"]) and slug(role["environment_capability"]),
                    f"roles.{name}: require a disabled private role with declared capabilities")
        if kind == WRITER:
            repo = role["allowed_repository"]
            require(isinstance(repo, str) and repo not in writers, "only one writer per repository")
            writers.add(repo)
    require(trusted_writers.keys() <= roles.keys(), "required writer missing")
    require(writers <= {p["repository"] for p in fleet["projects"].values()}, "unknown writer repository")


def check_projects(fleet: dict, projects: dict, roles: dict) -> None:
    remaining = {}
    for project in fleet["projects"].values():
        repository = project["repository"].lower()
        require(repository not in remaining, "duplicate fleet repository")
        remaining[repository] = project
    unused = {name for name, role in roles.items() if role["kind"] != WRITER}
    for name, project in projects.items():
        require(slug(name), "invalid project name")
        keys(project, {"repository", "release_images", "manifest", *KINDS}, f"projects.{name}")
        repo = project["repository"]
        item = remaining.pop(repo.lower(), None) if isinstance(repo, str) else None
        require(item and item["repository"] == repo, f"projects.{name}: require one exact fleet repository")
        manifest = project["manifest"]
        require(manifest == MANIFEST and type(manifest["schema_version"]) is int,
                f"projects.{name}: require build-once source and digest identity")
        images = project["release_images"]
        require(isinstance(images, dict) and images.get("app") == item["image"], f"projects.{name}: app image mismatch")
        for artifact, image in images.items():
            require(slug(artifact) and isinstance(image, str) and CORE["IMAGE"].fullmatch(image)
                    and image.startswith(fleet["organization"]["registry"] + "/")
                    and all(part not in ("", ".", "..") for part in image.split("/")),
                    f"projects.{name}: expected tag-free paths under the fleet registry")
        expected = {"production"} if project["development_role"] is None else {"development", "production"}
        require(set(item["deployments"]) == expected, f"projects.{name}: deployment coverage mismatch")
        for field, kind in KINDS.items():
            role_name = project[field]
            if field == "development_role" and role_name is None:
                continue
            require(slug(role_name) and role_name in unused, f"projects.{name}.{field}: missing or reused role")
            unused.remove(role_name)
            role = roles[role_name]
            require(role["kind"] == kind and role["allowed_repository"] == repo,
                    f"projects.{name}.{field}: role kind or repository mismatch")
            if kind == BUILD:
                continue
            target = kind.removesuffix("-deployment")
            environment = fleet["environments"][target]
            group = fleet["host_groups"][environment["host_group"]]
            require(group["environment_class"] == target
                    and environment["requires_approval"] is role["requires_approval"]
                    and environment["required_secret_names"] == role["required_secret_names"]
                    and (target != "production" or environment["automatic"] is False),
                    f"projects.{name}.{field}: environment class, approval or secret names differ")
    require(not remaining, "incomplete delivery project coverage")
    require(not unused, "unreferenced delivery role")


def validate(fleet: dict, policy: dict, *, trusted_writers: dict | None = None) -> None:
    """Check static consistency. Only independent private policy may supply writer expectations."""
    validation = CORE["Validation"]()
    CORE["scan_secret_material"](fleet, validation)
    CORE["scan_secret_material"](policy, validation)
    require(not validation.errors, "secret material or host details in input")
    try:
        CORE["validate_config"](fleet, validation, strict=False)
    except (TypeError, AttributeError, KeyError) as exc:
        raise ValueError("malformed fleet configuration") from exc
    require(not validation.errors and type(fleet["schema_version"]) is int, "invalid schema-v3 fleet inventory")
    keys(policy, {"schema_version", "deployment_boundary", "manifest_model", "controller_engines", "roles", "projects"},
         "delivery policy")
    require(type(policy["schema_version"]) is int and policy["schema_version"] == 2, "expected companion schema 2")
    boundary = policy["deployment_boundary"]
    require(boundary == BOUNDARY and type(boundary["version"]) is int, "expected inert deployment boundary 1")
    require(policy["manifest_model"] == "immutable-digest-set-v1", "expected immutable digest sets")
    engines = policy["controller_engines"]
    keys(engines, {"source_repository", "source_branch", "approved_refs"}, "controller_engines")
    require(engines["source_repository"] == fleet["organization"]["delivery_engine"]
            and engines["source_branch"] == "main", "controller engine source mismatch")
    refs = engines["approved_refs"]
    require(isinstance(refs, list) and refs
            and all(isinstance(ref, str) and CORE["COMMIT_SHA"].fullmatch(ref) and ref != "0" * 40 for ref in refs)
            and len(refs) == len(set(refs)), "expected unique full engine revisions")
    require(all(c["engine_ref"] in refs for c in fleet["controllers"].values()), "controller engine outside approved refs")
    for field in ("roles", "projects"):
        require(isinstance(policy[field], dict) and policy[field], f"{field}: expected a nonempty object")
    check_roles(fleet, policy["roles"], trusted_writers or {})
    check_projects(fleet, policy["projects"], policy["roles"])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--fleet", required=True, type=Path)
    parser.add_argument("--policy", required=True, type=Path)
    args = parser.parse_args()
    try:
        validation = CORE["Validation"]()
        for path in (args.fleet, args.policy):
            require(path.is_file() and not path.is_symlink(), "expected regular fleet and policy files")
        fleet = CORE["load_json"](args.fleet, validation)
        policy = CORE["load_json"](args.policy, validation)
        require(not validation.errors, "invalid JSON or duplicate object key")
        validate(fleet, policy)
    except (OSError, ValueError, RecursionError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    print("Delivery inventory matches the fleet. Deployment remains disabled.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
