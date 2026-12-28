#!/usr/bin/env bash
set -Eeuo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
python3 - "$repo_root" <<'PY'
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

repo = Path(sys.argv[1])
buildx_version = subprocess.check_output(['python3', str(repo / 'scripts/buildx_pin.py'), '--version'], text=True).strip()
fixture = (repo / 'scripts/test-install-worker-controller.sh').read_text()
docker_source = fixture.split('cat >"$fake_bin/docker" <<\'EOF\'\n', 1)[1].split('\nEOF', 1)[0]
with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    mock = root / 'docker'
    mock.write_text(docker_source)
    mock.chmod(0o755)
    old_revision, revision = '1' * 40, '2' * 40
    runner_id, controller_id, wrong_id = ('sha256:' + value * 64 for value in ('4', '3', '7'))
    old_runner, old_controller = ('sha256:' + value * 64 for value in ('5', '6'))
    environment = root / 'candidate.env'
    values = dict(CI_FLEET_ENGINE_REF=revision, CI_FLEET_COMMIT=revision, CI_FLEET_VERSION=revision[:12],
                  CI_FLEET_RUNNER_IMAGE='ci-fleet-runner:fixture', CI_FLEET_CONTROLLER_IMAGE='ci-fleet-controller:fixture',
                  CI_FLEET_RUNNER_IMAGE_DIGEST=runner_id, CI_FLEET_CONTROLLER_IMAGE_DIGEST=controller_id)
    environment.write_text(''.join(f'{key}={value}\n' for key, value in values.items()))
    env = os.environ | dict(PATH=str(root) + ':' + os.environ['PATH'],
                           FAKE_DEFAULT_BUILDX_VERSION=buildx_version,
                           FAKE_DOCKER_STATE=str(root / 'running'),
                           FAKE_RUNNER_IMAGE=values['CI_FLEET_RUNNER_IMAGE'],
                           FAKE_CONTROLLER_IMAGE=values['CI_FLEET_CONTROLLER_IMAGE'],
                           FAKE_RUNNER_IMAGE_STATE=str(root / 'runner-state'),
                           FAKE_CONTROLLER_IMAGE_STATE=str(root / 'controller-state'),
                           FAKE_RUNNER_IMAGE_ID_STATE=str(root / 'runner-id'),
                           FAKE_CONTROLLER_IMAGE_ID_STATE=str(root / 'controller-id'),
                           FAKE_AVAILABLE_IMAGE_IDS=str(root / 'available'),
                           FAKE_BUILDER_LOG=str(root / 'builders'),
                           FAKE_PARTIAL_RUNNER_IMAGE_ID=wrong_id)
    release = root / 'opaque-release'
    release.mkdir()
    (release / 'scripts').symlink_to(repo / 'scripts', target_is_directory=True)
    (release / 'engine-capabilities.json').write_text('{"schema_version":1,"capabilities":{"portable_managed_image_ids":false}}')
    builder_names = set()
    for case in ('create_failure', 'partial_create', 'bootstrap_failure', 'wrong_backend', 'missing_backend', 'partial', 'runner_mismatch', 'controller_mismatch', 'prepare', 'success'):
        (root / 'builders').write_text('')
        (root / 'running').touch()
        (root / 'runner-state').write_text(old_revision + '\n')
        (root / 'controller-state').write_text(old_revision + '\n')
        (root / 'runner-id').write_text(old_runner + '\n')
        (root / 'controller-id').write_text(old_controller + '\n')
        (root / 'available').write_text(old_runner + '\n' + old_controller + '\n')
        injected = dict(env)
        if case == 'create_failure': injected['FAKE_FAIL_BUILDER_CREATE'] = '1'
        if case == 'partial_create': injected['FAKE_PARTIAL_BUILDER_CREATE'] = '1'
        if case == 'bootstrap_failure': injected['FAKE_FAIL_BUILDER_BOOTSTRAP'] = '1'
        if case == 'wrong_backend': injected['FAKE_BUILDKIT_VERSION'] = 'v0.32.1'
        if case == 'missing_backend': injected['FAKE_BUILDKIT_VERSION'] = ''
        if case == 'partial': injected['FAKE_PARTIAL_BUILD_FAIL'] = '1'
        if case == 'runner_mismatch': injected['FAKE_BUILT_RUNNER_IMAGE_ID'] = wrong_id
        if case == 'controller_mismatch': injected['FAKE_BUILT_CONTROLLER_IMAGE_ID'] = wrong_id
        command = ['bash', str(repo / 'scripts/build-managed-images.sh'), str(release), str(environment)]
        if case == 'prepare': command.append(str(root / 'manifest'))
        result = subprocess.run(command,
                                env=injected, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        assert (result.returncode == 0) == (case in ('prepare', 'success')), (case, result.stdout)
        operations = (root / 'builders').read_text().splitlines()
        create = shlex.split(operations[0].split('|', 1)[1])
        builder = create[create.index('--name') + 1]
        assert builder.startswith('ci-fleet-managed-') and builder not in builder_names, operations
        builder_names.add(builder)
        assert operations[1:] == ([] if case == 'create_failure' else [f'rm|buildx rm --force {builder}']), operations
        assert not (root / 'running.builder').exists(), case
        if case == 'partial_create': assert result.returncode == 124, result.stdout
        for role in ('runner', 'controller'):
            assert (root / f'{role}-id.stage').exists() == (case == 'prepare'), case
        expected = (runner_id, controller_id) if case == 'success' else (old_runner, old_controller)
        assert tuple((root / name).read_text().strip() for name in ('runner-id', 'controller-id')) == expected, case
        assert (root / 'running').exists(), case
        if case == 'prepare':
            tags = (root / 'manifest').read_text().splitlines()
            assert len(tags) == 2 and all('-staged-' in tag for tag in tags), tags
        if case != 'success':
            assert (root / 'runner-state').read_text().strip() == old_revision, case
            assert (root / 'controller-state').read_text().strip() == old_revision, case
    (root / 'runner-state').write_text(old_revision + '\n')
    (root / 'runner-id').write_text(old_runner + '\n')
    subprocess.run([str(mock), 'image', 'tag', runner_id, values['CI_FLEET_RUNNER_IMAGE']], env=env, check=True)
    assert (root / 'runner-state').read_text().strip() == revision
    assert (root / 'runner-id').read_text().strip() == runner_id
    reject_cleanup = root / 'reject-cleanup.sh'
    reject_cleanup.write_text('rm() { [[ ${!#} != */.managed-build.* ]] && command rm "$@"; }\n')
    result = subprocess.run(command + [str(root / 'manifest')], env=env | {'BASH_ENV': str(reject_cleanup)},
                            capture_output=True, text=True)
    assert result.returncode and 'cleanup incomplete' in result.stderr, result.stderr
    assert not list(root.glob('*-id.stage')), 'failed temporary cleanup retained unclaimed staged tags'
    shutil.rmtree(next(root.glob('.managed-build.*')))

    installer = (repo / 'scripts/install-worker-controller.sh').read_text()
    cleanup = installer[installer.index('declare -A prepared_image_tags='):installer.index('\nrequire_commands() {')]
    build = installer[installer.index('record_prepared_image_tags() {'):installer.index('\ncontroller_status() {')]
    mappings = installer[installer.index('managed_image_mappings() {'):installer.index('\nmanaged_images_match() {')]
    signals = installer[installer.index('rollback_and_exit() {'):installer.index('on_policy_term() {')]
    harness = cleanup + build + mappings + signals + '''
staging_paths=()
transaction_active=false
trap on_term TERM
image_metadata_path() { :; }
build_managed_images "$1" "$2"
exit "$3"
'''
    handoff = root / 'handoff'
    (handoff / 'scripts').mkdir(parents=True)
    (handoff / 'scripts/build-managed-images.sh').write_text(r'''
printf '%s\n' "$FAKE_RUNNER_TAG" "$FAKE_CONTROLLER_TAG" >"$3"
if [[ $FAKE_INTERRUPT == 1 ]]; then kill -TERM "$PPID"; fi
''')
    log = root / 'cleanup.log'
    scratch = root / 'installer-temporary'
    scratch.mkdir()
    portable = root / 'portable.env'
    portable.write_text(environment.read_text() + f'CI_FLEET_RUNNER_RUNTIME_IMAGE_ID={old_runner}\n'
                        f'CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID={old_controller}\n')
    for failure, status in (('', 0), ('image-remove', 0), ('image-inventory', 7), ('image-remains', 0),
                            ('', 143), ('image-remove', 143), ('foreign-tag', 143), ('mixed-build', 143),
                            ('mixed-build', 1), ('retagged', 143)):
        interrupted = status == 143
        runner, controller = (old_runner, old_controller) if interrupted else (runner_id, controller_id)
        if failure == 'retagged':
            runner = wrong_id
        (root / 'runner-id.stage').write_text(runner + '\n')
        (root / 'controller-id.stage').write_text(controller + '\n')
        controller_tag = tags[1]
        if failure == 'foreign-tag':
            controller_tag = env['FAKE_CONTROLLER_IMAGE']
        if failure == 'mixed-build':
            controller_tag = env['FAKE_CONTROLLER_IMAGE'] + '-staged-11111111-1111-4111-8111-111111111111'
        log.write_text('')
        injected = dict(env, TMPDIR=str(scratch), FAKE_BUILD_CLEANUP_FAILURE=failure, FAKE_TRANSACTION_LOG=str(log),
                        FAKE_INTERRUPT='1' if interrupted else '0', FAKE_RUNNER_TAG=tags[0], FAKE_CONTROLLER_TAG=controller_tag)
        result = subprocess.run(['bash', '-euo', 'pipefail', '-c', harness, 'fixture', str(handoff),
                                 str(portable if interrupted else environment), '7' if status == 7 else '0'],
                                env=injected, capture_output=True, text=True)
        assert result.returncode == status and not any(scratch.iterdir()), (failure, status, result.returncode, result.stderr)
        operations = log.read_text().splitlines()
        if failure in ('foreign-tag', 'mixed-build'):
            assert not operations, operations
        if failure == 'retagged':
            assert (root / 'runner-id.stage').read_text().strip() == wrong_id
            assert not (root / 'controller-id.stage').exists()
        else:
            assert len(list(root.glob('*-id.stage'))) == (2 if failure else 0), (failure, status)
        if not failure:
            assert sorted(line for line in operations if line.startswith('docker image rm ')) == sorted(
                f'docker image rm {tag}' for tag in tags), (status, operations)
        assert ('cleanup incomplete' in result.stderr) == bool(failure), (failure, result.stderr)

    for failure in ('image-remove', 'image-inventory', 'image-remains', 'builder-remove', 'builder-inventory'):
        result = subprocess.run(command, env=env | {'FAKE_BUILD_CLEANUP_FAILURE': failure}, capture_output=True, text=True)
        assert result.returncode and 'cleanup incomplete' in result.stderr, (failure, result.stderr)
        assert not list(root.glob('.managed-build.*')), failure
        assert (root / 'running').exists(), failure
    for case in ('enabled', 'failure', 'invalid', 'removed', 'ambient'):
        secret_copy = root / 'secret-copy'
        secret_copy.unlink(missing_ok=True)
        proxy = 'http://cache.example.invalid:3142'
        extra = '' if case in ('removed', 'ambient') else f'CI_FLEET_APT_HTTP_PROXY={proxy}\n'
        if case == 'invalid': extra = 'CI_FLEET_APT_HTTP_PROXY=http://user:password@cache.example.invalid\n'
        environment.write_text(''.join(f'{key}={value}\n' for key, value in values.items()) + extra)
        injected = dict(env, FAKE_APT_SECRET_CONFIG=str(secret_copy))
        if case == 'ambient': injected['CI_FLEET_APT_HTTP_PROXY'] = proxy
        if case == 'failure': injected['FAKE_FAIL_BUILD'] = '1'
        result = subprocess.run(['bash', str(repo / 'scripts/build-managed-images.sh'), str(release), str(environment)],
                                env=injected, capture_output=True, text=True)
        assert (result.returncode == 0) == (case in ('enabled', 'removed', 'ambient')), (case, result.stderr)
        assert secret_copy.exists() == (case == 'enabled'), case
        if secret_copy.exists():
            assert f'Acquire::http::Proxy "{proxy}";' in secret_copy.read_text()
            assert 'Acquire::https::Proxy "DIRECT";' in secret_copy.read_text()
        assert proxy not in result.stdout + result.stderr and 'password' not in result.stdout + result.stderr
print('MANAGED_IMAGE_STAGING_TESTS_OK')
PY
