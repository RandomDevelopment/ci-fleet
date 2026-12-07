#!/usr/bin/env bash
# shellcheck disable=SC2016  # backslash-$ in grep -E patterns is intentional here
set -Eeuo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
installer=$repo_root/scripts/install-tester.sh
runtime=$repo_root/scripts/tester-runtime.sh
test_install=$repo_root/scripts/test-install-tester.sh

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

if grep -Eq -- '[A-Za-z0-9_./-]+\.sh:[0-9]+' "$0"; then
  fail 'name the comparison in the failure text; a script:line cite drifts and points at the wrong line'
fi

[[ -x $0 ]] || fail 'numeric regression test is not executable'
if ! python3 -I -B - "$repo_root" <<'PY_VALIDATION_TASK'
import sys
sys.path.insert(0, sys.argv[1] + '/scripts')
from validation_tasks import require_registered_task
require_registered_task(('numeric-regressions', ['scripts/test-numeric-regressions.sh'], False))
PY_VALIDATION_TASK
then
  fail 'validation does not run numeric regressions'
fi

for f in "$installer" "$runtime" "$test_install"; do
  bash -n "$f" || fail "syntax error in $f (corrupted numeric comparison?)"
done

check_site() {
  local file=$1 label=$2 pattern=$3
  if grep -Eq -- '-private-repository' "$file"; then
    fail "$label: corrupted '-private-repository' token still present in $file"
  fi
  if ! grep -Eq "$pattern" "$file"; then
    fail "$label: expected numeric '-lt' comparison not found in $file"
  fi
}

check_site "$installer" 'install-tester.sh disk gate' 'used -lt 80'
check_site "$runtime" 'tester-runtime.sh environment count' 'count -lt \$max_environments'
check_site "$runtime" 'tester-runtime.sh disk warn' 'used -lt \$disk_warn'
check_site "$test_install" 'test-install-tester.sh timer order' '\$disable_line -lt \$check_line && \$check_line -lt \$enable_line'

bash -c 'used=20; disk_warn=80; [[ $used =~ ^[0-9]+$ && $used -lt $disk_warn ]]' || fail 'low disk usage should pass the warn gate'
if bash -c 'used=90; disk_warn=80; [[ $used =~ ^[0-9]+$ && $used -lt $disk_warn ]]'; then
  fail 'high disk usage should trip the warn gate'
fi
bash -c 'count=2; max=3; [[ -f /nonexistent || $count -lt $max ]]' || fail 'new environment below max should be allowed'
bash -c 'count=3; max=3; [[ -f /nonexistent || $count -lt $max ]]' && fail 'new environment at max should be rejected'
tmp_existing=$(mktemp); bash -c 'count=3; max=3; [[ -f '"$tmp_existing"' || $count -lt $max ]]' || fail 'existing environment at max should still be allowed via existing-state path'; rm -f "$tmp_existing"

printf 'NUMERIC_REGRESSIONS_OK\n'
