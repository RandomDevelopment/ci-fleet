#!/usr/bin/env bash
set -Eeuo pipefail
validator_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "${CI_FLEET_VALIDATION_ROOT:-$(dirname "${BASH_SOURCE[0]}")/..}"
cmp -s scripts/scan_committed_secrets.py templates/config-repository/scripts/scan_committed_secrets.py
python3 templates/config-repository/scripts/test_policy.py
python3 templates/config-repository/scripts/scan_committed_secrets.py
templates/config-repository/scripts/validate.sh
templates/config-repository/scripts/validate.sh --config templates/config-repository/examples/multi-host/fleet.json
temporary_directory="$(mktemp -d)"
trap 'rm -rf "$temporary_directory"' EXIT
engine_ref=$(git rev-parse HEAD)
bash "$validator_dir/validate-initializer.sh" templates/config-repository/scripts/init.sh "$engine_ref" "$temporary_directory"
