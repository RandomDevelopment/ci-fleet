#!/usr/bin/env python3
"""Require host entrypoints to keep Python from writing release bytecode."""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"

# Validation helpers run from a disposable checkout, where __pycache__ is ignored.
# Host entrypoints run from immutable releases and must not create those caches.
EXCLUDED = re.compile(r"^(?:test[-_]|validate|build-validation-images\.sh$|validation_diagnostics\.sh$)")
EXPORT = re.compile(r"(?m)^[ \t]*export PYTHONDONTWRITEBYTECODE=1[ \t]*$")
INVOKE = re.compile(r"""python3(?P<flags>(?:[ \t]+-[A-Za-z]+)*)[ \t]+(?P<arg>[^\s]+\.py["']?)""")
FIX = "export PYTHONDONTWRITEBYTECODE=1"


def host_scripts(root: Path = SCRIPTS) -> list[Path]:
    return sorted(
        path for path in root.glob("*.sh")
        if path.is_file() and not EXCLUDED.match(path.name)
    )


def unguarded_invocations(source: str) -> list[str]:
    if EXPORT.search(source):
        return []
    missing = []
    for match in INVOKE.finditer(source):
        flags = match.group("flags")
        if "B" in flags.replace("-", ""):
            continue
        missing.append(match.group(0).strip())
    return missing


def violations(root: Path = SCRIPTS) -> list[str]:
    found = []
    for path in host_scripts(root):
        missing = unguarded_invocations(path.read_text())
        if missing:
            found.append(
                f"{path.relative_to(root.parent)} runs Python without disabling bytecode; "
                f"add {FIX} or invoke python3 -B"
            )
    return found


class BytecodeGuardTests(unittest.TestCase):
    def test_host_entrypoints_disable_python_bytecode(self):
        found = violations()
        self.assertEqual(found, [], "\n".join(found))

    def test_export_or_python_b_satisfies_the_guard(self):
        self.assertEqual(unguarded_invocations("export PYTHONDONTWRITEBYTECODE=1\npython3 scripts/health.py\n"), [])
        self.assertEqual(unguarded_invocations('python3 -EsB "$observer/scripts/tester_snapshot.py"\n'), [])
        self.assertEqual(
            unguarded_invocations('python3 "$script_dir/health.py"\n'),
            ['python3 "$script_dir/health.py"'],
        )

    def test_inline_python_does_not_require_a_file_guard(self):
        self.assertEqual(unguarded_invocations("python3 - \"$state_file\" <<'PY'\n"), [])


if __name__ == "__main__":
    unittest.main()
