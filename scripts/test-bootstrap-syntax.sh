#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=$script_dir/bootstrap-github.sh

bash -n "$script" || { echo "FAIL bootstrap-github.sh is not valid bash (syntax error)"; exit 1; }

# shellcheck disable=SC2016  # literal \$SECONDS pattern, not expansion
if grep -Eq '\$SECONDS -private-repository \$deadline' "$script"; then
  echo "FAIL corrupted comparison operator present in registration deadline loop"
  exit 1
fi

# shellcheck disable=SC2016  # literal \$SECONDS pattern, not expansion
grep -Eq '\$SECONDS[[:space:]]+-lt[[:space:]]+\$deadline' "$script" \
  || { echo "FAIL registration deadline loop must compare \$SECONDS -lt \$deadline"; exit 1; }

echo "BOOTSTRAP_SYNTAX_OK"
