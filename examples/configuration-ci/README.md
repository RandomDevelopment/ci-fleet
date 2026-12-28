# Check a configuration commit in isolation

Use this optional example for a configuration that retains the v1.0.0
template release record and compatibility file. Keep existing checks,
private rules and release gates in place. This example has no deployment
or signing authority.

## Select the inputs

Use a protected job to select the exact configuration commit, its integrated
base and an independently reviewed commit of the
[configuration template](https://github.com/RandomDevelopment/ci-fleet-config-template).
The template commit must include `scripts/check_selective_adopter.py`.
Keep both Git repositories complete, with trusted Git metadata. Use a
separately pinned engine checkout for the packager and Compose files.
Never let a proposed configuration select the checker or runner.

Set `SOURCE_SHA`, `BASE_SHA` and `SUITE_SHA` to full lowercase commit IDs.
Use forty zeroes for the base only on a reviewed first integration.
The packager verifies local commit identities and ancestry. The caller
establishes which template revision and event identities are approved.

## Package and run

The trusted packaging step needs Git and Python 3.11 or newer. The example
runner uses Bash, GNU coreutils, `setsid` from util-linux, Docker Engine with BuildKit
and Compose. Run it on an approved
[disposable worker](../../docs/LOCAL-VALIDATION.md#tools-and-execution-boundary).
Replace the example paths with your protected checkouts. Keep the package
outside any Git repository, on the machine that owns the Docker daemon.

```bash
set -euo pipefail
engine=/trusted/ci-fleet
scratch=$(mktemp -d /tmp/configuration-ci.XXXXXXXX)
trap 'rm -rf -- "$scratch"' EXIT
python3 -I "$engine/scripts/configuration_bundle.py" \
  --repository /inputs/configuration --source "$SOURCE_SHA" --base "$BASE_SHA" \
  --template /trusted/ci-fleet-config-template --suite "$SUITE_SHA" \
  --output "$scratch/package"
"$engine/examples/configuration-ci/run.sh" "$scratch/package"
```

The [packager](../../scripts/configuration_bundle.py) creates a new private
directory. It bundles only the source branch and its reachable history.
It extracts the checker, `local_validate.py`, `validate.py` and
`fleet.schema.json` from the pinned template commit. Keep the package private
and intact until cleanup. Its history may include deleted configuration.

The build downloads Git and Python into a digest-pinned Debian base.
The check runs offline as an unprivileged user with a read-only input mount,
a read-only root filesystem and bounded temporary storage. It opens a bare
clone and runs only the pinned checker. Size the temporary storage for the
complete history. Keep the ordinary job deadline in the calling workflow.

Each run uses a distinct Compose project. The wrapper removes only that
project's containers, volumes and local images. On cancellation it gives
the Compose process group two seconds to stop before forcing it to exit. Allow
another 32 seconds for cleanup. A cleanup failure fails a successful check
and preserves any earlier failure status. A hard kill can
interrupt cleanup. Use the recorded project name and
[ownership labels](../../docs/HOST-MAINTENANCE.md#workload-leftovers-and-activation-proof)
to investigate before removing leftovers.
