#!/usr/bin/env python3
"""Check conservative image selection and one compatible direct reference pair."""
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import tarfile
import unittest

from buildx_pin import DOCKERFILE, parse_pins, require_buildx
from local_validate import image_comparison_required, NO_PRIOR
from test_apt_cache_e2e import release_archive

ROOT = Path(__file__).resolve().parents[1]
BUILDX_VERSION = parse_pins((ROOT / DOCKERFILE).read_text()).client_version


class ManagedImageDocumentationTests(unittest.TestCase):
    def test_managed_image_pins_are_documented(self):
        doc = (ROOT / 'docs/MANAGED-IMAGES.md').read_text()
        dockerfiles = {}
        for path in ('runner/Dockerfile', 'controller/Dockerfile'):
            source = (ROOT / path).read_text()
            source = re.sub(r'^[ \t]*#[^\n]*\n', '', source, flags=re.MULTILINE)
            dockerfiles[path] = re.sub(r'\\[ \t]*\n', '', source)

        stages = re.compile(r'^[ \t]*(?i:FROM)[ \t]+(\S+)', re.MULTILINE)
        runner_base = stages.findall(dockerfiles['runner/Dockerfile'])[-1]
        controller_base = stages.findall(dockerfiles['controller/Dockerfile'])[-1]
        self.assertTrue(
            runner_base == controller_base and re.fullmatch(r'debian:[^@]+@sha256:[0-9a-f]{64}', runner_base),
            f'Expected the same Debian runtime tag and digest for runner {runner_base} and controller {controller_base}',
        )

        for path, dockerfile in dockerfiles.items():
            for image in stages.findall(dockerfile):
                with self.subTest(path=path, image=image):
                    self.assertRegex(image, r'@sha256:[0-9a-f]{64}$')
                    self.assertIn(image.split('@')[1], doc)

        runner = dockerfiles['runner/Dockerfile']
        runner_version = re.search(r'^[ \t]*(?i:ARG)[ \t]+RUNNER_VERSION=(\S+)', runner, re.MULTILINE)
        self.assertIsNotNone(runner_version, 'runner/Dockerfile is missing ARG RUNNER_VERSION')
        version = runner_version.group(1)
        with self.subTest(arg='RUNNER_VERSION'):
            self.assertIsNotNone(re.search(rf'\b{re.escape(version)}\b(?!\.\d)', doc),
                                 f'RUNNER_VERSION {version} is missing from MANAGED-IMAGES.md')

        for arg, digest in re.findall(r'^[ \t]*(?i:ARG)[ \t]+((?:DOCKER_CLI|COMPOSE|BUILDX)_SHA256_\w+)=(\S+)',
                                      runner, re.MULTILINE):
            with self.subTest(arg=arg):
                self.assertTrue(digest in doc, f'{arg} {digest} is missing from MANAGED-IMAGES.md')

        builder = re.search(r'^[ \t]*FROM[ \t]+golang:(\d+\.\d+\.\d+)', dockerfiles['controller/Dockerfile'],
                            re.MULTILINE | re.IGNORECASE)
        self.assertIsNotNone(builder, 'controller/Dockerfile is missing a versioned golang builder')
        self.assertRegex(dockerfiles['controller/Dockerfile'], r'(?m)^ENV GOTOOLCHAIN=local$')

    def test_only_controller_receives_app_key(self):
        import yaml

        compose = yaml.safe_load((ROOT / 'deploy/compose.yaml').read_text())
        key = 'github_app_private_key'
        self.assertEqual(set(compose['secrets']), {key})
        self.assertTrue(compose['secrets'][key]['file'].startswith('${CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE:?'))
        runner = compose['services']['runner-image']
        self.assertEqual(runner['build']['context'], '../runner')
        self.assertEqual(set(runner['build']['args']), {'CI_FLEET_COMMIT', 'SOURCE_DATE_EPOCH', 'RUNNER_VERSION'})
        self.assertNotRegex((ROOT / "runner/Dockerfile").read_text(), r"(?im)^[ \t]*(?:ADD|COPY)\s")
        controller = compose['services']['controller']
        self.assertEqual(controller['environment']['DOCKER_HOST'], 'unix:///run/ci-fleet/locks/docker.sock')
        self.assertEqual(controller['depends_on']['docker-socket-proxy']['condition'], 'service_healthy')
        self.assertNotIn('/var/run/docker.sock', json.dumps(controller))
        self.assertIn('/var/run/docker.sock:/var/run/docker.sock', compose['services']['docker-socket-proxy']['volumes'])
        consumers = {name: service['secrets'] for name, service in compose['services'].items()
                     if service.get('secrets')}
        self.assertEqual(consumers, {'controller': [key]})
        for name, service in compose['services'].items():
            if name != 'controller':
                with self.subTest(service=name):
                    self.assertNotIn('CI_FLEET_GITHUB_APP_', json.dumps(service))
                    self.assertNotIn('/etc/ci-fleet', json.dumps(service))


class ImageSelectionTests(unittest.TestCase):
    def test_only_known_documentation_can_omit_the_pair_comparison(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            def git(*args):
                return subprocess.check_output(['git', '-C', str(root), *args], text=True).strip()
            def commit():
                git('add', '.')
                git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'test: fixture')
                return git('rev-parse', 'HEAD')
            git('init', '-q')
            (root / 'controller').mkdir(); (root / 'controller/Dockerfile').write_text('FROM fixture\n')
            (root / 'runner').mkdir(); (root / 'runner/Dockerfile').write_text('FROM fixture\n')
            base = commit()
            (root / 'docs').mkdir(); (root / 'docs/guide.md').write_text('guide\n')
            docs = commit()
            self.assertFalse(image_comparison_required(root, base, docs))
            self.assertTrue(image_comparison_required(root, NO_PRIOR, docs))
            (root / 'unknown-input').write_text('unknown\n')
            unknown = commit()
            self.assertTrue(image_comparison_required(root, docs, unknown))
            (root / 'controller/Dockerfile').rename(root / 'docs/former-dockerfile.md')
            renamed = commit()
            self.assertTrue(image_comparison_required(root, unknown, renamed))

    def test_documentation_comparison_stays_required_when_a_dockerfile_consumes_docs(self):
        from unittest.mock import patch
        for definition in ('COPY docs/ /guide', 'copy\tdocs/ /guide',
                           'RUN --mount=source=docs,target=/guide cat /guide',
                           'RUN --mount=source=docs,type=bind,target=/guide cat /guide',
                           'RUN --mount=type=bind,from=build,source=/out,target=/out --mount=type=bind,source=docs,target=/guide cat /guide'):
            with self.subTest(definition=definition), \
                    patch('local_validate.subprocess.check_output', return_value=b'docs/guide.md\0'), \
                    patch('local_validate.git', return_value=definition):
                self.assertTrue(image_comparison_required(Path('/unused'), 'a' * 40, 'b' * 40))

    def test_build_stage_output_mounts_remain_independent_of_documentation(self):
        from unittest.mock import patch
        for definition in ('RUN --mount=type=bind,from=build,source=/out,target=/out copy /out',
                           'RUN --mount=from=build,source=/out,target=/out copy /out'):
            with self.subTest(definition=definition), \
                    patch('local_validate.subprocess.check_output', return_value=b'docs/guide.md\0'), \
                    patch('local_validate.git', return_value=definition):
                self.assertFalse(image_comparison_required(Path('/unused'), 'a' * 40, 'b' * 40))


class ReferenceBuildTests(unittest.TestCase):
    def test_client_preflight_requires_the_reviewed_buildx_version(self):
        require_buildx(f'github.com/docker/buildx {BUILDX_VERSION} fixture', ROOT)
        for version in ('github.com/docker/buildx v0.0.0 fixture', '', 'unexpected'):
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, 'reviewed Docker Buildx'):
                require_buildx(version, ROOT)

    def test_cache_fixture_contains_the_portable_identity_capability_manifest(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'engine-capabilities.json').write_text('{"portable_managed_image_ids": true}')
            (root / 'runner').mkdir(); (root / 'runner/Dockerfile').write_text('FROM fixture')
            (root / 'unrelated').write_text('outside build fixture')
            raw = release_archive(root, b'engine-capabilities.json\0runner/Dockerfile\0unrelated\0')
            with tarfile.open(fileobj=io.BytesIO(raw)) as archive:
                self.assertEqual(set(archive.getnames()), {'engine-capabilities.json', 'runner/Dockerfile'})
                self.assertEqual(archive.extractfile('engine-capabilities.json').read(), (root / 'engine-capabilities.json').read_bytes())

    def test_direct_pair_uses_managed_arguments_and_cleans_its_builder_on_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            docker = root / 'docker'
            docker.write_text('''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
with Path(os.environ['COMMANDS']).open('a') as log: log.write(json.dumps(args) + '\\n')
if args[:2] == ['buildx', 'inspect']: print('BuildKit version: v0.35.2')
if args[:2] == ['buildx', 'version']: print('github.com/docker/buildx', os.environ['BUILDX_VERSION'], 'fixture')
if args[:2] == ['buildx', 'build'] and 'controller/Dockerfile' in args:
    raise SystemExit(int(os.environ.get('FAIL_BUILD', '0')))
''')
            docker.chmod(0o755)
            for failure in ('0', '37'):
                log = root / ('commands-' + failure)
                env = dict(os.environ, PATH=str(root) + ':' + os.environ['PATH'], COMMANDS=str(log), BUILDX_VERSION=BUILDX_VERSION,
                           CI_FLEET_COMMIT='a' * 40, CI_FLEET_VERSION='a' * 12,
                           CI_FLEET_RUNNER_IMAGE='fixture-runner', CI_FLEET_CONTROLLER_IMAGE='fixture-controller', FAIL_BUILD=failure)
                result = subprocess.run(['bash', str(ROOT / 'scripts/build-validation-images.sh')],
                                        cwd=ROOT, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, int(failure), result.stderr)
                commands = [json.loads(line) for line in log.read_text().splitlines()]
                builds = [command for command in commands if command[:2] == ['buildx', 'build']]
                self.assertEqual(len(builds), 2)
                for build in builds:
                    for argument in ('--no-cache', '--load', '--provenance=false', '--sbom=false',
                                     'CI_FLEET_COMMIT=' + 'a' * 40, 'SOURCE_DATE_EPOCH=1786752000'):
                        self.assertIn(argument, build)
                    self.assertNotIn('--secret', build)
                self.assertIn('CI_FLEET_VERSION=' + 'a' * 12, builds[1])
                self.assertEqual(commands[-1][:3], ['buildx', 'rm', '--force'])

    def test_unreviewed_buildx_client_is_rejected_before_creating_a_builder(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            docker = root / 'docker'
            docker.write_text('''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
with Path(os.environ['COMMANDS']).open('a') as log: log.write(json.dumps(args) + '\\n')
if args[:2] == ['buildx', 'version']: print('github.com/docker/buildx v0.31.0 fixture')
if args[:2] == ['buildx', 'inspect']: print('BuildKit version: v0.35.2')
''')
            docker.chmod(0o755)
            log = root / 'commands'
            env = dict(os.environ, PATH=str(root) + ':' + os.environ['PATH'], COMMANDS=str(log),
                       CI_FLEET_COMMIT='a' * 40, CI_FLEET_VERSION='a' * 12,
                       CI_FLEET_RUNNER_IMAGE='fixture-runner', CI_FLEET_CONTROLLER_IMAGE='fixture-controller')
            result = subprocess.run(['bash', str(ROOT / 'scripts/build-validation-images.sh')],
                                    cwd=ROOT, env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual([json.loads(line) for line in log.read_text().splitlines()], [['buildx', 'version']])


if __name__ == '__main__':
    unittest.main()
