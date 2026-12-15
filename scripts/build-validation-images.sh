#!/usr/bin/env bash
set -Eeuo pipefail
# shellcheck source=scripts/validation_diagnostics.sh
source "$(dirname "${BASH_SOURCE[0]}")/validation_diagnostics.sh"
# The cache comparison reuses this direct pair, with identical managed build inputs.
version=$(docker buildx version 2>/dev/null) || version=
python3 "$(dirname "${BASH_SOURCE[0]}")/buildx_pin.py" --check "$version"
builder=ci-fleet-validation-$(</proc/sys/kernel/random/uuid)
cleanup() { docker buildx rm --force "$builder" >/dev/null; }
docker buildx create --name "$builder" --driver docker-container \
  --driver-opt image=moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c >/dev/null
trap cleanup EXIT
[[ $(docker buildx inspect --bootstrap "$builder" | awk '$1 == "BuildKit" && $2 == "version:" {print $3}') == v0.35.2 ]] || exit 1
build=(docker buildx build --builder "$builder" --no-cache --load --provenance=false --sbom=false
  --build-arg "CI_FLEET_COMMIT=${CI_FLEET_COMMIT:?}" --build-arg SOURCE_DATE_EPOCH=1786752000)
validation_command runner-reference "${build[@]}" --tag "${CI_FLEET_RUNNER_IMAGE:?}" runner
validation_command controller-reference "${build[@]}" --build-arg "CI_FLEET_VERSION=${CI_FLEET_VERSION:?}" \
  --tag "${CI_FLEET_CONTROLLER_IMAGE:?}" --file controller/Dockerfile .
