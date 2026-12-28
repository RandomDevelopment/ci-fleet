#!/bin/sh
set -eu
input=$1
source_sha=$(cat "$input/source")
base_sha=$(cat "$input/base")
git clone --quiet --bare --branch source --template= "$input/source.bundle" config.git
test "$(git -C config.git rev-parse HEAD)" = "$source_sha"
exec python3 -IB "$input/suite/scripts/check_selective_adopter.py" \
  --repository "$PWD/config.git" --source "$source_sha" --base "$base_sha"
