#!/usr/bin/env python3
"""Focused tests for the dependency updaters."""

from __future__ import annotations

import hashlib
import io
import json
import shutil
import subprocess
import tarfile
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest.mock import patch

import test_validation_images
import update_actions_runner as updater
import update_buildx


DOCKERFILE = """# syntax=docker/dockerfile:1.29.0
FROM debian:13.6-slim
ARG RUNNER_VERSION=2.336.0
ARG RUNNER_SHA256_AMD64=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
ARG RUNNER_SHA256_ARM64=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
"""
COMPOSE = """services:
  runner-image:
    build:
      args:
        RUNNER_VERSION: ${CI_FLEET_RUNNER_VERSION:-2.336.0}
"""


def asset(version: str, architecture: str, size: int = 123) -> dict[str, object]:
    return {
        "name": f"actions-runner-linux-{architecture}-{version}.tar.gz",
        "browser_download_url": updater.expected_asset_url(version, architecture),
        "size": size,
        "state": "uploaded",
    }


def release(version: str, *, draft: bool = False, prerelease: bool = False) -> dict[str, object]:
    return {
        "tag_name": f"v{version}",
        "draft": draft,
        "prerelease": prerelease,
        "assets": [asset(version, "x64"), asset(version, "arm64")],
    }


def selected_release(version: str = "2.337.0") -> updater.Release:
    return updater.select_latest_stable([release(version)])


class FakeResponse(io.BytesIO):
    def __init__(self, data: bytes, url: str, *, content_length: int | None = None) -> None:
        super().__init__(data)
        self.status = 200
        self._url = url
        self.headers = {} if content_length is None else {"Content-Length": str(content_length)}

    def geturl(self) -> str:
        return self._url

    def __enter__(self) -> FakeResponse:
        return self

    def __exit__(self, *_args: object) -> None:
        self.close()


def runner_archive() -> bytes:
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w:gz") as archive:
        for name in updater.ARCHIVE_MARKERS:
            content = f"fixture for {name}\n".encode()
            info = tarfile.TarInfo(name)
            info.size = len(content)
            archive.addfile(info, io.BytesIO(content))
    return output.getvalue()


class ReleaseTests(unittest.TestCase):
    def test_selects_highest_stable_and_ignores_draft_and_prerelease(self) -> None:
        payload = [
            release("2.339.0", prerelease=True),
            release("2.338.0", draft=True),
            release("2.336.0"),
            release("2.337.0"),
        ]

        selected = updater.select_latest_stable(payload)

        self.assertEqual(selected.version, "2.337.0")
        self.assertEqual([item.architecture for item in selected.assets], ["x64", "arm64"])

    def test_rejects_untrusted_tag_text(self) -> None:
        malformed = release("2.337.0")
        malformed["tag_name"] = "v2.337.0; touch /tmp/pwned"

        with self.assertRaisesRegex(updater.UpdateError, "malformed release tag"):
            updater.select_latest_stable([malformed])

    def test_rejects_mismatched_asset_url(self) -> None:
        malformed = release("2.337.0")
        assets = malformed["assets"]
        assert isinstance(assets, list)
        assets[0]["browser_download_url"] = updater.expected_asset_url("2.336.0", "x64")

        with self.assertRaisesRegex(updater.UpdateError, "official URL"):
            updater.select_latest_stable([malformed])

    def test_rejects_missing_architecture(self) -> None:
        malformed = release("2.337.0")
        malformed["assets"] = [asset("2.337.0", "x64")]

        with self.assertRaisesRegex(updater.UpdateError, "arm64"):
            updater.select_latest_stable([malformed])

    def test_fetch_rejects_malformed_json(self) -> None:
        def opener(_request: object, **_kwargs: object) -> FakeResponse:
            return FakeResponse(b"not json", updater.RELEASES_URL)

        with self.assertRaisesRegex(updater.UpdateError, "valid JSON"):
            updater.fetch_releases(opener=opener)


class DownloadTests(unittest.TestCase):
    def test_downloads_valid_archive_and_calculates_sha256(self) -> None:
        data = runner_archive()
        selected_asset = updater.Asset(
            architecture="x64",
            name="actions-runner-linux-x64-2.337.0.tar.gz",
            url=updater.expected_asset_url("2.337.0", "x64"),
            size=len(data),
        )

        def opener(_request: object, **_kwargs: object) -> FakeResponse:
            return FakeResponse(data, selected_asset.url, content_length=len(data))

        with tempfile.TemporaryDirectory() as temporary_directory:
            digest = updater.download_and_hash(
                selected_asset,
                Path(temporary_directory) / selected_asset.name,
                opener=opener,
            )

        self.assertEqual(digest, hashlib.sha256(data).hexdigest())

    def test_rejects_download_size_mismatch(self) -> None:
        data = runner_archive()
        selected_asset = updater.Asset(
            architecture="x64",
            name="actions-runner-linux-x64-2.337.0.tar.gz",
            url=updater.expected_asset_url("2.337.0", "x64"),
            size=len(data) + 1,
        )

        def opener(_request: object, **_kwargs: object) -> FakeResponse:
            return FakeResponse(data, selected_asset.url)

        with tempfile.TemporaryDirectory() as temporary_directory:
            with self.assertRaisesRegex(updater.UpdateError, "size does not match"):
                updater.download_and_hash(
                    selected_asset,
                    Path(temporary_directory) / selected_asset.name,
                    opener=opener,
                )

    def test_rejects_malformed_archive(self) -> None:
        data = b"not a tar archive"
        selected_asset = updater.Asset(
            architecture="arm64",
            name="actions-runner-linux-arm64-2.337.0.tar.gz",
            url=updater.expected_asset_url("2.337.0", "arm64"),
            size=len(data),
        )

        def opener(_request: object, **_kwargs: object) -> FakeResponse:
            return FakeResponse(data, selected_asset.url)

        with tempfile.TemporaryDirectory() as temporary_directory:
            with self.assertRaisesRegex(updater.UpdateError, "valid gzip-compressed tar"):
                updater.download_and_hash(
                    selected_asset,
                    Path(temporary_directory) / selected_asset.name,
                    opener=opener,
                )


class ReplacementTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary_directory.name)
        (self.root / "runner").mkdir()
        (self.root / "deploy").mkdir()
        (self.root / "runner" / "Dockerfile").write_text(DOCKERFILE)
        (self.root / "deploy" / "compose.yaml").write_text(COMPOSE)
        (self.root / "docs").mkdir()
        (self.root / "docs/MANAGED-IMAGES.md").write_text("| Actions Runner 2.336.0 | hashes | release |\n")
        self.checksums = {"x64": "c" * 64, "arm64": "d" * 64}

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def test_updates_all_four_pins(self) -> None:
        result = updater.update_repository(self.root, selected_release(), self.checksums)

        self.assertTrue(result.changed)
        pins = updater.parse_pins(
            (self.root / "runner" / "Dockerfile").read_text(),
            (self.root / "deploy" / "compose.yaml").read_text(),
        )
        self.assertEqual(pins, updater.Pins(version="2.337.0", amd64="c" * 64, arm64="d" * 64))

    def test_no_op_when_all_pins_are_current(self) -> None:
        updater.update_repository(self.root, selected_release(), self.checksums)
        docker_before = (self.root / "runner" / "Dockerfile").read_bytes()
        compose_before = (self.root / "deploy" / "compose.yaml").read_bytes()

        result = updater.update_repository(self.root, selected_release(), self.checksums)

        self.assertFalse(result.changed)
        self.assertEqual((self.root / "runner" / "Dockerfile").read_bytes(), docker_before)
        self.assertEqual((self.root / "deploy" / "compose.yaml").read_bytes(), compose_before)

    def test_current_runner_rejects_stale_documentation(self) -> None:
        (self.root / "docs/MANAGED-IMAGES.md").write_text("| Actions Runner 2.335.0 | hashes | release |\n")
        with self.assertRaisesRegex(updater.UpdateError, "MANAGED-IMAGES.md"):
            updater.update_repository(self.root, selected_release("2.336.0"), {"x64": "a" * 64, "arm64": "b" * 64})

    def test_rejects_mismatched_existing_versions(self) -> None:
        compose_path = self.root / "deploy" / "compose.yaml"
        compose_path.write_text(COMPOSE.replace("2.336.0", "2.335.0"))

        with self.assertRaisesRegex(updater.UpdateError, "versions are mismatched"):
            updater.update_repository(self.root, selected_release(), self.checksums)

    def test_rejects_malformed_existing_checksum(self) -> None:
        docker_path = self.root / "runner" / "Dockerfile"
        docker_path.write_text(DOCKERFILE.replace("a" * 64, "not-a-sha256"))

        with self.assertRaisesRegex(updater.UpdateError, "checksum is malformed"):
            updater.update_repository(self.root, selected_release(), self.checksums)

    def test_rejects_duplicate_field(self) -> None:
        docker_path = self.root / "runner" / "Dockerfile"
        docker_path.write_text(DOCKERFILE + "ARG RUNNER_VERSION=2.336.0\n")

        with self.assertRaisesRegex(updater.UpdateError, "exactly one Dockerfile runner version token"):
            updater.update_repository(self.root, selected_release(), self.checksums)

    def test_rejects_downgrade(self) -> None:
        updater.update_repository(self.root, selected_release("2.337.0"), self.checksums)

        with self.assertRaisesRegex(updater.UpdateError, "refusing to downgrade"):
            updater.update_repository(self.root, selected_release("2.336.0"), self.checksums)


class ManagedImageUpdateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for path in ("runner/Dockerfile", "controller/Dockerfile", "deploy/compose.yaml", "docs/MANAGED-IMAGES.md"):
            (self.root / path).parent.mkdir()
            shutil.copyfile(updater.ROOT / path, self.root / path)
        self.dockerfile = self.root / "runner/Dockerfile"
        self.compose = self.root / "deploy/compose.yaml"
        self.doc = self.root / "docs/MANAGED-IMAGES.md"
        self.original = self.doc.read_text()

    def check_documentation(self) -> None:
        with patch.object(test_validation_images, "ROOT", self.root):
            test_validation_images.ManagedImageDocumentationTests().test_managed_image_pins_are_documented()

    def test_runner_updates_only_current_row(self) -> None:
        current = updater.parse_pins(self.dockerfile.read_text(), self.compose.read_text())
        major, minor, patch_number = updater.parse_version(current.version)
        new = selected_release(f"{major}.{minor}.{patch_number + 1}")
        updater.update_repository(self.root, new, {"x64": "c" * 64, "arm64": "d" * 64})

        self.check_documentation()
        self.assertEqual(self.doc.read_text(), self.original.replace(
            f"| Actions Runner {current.version} |", f"| Actions Runner {new.version} |"
        ))

    def test_missing_runner_row_leaves_pins_intact(self) -> None:
        self.doc.write_text("")
        with self.assertRaisesRegex(updater.UpdateError, "MANAGED-IMAGES.md"):
            updater.update_repository(self.root, selected_release("99.0.0"), {"x64": "c" * 64, "arm64": "d" * 64})
        for path in ("runner/Dockerfile", "deploy/compose.yaml"):
            self.assertEqual((self.root / path).read_bytes(), (updater.ROOT / path).read_bytes())

    def update_buildx(self):
        version = "99.0.0-1~debian.13~trixie"
        packages = {
            arch: update_buildx.Package(version, arch, len(arch), hashlib.sha256(arch.encode()).hexdigest())
            for arch in update_buildx.ARCHITECTURES
        }

        def download(url, destination):
            destination.write_bytes(url.rsplit("/", 1)[1].encode())

        with patch("update_buildx.download", side_effect=download):
            return update_buildx.update_pins(self.dockerfile, packages, self.root)

    def test_buildx_updates_only_current_row_once(self) -> None:
        current = update_buildx.parse_pins(self.dockerfile.read_text())
        new, changed = self.update_buildx()
        self.assertTrue(changed)
        self.check_documentation()
        row = next(line for line in self.original.splitlines() if current.amd64 in line)
        updated = next(line for line in self.doc.read_text().splitlines() if new.amd64 in line)
        self.assertIn(f"Runner Buildx plugin `{new.package_version}`", updated)
        self.assertIn(f"`{new.amd64}` / `{new.arm64}`", updated)
        self.assertNotRegex(updated, r" on \d{4}-\d{2}-\d{2}")
        expected = self.original.replace(row, updated)
        self.assertEqual(self.doc.read_text(), expected)
        self.assertEqual(self.update_buildx(), (new, False))
        self.assertEqual(self.doc.read_text(), expected)

    def test_duplicate_buildx_row_leaves_pins_intact(self) -> None:
        current = update_buildx.parse_pins(self.dockerfile.read_text())
        row = next(line for line in self.original.splitlines() if current.amd64 in line)
        self.doc.write_text(self.original + row.replace(current.amd64, "e" * 64) + "\n")
        with self.assertRaisesRegex(ValueError, "MANAGED-IMAGES.md"):
            self.update_buildx()
        self.assertEqual(self.dockerfile.read_bytes(), (updater.ROOT / "runner/Dockerfile").read_bytes())

    def test_buildx_rejects_stale_documented_checksums(self) -> None:
        current = update_buildx.parse_pins(self.dockerfile.read_text())
        self.doc.write_text(self.original.replace(current.amd64, current.arm64))
        with self.assertRaisesRegex(ValueError, "MANAGED-IMAGES.md"):
            self.update_buildx()

    def test_current_buildx_rejects_stale_documentation(self) -> None:
        self.update_buildx()
        self.doc.write_text(self.original)
        with self.assertRaisesRegex(ValueError, "MANAGED-IMAGES.md"):
            self.update_buildx()


class BuildxUpdateTests(unittest.TestCase):
    def test_bad_arm64_download_leaves_all_pins_intact(self) -> None:
        version = "0.40.1-1~debian.13~trixie"
        artifacts = {"amd64": b"amd64-buildx", "arm64": b"arm64-buildx"}
        packages = {
            arch: update_buildx.Package(
                version, update_buildx.package_path(version, arch),
                len(data), hashlib.sha256(data).hexdigest(),
            )
            for arch, data in artifacts.items()
        }

        def download(url, destination):
            arch = "amd64" if url.endswith("_amd64.deb") else "arm64"
            destination.write_bytes(artifacts[arch] if arch == "amd64" else b"bad-download")

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            dockerfile = root / "Dockerfile"
            original = (
                "ARG BUILDX_VERSION=0.32.1-1~debian.13~trixie\n"
                f"ARG BUILDX_SHA256_AMD64={'a' * 64}\n"
                f"ARG BUILDX_SHA256_ARM64={'b' * 64}\n"
            )
            dockerfile.write_text(original)
            with patch("update_buildx.download", side_effect=download) as fetch:
                with self.assertRaisesRegex(ValueError, "arm64 package SHA-256 mismatch"):
                    update_buildx.update_pins(dockerfile, packages, root)
                self.assertEqual(fetch.call_count, 2)
            self.assertEqual(dockerfile.read_text(), original)


class PullRequestTests(unittest.TestCase):
    branch = "automation/update-actions-runner"

    def run_step(self, dockerfile: str, heads=(("manual", 1),), *,
                 base: str = DOCKERFILE, **env: str) -> subprocess.CompletedProcess[str]:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))

        def git(*args: str) -> None:
            subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", *args],
                           cwd=root, env={}, check=True, capture_output=True)

        git("init", "-q", "-b", "main")
        git("remote", "add", "origin", ".")
        (root / "runner").mkdir()
        for ref, content in (("refs/remotes/origin/main", base), ("refs/pull/42/head", dockerfile)):
            (root / "runner/Dockerfile").write_text(content)
            git("add", "runner/Dockerfile")
            git("commit", "-qm", "test: fixture")
            git("update-ref", ref, "HEAD")
        git("checkout", "-q", "--detach", "origin/main")

        workflow = (updater.ROOT / ".github/workflows/update-actions-runner.yml").read_text()
        step = workflow.split("id: pull_request\n", 1)[1].split("\n      - name:", 1)[0]
        script = textwrap.dedent(step.split("run: |\n", 1)[1])
        pulls = [
            {"number": number, "head": {"ref": ref, "repo": {"id": repo}}, "base": {"repo": {"id": 1}}}
            for number, (ref, repo) in enumerate(heads, 42)
        ]
        gh = """
        gh() {
          if [[ "$1" == api && "$*" != *--paginate* ]]; then return 1; fi
          case "$1 $2" in
            "api repos/example/fleet/pulls")
              [[ "$*" == *state=open* && "$*" == *base=main* ]] || return 1
              echo "$PULLS" ;;
            "pr create") echo create ;;
            "pr edit") echo "edit $3" ;;
            *) return 1 ;;
          esac
        }
        """
        return subprocess.run(["bash", "-c", gh + script], cwd=root, capture_output=True, text=True, env={
            "GITHUB_REPOSITORY": "example/fleet", "GITHUB_OUTPUT": "/dev/stdout", "BASE_BRANCH": "main",
            "UPDATE_BRANCH": self.branch, "TITLE_PREFIX": "Update", "VERIFICATION": "",
            "VERSION_ARG": "RUNNER_VERSION", "VERSION": "2.339.1",
            "PULLS": json.dumps(pulls),
            **env,
        })

    def test_same_runner_version_skips_creation(self) -> None:
        dockerfile = DOCKERFILE.replace("2.336.0", "2.339.1")
        result = self.run_step(dockerfile.replace("\n", "\r\n"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("create", result.stdout)
        self.assertIn("#42", result.stdout)
        self.assertIn("2.339.1", result.stdout)
        self.assertIn("covered=true", result.stdout)

    def test_different_runner_version_allows_creation(self) -> None:
        result = self.run_step(DOCKERFILE.replace("2.336.0", "2.339.10"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["create", "created=true"])

    def test_another_stage_does_not_replace_the_pin(self) -> None:
        for declaration in ("ARG RUNNER_VERSION=2.336.0\n", "ARG RUNNER_VERSION\r\n"):
            with self.subTest(declaration=declaration):
                result = self.run_step(declaration + "FROM scratch\nARG RUNNER_VERSION=2.339.1\n")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("created=true", result.stdout)

    def test_unchanged_version_does_not_block_creation(self) -> None:
        base = DOCKERFILE.replace("2.336.0", "2.339.1")
        result = self.run_step(base + "# unrelated change\n", base=base)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("created=true", result.stdout)

    def test_buildx_uses_the_same_guard(self) -> None:
        version = "0.40.1-1~debian.13~trixie"
        result = self.run_step(f"  ARG  BUILDX_VERSION={version}", VERSION_ARG="BUILDX_VERSION",
                               VERSION=version, UPDATE_BRANCH="automation/update-buildx")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("covered=true", result.stdout)

    def test_updater_pr_takes_priority_over_matching_pr(self) -> None:
        result = self.run_step("ARG RUNNER_VERSION=2.339.1", (("manual", 1), (self.branch, 1)))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["edit 43", "created=false"])

    def test_multiple_updater_prs_fail(self) -> None:
        result = self.run_step("", ((self.branch, 1), (self.branch, 1)))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_same_branch_name_on_fork_is_not_edited(self) -> None:
        result = self.run_step("ARG RUNNER_VERSION=2.339.1", ((self.branch, 2),))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("covered=true", result.stdout)


if __name__ == "__main__":
    unittest.main()
