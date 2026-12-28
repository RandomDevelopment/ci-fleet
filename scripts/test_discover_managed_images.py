#!/usr/bin/env python3
"""Test discovery offline, or run the native comparison on a disposable validation worker."""
import hashlib
import json
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "tests")]
import discover_managed_images as discovery
from test_managed_image_identity import ARCH, ENGINE, SECRET, FakeDocker, Image


class DiscoveryTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.source = self.root / "source"
        self.output = self.root / "output"
        self.output.mkdir()
        for relative in ("runner/Dockerfile", "controller/Dockerfile", "scripts/build-managed-images.sh"):
            (self.source / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / relative, self.source / relative)
        self.manifest = self.source / "engine-capabilities.json"
        self.manifest.write_text('{"schema_version":1,"capabilities":{"portable_managed_image_ids":true}}')
        self.fake = FakeDocker()
        for method in ("inspect", "identity", "export"):
            self.enterContext(patch.object(discovery.identity.Docker, method, getattr(self.fake, method)))
        self.cli = self.enterContext(patch.object(discovery, "docker", side_effect=self.docker))
        self.enterContext(patch.object(discovery.platform, "machine", return_value="x86_64"))
        self.enterContext(patch.object(discovery.platform, "system", return_value="Linux"))
        self.report = {}
        self.round = 0
        self.changed = False
        self.buildx, _, self.backend, self.epoch = discovery.build_pins(self.source)

    def docker(self, *args, **kwargs):
        if args[:2] == ("buildx", "version"):
            return "github.com/docker/buildx " + self.buildx
        if args[0] == "version":
            return "linux/amd64"
        if args[:2] == ("buildx", "create"):
            self.round += 1
        if args[:2] == ("buildx", "inspect"):
            return "BuildKit version: " + self.backend
        if args[:2] == ("buildx", "build"):
            tag = args[args.index("--tag") + 1]
            role = "runner" if "runner" in tag else "controller"
            salt = role + ("-changed" if self.changed and self.round == 2 else "")
            image = Image(salt=salt, direct=self.round == 2 and self.manifest.exists())
            self.fake.images[tag] = image
            self.fake.by_id[image.runtime] = image
        if args[:2] == ("image", "inspect"):
            return json.dumps([self.fake.inspect(args[-1])])
        if args[:2] == ("image", "save"):
            Path(args[args.index("--output") + 1]).write_bytes(self.fake.by_id[args[-1]].bytes())
        return ""

    def build(self):
        discovery.build(self.source, ENGINE, ARCH, self.output, self.report)

    def test_config_digests_match_despite_new_runtime_ids(self):
        self.build()
        self.assertEqual(self.round, 2)
        self.assertNotIn(SECRET, json.dumps(self.report))
        self.assertEqual(len(self.fake.exports), 6)
        for role in ("controller", "runner"):
            image = Image(salt=role, direct=True)
            self.assertEqual(self.report["images"][role], image.config)
            self.assertNotEqual(image.config, image.runtime)
            self.assertEqual((self.output / (role + ".tar")).read_bytes(), image.bytes())
            self.assertEqual(self.report["archives"][role + ".tar"], hashlib.sha256(image.bytes()).hexdigest())
        operations = [call.args for call in self.cli.call_args_list]
        builders = {c[c.index("--name") + 1] for c in operations if c[:2] == ("buildx", "create")}
        self.assertEqual(len(builders), 2)
        self.assertEqual(builders, {c[-1] for c in operations if c[:2] == ("buildx", "rm")})
        builds = [c for c in operations if c[:2] == ("buildx", "build")]
        self.assertEqual(len(builds), 4)
        self.assertTrue(all("--no-cache" in c for c in builds))
        self.assertTrue(all("SOURCE_DATE_EPOCH=" + self.epoch in c for c in builds))
        self.assertEqual({c[c.index("--tag") + 1] for c in builds},
                         {c[-1] for c in operations if c[:2] == ("image", "rm")})

    def test_legacy_keeps_exact_runtime_ids(self):
        self.manifest.unlink()
        self.build()
        self.assertEqual(self.fake.exports, [])
        for role in ("controller", "runner"):
            self.assertEqual(self.report["images"][role], Image(salt=role).runtime)
            self.assertEqual((self.output / (role + ".tar")).read_bytes(), Image(salt=role).bytes())

    def test_pre_package_buildx_pin(self):
        # f22446d predates the runner's Buildx package arguments.
        runner = self.source / "runner/Dockerfile"
        runner.write_text("FROM fixture\n")
        helper = self.source / "scripts/build-managed-images.sh"
        check = r"""[[ "$version" == v0.32.1 ]] || { printf 'reviewed Docker Buildx v0.32.1 is required\n' >&2; exit 1; }"""
        body = helper.read_text()
        for checks in ("", check + "\n" + check):
            helper.write_text(checks + "\n" + body)
            with self.assertRaisesRegex(ValueError, "Buildx"):
                self.build()
        helper.write_text(check + "\n" + body)
        runner.write_text((ROOT / "runner/Dockerfile").read_text())
        with self.assertRaisesRegex(ValueError, "conflicting Buildx"):
            self.build()
        runner.write_text("ARG BUILDX_VERSION=0.32.1-1~debian.13~trixie\n")
        with self.assertRaisesRegex(ValueError, "BUILDX_SHA256"):
            self.build()
        runner.write_text("FROM fixture\n")
        self.buildx = "v0.32.2"
        with self.assertRaisesRegex(ValueError, "v0.32.1"):
            self.build()
        self.assertEqual(self.round, 0)
        self.buildx = "v0.32.1"
        self.manifest.unlink()
        self.build()
        self.assertEqual(self.round, 2)

    def test_legacy_rejects_different_runtime_ids(self):
        self.manifest.write_text('{"schema_version":1,"capabilities":{"portable_managed_image_ids":false}}')
        with self.assertRaisesRegex(ValueError, "differs"):
            self.build()
        self.assertNotIn("images", self.report)

    def test_mismatch_fails_and_cleans_up(self):
        self.changed = True
        with self.assertRaises(ValueError):
            self.build()
        self.assertNotIn("images", self.report)
        self.assertEqual(sum(c.args[:2] == ("buildx", "rm") for c in self.cli.call_args_list), 2)

    def test_no_builder_for_bad_capabilities_or_client(self):
        self.buildx = "unreviewed"
        with self.assertRaisesRegex(ValueError, "Buildx"):
            self.build()
        self.manifest.write_text('{"schema_version":1,"capabilities":{"portable_managed_image_ids":1}}')
        with self.assertRaisesRegex(ValueError, "malformed"):
            self.build()
        self.manifest.unlink()
        self.manifest.symlink_to("missing")
        with self.assertRaisesRegex(ValueError, "capability declaration"):
            self.build()
        self.assertEqual(self.round, 0)

    def test_native_and_api_checks_precede_builder(self):
        with patch.object(discovery.platform, "machine", return_value="aarch64"), self.assertRaisesRegex(ValueError, "native"):
            self.build()
        with patch.object(discovery.identity.Docker, "identity", side_effect=OSError), self.assertRaises(OSError):
            self.build()
        self.assertEqual(self.round, 0)

    def test_source_must_be_merged_and_checkout_ignores_dirty_files(self):
        def git(*args):
            return discovery.git(self.source, *args)

        git("init", "-q")
        git("remote", "add", "origin", "https://github.com/RandomDevelopment/ci-fleet.git")
        git("add", ".")
        for _ in range(2):
            git("-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture", "--allow-empty")
        args = SimpleNamespace(repository=self.source, engine=git("rev-parse", "HEAD"), architecture=ARCH,
                               output=self.root / "unmerged")
        git("update-ref", "refs/remotes/origin/main", "HEAD^")
        with self.assertRaisesRegex(ValueError, "origin/main"):
            discovery.discover(args)
        self.assertEqual(json.loads((args.output / "report.json").read_text())["status"], "failed")
        self.cli.assert_not_called()
        git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.manifest.write_text("dirty")
        args.output = self.root / "merged"
        with patch.object(discovery, "build") as build:
            build.side_effect = lambda source, *_: self.assertIn("schema_version", (source / self.manifest.name).read_text())
            discovery.discover(args)
            build.assert_called_once()
        report = json.loads((args.output / "report.json").read_text())
        self.assertEqual(report["tree"], git("rev-parse", "HEAD^{tree}"))
        args.output = self.source / "logs"
        with self.assertRaisesRegex(ValueError, "outside Git"):
            discovery.discover(args)

    def test_failed_bootstrap_only_removes_the_builder(self):
        self.backend = "v0.0.0"
        with self.assertRaisesRegex(ValueError, "BuildKit"):
            self.build()
        self.assertEqual(self.cli.call_args.args[:2], ("buildx", "rm"))
        self.assertFalse(any(c.args[:2] == ("image", "rm") for c in self.cli.call_args_list))

    def test_interrupted_load_cleans_its_tag_and_builder(self):
        def interrupt(*args, **kwargs):
            if args[:2] == ("buildx", "build"):
                raise subprocess.TimeoutExpired(args, 10)
            return self.docker(*args, **kwargs)
        self.cli.side_effect = interrupt
        with self.assertRaises(subprocess.TimeoutExpired):
            self.build()
        build, untag, remove = [c.args for c in self.cli.call_args_list[-3:]]
        self.assertEqual(untag, ("image", "rm", build[build.index("--tag") + 1]))
        self.assertEqual(remove, ("buildx", "rm", "--force", build[build.index("--builder") + 1]))

    def test_interrupted_create_cleans_only_its_private_builder(self):
        def interrupt(*args, **kwargs):
            if args[:2] == ("buildx", "create"):
                path = Path(kwargs["buildx_config"]) / args[args.index("--name") + 1]
                path.touch()
                raise SystemExit(143)
            if args[:2] == ("buildx", "rm"):
                (Path(kwargs["buildx_config"]) / args[-1]).unlink()
            return self.docker(*args, **kwargs)
        self.cli.side_effect = interrupt
        with self.assertRaises(SystemExit):
            self.build()
        create, remove = self.cli.call_args_list[-2:]
        self.assertEqual(remove.args, ("buildx", "rm", "--force", create.args[create.args.index("--name") + 1]))
        self.assertFalse(Path(create.kwargs["buildx_config"]).exists())


def native_build():
    # The validation checkout has a local seed remote. Build its pinned public main.
    engine = discovery.git(ROOT, "rev-parse", "refs/remotes/origin/main")
    architecture = {"x86_64": "amd64", "aarch64": "arm64"}[discovery.platform.machine()]
    report = {}
    with tempfile.TemporaryDirectory() as directory:
        output = Path(directory)
        source = output / "engine"
        discovery.checkout(ROOT, source, engine, [engine])
        discovery.build(source, engine, architecture, output, report)
        if len(report["rounds"]) != 2 or set(report["images"]) != {"controller", "runner"}:
            raise ValueError("native discovery did not compare both image pairs")
        for role in report["images"]:
            archive = output / (role + ".tar")
            with archive.open("rb") as stream:
                if hashlib.file_digest(stream, "sha256").hexdigest() != report["archives"][archive.name]:
                    raise ValueError("native discovery archive checksum mismatch")


if __name__ == "__main__":
    if sys.argv[1:] == ["--native"]:
        signal.signal(signal.SIGTERM, discovery.terminate)
        native_build()
    else:
        unittest.main()
