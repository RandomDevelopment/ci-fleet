#!/usr/bin/env python3
"""Compare two clean native builds of a reviewed engine on an isolated builder."""

import argparse
from contextlib import contextmanager, ExitStack
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import uuid

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))

from buildx_pin import parse_pins
from desired_state import load_engine_capabilities
from engine_contract import verify_ancestry
from local_validate import checkout, git, output_directory
import managed_image_identity as identity


class RetainedExport(identity.Docker):
    """Keep the second build's verified full-ID export without exporting a second time."""

    def __init__(self, path):
        super().__init__()
        self.path = path
        self.sha256 = hashlib.sha256()

    @contextmanager
    def export(self, runtime):
        with super().export(runtime) as stream, self.path.open("xb") as target:
            def read(count):
                chunk = stream.read(count)
                target.write(chunk)
                self.sha256.update(chunk)
                return chunk
            yield SimpleNamespace(read=read)


def build_pins(source):
    for relative in ("runner/Dockerfile", "controller/Dockerfile", "scripts/build-managed-images.sh"):
        path = source / relative
        if path.resolve(strict=True) != path or not path.is_file():
            raise ValueError(f"{relative} must be a regular file in the selected source")
    helper = (source / "scripts/build-managed-images.sh").read_text()
    runner = (source / "runner/Dockerfile").read_text()
    # Before the runner packaged Buildx, only the managed build helper pinned it.
    checks = re.findall(r'^\[\[ "\$version".*$', helper, re.M)
    legacy = r"""[[ "$version" == v0.32.1 ]] || { printf 'reviewed Docker Buildx v0.32.1 is required\n' >&2; exit 1; }"""
    packaged = "BUILDX_" in runner
    if (checks or not packaged) and checks != [legacy]:
        raise ValueError("missing or ambiguous legacy Buildx version check")
    client = parse_pins(runner).client_version if packaged else "v0.32.1"
    if checks and client != "v0.32.1":
        raise ValueError("conflicting Buildx versions in runner and build helper")
    pins = re.findall(r"^managed_buildkit=(.*)$", helper, re.M)
    pin = re.fullmatch(r"'(moby/buildkit:(v[0-9]+\.[0-9]+\.[0-9]+)@sha256:[a-f0-9]{64})'", pins[0]) if len(pins) == 1 else None
    epochs = re.findall(r"--build-arg SOURCE_DATE_EPOCH=([1-9][0-9]*)\s", helper)
    if not pin or len(epochs) != 2 or epochs[0] != epochs[1]:
        raise ValueError("expected one reviewed BuildKit digest and matching build epochs")
    return client, pin[1], pin[2], epochs[0]


def docker(*args, log=None, buildx_config=None):
    # Buildx and the content verifier must use the same local daemon.
    env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"]}
    if buildx_config:
        env["BUILDX_CONFIG"] = buildx_config
    result = subprocess.run(["docker", "--host", "unix://" + identity.SOCKET_PATH, *args],
                            env=env,
                            stdout=subprocess.PIPE if log is None else log, stderr=log, check=True, text=True)
    return result.stdout.strip() if log is None else ""


def legacy_image(reference, engine, architecture, archive):
    image, = json.loads(docker("image", "inspect", reference))
    runtime = identity.valid_digest(image["Id"])
    if (image["Os"] != "linux" or image["Architecture"] != architecture
            or image["Config"]["Labels"][identity.REVISION_LABEL] != engine):
        raise ValueError("opaque image platform or revision mismatch")
    if archive:
        docker("image", "save", "--output", str(archive), runtime)
    return {"runtime_image_id": runtime, "source_revision": engine, "architecture": architecture}


def build(source, engine, architecture, output, report):
    manifest = source / "engine-capabilities.json"
    try:
        manifest.lstat()
    except FileNotFoundError:
        portable = False
    else:
        portable = identity.CAPABILITY in load_engine_capabilities(manifest)
    required, backend, backend_version, epoch = build_pins(source)
    version = docker("buildx", "version")
    if version.split()[1:2] != [required]:
        raise ValueError(f"reviewed Docker Buildx {required} is required")
    if (platform.system() != "Linux" or {"x86_64": "amd64", "aarch64": "arm64"}.get(platform.machine()) != architecture
            or docker("version", "--format", "{{.Server.Os}}/{{.Server.Arch}}") != "linux/" + architecture):
        raise ValueError("native Linux builder and daemon required")
    # This probes the exact API used for portable proof before either builder starts.
    daemon = identity.Docker().identity() if portable else None
    report.update(buildx=version, buildkit=backend, source_date_epoch=int(epoch),
                  identity="config_digest" if portable else "runtime_image_id", rounds=[], archives={})
    expected = {}
    for number in (1, 2):
        token = uuid.uuid4().hex
        builder = "ci-fleet-discovery-" + token
        records = {}
        report["rounds"].append(records)
        with (output / f"build-{number}.log").open("xb") as log, ExitStack() as cleanup:
            # Isolate builder metadata so cleanup can cover even an interrupted create.
            buildx = partial(docker, "buildx", buildx_config=cleanup.enter_context(tempfile.TemporaryDirectory()))
            cleanup.callback(buildx, "rm", "--force", builder)
            buildx("create", "--name", builder, "--driver", "docker-container", "--driver-opt", "image=" + backend)
            details = buildx("inspect", "--bootstrap", "--timeout", "180s", builder)
            (output / f"builder-{number}.txt").write_text(details + "\n")
            if re.findall(r"^\s*BuildKit version:\s*(\S+)", details, re.M) != [backend_version]:
                raise ValueError("BuildKit version differs from selected backend")
            for role in ("runner", "controller"):
                tag = f"ci-fleet-{role}:discovery-{token}"
                context = [str(source / "runner")] if role == "runner" else [
                    "--build-arg", "CI_FLEET_VERSION=" + engine[:12], "--file", str(source / "controller/Dockerfile"), str(source)]
                # A failed or interrupted load may already have created its unique tag.
                cleanup.callback(docker, "image", "rm", tag)
                buildx("build", "--builder", builder, "--no-cache", "--load", "--provenance=false",
                       "--sbom=false", "--build-arg", "CI_FLEET_COMMIT=" + engine, "--build-arg",
                       "SOURCE_DATE_EPOCH=" + epoch, "--tag", tag, *context, log=log)
                archive = output / (role + ".tar") if number == 2 else None
                if portable:
                    client = RetainedExport(archive) if archive else identity.Docker()
                    records[role] = identity.cold_proof(client, tag, expected.get(role), engine, architecture)
                    if client.identity() != daemon:
                        raise ValueError("build daemon changed during discovery")
                    if archive:
                        report["archives"][archive.name] = client.sha256.hexdigest()
                else:
                    records[role] = legacy_image(tag, engine, architecture, archive)
                    if archive:
                        with archive.open("rb") as stream:
                            report["archives"][archive.name] = hashlib.file_digest(stream, "sha256").hexdigest()
                scalar = records[role][report["identity"]]
                if expected.setdefault(role, scalar) != scalar:
                    raise ValueError(f"{role} identity differs between clean builds")
    report["images"] = expected


def discover(args):
    identity.validate_context(args.engine, args.architecture)
    repo = args.repository.resolve(strict=True)
    output = output_directory(args.output, repo)
    output.mkdir(mode=0o700, exist_ok=False)
    report = {"engine": args.engine, "architecture": args.architecture, "status": "failed", "acceptance": "developer-only"}
    try:
        report["public_main"] = verify_ancestry(repo, [args.engine])
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / "engine"
            checkout(repo, source, args.engine, [args.engine])
            if git(source, "rev-parse", "HEAD") != args.engine:
                raise ValueError("checkout differs from the selected engine")
            report["tree"] = git(source, "rev-parse", "HEAD^{tree}")
            build(source, args.engine, args.architecture, output, report)
        report["status"] = "passed"
    finally:
        (output / "report.json").write_text(json.dumps(report, sort_keys=True, indent=2) + "\n")


def terminate(signum, _frame):
    raise SystemExit(128 + signum)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--repository", type=Path, required=True)
    parser.add_argument("--engine", required=True)
    parser.add_argument("--architecture", choices=("amd64", "arm64"), required=True)
    parser.add_argument("--output", type=Path, required=True)

    signal.signal(signal.SIGTERM, terminate)
    try:
        discover(parser.parse_args())
    except (KeyError, OSError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"managed image discovery failed: {error}\n")


if __name__ == "__main__":
    main()
