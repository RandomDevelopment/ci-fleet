#!/usr/bin/env bash
set -Eeuo pipefail
initializer=$1
engine_ref=$2
temporary_directory=$3
args=(
  --organization test-company --project test-app --architecture amd64
  --controller-image-digest "sha256:$(printf '3%.0s' {1..64})"
  --runner-image-digest "sha256:$(printf '4%.0s' {1..64})"
)
if "$initializer" "${args[@]}" --output "$temporary_directory/missing-engine.json" 2>"$temporary_directory/missing-engine.err"; then
  echo 'initializer accepted a missing engine revision' >&2
  exit 1
fi
grep -Fq -- 'required: --engine-ref' "$temporary_directory/missing-engine.err"
test ! -e "$temporary_directory/missing-engine.json"
args+=(--engine-ref "$engine_ref")
if "$initializer" "${args[@]}" --registry BAD --output "$temporary_directory/invalid.json"; then
  echo 'initializer accepted an invalid registry' >&2
  exit 1
fi
test ! -e "$temporary_directory/invalid.json"
"$initializer" "${args[@]}" --output "$temporary_directory/fleet.json"
test "$(stat -c '%a' "$temporary_directory/fleet.json")" = 644
